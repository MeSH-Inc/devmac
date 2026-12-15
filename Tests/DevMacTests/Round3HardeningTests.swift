import XCTest
@testable import DevMacCore

final class Round3HardeningTests: XCTestCase {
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

    private func makeAPFSPlist(mountPoint: String, name: String, freeGiB: Int64 = 400, totalGiB: Int64 = 1000, uuid: String? = "UUID-EXT-1111") -> String {
        let freeBytes = freeGiB * 1024 * 1024 * 1024
        let totalBytes = totalGiB * 1024 * 1024 * 1024
        let uuidXML = uuid.map { "<key>VolumeUUID</key><string>\($0)</string>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>VolumeName</key><string>\(name)</string>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>FilesystemType</key><string>apfs</string>
            <key>FilesystemName</key><string>APFS</string>
            <key>Internal</key><false/>
            <key>Writable</key><true/>
            <key>WritableVolume</key><true/>
            <key>ReadOnly</key><false/>
            <key>APFSContainerFree</key><integer>\(freeBytes)</integer>
            <key>APFSContainerSize</key><integer>\(totalBytes)</integer>
            \(uuidXML)
        </dict>
        </plist>
        """
    }

    // MARK: - P0-1 & P1-16: LaunchAgent SHA-256 Conflict Protection (Unified + Legacy v1) & Bootstrap-Only Revert

    func testLaunchAgentRevertProtectsCustomizedPlistsBothUnifiedAndLegacyPaired() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        var loadedLabels = Set<String>()
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which" {
                if args == ["sccache"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/sccache\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl" {
                if args.first == "print", let target = args.last {
                    let loaded = loadedLabels.contains(where: { target.hasSuffix("/\($0)") })
                    return CommandResult(exitCode: loaded ? 0 : 113, stdout: "", stderr: "")
                }
                if args.first == "bootstrap", let plistPath = args.last {
                    if plistPath.contains("sccache") { loadedLabels.insert(RustCacheEnvAndDaemonRule.sccacheAgentLabel) }
                    if plistPath.contains("storage-gc") { loadedLabels.insert(StorageGCAgentRule.agentLabel) }
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if args.first == "bootout", let target = args.last {
                    loadedLabels = loadedLabels.filter { !target.hasSuffix("/\($0)") }
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studioHardware,
            profile: .agentic,
            rustOptions: RustOptions(enabled: true, cacheBackend: .sccache),
            enabledModules: [.rust, .storageGC]
        )

        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["rust.cache-env", "storage.gc-agent"])
        XCTAssertTrue(applied.outcomes.allSatisfy { $0.status == .applied })
        let receiptPath = try XCTUnwrap(applied.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: receiptPath)

        // Verify unified `.launchAgentRemove` records exist with postApplySHA256 and NO duplicate `.restoreFile` for either plist!
        let sccachePath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        let gcPath = fs.expandTilde(StorageGCAgentRule.agentRelPath)
        XCTAssertFalse(receipt.records.contains(where: { $0.kind == .restoreFile && ($0.payload["path"] == sccachePath || $0.payload["path"] == gcPath) }))
        let agentRecords = receipt.records.filter { $0.kind == .launchAgentRemove }
        XCTAssertEqual(agentRecords.count, 2)
        XCTAssertTrue(agentRecords.allSatisfy { ($0.payload["postApplySHA256"] ?? "").count == 64 })

        // User customizes BOTH LaunchAgent plists after apply!
        let customSccache = try fs.readString(atPath: sccachePath) + "<!-- user custom sccache -->\n"
        let customGC = try fs.readString(atPath: gcPath) + "<!-- user custom gc -->\n"
        try fs.writeString(customSccache, toPath: sccachePath)
        try fs.writeString(customGC, toPath: gcPath)

        let rev = DevMacEngine.revert(receipt: receipt, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(rev.conflictCount, 3, "Both customized LaunchAgent plists plus dependent devmac-gc.sh must report conflict warnings")
        XCTAssertFalse(rev.isComplete)
        XCTAssertEqual(try fs.readString(atPath: sccachePath), customSccache, "Customized sccache plist must be preserved")
        XCTAssertEqual(try fs.readString(atPath: gcPath), customGC, "Customized storage-gc plist must be preserved")
        XCTAssertTrue(fs.fileExists(atPath: fs.expandTilde(StorageGCAgentRule.scriptRelPath)), "Dependent devmac-gc.sh must be preserved while its LaunchAgent remains active")
        XCTAssertTrue(loadedLabels.contains(RustCacheEnvAndDaemonRule.sccacheAgentLabel), "Customized LaunchAgent must not be booted out on conflict")

        // Also test legacy v1 paired (.restoreFile + .launchAgentRemove) receipt protection!
        let legacyPlist = fs.expandTilde("~/Library/LaunchAgents/dev.devmac.legacy.plist")
        try fs.writeString("<plist>v1</plist>", toPath: legacyPlist)
        let origHash = RuleHelpers.sha256Hex(of: Data("<plist>v1</plist>".utf8))
        try fs.writeString("<plist>user-edited</plist>", toPath: legacyPlist)
        let legacyReceipt = StateReceipt(
            id: "legacy-v1",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "storage.gc-agent", kind: .restoreFile, summary: "Restore plist", payload: ["path": legacyPlist, "existed": "false", "postApplySHA256": origHash]),
                RevertRecord(ruleID: "storage.gc-agent", kind: .launchAgentRemove, summary: "Unload plist", payload: ["path": legacyPlist, "label": "dev.devmac.legacy"]),
            ]
        )
        let legacyRev = DevMacEngine.revert(receipt: legacyReceipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(legacyRev.conflictCount, 2)
        XCTAssertEqual(try fs.readString(atPath: legacyPlist), "<plist>user-edited</plist>")

        // P1-16: Bootstrap-only apply (plist already matches on disk, just unloaded) records revert that unloads without deleting file!
        let fs2 = try SandboxFileSystem()
        defer { fs2.cleanup() }
        var gcLoaded = false
        let runner2 = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl" {
                if args.first == "print" { return CommandResult(exitCode: gcLoaded ? 0 : 113, stdout: "", stderr: "") }
                if args.first == "bootstrap" { gcLoaded = true; return CommandResult(exitCode: 0, stdout: "", stderr: "") }
                if args.first == "bootout" { gcLoaded = false; return CommandResult(exitCode: 0, stdout: "", stderr: "") }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let logPath2 = fs2.expandTilde(StorageGCAgentRule.logRelPath)
        let scriptPath2 = fs2.expandTilde(StorageGCAgentRule.scriptRelPath)
        let plistPath2 = fs2.expandTilde(StorageGCAgentRule.agentRelPath)
        try fs2.createDirectory(atPath: URL(fileURLWithPath: logPath2).deletingLastPathComponent().path)
        try fs2.writeString(StorageGCAgentRule.renderGCScript(logPath: logPath2) + "\n", toPath: scriptPath2)
        let preExistingPlist = try StorageGCAgentRule.renderLaunchAgentPlist(scriptPath: scriptPath2, logPath: logPath2)
        try fs2.writeString(preExistingPlist, toPath: plistPath2)

        let ctx2 = SettingContext(fs: fs2, runner: runner2, hardware: studioHardware, profile: .agentic, enabledModules: [.storageGC])
        let bootOnly = try DevMacEngine.apply(context: ctx2, dryRun: false, onlyIDs: ["storage.gc-agent"])
        XCTAssertEqual(bootOnly.outcomes.first?.status, .applied)
        XCTAssertTrue(gcLoaded)
        let bootReceipt = try ReceiptStore(fs: fs2).load(fromPath: try XCTUnwrap(bootOnly.receiptPath))
        let bootRev = DevMacEngine.revert(receipt: bootReceipt, fs: fs2, runner: runner2, allowSudo: true, dryRun: false)
        XCTAssertTrue(bootRev.isComplete)
        XCTAssertFalse(gcLoaded, "Revert must unload agent that devmac bootstrapped")
        XCTAssertTrue(fs2.fileExists(atPath: plistPath2), "Bootstrap-only revert must NOT delete preexisting plist")
    }

    // MARK: - P0-2: Privileged File & LaunchDaemon Post-Apply SHA-256 + Backup Integrity Checks

    func testPrivilegedFilesAndLaunchDaemonRevertProtectPostApplyEditsAndCorruptBackups() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.writeString("# template\n", toPath: TouchIDSudoRule.sudoTemplatePath)
        try fs.writeString("<!-- original net plist -->\n", toPath: NetSocketTuningRule.launchDaemonPath)

        var sudoRmCalled = false
        var sudoBootoutCalled = false
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl" {
                if args == ["-n", "kern.ipc.somaxconn"] { return CommandResult(exitCode: 0, stdout: "128\n", stderr: "") }
                if args == ["-n", "net.inet.ip.portrange.first"] { return CommandResult(exitCode: 0, stdout: "49152\n", stderr: "") }
            }
            if exe == "/usr/bin/sudo" {
                if args.contains("/usr/bin/install"), args.count >= 10 {
                    if let data = try? fs.readData(atPath: args[8]) {
                        try? fs.writeData(data, toPath: args[9])
                    }
                }
                if args.contains("/bin/rm") { sudoRmCalled = true }
                if args.contains("bootout") { sudoBootoutCalled = true }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.netDev])
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["security.touchid-sudo", "net.socket-tuning"])
        XCTAssertTrue(applied.outcomes.allSatisfy { $0.status == .applied })
        let receiptPath = try XCTUnwrap(applied.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: receiptPath)

        // 1. User edits BOTH /etc/pam.d/sudo_local AND /Library/LaunchDaemons/dev.devmac.sysctl.net.plist after apply
        let editedSudoLocal = try fs.readString(atPath: TouchIDSudoRule.sudoLocalPath) + "# user pam tweak\n"
        try fs.writeString(editedSudoLocal, toPath: TouchIDSudoRule.sudoLocalPath)
        let editedDaemon = try fs.readString(atPath: NetSocketTuningRule.launchDaemonPath) + "<!-- user sysctl tweak -->\n"
        try fs.writeString(editedDaemon, toPath: NetSocketTuningRule.launchDaemonPath)

        sudoRmCalled = false
        sudoBootoutCalled = false
        let revConflict = DevMacEngine.revert(receipt: receipt, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(revConflict.conflictCount, 2)
        XCTAssertFalse(sudoRmCalled, "Must not delete user-modified /etc/pam.d/sudo_local")
        XCTAssertFalse(sudoBootoutCalled, "Must not bootout user-modified LaunchDaemon")
        XCTAssertEqual(try fs.readString(atPath: TouchIDSudoRule.sudoLocalPath), editedSudoLocal)
        XCTAssertEqual(try fs.readString(atPath: NetSocketTuningRule.launchDaemonPath), editedDaemon)

        // 2. Restore daemon to post-apply bytes, then tamper with backup file -> backupSHA256 mismatch MUST block before bootout/install!
        let daemonRec = try XCTUnwrap(receipt.records.first(where: { $0.kind == .launchDaemonRemove }))
        let backupPath = try XCTUnwrap(daemonRec.payload["backupPath"])
        try fs.writeString(try NetSocketTuningRule.plistContent(), toPath: NetSocketTuningRule.launchDaemonPath)
        try fs.writeString("TAMPERED BACKUP CONTENT", toPath: backupPath)

        sudoBootoutCalled = false
        let tamperedReceipt = StateReceipt(id: "tamper-test", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .agentic, macOSVersion: "26.7.4", backupDirectory: "", records: [daemonRec])
        let revTampered = DevMacEngine.revert(receipt: tamperedReceipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(revTampered.failedCount, 1)
        XCTAssertFalse(sudoBootoutCalled, "Corrupt backup must fail BEFORE calling launchctl bootout")
        XCTAssertTrue(revTampered.outcomes.first?.detail.contains("Backup integrity mismatch") == true)
    }

    // MARK: - P0-3 & Opus P2-5: CRLF ManagedBlock Preservation & Malformed Marker Refusal

    func testCRLFManagedBlockPreservesSurroundingUserTextAndRejectsMalformedMarkers() throws {
        let original = "user_top = 1\r\n# >>> devmac:rust >>>\r\nold = 1\r\n# <<< devmac:rust <<<\r\nuser_bottom = 2\r\n"

        let updated = try ManagedBlock.safeUpsert(section: "rust", body: "new = 2", in: original)
        XCTAssertTrue(updated.contains("user_top = 1\r\n"), "Must preserve user content above block on CRLF file")
        XCTAssertTrue(updated.contains("user_bottom = 2\r\n"), "Must preserve user content below block on CRLF file")
        XCTAssertTrue(updated.contains("new = 2"))
        XCTAssertFalse(updated.contains("old = 1"))

        let removed = try ManagedBlock.safeRemove(section: "rust", from: updated)
        XCTAssertTrue(removed.contains("user_top = 1"))
        XCTAssertTrue(removed.contains("user_bottom = 2"))
        XCTAssertFalse(removed.contains("devmac:rust"))

        // Malformed markers MUST throw instead of deleting user lines!
        let orphanStart = "keep_me\n# >>> devmac:rust >>>\nuser_below\n"
        XCTAssertThrowsError(try ManagedBlock.safeUpsert(section: "rust", body: "x=1", in: orphanStart))
        XCTAssertThrowsError(try ManagedBlock.safeRemove(section: "rust", from: orphanStart))

        let orphanEnd = "keep_me\n# <<< devmac:rust <<<\n"
        XCTAssertThrowsError(try ManagedBlock.validate(section: "rust", in: orphanEnd))

        let reversed = "# <<< devmac:rust <<<\nfoo\n# >>> devmac:rust >>>\n"
        XCTAssertThrowsError(try ManagedBlock.validate(section: "rust", in: reversed))
    }

    // MARK: - P0-4: Headless SSH PubkeyAuthentication Pre-Flight & Automatic Rollback on Post-Install Failure

    func testHeadlessSSHBlocksPubkeyDisabledAndRollsBackOnPostInstallVerificationFailure() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let keyBase = fs.rootDir + "/r3-id-ed25519"
        let liveRunner = LiveCommandRunner()
        XCTAssertTrue(liveRunner.run("/usr/bin/ssh-keygen", ["-t", "ed25519", "-N", "", "-f", keyBase, "-q"]).succeeded)
        let validPubKey = try String(contentsOfFile: keyBase + ".pub", encoding: .utf8)
        try fs.writeString(validPubKey, toPath: fs.expandTilde("~/.ssh/authorized_keys"), posixPermissions: 0o600)

        // Case 1: Pre-flight reports pubkeyauthentication=no -> MUST fail before installing drop-in!
        var installCount = 0
        var rmCount = 0
        let sshdResponses: [String] = [
            "pubkeyauthentication no\npasswordauthentication yes\nkbdinteractiveauthentication yes\npermitrootlogin yes\n",
        ]
        var sshdCallIndex = 0
        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["print", "system/com.openssh.sshd"] {
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            if exe == "/usr/bin/ssh-keygen", args.first == "-lf" {
                return liveRunner.run("/usr/bin/ssh-keygen", ["-lf", fs.rootDir + "/home/.ssh/authorized_keys"])
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/sbin/sshd"), args.contains("-T") {
                let idx = min(sshdCallIndex, sshdResponses.count - 1)
                sshdCallIndex += 1
                return CommandResult(exitCode: 0, stdout: sshdResponses[idx], stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install"), args.count >= 10 {
                installCount += 1
                if let data = try? fs.readData(atPath: args[8]) {
                    try? fs.writeData(data, toPath: args[9])
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/bin/rm") {
                rmCount += 1
                try? fs.removeRegularFile(atPath: HeadlessSSHHardeningRule.dropInPath)
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, role: .headless)
        // HeadlessSSHHardeningRule is audit-only: never installs /etc/ssh drop-ins automatically!
        let auditOnlyApply = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(auditOnlyApply.outcomes.first?.status, .warning)
        XCTAssertEqual(installCount, 0, "Audit-only headless.ssh-hardening must never mutate /etc/ssh")
        XCTAssertEqual(rmCount, 0)
        XCTAssertNil(auditOnlyApply.receiptPath)

        // When drop-in exists manually on disk but sshd -T reports passwordauthentication=yes (shadowed), audit warns!
        try fs.writeString(HeadlessSSHHardeningRule.dropInContent() + "\n", toPath: HeadlessSSHHardeningRule.dropInPath)
        let shadowRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["print", "system/com.openssh.sshd"] {
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            if exe == "/usr/sbin/sshd", args.first == "-T" {
                return CommandResult(exitCode: 0, stdout: "pubkeyauthentication yes\npasswordauthentication yes\nkbdinteractiveauthentication no\npermitrootlogin no\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let shadowCtx = SettingContext(fs: fs, runner: shadowRunner, hardware: studioHardware, profile: .agentic, role: .headless)
        XCTAssertEqual(HeadlessSSHHardeningRule().audit(context: shadowCtx).status, .warning)
    }

    // MARK: - P1-1 & P1-2: Atomic Write Records & Two-Receipt Managed-Section Merge-Base

    func testFailedManagedFileWriteLeavesZeroRecordsAndTwoReceiptMergeBasePreservesPriorSection() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()
        let store = ReceiptStore(fs: fs)

        // P1-1: Write failure leaves zero revert records!
        let failPath = fs.expandTilde("~/.config/devmac/fail-target.txt")
        fs.failWritesAtPaths.insert(failPath)
        var emptyRecords: [RevertRecord] = []
        let failCtx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard, backupDirectory: store.backupDirectory(forReceiptID: "r-fail"))
        XCTAssertThrowsError(try RuleHelpers.writeManagedFile(
            ruleID: "test.rule",
            path: failPath,
            content: "hello",
            summary: "Restore fail-target",
            context: failCtx,
            records: &emptyRecords
        ))
        XCTAssertTrue(emptyRecords.isEmpty, "Failed write must not append unfinalized revert records")
        fs.failWritesAtPaths.removeAll()

        // P1-2: Two-receipt managed-section merge-base
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        try fs.writeString("[net]\ngit-fetch-with-cli = true\n", toPath: cargoPath)

        // Receipt A writes devmac:rust v1
        let ctxA = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard, backupDirectory: store.backupDirectory(forReceiptID: "rec-A"))
        var recA: [RevertRecord] = []
        let v1 = try ManagedBlock.safeUpsert(section: "rust", body: "[build]\njobs = 4", in: try fs.readString(atPath: cargoPath))
        try RuleHelpers.writeManagedFile(ruleID: "rust.cargo-config", path: cargoPath, content: v1, managedSection: "rust", summary: "Restore cargo", context: ctxA, records: &recA)

        // Receipt B updates devmac:rust to v2
        let ctxB = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard, backupDirectory: store.backupDirectory(forReceiptID: "rec-B"))
        var recB: [RevertRecord] = []
        let v2 = try ManagedBlock.safeUpsert(section: "rust", body: "[build]\njobs = 6", in: try fs.readString(atPath: cargoPath))
        try RuleHelpers.writeManagedFile(ruleID: "rust.cargo-config", path: cargoPath, content: v2, managedSection: "rust", summary: "Restore cargo", context: ctxB, records: &recB)

        // User adds unrelated table OUTSIDE managed block
        let withUserEdit = try fs.readString(atPath: cargoPath) + "\n[alias]\nx = \"check\"\n"
        try fs.writeString(withUserEdit, toPath: cargoPath)

        // Reverting Receipt B MUST restore Receipt A's `jobs = 4` (NOT erase the rust block!) AND preserve `[alias]`!
        let receiptB = StateReceipt(id: "rec-B", createdAtISO8601: "2026-12-14T00:00:01Z", profile: .standard, macOSVersion: "26.7.4", backupDirectory: ctxB.backupDirectory, records: recB)
        let revB = DevMacEngine.revert(receipt: receiptB, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(revB.isComplete)
        let afterRevB = try fs.readString(atPath: cargoPath)
        XCTAssertTrue(afterRevB.contains("jobs = 4"), "Merge-base revert must restore prior Receipt A's managed section")
        XCTAssertTrue(afterRevB.contains("x = \"check\""), "Merge-base revert must preserve post-apply user edits outside block")

        // Now user edits INSIDE devmac:rust block -> reverting Receipt A MUST warn conflict instead of clobbering!
        let insideEdit = afterRevB.replacingOccurrences(of: "jobs = 4", with: "jobs = 99")
        try fs.writeString(insideEdit, toPath: cargoPath)
        let receiptA = StateReceipt(id: "rec-A", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .standard, macOSVersion: "26.7.4", backupDirectory: ctxA.backupDirectory, records: recA)
        let revA = DevMacEngine.revert(receipt: receiptA, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(revA.conflictCount, 1)
        XCTAssertTrue(try fs.readString(atPath: cargoPath).contains("jobs = 99"), "Manual edit inside managed block must be preserved")
    }

    // MARK: - P1-3, P1-4, P1-5 & Opus P1-1: Receipt Sync, Checkpoint Halt & RevertSummary Completeness

    func testReceiptSyncOnLatestRevertCheckpointFailureStopsRollbackAndRevertCompletenessClassification() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()
        let store = ReceiptStore(fs: fs)

        // P1-4: Reverting via latest-receipt.json syncs the canonical dated receipt too!
        let testFile = fs.expandTilde("~/sync-check.txt")
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard, backupDirectory: store.backupDirectory(forReceiptID: "r-sync"))
        var recs: [RevertRecord] = []
        try RuleHelpers.writeManagedFile(ruleID: "test.sync", path: testFile, content: "data", summary: "Remove sync-check", context: ctx, records: &recs)
        let savedReceipt = StateReceipt(id: "20261214-120000-SYNC", createdAtISO8601: "2026-12-14T12:00:00Z", profile: .standard, macOSVersion: "26.7.4", backupDirectory: ctx.backupDirectory, records: recs)
        let canonicalPath = try store.save(savedReceipt)
        let latestPath = store.latestReceiptPath

        let revViaLatest = DevMacEngine.revert(receipt: savedReceipt, receiptPath: latestPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(revViaLatest.isComplete)
        XCTAssertTrue(try store.load(fromPath: canonicalPath).isReverted, "Canonical dated receipt must be marked reverted when reverting via latest-receipt.json")
        XCTAssertFalse(fs.fileExists(atPath: latestPath), "latest-receipt.json must be removed when no active receipts remain")
        XCTAssertThrowsError(try store.loadLatestUnreverted())

        // P1-3: Failing checkpoint write during revert stops rollback immediately!
        let f1 = fs.expandTilde("~/cp1.txt")
        let f2 = fs.expandTilde("~/cp2.txt")
        try fs.writeString("1", toPath: f1)
        try fs.writeString("2", toPath: f2)
        let cpReceipt = StateReceipt(
            id: "20261214-120001-CP",
            createdAtISO8601: "2026-12-14T12:00:01Z",
            profile: .standard,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "r1", kind: .restoreFile, summary: "rm f1", payload: ["path": f1, "existed": "false", "postApplySHA256": RuleHelpers.sha256Hex(of: Data("1".utf8))]),
                RevertRecord(ruleID: "r2", kind: .restoreFile, summary: "rm f2", payload: ["path": f2, "existed": "false", "postApplySHA256": RuleHelpers.sha256Hex(of: Data("2".utf8))]),
            ]
        )
        let cpPath = try store.save(cpReceipt)
        fs.failWritesAtPaths.insert(cpPath)
        let cpRev = DevMacEngine.revert(receipt: cpReceipt, receiptPath: cpPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertFalse(cpRev.isComplete)
        XCTAssertTrue(cpRev.outcomes.contains(where: { $0.ruleID == "receipt.checkpoint" && $0.status == .failed }))
        XCTAssertTrue(fs.fileExists(atPath: f1), "Rollback must halt before reverting earlier record when checkpoint write fails")
        fs.failWritesAtPaths.removeAll()

        // P1-5 & Opus P1-1: Preserved non-empty dir is complete; deferred --no-sudo & unmounted volume are incomplete!
        let nonEmptyDir = fs.expandTilde("~/DevBuild.noindex")
        try fs.writeString("user build output", toPath: "\(nonEmptyDir)/keep.o")
        let dirReceipt = StateReceipt(
            id: "dir-preserve",
            createdAtISO8601: "2026-12-14T12:00:02Z",
            profile: .standard,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [RevertRecord(ruleID: "test.dir", kind: .removeDirectoryIfEmpty, summary: "Remove dir", payload: ["path": nonEmptyDir])]
        )
        let dirRev = DevMacEngine.revert(receipt: dirReceipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(dirRev.isComplete, "Preserving a non-empty user directory must count as a complete revert")
        XCTAssertEqual(dirRev.preservedDirectoryCount, 1)

        let sudoReceipt = StateReceipt(
            id: "sudo-defer",
            createdAtISO8601: "2026-12-14T12:00:03Z",
            profile: .standard,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [RevertRecord(ruleID: "security.devtools-security", kind: .devToolsSecurityRestore, summary: "Restore DTS", payload: ["priorEnabled": "false"])]
        )
        let sudoRev = DevMacEngine.revert(receipt: sudoReceipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertFalse(sudoRev.isComplete, "Deferred --no-sudo records must mark revert incomplete")
        XCTAssertEqual(sudoRev.deferredSudoCount, 1)

        let unmountedReceipt = StateReceipt(
            id: "vol-defer",
            createdAtISO8601: "2026-12-14T12:00:04Z",
            profile: .standard,
            macOSVersion: "26.7.4",
            backupDirectory: "",
            records: [RevertRecord(ruleID: "ext.volume-prep", kind: .removeDirectoryIfEmpty, summary: "Remove ext dir", payload: ["path": "/Volumes/GhostSSD/devmac-build.noindex"])]
        )
        let volRev = DevMacEngine.revert(receipt: unmountedReceipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertFalse(volRev.isComplete, "Unmounted /Volumes/... directory cleanup must defer and mark revert incomplete")
        XCTAssertEqual(volRev.deferredUnmountedCount, 1)
    }

    // MARK: - P1-7, P1-8, Opus P2-8/9: Manifest Preset Provenance & CLI Parsing Hardening

    func testManifestPresetProvenanceDoesNotReenableOptedOutModulesAndCLIHardening() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let store = HostManifestStore(fs: fs)

        // User started wizard from `agent-workstation` preset (which includes `.netDev`, `.gitPro`, `.agentBudget`, `.caches`),
        // then explicitly opted OUT of `.netDev` and `.caches`!
        let customized = HostManifest(
            profile: .agentic,
            role: .workstation,
            preset: .agentWorkstation,
            enabledModules: [.workstation, .agentBudget, .gitPro],
            skipIDs: ["dev.git-macos-perf"]
        )
        _ = try store.save(customized)

        // Bare `devmac audit` reloading manifest must NOT re-expand `preset: .agentWorkstation` and re-enable `.netDev` or `.caches`!
        let bareAudit = try CLIParser.parse(["audit"])
        let (effective, _) = try CLIResolver.resolveEffectiveInvocation(bareAudit, fs: fs)
        XCTAssertEqual(effective.preset, .agentWorkstation)
        XCTAssertFalse(effective.enabledModules.contains(.netDev), "Saved preset provenance must NOT re-enable wizard opt-outs")
        XCTAssertFalse(effective.enabledModules.contains(.caches))
        XCTAssertTrue(effective.enabledModules.contains(.gitPro))

        // Opus P2-9: `--only <id>` MUST override saved `skipIDs` from manifest!
        let explicitOnly = try CLIParser.parse(["audit", "--only", "dev.git-macos-perf"])
        let (effectiveOnly, _) = try CLIResolver.resolveEffectiveInvocation(explicitOnly, fs: fs)
        XCTAssertFalse(effectiveOnly.skipIDs.contains("dev.git-macos-perf"), "--only must override saved manifest skipIDs")

        // P1-8 / Opus P2-8: `--save-manifest`, `--always-on` order-invariance, and `--` passthrough
        let saveFlag = try CLIParser.parse(["apply", "--no-manifest", "--save-manifest", "--dry-run"])
        XCTAssertTrue(saveFlag.saveManifest)
        XCTAssertTrue(saveFlag.saveManifestExplicitlySet)

        let alwaysOnThenLaptop = try CLIParser.parse(["apply", "--always-on", "--role", "laptop", "--dry-run"])
        XCTAssertEqual(alwaysOnThenLaptop.role, .laptop)
        XCTAssertFalse(alwaysOnThenLaptop.enabledModules.contains(.workstation))

        let laptopThenAlwaysOn = try CLIParser.parse(["apply", "--role", "laptop", "--always-on", "--dry-run"])
        XCTAssertEqual(laptopThenAlwaysOn.role, .workstation)
        XCTAssertTrue(laptopThenAlwaysOn.enabledModules.contains(.workstation))

        let dashPassthrough = try CLIParser.parse(["unquarantine", "--dry-run", "--", "-weird-binary"])
        XCTAssertEqual(dashPassthrough.positionalArgs, ["-weird-binary"])
    }

    // MARK: - P1-9, P1-10, P1-11: TOML Inline Tables, Spaced Headers, Multiline Values & CARGO_HOME Precedence

    func testTOMLHardeningAndCargoHomeExtensionlessConfigPrecedence() throws {
        let toml = """
        build = { jobs = 2 }
        profile.dev.debug = 1
        [ profile . dev ]
        opt-level = 0
        [net]
        git-fetch-with-cli = true
        """
        let tables = ManagedBlock.externalTOMLTables(in: toml, ignoringSection: "rust")
        XCTAssertTrue(tables.contains("build"), "Must detect inline table `build = { ... }`")
        XCTAssertTrue(tables.contains("profile.dev"), "Must normalize spaced `[ profile . dev ]` and dotted root `profile.dev.debug`")

        let multiline = """
        build.rustflags = [
          "-C",
          "target-cpu=native"
        ]
        [net]
        retry = 3
        """
        let multiScan = ManagedBlock.scanExternalTOML(in: multiline, ignoringSection: "rust")
        XCTAssertTrue(multiScan.tables.contains("build"))
        XCTAssertTrue(multiScan.tables.contains("net"))
        XCTAssertFalse(multiScan.hasUnterminatedStructure)

        let unterminated = "build.rustflags = [\n  \"-C\"\n"
        XCTAssertTrue(ManagedBlock.scanExternalTOML(in: unterminated, ignoringSection: "rust").hasUnterminatedStructure)

        // P1-11: CARGO_HOME + extensionless `config` precedence
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        fs.envVars["CARGO_HOME"] = "/custom/cargo-home"
        XCTAssertEqual(RuleHelpers.resolveCargoConfigPath(fs: fs), "/custom/cargo-home/config.toml")
        try fs.writeString("[build]\njobs = 2\n", toPath: "/custom/cargo-home/config")
        XCTAssertEqual(RuleHelpers.resolveCargoConfigPath(fs: fs), "/custom/cargo-home/config", "Extensionless CARGO_HOME/config must take precedence when present")
    }

    // MARK: - P1-12..P1-15, P2-1, Opus P2-6/13: External Offload Recovery Hardening

    func testExternalOffloadHardeningCorruptStateUnplugBeforePauseSccacheRetryAndDeletedSettingConflict() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // P1-14: Corrupt ext-paused-state.json fails explicitly instead of pretending absent!
        try fs.writeString("{ invalid json", toPath: ExternalOffloadManager.pausedStatePath(fs: fs))
        let corruptRunner = MockCommandRunner()
        let corruptPause = try ExternalOffloadManager.pause(fs: fs, runner: corruptRunner, dryRun: false)
        XCTAssertFalse(corruptPause.succeeded)
        let corruptResume = try ExternalOffloadManager.resume(fs: fs, runner: corruptRunner, dryRun: false)
        XCTAssertFalse(corruptResume.succeeded)
        let corruptStatus = ExternalOffloadManager.status(fs: fs, runner: corruptRunner)
        XCTAssertNotNil(corruptStatus.stateWarning)
        try fs.removeRegularFile(atPath: ExternalOffloadManager.pausedStatePath(fs: fs))

        // P1-15: Unplugging drive BEFORE `ext pause` inherits UUID from saved HostManifest!
        _ = try HostManifestStore(fs: fs).save(HostManifest(
            profile: .agentic,
            externalVolumePath: "/Volumes/WorkSSD",
            externalVolumeUUID: "MANIFEST-UUID-9999"
        ))
        try fs.writeString("[build]\nbuild-dir = \"/Volumes/WorkSSD/devmac-build.noindex/cargo/{workspace-path-hash}\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))
        // Note: /Volumes/WorkSSD is NOT mounted during pause!
        var mountedPlist: String? = nil
        let offloadRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/WorkSSD"] {
                if let plist = mountedPlist { return CommandResult(exitCode: 0, stdout: plist, stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "not mounted")
            }
            if exe == "/usr/bin/which" { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let pausedUnplugged = try ExternalOffloadManager.pause(fs: fs, runner: offloadRunner, dryRun: false)
        XCTAssertTrue(pausedUnplugged.succeeded)
        let savedState = try XCTUnwrap(ExternalOffloadManager.loadPausedState(fs: fs))
        XCTAssertEqual(savedState.volumeUUIDs["/Volumes/WorkSSD"], "MANIFEST-UUID-9999", "Must inherit saved manifest UUID when paused while already unplugged")

        // Mounting a DIFFERENT drive at /Volumes/WorkSSD with wrong UUID MUST be rejected on resume!
        try fs.createDirectory(atPath: "/Volumes/WorkSSD")
        mountedPlist = makeAPFSPlist(mountPoint: "/Volumes/WorkSSD", name: "WorkSSD", uuid: "WRONG-UUID-0000")
        let wrongDiskResume = try ExternalOffloadManager.resume(fs: fs, runner: offloadRunner, dryRun: false)
        XCTAssertFalse(wrongDiskResume.succeeded)
        XCTAssertTrue(wrongDiskResume.failedBindings.first?.contains("UUID mismatch") == true)

        // P1-12 + P1-13 + Opus P2-6: sccache failed bootstrap retry + deleted Xcode/Go setting conflict!
        let fs2 = try SandboxFileSystem()
        defer { fs2.cleanup() }
        try fs2.createDirectory(atPath: "/Volumes/DevSSD")
        let sccachePlistPath = fs2.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        let sccacheXML = RustCacheEnvAndDaemonRule.renderSccacheAgentPlist(
            sccacheBinary: "/opt/homebrew/bin/sccache",
            cacheDir: "/Volumes/DevSSD/devmac-cache.noindex/sccache",
            cacheSizeGiB: 20,
            privateTmpDir: fs2.expandTilde("~/Library/Caches/devmac-tmp")
        )
        try fs2.writeString(sccacheXML, toPath: sccachePlistPath)
        let goEnvFile = fs2.expandTilde("~/Library/Application Support/go/env")
        try fs2.writeString("# GOCACHE was unset by user while paused!\n", toPath: goEnvFile)

        let manualState = ExternalPausedState(
            volumePath: "/Volumes/DevSSD",
            volumeUUIDs: ["/Volumes/DevSSD": "UUID-EXT-1111"],
            xcodeDerivedData: "/Volumes/DevSSD/devmac-build.noindex/xcode/DerivedData",
            xcodeDerivedDataFallback: fs2.expandTilde("~/DevBuild.noindex/DerivedData"),
            sccacheDir: "/Volumes/DevSSD/devmac-cache.noindex/sccache",
            sccacheDirFallback: fs2.expandTilde("~/DevBuild.noindex/cache/sccache"),
            goCache: "/Volumes/DevSSD/devmac-cache.noindex/go/build",
            goCacheFallback: fs2.expandTilde("~/DevBuild.noindex/cache/go/build"),
            goEnvPath: goEnvFile
        )
        let encoded = try JSONEncoder().encode(manualState)
        try fs2.writeData(encoded, toPath: ExternalOffloadManager.pausedStatePath(fs: fs2))

        var sccacheBootstrapped = false
        let retryRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil" { return CommandResult(exitCode: 0, stdout: self.makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD"), stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" {
                // Xcode DerivedData was DELETED while paused!
                return CommandResult(exitCode: 1, stdout: "", stderr: "The domain/default pair does not exist")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: sccacheBootstrapped ? 0 : 113, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "bootstrap" {
                sccacheBootstrapped = true
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/which", args == ["go"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/go\n", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let retryRes = try ExternalOffloadManager.resume(fs: fs2, runner: retryRunner, dryRun: false)
        XCTAssertTrue(sccacheBootstrapped, "Resume must bootstrap unloaded sccache LaunchAgent even when plist already contains external SCCACHE_DIR")
        XCTAssertTrue(retryRes.failedBindings.contains(where: { $0.contains("Xcode DerivedData was deleted") }), "Deleted Xcode default while paused must be reported as conflict")
        XCTAssertTrue(retryRes.failedBindings.contains(where: { $0.contains("Go GOCACHE was modified or unset") }), "Unset Go GOCACHE while paused must be reported as conflict")
        let remaining = try XCTUnwrap(ExternalOffloadManager.loadPausedState(fs: fs2))
        XCTAssertNil(remaining.sccacheDir, "Successfully bootstrapped sccache binding should be cleared from paused state")
        XCTAssertNotNil(remaining.xcodeDerivedData)
        XCTAssertNotNil(remaining.goCache)
    }

    // MARK: - P1-17, P1-18 & Opus P1-2: Git Maintenance Deleted Repo, Worktree Common-Dir & `-C <repo> maintenance stop`

    func testGitMaintenanceRevertHandlesDeletedRepoWorktreeDedupAndDashCStop() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let repoA = fs.expandTilde("~/Developer/app-main")
        let repoB = fs.expandTilde("~/Developer/app-wt2")
        try fs.createDirectory(atPath: "\(repoA)/.git")
        try fs.writeString("gitdir: \(repoA)/.git/worktrees/app-wt2\n", toPath: "\(repoB)/.git")

        let canonicalA = URL(fileURLWithPath: repoA).resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalB = URL(fileURLWithPath: repoB).resolvingSymlinksInPath().standardizedFileURL.path
        let sharedCommonDir = "\(canonicalA)/.git"

        var localAuto: String? = "true"
        var localStrategy: String? = nil
        var globalRepos: [String] = []
        var stopArgs: [String]? = nil
        var unsetDeletedCalled = false

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
            if exe == "/opt/homebrew/bin/git" {
                if args.contains("rev-parse"), args.contains("--show-toplevel"), args.count >= 2, args[0] == "-C" {
                    return CommandResult(exitCode: 0, stdout: args[1] + "\n", stderr: "")
                }
                if args.contains("rev-parse"), args.contains("--git-common-dir") {
                    return CommandResult(exitCode: 0, stdout: sharedCommonDir + "\n", stderr: "")
                }
                if args == ["config", "--global", "--get-all", "maintenance.repo"] {
                    return CommandResult(exitCode: globalRepos.isEmpty ? 1 : 0, stdout: globalRepos.joined(separator: "\n"), stderr: "")
                }
                if args.count == 6, args[0] == "config", args[1] == "--global", args[2] == "--fixed-value", args[3] == "--unset-all", args[4] == "maintenance.repo" {
                    unsetDeletedCalled = true
                    globalRepos.removeAll { $0 == args[5] }
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if args.count >= 4, args[0] == "-C" {
                    let targetRepo = args[1]
                    let rest = Array(args.dropFirst(2))
                    if rest == ["config", "--local", "--get", "maintenance.auto"] {
                        return localAuto.map { CommandResult(exitCode: 0, stdout: $0 + "\n", stderr: "") } ?? CommandResult(exitCode: 1, stdout: "", stderr: "")
                    }
                    if rest == ["config", "--local", "--get", "maintenance.strategy"] {
                        return localStrategy.map { CommandResult(exitCode: 0, stdout: $0 + "\n", stderr: "") } ?? CommandResult(exitCode: 1, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "start"] || rest == ["maintenance", "register"] {
                        globalRepos.append(targetRepo)
                        localAuto = "false"
                        localStrategy = "incremental"
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "unregister", "--force"] {
                        globalRepos.removeAll { $0 == targetRepo }
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "stop"] {
                        stopArgs = args
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest.count == 4, rest[0] == "config", rest[1] == "--local", rest[2] == "maintenance.auto" {
                        localAuto = rest[3]
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["config", "--local", "--unset", "maintenance.strategy"] {
                        localStrategy = nil
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // Verify legacy v0.4.0 `.gitMaintenanceUnregister` receipt rollback handles deleted worktree, worktree dedup & `-C` stop!
        globalRepos = [canonicalA, canonicalB]
        localAuto = "false"
        localStrategy = "incremental"
        let receipt = StateReceipt(
            id: "legacy-r3-git-maint",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "git.maintenance", kind: .gitMaintenanceUnregister, summary: "Unregister", payload: [
                    "repos": "\(canonicalA)\n\(canonicalB)",
                    "priorMaintenanceAuto": "true\n__SKIP__",
                    "priorMaintenanceStrategy": "__ABSENT__\n__SKIP__",
                    "commonDirSnapshots": "\(sharedCommonDir)\ttrue\t__ABSENT__\tfalse\tincremental",
                    "repoCommonDirs": "\(canonicalA)\t\(sharedCommonDir)\n\(canonicalB)\t\(sharedCommonDir)",
                    "stopSchedule": "true",
                    "scheduleRepo": canonicalA,
                ])
            ]
        )

        // Delete repoB on disk before revert!
        try fs.removeItem(atPath: repoB)
        XCTAssertFalse(fs.isDirectory(atPath: canonicalB))

        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertTrue(rev.isComplete, "Deleted repo must not wedge git maintenance revert")
        XCTAssertTrue(unsetDeletedCalled, "Deleted repo must be cleaned via `git config --global --fixed-value --unset-all maintenance.repo`")
        XCTAssertEqual(localAuto, "true", "Original shared worktree maintenance.auto='true' must be restored")
        XCTAssertNil(localStrategy)
        XCTAssertEqual(stopArgs, ["-C", canonicalA, "maintenance", "stop"], "`git maintenance stop` must pass `-C <survivingRepo>`")
    }

    // MARK: - P1-19..P1-21, Opus P1-3, P2-7, P2-11, P2-14: Strict Probes, GOTOOLCHAIN=local, Bash ~/.profile, SSH Bottom & Partial du

    func testStrictProbesGoToolchainLocalBashProfilePrecedenceSSHBottomAndPartialDu() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // P1-19: Failing DevToolsSecurity / tmutil refuses mutation!
        let badProbeRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/DevToolsSecurity" { return CommandResult(exitCode: 1, stdout: "", stderr: "unavailable") }
            if exe == "/usr/bin/tmutil", args.first == "isexcluded" { return CommandResult(exitCode: 1, stdout: "", stderr: "tmutil error") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        try fs.createDirectory(atPath: fs.expandTilde("~/.cargo/registry"))
        let badCtx = SettingContext(fs: fs, runner: badProbeRunner, hardware: studioHardware, profile: .standard)
        XCTAssertEqual(DevToolsSecurityRule().audit(context: badCtx).status, .warning)
        var dummyRecs: [RevertRecord] = []
        XCTAssertEqual(DevToolsSecurityRule().apply(context: badCtx, dryRun: false, records: &dummyRecs).status, .failed)
        XCTAssertEqual(TimeMachineExclusionsRule().audit(context: badCtx).status, .warning)
        XCTAssertEqual(TimeMachineExclusionsRule().apply(context: badCtx, dryRun: false, records: &dummyRecs).status, .failed)

        // P1-20: MaxFilesLimitRule detects missing daemon persistence AND preserves stronger preexisting launchd limits!
        let tempLimitRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    65536          524288\n", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: 113, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let tempCtx = SettingContext(fs: fs, runner: tempLimitRunner, hardware: studioHardware, profile: .standard)
        try fs.writeString("# >>> devmac:limits >>>\nulimit -n 65536 2>/dev/null || true\n# <<< devmac:limits <<<\n", toPath: tempCtx.shellEnvFile)
        try fs.writeString("# >>> devmac:shell >>>\n. \"$HOME/.config/devmac/env.zsh\"\n# <<< devmac:shell <<<\n", toPath: fs.expandTilde("~/.zshrc"))
        XCTAssertEqual(MaxFilesLimitRule().audit(context: tempCtx).status, .needsAction, "Temporary live soft=65536 without LaunchDaemon must not pass as configured")

        // Stronger preexisting external limit (1048576 unlimited) must NOT be downgraded when only shell ulimit is missing!
        let fsStrong = try SandboxFileSystem()
        defer { fsStrong.cleanup() }
        let strongRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    1048576        unlimited\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let strongCtx = SettingContext(fs: fsStrong, runner: strongRunner, hardware: studioHardware, profile: .standard)
        let strongApplied = try DevMacEngine.apply(context: strongCtx, dryRun: false, onlyIDs: ["limits.maxfiles"])
        XCTAssertEqual(strongApplied.outcomes.first?.status, .applied)
        XCTAssertFalse(strongRunner.calls.contains(where: { $0.executable == "/usr/bin/sudo" }), "Stronger preexisting launchd limit must be preserved without sudo downgrade")

        // P1-21: Go probes pass GOTOOLCHAIN=local!
        let goRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["go"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/go\n", stderr: "") }
            if exe == "/opt/homebrew/bin/go", args == ["env", "GOENV"] {
                return CommandResult(exitCode: 0, stdout: fs.expandTilde("~/Library/Application Support/go/env") + "\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        _ = RuleHelpers.inspectPersistedGoEnv(goBin: "/opt/homebrew/bin/go", runner: goRunner, fs: fs)
        let goCall = try XCTUnwrap(goRunner.calls.first(where: { $0.executable == "/opt/homebrew/bin/go" }))
        XCTAssertEqual(goCall.environment?["GOTOOLCHAIN"], "local", "Read-only go env probe must set GOTOOLCHAIN=local")

        // Opus P1-3: Bash shell with existing ~/.profile writes into ~/.profile instead of shadowing it with ~/.bash_profile!
        let bashFS = try SandboxFileSystem()
        defer { bashFS.cleanup() }
        bashFS.loginShellPath = "/bin/bash"
        let bashProfilePath = bashFS.expandTilde("~/.profile")
        try bashFS.writeString("export EXISTING_PROFILE=1\n", toPath: bashProfilePath)
        let bashCtx = SettingContext(fs: bashFS, runner: MockCommandRunner(), hardware: studioHardware, profile: .agentic)
        XCTAssertEqual(bashCtx.shellRCFile, bashProfilePath)
        _ = try DevMacEngine.apply(context: bashCtx, dryRun: false, onlyIDs: ["dev.homebrew-agent-env"])
        XCTAssertFalse(bashFS.fileExists(atPath: bashFS.expandTilde("~/.bash_profile")), "Must NOT create shadowing ~/.bash_profile when ~/.profile already exists")
        XCTAssertTrue(try bashFS.readString(atPath: bashProfilePath).contains("devmac:shell"))

        // Opus P2-14 & Astra P2-5: SSH IgnoreUnknown conflict & moving block back to bottom of ~/.ssh/config
        let sshFS = try SandboxFileSystem()
        defer { sshFS.cleanup() }
        let sshConfig = sshFS.expandTilde("~/.ssh/config")
        try sshFS.writeString("""
        IgnoreUnknown AddKeysToAgent
        # >>> devmac:ssh-mux >>>
        Host *
          Include ~/.config/devmac/ssh_mux.conf
        # <<< devmac:ssh-mux <<<

        Host late-added
          HostName 10.0.0.9
        """, toPath: sshConfig, posixPermissions: 0o600)
        let sshCtx = SettingContext(fs: sshFS, runner: MockCommandRunner(), hardware: studioHardware, profile: .agentic, enabledModules: [.netDev])
        XCTAssertEqual(NetSSHMuxRule().audit(context: sshCtx).status, .needsAction, "Block above a user Host entry must trigger needsAction")
        let sshApplied = try DevMacEngine.apply(context: sshCtx, dryRun: false, onlyIDs: ["net.ssh-mux"])
        XCTAssertEqual(sshApplied.outcomes.first?.status, .applied)
        let finalSSH = try sshFS.readString(atPath: sshConfig)
        XCTAssertTrue(ManagedBlock.isAtBottom(section: "ssh-mux", in: finalSSH), "Apply must move ssh-mux block back to bottom")
        let finalDropIn = try sshFS.readString(atPath: sshFS.expandTilde(NetSSHMuxRule.dropInRelPath))
        XCTAssertFalse(finalDropIn.contains("UseKeychain"), "Must omit UseKeychain when earlier user IgnoreUnknown excludes it")

        // Opus P2-11: Partial `du -Hsk` exit code 1 (Permission denied on subfolder) still parses total KiB!
        let partialDuRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/du" {
                XCTAssertEqual(args.first, "-Hsk")
                return CommandResult(exitCode: 1, stdout: "420000\t/Users/dev/.cache\n", stderr: "du: /Users/dev/.cache/locked: Permission denied\n")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        XCTAssertEqual(DiskAuditEngine.measureDirectoryKiB(atPath: "/Users/dev/.cache", runner: partialDuRunner), 420_000)

        // Opus P2-7: Receipt ID is always ASCII POSIX Gregorian format
        let rid = DevMacEngine.makeReceiptID()
        XCTAssertNotNil(rid.range(of: #"^\d{8}-\d{9}-\d{4}-[a-f0-9]{8}$"#, options: .regularExpression))
    }
}
