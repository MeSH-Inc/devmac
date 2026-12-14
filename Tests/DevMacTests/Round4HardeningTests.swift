import XCTest
import Foundation
@testable import DevMacCore

final class Round4HardeningTests: XCTestCase {
    private let studioHardware = HardwareProfile(
        performanceCores: 12,
        efficiencyCores: 4,
        totalCores: 16,
        memoryGiB: 64,
        architecture: "arm64",
        macOSVersion: "26.7.4",
        hasBattery: false,
        supportsHighPowerMode: true
    )

    private func makeAPFSPlist(mountPoint: String, name: String, uuid: String?) -> String {
        let uuidEntry = uuid.map { "<key>VolumeUUID</key><string>\($0)</string>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>VolumeName</key><string>\(name)</string>
            \(uuidEntry)
            <key>FilesystemName</key><string>APFS</string>
            <key>Internal</key><false/>
            <key>WritableVolume</key><true/>
            <key>APFSContainerFree</key><integer>300000000000</integer>
            <key>APFSContainerSize</key><integer>1000000000000</integer>
        </dict></plist>
        """
    }

    // MARK: - 1. Actual v0.3.0 Legacy Receipt Without postApplySHA256 / managedSection (Astra P0-1)

    func testLegacyV030ReceiptWithoutPostApplyHashProtectsUserEditsOnBothPreexistingAndCreatedFiles() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        let zshrcPath = fs.expandTilde("~/.zshrc")
        let createdPath = fs.expandTilde("~/.config/devmac/env.sh")
        let backupDir = fs.expandTilde("~/.config/devmac/backups/20260115-090000-LEG1")
        let backupZshrc = "\(backupDir)/zshrc.bak"

        try fs.writeString("# original pre-devmac zshrc\nexport EDITOR=vim\n", toPath: backupZshrc)
        // User edited BOTH ~/.zshrc and created file after v0.3.0 apply:
        let editedZshrc = "# original pre-devmac zshrc\nexport EDITOR=nvim\nexport MY_CUSTOM=1\n"
        let editedCreated = "# user customized env.sh\nexport EXTRA=1\n"
        try fs.writeString(editedZshrc, toPath: zshrcPath)
        try fs.writeString(editedCreated, toPath: createdPath)

        // Decode an authentic v0.3.0 schema JSON receipt (schemaVersion 1, no postApplySHA256, no managedSection)
        let v030JSON = """
        {
          "schemaVersion": 1,
          "id": "20260115-090000-LEG1",
          "createdAtISO8601": "2026-01-15T09:00:00Z",
          "profile": "agentic",
          "macOSVersion": "15.4",
          "backupDirectory": "\(backupDir)",
          "records": [
            {
              "ruleID": "dev.homebrew-agent-env",
              "kind": "restore-file",
              "summary": "Restore ~/.zshrc",
              "payload": {
                "path": "\(zshrcPath)",
                "existed": "true",
                "backupPath": "\(backupZshrc)"
              }
            },
            {
              "ruleID": "dev.homebrew-agent-env",
              "kind": "restore-file",
              "summary": "Remove ~/.config/devmac/env.sh",
              "payload": {
                "path": "\(createdPath)",
                "existed": "false"
              }
            }
          ],
          "isReverted": false
        }
        """
        let receiptPath = fs.expandTilde("~/.config/devmac/receipts/20260115-090000-LEG1.json")
        try fs.writeString(v030JSON, toPath: receiptPath)

        let decoded = try ReceiptStore(fs: fs).load(fromPath: receiptPath)
        XCTAssertEqual(decoded.schemaVersion, 1)

        // Dry-run and live revert MUST both refuse to overwrite or delete files lacking postApplySHA256!
        let dryRev = DevMacEngine.revert(receipt: decoded, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: true)
        XCTAssertEqual(dryRev.conflictCount, 2)
        XCTAssertFalse(dryRev.isComplete)

        let liveRev = DevMacEngine.revert(receipt: decoded, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(liveRev.conflictCount, 2)
        XCTAssertFalse(liveRev.isComplete)
        XCTAssertEqual(try fs.readString(atPath: zshrcPath), editedZshrc, "Preexisting edited file must NOT be clobbered by legacy receipt")
        XCTAssertEqual(try fs.readString(atPath: createdPath), editedCreated, "Created edited file must NOT be deleted by legacy receipt")

        // When preexisting file already matches its backup byte-for-byte, legacy receipt succeeds cleanly as alreadyClean!
        try fs.writeString("# original pre-devmac zshrc\nexport EDITOR=vim\n", toPath: zshrcPath)
        let matchBakRev = DevMacEngine.revert(receipt: decoded, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        let zshOutcome = try XCTUnwrap(matchBakRev.outcomes.first(where: { $0.title.contains(".zshrc") }))
        XCTAssertEqual(zshOutcome.status, .alreadyConfigured)
        XCTAssertEqual(zshOutcome.revertDisposition, .alreadyClean)
    }

    // MARK: - 2. Missing / Corrupted Backup Blocks Managed-Section Merge (Astra P0-2 / Opus P2-2)

    func testManagedSectionMergeFailsCleanlyWhenBackupIsMissingOrCorrupted() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        let zshrcPath = fs.expandTilde("~/.zshrc")
        try fs.writeString("# original user shell\n", toPath: zshrcPath)

        // First apply creates managed section in ~/.zshrc
        let ctx1 = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.quietCLI])
        let app1 = try DevMacEngine.apply(context: ctx1, dryRun: false, onlyIDs: ["dev.quiet-cli-env"])
        let r1Path = try XCTUnwrap(app1.receiptPath)
        let r1 = try ReceiptStore(fs: fs).load(fromPath: r1Path)

        // Add external user edit after apply so revert enters managed-section merge path
        let afterEdit = try fs.readString(atPath: zshrcPath) + "\nexport MY_USER_EDIT=1\n"
        try fs.writeString(afterEdit, toPath: zshrcPath)

        // Locate backupPath for ~/.zshrc in receipt 1
        let zshRecord = try XCTUnwrap(r1.records.first(where: { $0.kind == .restoreFile && $0.payload["path"] == zshrcPath }))
        let bakPath = try XCTUnwrap(zshRecord.payload["backupPath"])

        // 2a. Corrupt backup bytes -> MUST fail and leave ~/.zshrc untouched!
        try fs.writeString("# TAMPERED BACKUP\n", toPath: bakPath)
        let corruptDry = DevMacEngine.revert(receipt: r1, receiptPath: r1Path, fs: fs, runner: runner, allowSudo: true, dryRun: true)
        XCTAssertEqual(corruptDry.failedCount, 1)
        let corruptLive = DevMacEngine.revert(receipt: r1, receiptPath: r1Path, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(corruptLive.failedCount, 1)
        XCTAssertFalse(corruptLive.isComplete)
        XCTAssertEqual(try fs.readString(atPath: zshrcPath), afterEdit, "Corrupted backup must NOT trigger section strip")

        // 2b. Missing backup file -> MUST fail and leave ~/.zshrc untouched!
        try fs.removeRegularFile(atPath: bakPath)
        let missingLive = DevMacEngine.revert(receipt: r1, receiptPath: r1Path, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(missingLive.failedCount, 1)
        XCTAssertEqual(try fs.readString(atPath: zshrcPath), afterEdit, "Missing backup must NOT silently strip managed block")
    }

    // MARK: - 3. Forced Cargo Merge + Post-Apply Edit Refuses Lossy Strip (Astra P1-1 / Opus P1-2)

    func testForceCargoMergeWithPostApplyEditRefusesPartialStripAndPreservesUserTables() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["cargo"] {
                return CommandResult(exitCode: 0, stdout: "/Users/testdev/.cargo/bin/cargo\n", stderr: "")
            }
            if exe == "cargo", args == ["--version"] {
                return CommandResult(exitCode: 0, stdout: "cargo 1.92.0 (abc 2026-01-01)\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        let origCargo = """
        [alias]
        t = "nextest run"

        [build]
        jobs = 4
        rustc-wrapper = "custom-wrapper"
        """
        try fs.writeString(origCargo, toPath: cargoPath)

        var rustOpts = RustOptions()
        rustOpts.forceCargoConfigMerge = true
        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studioHardware,
            profile: .agentic,
            rustOptions: rustOpts,
            enabledModules: [.rust]
        )
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["rust.cargo-config"])
        XCTAssertEqual(applied.outcomes.first?.status, .applied)

        let receiptPath = try XCTUnwrap(applied.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: receiptPath)
        let cargoRec = try XCTUnwrap(receipt.records.first(where: { $0.kind == .restoreFile && $0.payload["path"] == cargoPath }))
        XCTAssertEqual(cargoRec.payload["nonManagedContentChanged"], "true", "Force merge altering non-managed tables must record nonManagedContentChanged=true")

        // User edits an unrelated section after apply
        let editedAfter = try fs.readString(atPath: cargoPath) + "\n[registries.crates-io]\nprotocol = \"sparse\"\n"
        try fs.writeString(editedAfter, toPath: cargoPath)

        let rev = DevMacEngine.revert(receipt: receipt, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(rev.conflictCount, 1, "Revert must refuse lossy section-strip when non-managed tables were stripped during apply")
        XCTAssertFalse(rev.isComplete)
        XCTAssertEqual(try fs.readString(atPath: cargoPath), editedAfter, "User's post-apply edits must be preserved")
    }

    // MARK: - 4. TOML Inline Tables, Closed Ancestors & Multiline Strings Under Skipped Tables (Astra P0-3)

    func testTOMLScannerAndRemovalHandleNestedInlineTablesClosedAncestorsAndSkippedMultilineStrings() throws {
        // 4a. Root-level nested inline table `profile = { dev = { debug = 1 } }`
        let nestedInline = """
        profile = { dev = { debug = 1 } }

        [alias]
        c = "check"
        """
        let scan1 = ManagedBlock.scanExternalTOML(in: nestedInline, ignoringSection: "rust-cargo")
        XCTAssertTrue(scan1.tables.contains("profile.dev"))
        XCTAssertTrue(scan1.inlineTableRoots.contains("profile"))
        XCTAssertTrue(scan1.conflicts(with: ["profile.dev"]).contains("profile.dev"))
        // Closed inline table ancestor `profile = { ... }` also blocks adding `[profile.release]` under TOML 1.0!
        XCTAssertTrue(scan1.conflicts(with: ["profile.release"]).contains("profile"))

        // 4b. Multiline string containing `[net]` inside a skipped `[env]` table must NOT terminate skipping or match `[net]`!
        let skippedWithMultiline = """
        [alias]
        b = "build"

        [env]
        DOC = \"\"\"
        [net]
        git-fetch-with-cli = false
        \"\"\"
        EXTRA = "still-in-env"

        [alias.extra]
        k = "v"
        """
        let scan2 = ManagedBlock.scanExternalTOML(in: skippedWithMultiline, ignoringSection: "rust-cargo")
        XCTAssertTrue(scan2.tables.contains("env"))
        XCTAssertFalse(scan2.tables.contains("net"), "Fake [net] inside multiline string under [env] must NOT be parsed as a real table")

        let stripped = try ManagedBlock.removeConflictingTOMLTablesChecked(["env"], ignoringSection: "rust-cargo", from: skippedWithMultiline)
        XCTAssertFalse(stripped.contains("EXTRA = \"still-in-env\""), "Content after multiline string inside skipped [env] must still be removed")
        XCTAssertFalse(stripped.contains("git-fetch-with-cli"), "Multiline body inside skipped [env] must be removed")
        XCTAssertTrue(stripped.contains("[alias]"))
        XCTAssertTrue(stripped.contains("[alias.extra]"))
        XCTAssertTrue(stripped.contains("k = \"v\""))

        // 4c. Root-level dotted key `profile.dev.debug = 1` outside managed block also blocks `[profile.dev]`
        let dotted = """
        profile.dev.debug = 1

        [alias]
        x = "check"
        """
        let scan3 = ManagedBlock.scanExternalTOML(in: dotted, ignoringSection: "rust-cargo")
        XCTAssertTrue(scan3.conflicts(with: ["profile.dev"]).contains("profile.dev"))
    }

    // MARK: - 5. Dangling Symlink Dotfile Preserved Across Apply & Revert + POSIX Mode Preservation (Astra P1-2 / Opus P2-3 + Nit 3)

    func testDanglingSymlinkDotfileAndPosixPermissionsPreservedAcrossApplyAndRevert() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        // 5a. Dangling symlink ~/.zshrc -> ~/dotfiles/zshrc (target does not exist yet!)
        let dotfilesDir = fs.expandTilde("~/dotfiles")
        try fs.createDirectory(atPath: dotfilesDir)
        let targetPath = "\(dotfilesDir)/zshrc"
        let zshrcPath = fs.expandTilde("~/.zshrc")
        XCTAssertEqual(symlink(targetPath, zshrcPath), 0)
        XCTAssertTrue(fs.isSymlink(atPath: zshrcPath))
        XCTAssertFalse(fs.fileExists(atPath: zshrcPath))

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.quietCLI])
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["dev.quiet-cli-env"])
        XCTAssertEqual(applied.outcomes.first?.status, .applied)
        XCTAssertTrue(fs.isSymlink(atPath: zshrcPath), "Symlink must stay a symlink after apply")
        XCTAssertTrue(fs.fileExists(atPath: targetPath), "Apply should create the dangling symlink's target file")

        let rPath = try XCTUnwrap(applied.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: rPath)
        let zshRec = try XCTUnwrap(receipt.records.first(where: { $0.kind == .restoreFile && $0.payload["path"] == zshrcPath }))
        XCTAssertEqual(zshRec.payload["wasDanglingSymlink"], "true")
        XCTAssertEqual(zshRec.payload["resolvedTargetPath"], URL(fileURLWithPath: targetPath).standardizedFileURL.path)

        let rev = DevMacEngine.revert(receipt: receipt, receiptPath: rPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(rev.isComplete)
        XCTAssertTrue(fs.isSymlink(atPath: zshrcPath), "Original user symlink MUST survive revert!")
        XCTAssertFalse(fs.fileExists(atPath: targetPath), "Target created by apply should be removed cleanly")

        // 5b. Preexisting 0600 ~/.ssh/config preserves 0600 permissions through apply AND revert (including symlinked target!)
        let realSSH = fs.expandTilde("~/dotfiles/ssh_config")
        try fs.writeString("Host prod\n  User ops\n", toPath: realSSH, posixPermissions: 0o600)
        let sshConfig = fs.expandTilde("~/.ssh/config")
        try fs.createDirectory(atPath: fs.expandTilde("~/.ssh"), posixPermissions: 0o700)
        XCTAssertEqual(symlink(realSSH, sshConfig), 0)
        XCTAssertEqual(fs.posixPermissions(atPath: sshConfig), 0o600, "posixPermissions must stat(2) through symlink to real target mode")

        let netCtx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard, enabledModules: [.netDev])
        let netApp = try DevMacEngine.apply(context: netCtx, dryRun: false, onlyIDs: ["net.ssh-mux"])
        XCTAssertEqual(netApp.outcomes.first?.status, .applied)
        XCTAssertEqual(fs.posixPermissions(atPath: realSSH), 0o600, "Apply must preserve 0600 mode on ~/.ssh/config target")

        let netRev = DevMacEngine.revert(
            receipt: try ReceiptStore(fs: fs).load(fromPath: try XCTUnwrap(netApp.receiptPath)),
            fs: fs,
            runner: runner,
            allowSudo: true,
            dryRun: false
        )
        XCTAssertTrue(netRev.isComplete)
        XCTAssertEqual(fs.posixPermissions(atPath: realSSH), 0o600, "Revert must restore 0600 mode on ~/.ssh/config target")
    }

    // MARK: - 6. Launchd Verified Bootout, Retry-Safe Bootstrap & Live-Only MaxFiles Repair (Astra P1-5, P1-6, P1-8 / Opus P2-9)

    func testLaunchdBootoutFailureVerificationRetrySafeBootstrapAndLiveOnlyMaxFilesRepair() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 6a. Failed launchctl bootout while service is STILL loaded must fail and NOT delete the plist!
        let plistPath = fs.expandTilde("~/Library/LaunchAgents/dev.devmac.test.plist")
        let plistBody = "<plist>v1</plist>"
        try fs.writeString(plistBody, toPath: plistPath)
        let bootoutFailRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args.first == "bootout" {
                return CommandResult(exitCode: 5, stdout: "", stderr: "Input/output error")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let bootoutReceipt = StateReceipt(
            id: "bootout-fail",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "test.agent", kind: .launchAgentRemove, summary: "Unload agent", payload: [
                    "path": plistPath,
                    "label": "dev.devmac.test",
                    "existed": "false",
                    "fileChanged": "true",
                    "postApplySHA256": RuleHelpers.sha256Hex(of: Data(plistBody.utf8)),
                ])
            ]
        )
        let bootoutRev = DevMacEngine.revert(receipt: bootoutReceipt, fs: fs, runner: bootoutFailRunner, allowSudo: true, dryRun: false)
        XCTAssertEqual(bootoutRev.failedCount, 1)
        XCTAssertTrue(fs.fileExists(atPath: plistPath), "Plist MUST NOT be deleted when launchctl bootout failed and service is still loaded")

        // 6b. Preexisting loaded agent: restore bytes succeed, bootstrap fails on attempt 1 -> retry attempt 2 recognizes matchesBackupAlready and bootstraps cleanly!
        let prePath = fs.expandTilde("~/Library/LaunchAgents/dev.devmac.pre.plist")
        let preBakPath = fs.expandTilde("~/.config/devmac/backups/pre.plist.bak")
        let origData = Data("<plist>original</plist>".utf8)
        let newData = Data("<plist>updated</plist>".utf8)
        try fs.writeData(origData, toPath: preBakPath)
        try fs.writeData(newData, toPath: prePath)

        var bootstrapAttempts = 0
        var isLoaded = true
        let retryRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args.first == "bootout" {
                isLoaded = false
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return isLoaded
                    ? CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
                    : CommandResult(exitCode: 113, stdout: "", stderr: "Could not find service")
            }
            if exe == "/bin/launchctl", args.first == "bootstrap" {
                bootstrapAttempts += 1
                if bootstrapAttempts == 1 {
                    return CommandResult(exitCode: 5, stdout: "", stderr: "transient bootstrap error")
                }
                isLoaded = true
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let retryReceipt = StateReceipt(
            id: "retry-bootstrap",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "test.pre", kind: .launchAgentRemove, summary: "Restore pre agent", payload: [
                    "path": prePath,
                    "label": "dev.devmac.pre",
                    "existed": "true",
                    "priorLoaded": "true",
                    "fileChanged": "true",
                    "backupPath": preBakPath,
                    "backupSHA256": RuleHelpers.sha256Hex(of: origData),
                    "postApplySHA256": RuleHelpers.sha256Hex(of: newData),
                ])
            ]
        )
        let attempt1 = DevMacEngine.revert(receipt: retryReceipt, fs: fs, runner: retryRunner, allowSudo: true, dryRun: false)
        XCTAssertEqual(attempt1.failedCount, 1, "Attempt 1 fails on transient bootstrap error after restoring original bytes")
        XCTAssertEqual(try fs.readData(atPath: prePath), origData)

        let attempt2 = DevMacEngine.revert(receipt: retryReceipt, fs: fs, runner: retryRunner, allowSudo: true, dryRun: false)
        XCTAssertTrue(attempt2.isComplete, "Attempt 2 must recognize matchesBackupAlready instead of reporting conflict, and complete bootstrap!")
        XCTAssertEqual(bootstrapAttempts, 2)
        XCTAssertTrue(isLoaded)

        // 6c. MaxFilesLimitRule live-only repair (plist already matches & loaded, only live soft limit drifted) MUST NOT bootout daemon on revert!
        let fs3 = try SandboxFileSystem()
        defer { fs3.cleanup() }
        try fs3.writeString(MaxFilesLimitRule.plistContent(soft: 65536, hard: "unlimited"), toPath: MaxFilesLimitRule.launchDaemonPath)
        var currentSoft = "256"
        var bootoutCalled = false
        let liveOnlyRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    \(currentSoft)            unlimited\n", stderr: "")
            }
            if exe == "/bin/launchctl", args == ["print", "system/\(MaxFilesLimitRule.launchDaemonLabel)"] {
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            if exe == "/usr/bin/sudo" {
                if args.contains("bootout") { bootoutCalled = true }
                if args.contains("limit"), args.count >= 5 { currentSoft = args[4] }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let limCtx = SettingContext(fs: fs3, runner: liveOnlyRunner, hardware: studioHardware, profile: .agentic)
        let limApp = try DevMacEngine.apply(context: limCtx, dryRun: false, onlyIDs: ["limits.maxfiles"])
        XCTAssertEqual(limApp.outcomes.first?.status, .applied)
        XCTAssertEqual(currentSoft, "65536")

        let limReceipt = try ReceiptStore(fs: fs3).load(fromPath: try XCTUnwrap(limApp.receiptPath))
        let limRec = try XCTUnwrap(limReceipt.records.first(where: { $0.kind == .launchDaemonRemove }))
        XCTAssertEqual(limRec.payload["fileChanged"], "false")
        XCTAssertEqual(limRec.payload["bootstrapPerformed"], "false")

        let limRev = DevMacEngine.revert(receipt: limReceipt, fs: fs3, runner: liveOnlyRunner, allowSudo: true, dryRun: false)
        XCTAssertTrue(limRev.isComplete)
        XCTAssertFalse(bootoutCalled, "Reverting a live-only maxfiles repair MUST NOT bootout the preexisting loaded LaunchDaemon!")
        XCTAssertEqual(currentSoft, "256")
    }

    // MARK: - 7. Mid-Rule Apply Checkpoint Failure Halts Engine Immediately (Astra P1-3)

    func testMidRuleApplyCheckpointFailureHaltsImmediatelyWithoutRunningSubsequentRules() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        // Make ~/.config/devmac/receipts directory a regular file so saving mid-rule receipt checkpoint throws!
        let receiptsDir = fs.expandTilde("~/.config/devmac/receipts")
        try fs.writeString("blocker", toPath: receiptsDir)

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.quietCLI, .netDev])
        XCTAssertThrowsError(try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["net.ssh-mux", "dev.quiet-cli-env"]))
        // Preflight/checkpoint failure MUST prevent ANY rule from writing on disk!
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.config/devmac/ssh_mux.conf")))
        XCTAssertFalse(fs.fileExists(atPath: ctx.shellEnvFile))
    }

    // MARK: - 8. Canonical Receipt Resolution When --receipt latest-receipt.json Is Stale (Astra P1-4)

    func testRevertViaStaleLatestReceiptResolvesCanonicalDatedReceiptAndNeverReplaysCompletedIndices() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let store = ReceiptStore(fs: fs)

        let fileA = fs.expandTilde("~/a.txt")
        let fileB = fs.expandTilde("~/b.txt")
        try fs.writeString("A", toPath: fileA)
        try fs.writeString("B", toPath: fileB)

        let orig = StateReceipt(
            id: "20261214-140000-CANON",
            createdAtISO8601: "2026-12-14T14:00:00Z",
            profile: .standard,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "r.a", kind: .restoreFile, summary: "rm A", payload: ["path": fileA, "existed": "false", "postApplySHA256": RuleHelpers.sha256Hex(of: Data("A".utf8))]),
                RevertRecord(ruleID: "r.b", kind: .restoreFile, summary: "rm B", payload: ["path": fileB, "existed": "false", "postApplySHA256": RuleHelpers.sha256Hex(of: Data("B".utf8))]),
            ]
        )
        let canonicalPath = try store.save(orig)

        // Simulate canonical receipt having already completed index 1 (`fileB` removed), while `latest-receipt.json` is stale (0 completed indices)!
        try fs.removeRegularFile(atPath: fileB)
        var advanced = orig
        advanced.completedRecordIndices = [1]
        try store.saveCheckpoint(advanced, toPath: canonicalPath)
        // Re-create fileB with user content to prove stale latest-receipt MUST NOT replay index 1!
        try fs.writeString("USER NEW B", toPath: fileB)

        let latestPath = fs.expandTilde("~/.config/devmac/latest-receipt.json")
        let resolved = try store.loadCanonical(fromPath: latestPath)
        XCTAssertEqual(resolved.path, canonicalPath)
        XCTAssertEqual(resolved.receipt.completedRecordIndices, [1])

        // Even if caller passes stale `orig` + `latestPath`, DevMacEngine.revert resolves canonical receipt automatically!
        let rev = DevMacEngine.revert(receipt: orig, receiptPath: latestPath, fs: fs, runner: MockCommandRunner(), allowSudo: true, dryRun: false)
        XCTAssertTrue(rev.isComplete)
        XCTAssertFalse(fs.fileExists(atPath: fileA))
        XCTAssertEqual(try fs.readString(atPath: fileB), "USER NEW B", "Completed index 1 from canonical receipt must NOT be replayed")
    }

    // MARK: - 9. Git Worktree Common-Dir Restoration Surviving Deleted First Worktree + Partial Schedule Cleanup (Astra P1-12, P1-13)

    func testGitMaintenanceRestoresCommonDirAfterFirstWorktreeDeletionAndRecordsFailedStartSchedule() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let wt1 = fs.expandTilde("~/code/wt1")
        let wt2 = fs.expandTilde("~/code/wt2")
        let commonDir = fs.expandTilde("~/code/main/.git")
        try fs.createDirectory(atPath: "\(wt1)/.git") // marker so scan discovers it
        try fs.createDirectory(atPath: "\(wt2)/.git")
        try fs.createDirectory(atPath: commonDir)

        var registeredRepos: [String] = []
        var commonConfig: [String: String] = ["maintenance.auto": "true"]
        var localConfigByWorktree: [String: [String: String]] = [:]
        var createdLaunchdSchedule = false

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
            if exe == "/opt/homebrew/bin/git" {
                if args == ["config", "--global", "--get-all", "maintenance.repo"] {
                    return CommandResult(exitCode: registeredRepos.isEmpty ? 1 : 0, stdout: registeredRepos.joined(separator: "\n") + (registeredRepos.isEmpty ? "" : "\n"), stderr: "")
                }
                if args.count == 6, args[0] == "config", args[1] == "--global", args[2] == "--fixed-value", args[3] == "--unset-all", args[4] == "maintenance.repo" {
                    registeredRepos.removeAll { $0 == args[5] }
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if args.count >= 4, args[0] == "-C" {
                    let repo = args[1]
                    let rest = Array(args.dropFirst(2))
                    if rest == ["rev-parse", "--path-format=absolute", "--git-common-dir"] {
                        return CommandResult(exitCode: 0, stdout: commonDir + "\n", stderr: "")
                    }
                    if rest == ["config", "--local", "--get", "maintenance.auto"] {
                        if let v = localConfigByWorktree[repo]?["maintenance.auto"] ?? commonConfig["maintenance.auto"] {
                            return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "")
                        }
                        return CommandResult(exitCode: 1, stdout: "", stderr: "")
                    }
                    if rest == ["config", "--local", "--get", "maintenance.strategy"] {
                        if let v = localConfigByWorktree[repo]?["maintenance.strategy"] ?? commonConfig["maintenance.strategy"] {
                            return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "")
                        }
                        return CommandResult(exitCode: 1, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "register"] {
                        if !registeredRepos.contains(repo) { registeredRepos.append(repo) }
                        commonConfig["maintenance.auto"] = "false"
                        commonConfig["maintenance.strategy"] = "incremental"
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "unregister", "--force"] || rest == ["maintenance", "unregister"] {
                        registeredRepos.removeAll { $0 == repo }
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "stop"] {
                        let plist = fs.expandTilde("~/Library/LaunchAgents/org.git-scm.git.hourly.plist")
                        try? fs.removeRegularFile(atPath: plist)
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "start"] {
                        // Simulate partial failure that still wrote a launchd plist before exiting non-zero!
                        let plist = fs.expandTilde("~/Library/LaunchAgents/org.git-scm.git.hourly.plist")
                        try? fs.writeString("<plist>git</plist>", toPath: plist)
                        createdLaunchdSchedule = true
                        return CommandResult(exitCode: 1, stdout: "", stderr: "launchctl bootstrap failed halfway")
                    }
                    if rest.count >= 4, rest[0] == "config", rest[1] == "--local" {
                        if rest[2] == "--unset" || rest[2] == "--unset-all" {
                            commonConfig.removeValue(forKey: rest[3])
                            localConfigByWorktree[repo]?.removeValue(forKey: rest[3])
                            return CommandResult(exitCode: 0, stdout: "", stderr: "")
                        }
                        commonConfig[rest[2]] = rest[3]
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.gitPro])
        let app = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["git.maintenance"])
        // Start failed -> rule fails, YET receipt records both registered repos AND createdSchedule=true so revert cleans up the partial plist!
        XCTAssertEqual(app.outcomes.first?.status, .failed)
        XCTAssertTrue(createdLaunchdSchedule)
        let rPath = try XCTUnwrap(app.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: rPath)
        let maintRec = try XCTUnwrap(receipt.records.first(where: { $0.kind == .gitMaintenanceUnregister }))
        XCTAssertEqual(maintRec.payload["stopSchedule"], "true", "Partial launchd plist created by failed maintenance start must be recorded for rollback")
        XCTAssertNotNil(maintRec.payload["commonDirSnapshots"])

        // Delete the FIRST linked worktree (wt1) before revert!
        try fs.removeItem(atPath: wt1)
        XCTAssertFalse(fs.isDirectory(atPath: wt1))
        XCTAssertTrue(fs.isDirectory(atPath: wt2))

        // Revert must still restore common-dir `maintenance.auto=true` via surviving wt2 AND remove the partial git plist!
        let rev = DevMacEngine.revert(receipt: receipt, receiptPath: rPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(rev.isComplete)
        XCTAssertEqual(commonConfig["maintenance.auto"], "true", "Common-dir maintenance.auto must be restored via surviving worktree wt2 even after wt1 was deleted")
        XCTAssertNil(commonConfig["maintenance.strategy"], "Common-dir maintenance.strategy must be unset via surviving worktree wt2")
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/Library/LaunchAgents/org.git-scm.git.hourly.plist")))
    }

    // MARK: - 10. External Offload: CARGO_HOME Drift, Wrong Disk UUID on Pause/Apply & Unreadable Probe (Astra P1-9, P1-10, P1-11)

    func testExternalOffloadTracksCargoConfigPathEnforcesManifestUUIDAndFailsOnUnreadableBindings() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Save manifest expecting UUID-EXPECTED-1111 at /Volumes/DevSSD
        try fs.createDirectory(atPath: "/Volumes/DevSSD")
        _ = try HostManifestStore(fs: fs).save(HostManifest(
            profile: .agentic,
            enabledModules: [.extVolume, .rust],
            externalVolumePath: "/Volumes/DevSSD",
            externalVolumeUUID: "UUID-EXPECTED-1111"
        ))

        var currentUUID = "UUID-WRONG-9999"
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: self.makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD", uuid: currentUUID), stderr: "")
            }
            if exe == "/usr/bin/which" { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // 10a. Bare apply carrying expectedExternalVolumeUUID rejects a different disk mounted at /Volumes/DevSSD!
        let wrongApplyCtx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studioHardware,
            profile: .agentic,
            externalVolumePath: "/Volumes/DevSSD",
            expectedExternalVolumeUUID: "UUID-EXPECTED-1111",
            enabledModules: [.extVolume, .rust]
        )
        let wrongApply = try DevMacEngine.apply(context: wrongApplyCtx, dryRun: false, onlyIDs: ["ext.volume-prep", "rust.cargo-config"])
        XCTAssertEqual(wrongApply.outcomes.first(where: { $0.ruleID == "ext.volume-prep" })?.status, .failed)
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.cargo/config.toml")), "Mismatched disk UUID must block dependent Cargo offload")

        // 10b. `ext pause` ALSO rejects a mismatched disk mounted at /Volumes/DevSSD instead of stamping the wrong UUID!
        let customCargoHome = fs.expandTilde("~/custom-cargo-home")
        fs.envVars["CARGO_HOME"] = customCargoHome
        let customCargoConfig = "\(customCargoHome)/config.toml"
        try fs.writeString("[build]\nbuild-dir = \"/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}\"\n", toPath: customCargoConfig)

        let wrongPause = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: false)
        XCTAssertFalse(wrongPause.succeeded, "Pause must refuse to record wrong disk UUID when manifest expects UUID-EXPECTED-1111")
        XCTAssertTrue(wrongPause.failedBindings.contains(where: { $0.contains("does not match saved manifest UUID") }))

        // 10c. Matching UUID succeeds and records exact `cargoConfigPath`, so `resume` still updates `customCargoConfig` even after `CARGO_HOME` changes!
        currentUUID = "UUID-EXPECTED-1111"
        let okPause = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: false)
        XCTAssertTrue(okPause.succeeded)
        let saved = try XCTUnwrap(ExternalOffloadManager.loadPausedState(fs: fs))
        XCTAssertEqual(saved.cargoConfigPath, customCargoConfig)

        // Change CARGO_HOME before resume!
        fs.envVars["CARGO_HOME"] = fs.expandTilde("~/different-cargo-home")
        let okResume = try ExternalOffloadManager.resume(fs: fs, runner: runner, dryRun: false)
        XCTAssertTrue(okResume.succeeded)
        XCTAssertTrue(try fs.readString(atPath: customCargoConfig).contains("/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}"))

        // 10d. Malformed sccache plist MUST fail `ext pause` instead of falsely saying "no active bindings"!
        let sccachePlist = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        try fs.writeString("NOT VALID XML PLIST {{{", toPath: sccachePlist)
        // Remove Cargo external path so sccache is the only thing present
        try fs.removeRegularFile(atPath: customCargoConfig)
        let corruptProbe = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: false)
        XCTAssertFalse(corruptProbe.succeeded, "Malformed sccache plist must report a probe failure, not 'no active bindings'")
        XCTAssertTrue(corruptProbe.failedBindings.contains(where: { $0.contains("sccache") }))
    }

    // MARK: - 11. Real macOS `dseditgroup` Exit Code 67 Non-Member Handling (Opus P1-1)

    func testDevToolsSecurityHandlesRealMacOSDseditgroupExitCode67() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        var dtsEnabled = true
        var isMember = false
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/DevToolsSecurity" {
                return CommandResult(exitCode: 0, stdout: dtsEnabled ? "Developer mode is currently enabled.\n" : "Developer mode is currently disabled.\n", stderr: "")
            }
            if exe == "/usr/sbin/dseditgroup", args.contains("checkmember") {
                return isMember
                    ? CommandResult(exitCode: 0, stdout: "yes \(fs.currentUser) is a member of _developer\n", stderr: "")
                    : CommandResult(exitCode: 67, stdout: "no \(fs.currentUser) is NOT a member of _developer\n", stderr: "")
            }
            if exe == "/usr/bin/sudo" {
                if args.contains("/usr/sbin/DevToolsSecurity") { dtsEnabled = args.contains("-enable") }
                if args.contains("/usr/sbin/dseditgroup") && args.contains("-a") { isMember = true }
                if args.contains("/usr/sbin/dseditgroup") && args.contains("-d") { isMember = false }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard)
        // Before apply: DevToolsSecurity enabled, dseditgroup returns real macOS exit code 67 -> MUST audit `.needsAction`, NOT `.error`!
        let auditBefore = DevToolsSecurityRule().audit(context: ctx)
        XCTAssertEqual(auditBefore.status, .needsAction)

        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["security.devtools-security"])
        XCTAssertEqual(applied.outcomes.first?.status, .applied)
        XCTAssertTrue(isMember)

        let auditAfter = DevToolsSecurityRule().audit(context: ctx)
        XCTAssertEqual(auditAfter.status, .configured)

        let rev = DevMacEngine.revert(
            receipt: try ReceiptStore(fs: fs).load(fromPath: try XCTUnwrap(applied.receiptPath)),
            fs: fs,
            runner: runner,
            allowSudo: true,
            dryRun: false
        )
        XCTAssertTrue(rev.isComplete)
        XCTAssertFalse(isMember)
    }

    // MARK: - 12. Remaining P1/P2 Invariants (CLI skip/only, Env Parser, Structured RevertSummary, Unmounted Vol, Net/SSH/Sccache/DiskAudit)

    func testRemainingRound4Invariants() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 12a. `--only X --skip X` behaves identically with saved manifest (`onlyIDs` only overrides inherited manifest skips, not explicit CLI --skip)
        let manifest = HostManifest(profile: .agentic, skipIDs: ["desktop.typing"], noShellRC: true)
        let invBoth = try CLIParser.parse(["apply", "--only", "desktop.typing", "--skip", "desktop.typing"]).applyingManifest(manifest)
        XCTAssertTrue(invBoth.skipIDs.contains("desktop.typing"), "Explicit CLI --skip must survive --only")

        let invOnly = try CLIParser.parse(["apply", "--only", "desktop.typing"]).applyingManifest(manifest)
        XCTAssertFalse(invOnly.skipIDs.contains("desktop.typing"), "--only must override inherited manifest skipIDs")

        // `--shell-rc` overrides saved `noShellRC: true`!
        let invShellRC = try CLIParser.parse(["apply", "--shell-rc"]).applyingManifest(manifest)
        XCTAssertFalse(invShellRC.noShellRC, "Explicit --shell-rc must override saved manifest noShellRC=true")

        // 12b. `isEnvConfigured` rejects `DOCKER_BUILDKIT=0` + `COMPOSE_BAKE=1` false positive (Astra P1-16)
        let envCtx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studioHardware, profile: .agentic, noShellRC: true)
        let envFile = envCtx.shellEnvFile
        let envContent = try ManagedBlock.safeUpsert(section: "containers", body: "export DOCKER_BUILDKIT=0\nexport COMPOSE_BAKE=1", in: "")
        try fs.writeString(envContent, toPath: envFile)
        XCTAssertFalse(RuleHelpers.isEnvConfigured(varName: "DOCKER_BUILDKIT", expectedSubstring: "1", section: "containers", context: envCtx))
        XCTAssertTrue(RuleHelpers.isEnvConfigured(varName: "COMPOSE_BAKE", expectedSubstring: "1", section: "containers", context: envCtx))

        // 12c. Unmounted volume on .mdutilRestore / .tmutilRemoveVolumeExclusion returns .deferredUnmountedVolume + structured JSON RevertSummary!
        let volReceipt = StateReceipt(
            id: "vol-defer",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "ext.vol", kind: .mdutilRestore, summary: "Restore Spotlight on SSD", payload: ["volume": "/Volumes/UnpluggedSSD", "priorEnabled": "true"]),
                RevertRecord(ruleID: "ext.tm", kind: .tmutilRemoveVolumeExclusion, summary: "Remove TM exclusion", payload: ["volume": "/Volumes/UnpluggedSSD"]),
            ]
        )
        let volRev = DevMacEngine.revert(receipt: volReceipt, fs: fs, runner: MockCommandRunner(), allowSudo: true, dryRun: false)
        XCTAssertEqual(volRev.deferredUnmountedCount, 2)
        XCTAssertEqual(volRev.failedCount, 0)
        XCTAssertFalse(volRev.isComplete)
        let encoded = try JSONEncoder().encode(volRev)
        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(jsonObj["deferredUnmountedCount"] as? Int, 2)
        XCTAssertEqual(jsonObj["isComplete"] as? Bool, false)

        // 12d. NetSocketTuningRule preserves stronger preexisting somaxconn=8192 / portrange.first=16384 (Opus P2-6)
        var sysctlApplied: [String] = []
        let netRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "kern.ipc.somaxconn"] { return CommandResult(exitCode: 0, stdout: "8192\n", stderr: "") }
            if exe == "/usr/sbin/sysctl", args == ["-n", "net.inet.ip.portrange.first"] { return CommandResult(exitCode: 0, stdout: "16384\n", stderr: "") }
            if exe == "/bin/launchctl", args == ["print", "system/\(NetSocketTuningRule.launchDaemonLabel)"] { return CommandResult(exitCode: 113, stdout: "", stderr: "not found") }
            if exe == "/usr/bin/sudo" {
                if args.contains("/usr/sbin/sysctl") {
                    sysctlApplied.append(contentsOf: args.filter { $0.contains("=") })
                }
                if args.contains("/usr/bin/install"), args.count >= 10, let data = try? fs.readData(atPath: args[8]) {
                    try? fs.writeData(data, toPath: args[9])
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let netCtx = SettingContext(fs: fs, runner: netRunner, hardware: studioHardware, profile: .agentic, enabledModules: [.netDev])
        let netRes = try DevMacEngine.apply(context: netCtx, dryRun: false, onlyIDs: ["net.socket-tuning"])
        XCTAssertEqual(netRes.outcomes.first?.status, .applied)
        XCTAssertTrue(sysctlApplied.contains("kern.ipc.somaxconn=8192"), "Must preserve stronger preexisting somaxconn=8192")
        XCTAssertTrue(sysctlApplied.contains("net.inet.ip.portrange.first=16384"), "Must preserve stronger preexisting portrange.first=16384")
        let installedPlist = try fs.readString(atPath: NetSocketTuningRule.launchDaemonPath)
        XCTAssertTrue(installedPlist.contains("kern.ipc.somaxconn=8192"))
        XCTAssertTrue(installedPlist.contains("net.inet.ip.portrange.first=16384"))

        // 12e. HeadlessSSHHardeningRule rejects AuthorizedKeysFile=none, rejects group-writable ~/.ssh under StrictModes, and ignores commented directives!
        try fs.writeString("# PasswordAuthentication no\n# KbdInteractiveAuthentication no\n# PermitRootLogin no\n", toPath: HeadlessSSHHardeningRule.dropInPath)
        let sshDir = fs.expandTilde("~/.ssh")
        try fs.createDirectory(atPath: sshDir, posixPermissions: 0o775) // group-writable!
        let authKeys = "\(sshDir)/authorized_keys"
        try fs.writeString("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host\n", toPath: authKeys, posixPermissions: 0o600)

        var sshdConfigOutput = "pubkeyauthentication yes\npasswordauthentication yes\nkbdinteractiveauthentication yes\npermitrootlogin yes\nauthorizedkeysfile none\nstrictmodes yes\n"
        let sshRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["print", "system/com.openssh.sshd"] { return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "") }
            if exe == "/usr/bin/ssh-keygen" { return CommandResult(exitCode: 0, stdout: "256 SHA256:abc user@host (ED25519)\n", stderr: "") }
            if exe == "/usr/sbin/sshd" || (exe == "/usr/bin/sudo" && args.contains("/usr/sbin/sshd")) {
                return CommandResult(exitCode: 0, stdout: sshdConfigOutput, stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let sshCtx = SettingContext(fs: fs, runner: sshRunner, hardware: studioHardware, profile: .agentic, role: .headless)
        // Commented-out drop-in must NOT audit as configured!
        XCTAssertEqual(HeadlessSSHHardeningRule().audit(context: sshCtx).status, .needsAction)
        // Apply with AuthorizedKeysFile=none must block with .failed!
        let noneRes = try DevMacEngine.apply(context: sshCtx, dryRun: false, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(noneRes.outcomes.first?.status, .failed)
        XCTAssertTrue(noneRes.outcomes.first?.detail.contains("AuthorizedKeysFile=none") == true)

        // Apply with normal AuthorizedKeysFile but group-writable ~/.ssh (0775) under StrictModes=yes must block with .failed!
        sshdConfigOutput = "pubkeyauthentication yes\npasswordauthentication yes\nkbdinteractiveauthentication yes\npermitrootlogin yes\nauthorizedkeysfile .ssh/authorized_keys\nstrictmodes yes\n"
        let strictRes = try DevMacEngine.apply(context: sshCtx, dryRun: false, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(strictRes.outcomes.first?.status, .failed)
        XCTAssertTrue(strictRes.outcomes.first?.detail.contains("StrictModes") == true)

        // 12f. RustCacheEnvAndDaemonRule still checks LaunchAgent loaded state even when Mozilla.sccache/config has large cache_size (Astra P2-8)
        let sccacheCfg = fs.expandTilde("~/Library/Application Support/Mozilla.sccache/config")
        try fs.writeString("[cache.disk]\nsize = 53687091200\n", toPath: sccacheCfg)
        let sccacheRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["cargo"] { return CommandResult(exitCode: 0, stdout: "/Users/testdev/.cargo/bin/cargo\n", stderr: "") }
            if exe == "cargo", args == ["--version"] { return CommandResult(exitCode: 0, stdout: "cargo 1.92.0 (abc 2026-01-01)\n", stderr: "") }
            if exe == "/usr/bin/which", args == ["sccache"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/sccache\n", stderr: "") }
            if exe == "/bin/launchctl", args.first == "print" { return CommandResult(exitCode: 113, stdout: "", stderr: "not loaded") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let rustCtx = SettingContext(fs: fs, runner: sccacheRunner, hardware: studioHardware, profile: .agentic, enabledModules: [.rust])
        XCTAssertEqual(RustCacheEnvAndDaemonRule().audit(context: rustCtx).status, .needsAction)

        // 12g. DiskAuditEngine surfaces `isPartial == true` on `du` exit code 1 (Astra P2-7)
        let partialDuRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/du" { return CommandResult(exitCode: 1, stdout: "4096\t/some/dir\n", stderr: "du: Permission denied\n") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let measured = DiskAuditEngine.measureDirectoryKiBWithStatus(atPath: "/some/dir", runner: partialDuRunner)
        XCTAssertEqual(measured?.kib, 4096)
        XCTAssertEqual(measured?.isPartial, true)
    }
}
