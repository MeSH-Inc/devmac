import XCTest
import Foundation
@testable import DevMacCore

final class Round5HardeningTests: XCTestCase {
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

    private func makeAPFSPlist(mountPoint: String, name: String, uuid: String?, freeGiB: Int64 = 300, totalGiB: Int64 = 1000) -> String {
        let uuidXML = uuid.map { "<key>VolumeUUID</key><string>\($0)</string>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>VolumeName</key><string>\(name)</string>
            \(uuidXML)
            <key>FilesystemName</key><string>APFS</string>
            <key>Internal</key><false/>
            <key>WritableVolume</key><true/>
            <key>APFSContainerFree</key><integer>\(freeGiB * 1024 * 1024 * 1024)</integer>
            <key>APFSContainerSize</key><integer>\(totalGiB * 1024 * 1024 * 1024)</integer>
        </dict></plist>
        """
    }

    // MARK: - 1. R5-01: SSH Remote Evaluation Context & Conditional Match Block Guard

    func testSSHVerificationUsesRemoteContextNotLoopbackAndGuardsMatchBlocks() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: fs.expandTilde("~/.ssh"), posixPermissions: 0o700)
        try fs.writeString("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest user@host\n", toPath: fs.expandTilde("~/.ssh/authorized_keys"), posixPermissions: 0o600)

        var seenSpecs: [String] = []
        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["print", "system/com.openssh.sshd"] {
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            if exe == "/usr/bin/ssh-keygen" {
                return CommandResult(exitCode: 0, stdout: "256 SHA256:ok user@host (ED25519)\n", stderr: "")
            }
            if exe == "/usr/sbin/sshd" || (exe == "/usr/bin/sudo" && args.contains("/usr/sbin/sshd")) {
                if let cIdx = args.firstIndex(of: "-C"), cIdx + 1 < args.count {
                    let spec = args[cIdx + 1]
                    seenSpecs.append(spec)
                    // Simulate address-dependent policy: loopback allows pubkey, remote denies it!
                    if spec.contains("127.0.0.1") {
                        return CommandResult(exitCode: 0, stdout: "pubkeyauthentication yes\npasswordauthentication no\nkbdinteractiveauthentication no\npermitrootlogin no\n", stderr: "")
                    }
                    return CommandResult(exitCode: 0, stdout: "pubkeyauthentication no\npasswordauthentication yes\nkbdinteractiveauthentication yes\npermitrootlogin no\n", stderr: "")
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // Audit with an existing drop-in evaluates remote context (never loopback 127.0.0.1) AND includes active SSH_CONNECTION client IP!
        try fs.writeString(HeadlessSSHHardeningRule.dropInContent() + "\n", toPath: HeadlessSSHHardeningRule.dropInPath)
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, role: .headless)
        let audited = HeadlessSSHHardeningRule().audit(context: ctx)
        XCTAssertEqual(audited.status, .warning)
        XCTAssertFalse(seenSpecs.isEmpty)
        XCTAssertTrue(seenSpecs.allSatisfy { !$0.contains("127.0.0.1") }, "Must evaluate remote context, never loopback 127.0.0.1")

        // When SSH_CONNECTION is set, evaluator probes the real remote client IP too!
        seenSpecs.removeAll()
        fs.envVars["SSH_CONNECTION"] = "203.0.113.42 54321 10.0.0.2 22"
        _ = HeadlessSSHHardeningRule().audit(context: ctx)
        XCTAssertTrue(seenSpecs.contains(where: { $0.contains("addr=203.0.113.42") }))

        // Without drop-in, active Match blocks surface in audit warning and apply never mutates /etc/ssh!
        try fs.removeItem(atPath: HeadlessSSHHardeningRule.dropInPath)
        try fs.writeString("Match Address 10.0.0.0/8\n  PubkeyAuthentication yes\n", toPath: "/etc/ssh/sshd_config")
        let matchAudit = HeadlessSSHHardeningRule().audit(context: ctx)
        XCTAssertEqual(matchAudit.status, .warning)
        XCTAssertTrue(matchAudit.detail.contains("Match"))
        let res = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(res.outcomes.first?.status, .warning)
        XCTAssertNil(res.receiptPath)
    }

    // MARK: - 2. R5-02 & R5-03: Legacy v2 Missing managedSectionHashes & Round-3 Forced Cargo Merge

    func testLegacyV2MissingSectionHashesAndRound3ForcedCargoMergeRefuseUnsafeStrip() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        // R5-02: Round-2 v2 receipt has postApplySHA256 + managedSection, but NO managedSectionHashes!
        let zshPath = fs.expandTilde("~/.zshrc")
        let bakPath = fs.expandTilde("~/.config/devmac/backups/r2-zshrc.bak")
        try fs.writeString("# original\n", toPath: bakPath)
        let appliedText = try ManagedBlock.safeUpsert(section: "shell", body: "source ~/.config/devmac/env.zsh", in: "# original\n")
        // User manually edits INSIDE the managed block after apply!
        let editedInBlock = appliedText.replacingOccurrences(of: "source ~/.config/devmac/env.zsh", with: "source ~/.config/devmac/env.zsh\nexport USER_IN_BLOCK=1")
        try fs.writeString(editedInBlock, toPath: zshPath)

        let r2Receipt = StateReceipt(
            id: "r2-no-sec-hash",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "dev.shell", kind: .restoreFile, summary: "Restore ~/.zshrc", payload: [
                    "path": zshPath,
                    "existed": "true",
                    "backupPath": bakPath,
                    "backupSHA256": RuleHelpers.sha256Hex(of: Data("# original\n".utf8)),
                    "postApplySHA256": RuleHelpers.sha256Hex(of: Data(appliedText.utf8)),
                    "managedSection": "shell",
                ])
            ]
        )
        let r2Rev = DevMacEngine.revert(receipt: r2Receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(r2Rev.conflictCount, 1, "Missing managedSectionHashes must trigger conflict instead of erasing in-block edits")
        XCTAssertEqual(try fs.readString(atPath: zshPath), editedInBlock)

        // R5-03: Round-3 forced Cargo merge receipt has managedSectionHashes but NO nonManagedContentChanged!
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        let cargoBak = fs.expandTilde("~/.config/devmac/backups/r3-cargo.bak")
        let origCargo = "[build]\njobs = 4\n"
        try fs.writeString(origCargo, toPath: cargoBak)
        let rustBody = "[build]\njobs = 10"
        let appliedCargo = try ManagedBlock.safeUpsert(section: "rust", body: rustBody, in: "")
        // User adds unrelated [alias] table after apply -> triggers managed-section merge path
        let editedCargo = appliedCargo + "\n[alias]\nt = \"test\"\n"
        try fs.writeString(editedCargo, toPath: cargoPath)

        let r3Receipt = StateReceipt(
            id: "r3-cargo-legacy",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "rust.cargo-config", kind: .restoreFile, summary: "Restore cargo config", payload: [
                    "path": cargoPath,
                    "existed": "true",
                    "backupPath": cargoBak,
                    "backupSHA256": RuleHelpers.sha256Hex(of: Data(origCargo.utf8)),
                    "postApplySHA256": RuleHelpers.sha256Hex(of: Data(appliedCargo.utf8)),
                    "managedSection": "rust",
                    "managedSectionHashes": "rust=\(RuleHelpers.sha256Hex(of: Data(rustBody.utf8)))",
                ])
            ]
        )
        let r3Rev = DevMacEngine.revert(receipt: r3Receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(r3Rev.conflictCount, 1, "Legacy Cargo receipt whose backup had overlapping [build] table must refuse lossy strip")
        XCTAssertEqual(try fs.readString(atPath: cargoPath), editedCargo)
    }

    // MARK: - 3. R5-04 & R5-05: Preflight Receipt Store Check & Mid-Rule Halt on Multi-Mutation Rules

    func testPreflightReceiptCheckAndMultiWriteRulesStopImmediatelyOnError() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // R5-04: Blocked ~/.config/devmac/receipts fails preflight BEFORE even the first rule mutates disk!
        try fs.writeString("not-a-dir", toPath: fs.expandTilde("~/.config/devmac/receipts"))
        let ctxFail = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studioHardware, profile: .agentic, enabledModules: [.netDev, .quietCLI])
        XCTAssertThrowsError(try DevMacEngine.apply(context: ctxFail, dryRun: false, onlyIDs: ["net.ssh-mux", "dev.quiet-cli-env"]))
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.config/devmac/ssh_mux.conf")), "Preflight must stop before rule 1 writes anything")
        XCTAssertFalse(fs.fileExists(atPath: ctxFail.shellEnvFile))

        // R5-05: DisableDSStoreRule stops immediately when 1st defaults write fails (never executes 2nd write!)
        let fs2 = try SandboxFileSystem()
        defer { fs2.cleanup() }
        var defaultsWrites: [String] = []
        let dsRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            if exe == "/usr/bin/defaults", args.first == "write", args.count >= 3 {
                defaultsWrites.append(args[2])
                return CommandResult(exitCode: 1, stdout: "", stderr: "simulated write error")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let dsCtx = SettingContext(fs: fs2, runner: dsRunner, hardware: studioHardware, profile: .standard)
        let dsRes = try DevMacEngine.apply(context: dsCtx, dryRun: false, onlyIDs: ["storage.dsstore-off"])
        XCTAssertEqual(dsRes.outcomes.first?.status, .failed)
        XCTAssertEqual(defaultsWrites, ["DSDontWriteNetworkStores"], "Must NOT attempt second defaults write after first fails")

        // R5-05: GitWorkflowProRule checkpoints every key and halts on first checkpoint failure!
        var gitWrites: [String] = []
        let gitRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
            if exe == "/opt/homebrew/bin/git", args.contains("--get") { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/opt/homebrew/bin/git", args.count == 4, args[0] == "config", args[1] == "--global" {
                gitWrites.append(args[2])
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        final class CounterBox: @unchecked Sendable {
            var count = 0
        }
        let cpBox = CounterBox()
        var recs: [RevertRecord] = []
        let gitCtx = SettingContext(
            fs: fs2,
            runner: gitRunner,
            hardware: studioHardware,
            profile: .agentic,
            enabledModules: [.gitPro],
            checkpointRecords: { _ in
                cpBox.count += 1
                throw NSError(domain: "Test", code: 9, userInfo: [NSLocalizedDescriptionKey: "checkpoint failed"])
            }
        )
        let gitOut = GitWorkflowProRule().apply(context: gitCtx, dryRun: false, records: &recs)
        XCTAssertEqual(gitOut.status, .failed)
        XCTAssertEqual(gitWrites.count, 1, "Must halt after 1st git write when checkpoint throws")
        XCTAssertEqual(cpBox.count, 1)
    }

    // MARK: - 4. R5-06 & Opus Nit-3: MaxFiles Preserves `unlimited`, Records restoreMaxfiles on Bootstrap, Recognizes External Daemon

    func testMaxFilesPreservesUnlimitedHardLimitRecordsRestoreOnBootstrapAndDetectsExternalDaemon() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        var installedPlist: String? = nil
        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    65536          unlimited\n", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: 113, stdout: "", stderr: "Could not find service")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install"), args.count >= 10 {
                installedPlist = try? fs.readString(atPath: args[8])
                if let p = installedPlist { try? fs.writeString(p, toPath: args[9]) }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard, noShellRC: true)
        let app = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["limits.maxfiles"])
        XCTAssertEqual(app.outcomes.first?.status, .applied)
        XCTAssertTrue(installedPlist?.contains("<string>unlimited</string>") == true, "Must preserve unlimited hard limit instead of lowering to 524288")
        let receipt = try ReceiptStore(fs: fs).load(fromPath: try XCTUnwrap(app.receiptPath))
        let ldRec = try XCTUnwrap(receipt.records.first(where: { $0.kind == .launchDaemonRemove }))
        XCTAssertEqual(ldRec.payload["restoreMaxfiles"], "65536 unlimited", "Bootstrap RunAtLoad must always record restoreMaxfiles")

        // External persistent LaunchDaemon (e.g. legacy dev.yolomac.limit.maxfiles.plist) satisfies persistence without installing a duplicate!
        let fs2 = try SandboxFileSystem()
        defer { fs2.cleanup() }
        try fs2.writeString(MaxFilesLimitRule.plistContent(soft: 65536, hard: "unlimited"), toPath: "/Library/LaunchDaemons/dev.other.limit.maxfiles.plist")
        let ctx2 = SettingContext(fs: fs2, runner: runner, hardware: studioHardware, profile: .standard, noShellRC: true)
        try fs2.writeString("# >>> devmac:limits >>>\n\(MaxFilesLimitRule.renderShellUlimitBody(for: ctx2.detectedShell))\n# <<< devmac:limits <<<\n", toPath: ctx2.shellEnvFile)
        XCTAssertEqual(MaxFilesLimitRule().audit(context: ctx2).status, .configured)
    }

    // MARK: - 5. R5-07: verifiedBootout Distinguishes Confirmed Exit-113 Absence From Inspection Failure

    func testVerifiedBootoutRefusesDeleteOnUnknownInspectionErrorAndAllowsConfirmedExit113() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let plistPath = fs.expandTilde("~/Library/LaunchAgents/dev.devmac.probe.plist")
        let body = "<plist>body</plist>"
        try fs.writeString(body, toPath: plistPath)

        var printExit: Int32 = 124 // simulated timeout / inspection failure
        var printStderr = "timed out"
        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args.first == "bootout" {
                return CommandResult(exitCode: 5, stdout: "", stderr: "bootout error")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: printExit, stdout: "", stderr: printStderr)
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let rec = StateReceipt(
            id: "bootout-probe",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "test.agent", kind: .launchAgentRemove, summary: "Unload", payload: [
                    "path": plistPath,
                    "label": "dev.devmac.probe",
                    "existed": "false",
                    "fileChanged": "true",
                    "postApplySHA256": RuleHelpers.sha256Hex(of: Data(body.utf8)),
                ])
            ]
        )

        // Unknown inspection error (exit 124) -> MUST fail and keep plist!
        let failRev = DevMacEngine.revert(receipt: rec, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(failRev.failedCount, 1)
        XCTAssertTrue(fs.fileExists(atPath: plistPath))

        // Confirmed exit 113 ("Could not find service") -> removes plist cleanly!
        printExit = 113
        printStderr = "Could not find service"
        let okRev = DevMacEngine.revert(receipt: rec, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(okRev.isComplete)
        XCTAssertFalse(fs.fileExists(atPath: plistPath))
    }

    // MARK: - 6. R5-08 & R5-09: External Directory & External Config File UUID Verification & Unmounted Deferral

    func testExternalDirectoryAndConfigFileRevertVerifyUUIDAndDeferWhenUnmounted() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/DevSSD")
        let extCargoHome = "/Volumes/DevSSD/cargo-home"
        fs.envVars["CARGO_HOME"] = extCargoHome

        var liveUUID = "UUID-ORIG-5555"
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: self.makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD", uuid: liveUUID), stderr: "")
            }
            if exe == "/usr/bin/which", args == ["cargo"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/cargo\n", stderr: "") }
            if exe == "cargo", args == ["--version"] { return CommandResult(exitCode: 0, stdout: "cargo 1.92.0\n", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studioHardware,
            profile: .agentic,
            externalVolumePath: "/Volumes/DevSSD",
            enabledModules: [.extVolume, .rust]
        )
        let app = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["ext.volume-prep", "rust.cargo-config"])
        let rPath = try XCTUnwrap(app.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: rPath)

        // Replacement SSD with WRONG UUID mounted at /Volumes/DevSSD -> MUST refuse both rmdir AND cargo config delete!
        liveUUID = "UUID-WRONG-9999"
        let wrongRev = DevMacEngine.revert(receipt: receipt, receiptPath: rPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertGreaterThan(wrongRev.failedCount, 0)
        XCTAssertTrue(fs.fileExists(atPath: "\(extCargoHome)/config.toml"), "Must NOT delete file on replacement SSD with wrong UUID")
        XCTAssertTrue(fs.isDirectory(atPath: "/Volumes/DevSSD/devmac-build.noindex"), "Must NOT rmdir on replacement SSD with wrong UUID")

        // Unplug external SSD -> MUST defer external file & dirs as .deferredUnmountedVolume (NEVER mark .alreadyClean!)
        try fs.removeItem(atPath: "/Volumes/DevSSD")
        let unmountedRev = DevMacEngine.revert(receipt: receipt, receiptPath: rPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertGreaterThanOrEqual(unmountedRev.deferredUnmountedCount, 2)
        XCTAssertFalse(unmountedRev.isComplete, "Unmounted external config file must NOT mark receipt complete!")
    }

    // MARK: - 7. R5-10, R5-11, R5-12, R5-13, R5-19: External Offload Pause/Resume & Inline/Unicode TOML

    func testOffloadRepeatedPauseGuardStrictManifestInlineCargoAndSccacheReloadRetry() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/DevSSD")

        // R5-19: Unicode TOML escape `["b\u0075ild"]` decodes to `build` and triggers conflict!
        let unicodeToml = "[\"b\\u0075ild\"]\njobs = 2\n"
        let uScan = ManagedBlock.scanExternalTOML(in: unicodeToml, ignoringSection: "rust")
        XCTAssertTrue(uScan.tables.contains("build"))
        XCTAssertEqual(uScan.conflicts(with: ["build"]), ["build"])

        // R5-12: Inline `build = { target-dir = "/Volumes/DevSSD/target", jobs = 8 }` works end-to-end across pause & resume!
        let cargoHomeA = fs.expandTilde("~/cargoA")
        let cargoConfigA = "\(cargoHomeA)/config.toml"
        try fs.writeString("build = { target-dir = \"/Volumes/DevSSD/target\", jobs = 8 }\n", toPath: cargoConfigA)
        fs.envVars["CARGO_HOME"] = cargoHomeA

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: self.makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD", uuid: "UUID-1111"), stderr: "")
            }
            if exe == "/usr/bin/which" { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // R5-11: Missing explicit --config manifest MUST fail pause instead of silently dropping UUID validation!
        let badCfgPause = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: false, manifestPath: "~/does-not-exist.json", useSavedManifest: true)
        XCTAssertFalse(badCfgPause.succeeded)
        XCTAssertTrue(badCfgPause.failedBindings.first?.contains("does not exist") == true)

        // Pause Cargo home A with inline table
        let pauseA = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: false)
        XCTAssertTrue(pauseA.succeeded)
        let pausedTextA = try fs.readString(atPath: cargoConfigA)
        XCTAssertTrue(pausedTextA.contains("DevBuild.noindex/cargo/shared-target"))
        XCTAssertTrue(pausedTextA.contains("jobs = 8"), "Inline sibling keys must be preserved")

        // R5-10: Switching CARGO_HOME to B and pausing again MUST fail without overwriting A's recovery state!
        let cargoHomeB = fs.expandTilde("~/cargoB")
        try fs.writeString("[build]\nbuild-dir = \"/Volumes/DevSSD/buildB\"\n", toPath: "\(cargoHomeB)/config.toml")
        fs.envVars["CARGO_HOME"] = cargoHomeB
        let pauseB = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: false)
        XCTAssertFalse(pauseB.succeeded)
        XCTAssertTrue(pauseB.failedBindings.first?.contains("has not been resumed yet") == true)

        // Resume restores A cleanly!
        let resumeA = try ExternalOffloadManager.resume(fs: fs, runner: runner, dryRun: false)
        XCTAssertTrue(resumeA.succeeded)
        XCTAssertTrue(try fs.readString(atPath: cargoConfigA).contains("/Volumes/DevSSD/target"))

        // R5-13: sccache resume retry with failed bootout retains `sccacheNeedsReload = true` and reloads on retry even while old job is still loaded!
        let fs2 = try SandboxFileSystem()
        defer { fs2.cleanup() }
        try fs2.createDirectory(atPath: "/Volumes/DevSSD")
        let sccachePlist = fs2.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        let xml = RustCacheEnvAndDaemonRule.renderSccacheAgentPlist(
            sccacheBinary: "/opt/homebrew/bin/sccache",
            cacheDir: "/Volumes/DevSSD/devmac-cache.noindex/sccache",
            cacheSizeGiB: 50,
            privateTmpDir: fs2.expandTilde("~/.cache/devmac/sccache-tmp")
        )
        try fs2.writeString(xml, toPath: sccachePlist)

        var bootoutShouldFail = false
        var bootstrapCount = 0
        let scRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: self.makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD", uuid: "UUID-SC"), stderr: "")
            }
            if exe == "/usr/bin/which" { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            if exe == "/bin/launchctl", args.first == "bootout" {
                return bootoutShouldFail
                    ? CommandResult(exitCode: 5, stdout: "", stderr: "busy")
                    : CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                // Old job stays loaded!
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "bootstrap" {
                bootstrapCount += 1
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let scPause = try ExternalOffloadManager.pause(fs: fs2, runner: scRunner, dryRun: false)
        XCTAssertTrue(scPause.succeeded)

        // Resume attempt 1: bootout fails -> plist updated to restored dir, old job STILL loaded, sccacheNeedsReload persisted!
        bootoutShouldFail = true
        let scRes1 = try ExternalOffloadManager.resume(fs: fs2, runner: scRunner, dryRun: false)
        XCTAssertFalse(scRes1.succeeded)
        XCTAssertEqual(ExternalOffloadManager.loadPausedState(fs: fs2)?.sccacheNeedsReload, true)

        // Resume attempt 2: bootout now succeeds -> MUST NOT falsely skip reload even though print==0 and plist matches!
        bootoutShouldFail = false
        let beforeBoot = bootstrapCount
        let scRes2 = try ExternalOffloadManager.resume(fs: fs2, runner: scRunner, dryRun: false)
        XCTAssertTrue(scRes2.succeeded)
        XCTAssertEqual(bootstrapCount, beforeBoot + 1, "Retry must actually reload sccache LaunchAgent when sccacheNeedsReload=true")
        XCTAssertNil(ExternalOffloadManager.loadPausedState(fs: fs2))
    }

    // MARK: - 8. R5-14 & R5-15: Git Maintenance Partial Schedule Repair & Reused Repo Identity Conflict

    func testGitMaintenanceRepairsPartialScheduleAndProtectsReusedRepoPath() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let repoPath = fs.expandTilde("~/code/app")
        try fs.createDirectory(atPath: "\(repoPath)/.git")
        let canonicalRepo = URL(fileURLWithPath: repoPath).resolvingSymlinksInPath().standardizedFileURL.path

        // Only hourly plist exists (missing daily & weekly!) while repo is already registered
        let agentsDir = fs.expandTilde("~/Library/LaunchAgents")
        try fs.writeString("<plist/>", toPath: "\(agentsDir)/org.git-scm.git.hourly.plist")

        var startCalled = false
        var liveCommonDir = "\(canonicalRepo)/.git"
        var localConfigWrites = 0
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
            if exe == "/opt/homebrew/bin/git" {
                if args == ["config", "--global", "--get-all", "maintenance.repo"] {
                    return CommandResult(exitCode: 0, stdout: canonicalRepo + "\n", stderr: "")
                }
                if args.count >= 4, args[0] == "-C" {
                    let rest = Array(args.dropFirst(2))
                    if rest == ["maintenance", "start"] {
                        startCalled = true
                        try? fs.writeString("<plist/>", toPath: "\(agentsDir)/org.git-scm.git.daily.plist")
                        try? fs.writeString("<plist/>", toPath: "\(agentsDir)/org.git-scm.git.weekly.plist")
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["rev-parse", "--path-format=absolute", "--show-toplevel"] {
                        return CommandResult(exitCode: 0, stdout: canonicalRepo + "\n", stderr: "")
                    }
                    if rest == ["rev-parse", "--path-format=absolute", "--git-common-dir"] {
                        return CommandResult(exitCode: 0, stdout: liveCommonDir + "\n", stderr: "")
                    }
                    if rest.first == "config", rest.contains("--local"), !rest.contains("--get") {
                        localConfigWrites += 1
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.gitPro])
        // Partial schedule MUST audit `.warning` (audit-only!) and apply must NEVER invoke `git maintenance start`!
        let partialAudit = GitMaintenanceRule().audit(context: ctx)
        XCTAssertEqual(partialAudit.status, .warning)
        XCTAssertTrue(partialAudit.remediation?.contains("prefetch") == true)
        let auditOnlyApply = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["git.maintenance"])
        XCTAssertEqual(auditOnlyApply.outcomes.first?.status, .warning)
        XCTAssertFalse(startCalled, "Audit-only git.maintenance must never invoke git maintenance start")
        // Once all 3 schedule plists exist, audit reports `.configured`!
        try fs.writeString("<plist/>", toPath: "\(agentsDir)/org.git-scm.git.daily.plist")
        try fs.writeString("<plist/>", toPath: "\(agentsDir)/org.git-scm.git.weekly.plist")
        XCTAssertEqual(GitMaintenanceRule().audit(context: ctx).status, .configured)

        // R5-15: Reused path now belongs to a DIFFERENT common-dir -> revert reports conflict and makes ZERO local config writes!
        liveCommonDir = "/tmp/some-other-repo/.git"
        let receipt = StateReceipt(
            id: "git-reused",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "git.maintenance", kind: .gitMaintenanceUnregister, summary: "Unregister", payload: [
                    "repos": canonicalRepo,
                    "commonDirSnapshots": "\(canonicalRepo)/.git\ttrue\t__ABSENT__",
                    "repoCommonDirs": "\(canonicalRepo)\t\(canonicalRepo)/.git",
                    "stopSchedule": "false",
                ])
            ]
        )
        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(rev.conflictCount, 1)
        XCTAssertEqual(localConfigWrites, 0, "Must NEVER modify local config of a replacement repository at a reused path")
    }

    // MARK: - 9. R5-16: Defaults, Git Global, and Go Env Rollback Protect Post-Apply User Edits

    func testDefaultsGitGlobalAndGoEnvRevertPreserveSubsequentUserEdits() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let goEnvFile = fs.expandTilde("~/Library/Application Support/go/env")

        let defaultsStore: [String: String] = ["com.apple.dt.Xcode::IDECustomDerivedDataLocation": "/Users/dev/UserCustomDerivedData"]
        let gitStore: [String: String] = ["diff.algorithm": "patience"] // user changed from histogram -> patience!
        try fs.writeString("GOCACHE=/Users/dev/custom-go-cache\n", toPath: goEnvFile)

        var mutated = false
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which" {
                if args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
                if args == ["go"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/go\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/defaults" {
                if args.first == "read-type", args.count >= 3 {
                    return defaultsStore["\(args[1])::\(args[2])"] != nil
                        ? CommandResult(exitCode: 0, stdout: "Type is string\n", stderr: "")
                        : CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
                }
                if args.first == "read", args.count >= 3 {
                    if let v = defaultsStore["\(args[1])::\(args[2])"] { return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "") }
                    return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
                }
                mutated = true
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/opt/homebrew/bin/git" {
                if args.count == 4, args[2] == "--get" {
                    if let v = gitStore[args[3]] { return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "") }
                    return CommandResult(exitCode: 1, stdout: "", stderr: "")
                }
                mutated = true
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/opt/homebrew/bin/go" {
                if args == ["env", "GOENV"] { return CommandResult(exitCode: 0, stdout: goEnvFile + "\n", stderr: "") }
                mutated = true
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let receipt = StateReceipt(
            id: "r5-16-conflicts",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "xcode.derived-data", kind: .defaultsRestore, summary: "Restore Xcode DD", payload: [
                    "domain": "com.apple.dt.Xcode", "key": "IDECustomDerivedDataLocation", "type": "string",
                    "prior": "__ABSENT__", "appliedValue": "/Users/dev/DevBuild.noindex/DerivedData",
                ]),
                RevertRecord(ruleID: "git.workflow-pro", kind: .gitGlobalRestore, summary: "Restore diff.algorithm", payload: [
                    "key": "diff.algorithm", "prior": "__ABSENT__", "appliedValue": "histogram",
                ]),
                RevertRecord(ruleID: "caches.multi-stack-offload", kind: .goEnvRestore, summary: "Restore GOCACHE", payload: [
                    "key": "GOCACHE", "prior": "__ABSENT__", "appliedValue": "/Users/dev/DevBuild.noindex/cache/go/build", "goEnvPath": goEnvFile,
                ]),
            ]
        )

        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(rev.conflictCount, 3, "All 3 user-modified settings must report conflicts")
        XCTAssertFalse(mutated, "No mutating defaults/git/go command may execute on user-edited settings")
    }

    // MARK: - 10. R5-17: Dangling LaunchAgent Symlink Preserved Across Apply & Revert

    func testDanglingLaunchAgentSymlinkPreservedAcrossApplyAndRevert() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let agentsDir = fs.expandTilde("~/Library/LaunchAgents")
        try fs.createDirectory(atPath: agentsDir)
        let dotAgents = fs.expandTilde("~/dotfiles/agents")
        try fs.createDirectory(atPath: dotAgents)
        let targetPlist = "\(dotAgents)/dev.devmac.storage-gc.plist"
        let linkPlist = fs.expandTilde(StorageGCAgentRule.agentRelPath)
        XCTAssertEqual(symlink(targetPlist, linkPlist), 0)
        XCTAssertTrue(fs.isSymlink(atPath: linkPlist))
        XCTAssertFalse(fs.fileExists(atPath: linkPlist))

        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: 113, stdout: "", stderr: "Could not find service")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.storageGC])
        let app = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["storage.gc-agent"])
        XCTAssertEqual(app.outcomes.first?.status, .applied)
        XCTAssertTrue(fs.isSymlink(atPath: linkPlist))
        XCTAssertTrue(fs.fileExists(atPath: targetPlist))

        let receipt = try ReceiptStore(fs: fs).load(fromPath: try XCTUnwrap(app.receiptPath))
        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(rev.isComplete)
        XCTAssertTrue(fs.isSymlink(atPath: linkPlist), "Dangling LaunchAgent symlink must survive revert!")
        XCTAssertFalse(fs.fileExists(atPath: targetPlist), "Target created by apply must be unlinked cleanly")
    }

    // MARK: - 11. Opus P2-1/P2-2/Nits + Astra R5-18/R5-20/R5-21/R5-22

    func testOpusAndAstraP2AndNitHardening() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Opus P2-2: security.dev-tools declares reversible == false
        XCTAssertFalse(DeveloperToolsTCCRule().metadata.reversible)

        // Opus P2-1: Reverting while `ext pause` is active reports explicit `ext.paused-state` warning instead of blaming user!
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        try fs.writeString("[build]\nbuild-dir = \"/Users/testdev/DevBuild.noindex/cargo/{workspace-path-hash}\"\n", toPath: cargoPath)
        let pausedPayload = try JSONEncoder().encode(ExternalPausedState(
            volumePath: "/Volumes/DevSSD",
            cargoConfigPath: cargoPath,
            cargoBuildDir: "/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}",
            cargoBuildFallback: "/Users/testdev/DevBuild.noindex/cargo/{workspace-path-hash}"
        ))
        try fs.writeData(pausedPayload, toPath: ExternalOffloadManager.pausedStatePath(fs: fs))
        let cargoReceipt = StateReceipt(
            id: "paused-conflict",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "rust.cargo-config", kind: .restoreFile, summary: "Restore cargo", payload: [
                    "path": cargoPath, "existed": "false", "postApplySHA256": "deadbeef",
                ])
            ]
        )
        let pausedRev = DevMacEngine.revert(receipt: cargoReceipt, fs: fs, runner: MockCommandRunner(), allowSudo: true, dryRun: false)
        XCTAssertEqual(pausedRev.outcomes.first?.ruleID, "ext.paused-state")
        XCTAssertEqual(pausedRev.conflictCount, 1)
        XCTAssertTrue(pausedRev.outcomes.first?.detail.contains("devmac ext resume") == true)
        try fs.removeRegularFile(atPath: ExternalOffloadManager.pausedStatePath(fs: fs))

        // Opus Nit-1: Corrupt canonical dated receipt fails DevMacEngine.revert instead of silently falling back to latest-receipt.json!
        let store = ReceiptStore(fs: fs)
        let datedPath = store.receiptPath(forID: cargoReceipt.id)
        try fs.writeString("{corrupt json", toPath: datedPath)
        let corruptCanon = DevMacEngine.revert(receipt: cargoReceipt, receiptPath: fs.expandTilde("~/.config/devmac/latest-receipt.json"), fs: fs, runner: MockCommandRunner(), allowSudo: true, dryRun: false)
        XCTAssertEqual(corruptCanon.failedCount, 1)
        XCTAssertEqual(corruptCanon.outcomes.first?.ruleID, "receipt.canonical")

        // Opus Nit-2: NetSocketTuningRule parses plist ProgramArguments cleanly (rejects substring match portrange.first=327680!)
        let bogusPlist = try NetSocketTuningRule.plistContent(somaxconn: 4096, portrangeFirst: 327680)
        try fs.writeString(bogusPlist, toPath: NetSocketTuningRule.launchDaemonPath)
        let netRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "kern.ipc.somaxconn"] { return CommandResult(exitCode: 0, stdout: "4096\n", stderr: "") }
            if exe == "/usr/sbin/sysctl", args == ["-n", "net.inet.ip.portrange.first"] { return CommandResult(exitCode: 0, stdout: "32768\n", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let netCtx = SettingContext(fs: fs, runner: netRunner, hardware: studioHardware, profile: .agentic, enabledModules: [.netDev])
        XCTAssertEqual(NetSocketTuningRule().audit(context: netCtx).status, .needsAction, "portrange.first=327680 must NOT substring-match 32768")

        // R5-18: Stacked dry-run preview avoids false conflict on older receipt when newer receipt already reverts that path!
        let stackedFile = fs.expandTilde("~/stacked.txt")
        try fs.writeString("v2", toPath: stackedFile)
        let olderRec = StateReceipt(
            id: "older",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .standard,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "r.old", kind: .restoreFile, summary: "rm stacked", payload: [
                    "path": stackedFile, "existed": "false", "postApplySHA256": RuleHelpers.sha256Hex(of: Data("v1".utf8)),
                ])
            ]
        )
        let stackedPreview = DevMacEngine.revert(
            receipt: olderRec,
            fs: fs,
            runner: MockCommandRunner(),
            allowSudo: true,
            dryRun: true,
            stackedPriorTargets: ["file:\(stackedFile)"]
        )
        XCTAssertEqual(stackedPreview.conflictCount, 0)
        XCTAssertEqual(stackedPreview.outcomes.first?.revertDisposition, .wouldRevert)

        // R5-20: Shell env detection rejects unexported `DOCKER_BUILDKIT=1` AND ignores fish conf.d when login shell is zsh!
        let envCtx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studioHardware, profile: .agentic, noShellRC: true)
        let unexported = try ManagedBlock.safeUpsert(section: "containers", body: "DOCKER_BUILDKIT=1\nCOMPOSE_BAKE=1", in: "")
        try fs.writeString(unexported, toPath: envCtx.shellEnvFile)
        XCTAssertFalse(RuleHelpers.isEnvConfigured(varName: "DOCKER_BUILDKIT", expectedSubstring: "1", section: "containers", context: envCtx))
        try fs.writeString("set -gx DOCKER_BUILDKIT 1\n", toPath: fs.expandTilde("~/.config/fish/conf.d/custom.fish"))
        XCTAssertFalse(RuleHelpers.isEnvConfigured(varName: "DOCKER_BUILDKIT", expectedSubstring: "1", section: "containers", context: envCtx), "zsh login shell must ignore ~/.config/fish/conf.d")

        // R5-21: Audit & ExternalOffloadManager.status surface saved-manifest UUID drift!
        try fs.createDirectory(atPath: "/Volumes/DriftSSD")
        _ = try HostManifestStore(fs: fs).save(HostManifest(
            profile: .agentic,
            enabledModules: [.extVolume],
            externalVolumePath: "/Volumes/DriftSSD",
            externalVolumeUUID: "UUID-SAVED-1111"
        ))
        let driftRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DriftSSD"] {
                return CommandResult(exitCode: 0, stdout: self.makeAPFSPlist(mountPoint: "/Volumes/DriftSSD", name: "DriftSSD", uuid: "UUID-OTHER-9999"), stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let driftCtx = SettingContext(
            fs: fs,
            runner: driftRunner,
            hardware: studioHardware,
            profile: .agentic,
            externalVolumePath: "/Volumes/DriftSSD",
            expectedExternalVolumeUUID: "UUID-SAVED-1111",
            enabledModules: [.extVolume]
        )
        let driftAudit = ExternalVolumePrepRule().audit(context: driftCtx)
        XCTAssertEqual(driftAudit.status, .warning)
        XCTAssertTrue(driftAudit.detail.contains("does not match saved manifest UUID"))

        let driftStatus = ExternalOffloadManager.status(fs: fs, runner: driftRunner, configuredExternalVolume: "/Volumes/DriftSSD")
        XCTAssertFalse(driftStatus.volumeMounted)
        XCTAssertTrue(driftStatus.stateWarning?.contains("does not match expected UUID") == true)

        // R5-22: DiskAuditEngine distinguishes failed tmutil snapshot probe (nil) from 0 snapshots!
        let failSnapRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/tmutil" { return CommandResult(exitCode: 1, stdout: "", stderr: "Failed to list snapshots") }
            if exe == "/usr/sbin/diskutil" { return CommandResult(exitCode: 0, stdout: self.makeAPFSPlist(mountPoint: "/", name: "Macintosh HD", uuid: "BOOT"), stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let diskReport = DiskAuditEngine.run(fs: fs, runner: failSnapRunner)
        XCTAssertNil(diskReport.localSnapshotCount)
        XCTAssertTrue(diskReport.snapshotProbeFailed)
    }
}
