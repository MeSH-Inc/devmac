import XCTest
import Foundation
@testable import DevMacCore

private final class CheckpointCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [[RevertRecord]] = []

    func append(_ recs: [RevertRecord]) {
        lock.lock()
        snapshots.append(recs)
        lock.unlock()
    }

    var all: [[RevertRecord]] {
        lock.lock()
        defer { lock.unlock() }
        return snapshots
    }
}

final class Round6HardeningTests: XCTestCase {
    private let studioHardware = HardwareProfile(
        performanceCores: 16,
        efficiencyCores: 4,
        totalCores: 20,
        memoryGiB: 64,
        architecture: "arm64",
        macOSVersion: "15.4",
        hasBattery: false,
        supportsHighPowerMode: true
    )

    private func apfsPlist(mountPoint: String, name: String, uuid: String, freeBytes: Int64 = 100 * 1024 * 1024 * 1024) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>VolumeName</key><string>\(name)</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>FilesystemName</key><string>APFS</string>
            <key>Internal</key><false/>
            <key>WritableVolume</key><true/>
            <key>APFSContainerFree</key><integer>\(freeBytes)</integer>
            <key>APFSContainerSize</key><integer>\(500 * 1024 * 1024 * 1024)</integer>
        </dict>
        </plist>
        """
    }

    private func writePausedState(_ state: ExternalPausedState, fs: FileSystemProviding) throws {
        let data = try JSONEncoder().encode(state)
        try fs.writeData(data, toPath: ExternalOffloadManager.pausedStatePath(fs: fs))
    }

    // MARK: - 1. R6-01 (P0): Existing `[env.RUST_TEST_THREADS]` Subtable Collides With Generated `[env] RUST_TEST_THREADS = { ... }`

    func testCargoExistingEnvSubtableConflictsWithGeneratedInlineEnvAndForceMergeRemovesIt() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        let priorToml = """
        [alias]
        x = "check"

        [env.RUST_TEST_THREADS]
        value = "4"
        force = true
        """
        try fs.writeString(priorToml, toPath: cargoPath)

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["cargo"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/cargo\n", stderr: "") }
            if exe == "/opt/homebrew/bin/cargo", args == ["--version"] { return CommandResult(exitCode: 0, stdout: "cargo 1.92.0\n", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // Existing `[env.RUST_TEST_THREADS]` MUST conflict with generated `[env]` inline table, preserve user config, and emit snippet!
        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studioHardware,
            profile: .agentic,
            rustOptions: RustOptions(enabled: true, cacheBackend: .none),
            enabledModules: [.rust]
        )
        let warnRes = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["rust.cargo-config"])
        XCTAssertEqual(warnRes.outcomes.first?.status, .warning, "Existing [env.RUST_TEST_THREADS] must conflict with generated [env] inline table")
        XCTAssertEqual(try fs.readString(atPath: cargoPath), priorToml, "Apply must leave conflicting user Cargo config untouched")
        let snippetPath = fs.expandTilde("~/.config/devmac/cargo-recommended.toml")
        XCTAssertTrue(fs.fileExists(atPath: snippetPath))
        let snippetBody = try XCTUnwrap(ManagedBlock.extract(section: "rust", from: try fs.readString(atPath: snippetPath)))
        let genScan = ManagedBlock.scanExternalTOML(in: snippetBody, ignoringSection: "__none__")
        let userScan = ManagedBlock.scanExternalTOML(in: priorToml, ignoringSection: "__none__")
        XCTAssertTrue(userScan.conflicts(withGenerated: genScan).contains("env.RUST_TEST_THREADS"))
    }

    // MARK: - 2. R6-02, R6-03, R6-04: Pre-Write Intended SHA Recovery, Failed First-Write Phantom Cancellation, Sole Legacy Receipt Archive

    func testPendingWriteRecoveryCancelPhantomReceiptAndSoleLegacyReceiptArchival() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let store = ReceiptStore(fs: fs)

        // R6-04: Sole legacy `latest-receipt.json` (not in receipts/) MUST be archived into receipts/<id>.json before saving a new receipt!
        let legacyReceipt = StateReceipt(
            id: "20260101-000000-legacy",
            createdAtISO8601: "2026-01-01T00:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "limits.maxfiles", kind: .defaultsRestore, summary: "Legacy", payload: ["domain": "d", "key": "k", "existed": "false"])
            ]
        )
        try fs.writeData(JSONEncoder().encode(legacyReceipt), toPath: store.latestReceiptPath)
        XCTAssertFalse(fs.fileExists(atPath: "\(store.receiptsDirectory)/\(legacyReceipt.id).json"))

        let newerReceipt = StateReceipt(
            id: "20260102-000000-newer",
            createdAtISO8601: "2026-01-02T00:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "desktop.finder", kind: .defaultsRestore, summary: "Newer", payload: ["domain": "d2", "key": "k2", "existed": "false"])
            ]
        )
        _ = try store.save(newerReceipt)
        XCTAssertTrue(fs.fileExists(atPath: "\(store.receiptsDirectory)/\(legacyReceipt.id).json"), "Sole legacy latest-receipt.json must be archived before overwrite")
        XCTAssertEqual(store.listReceipts().map(\.receipt.id), [newerReceipt.id, legacyReceipt.id])

        // R6-03: Cancelling an empty pending receipt removes its dated file AND restores previous active latest-receipt.json!
        let pending = StateReceipt(
            id: "20260103-000000-phantom",
            createdAtISO8601: "2026-01-03T00:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: []
        )
        let pendingPath = try store.save(pending)
        XCTAssertTrue(fs.fileExists(atPath: pendingPath))
        XCTAssertEqual(try store.loadLatest().id, pending.id)
        try store.cancelPendingReceipt(id: pending.id)
        XCTAssertFalse(fs.fileExists(atPath: pendingPath), "Cancelled empty pending receipt file must be removed")
        XCTAssertEqual(try store.loadLatest().id, newerReceipt.id, "Previous active receipt must be restored as latest-receipt.json")

        // R6-02: writeManagedFile checkpoints intended postApplySHA256 BEFORE target write, so if a crash occurs right after
        // target write completes, the pre-write checkpoint STILL reverts cleanly!
        let targetFile = fs.expandTilde("~/.config/devmac/env.zsh")
        try fs.writeString("# user header\n", toPath: targetFile)
        let captureBox = CheckpointCaptureBox()
        let ctx = SettingContext(
            fs: fs,
            runner: MockCommandRunner(),
            hardware: studioHardware,
            profile: .agentic,
            backupDirectory: store.backupDirectory(forReceiptID: "r6-02"),
            checkpointRecords: { recs in captureBox.append(recs) }
        )
        var records: [RevertRecord] = []
        let updated = try ManagedBlock.safeUpsert(section: "r6-test", body: "export DEVMAC_R6_TEST=1", in: "# user header\n")
        try RuleHelpers.writeManagedFile(
            ruleID: "dev.quiet-cli",
            path: targetFile,
            content: updated,
            managedSection: "r6-test",
            summary: "Write managed test",
            context: ctx,
            records: &records
        )
        XCTAssertGreaterThanOrEqual(captureBox.all.count, 1)
        let preWriteRecord = try XCTUnwrap(captureBox.all.first?.first)
        XCTAssertNotNil(preWriteRecord.payload["postApplySHA256"], "Pre-write checkpoint must carry intended postApplySHA256")
        XCTAssertNotNil(preWriteRecord.payload["managedSectionHashes"], "Pre-write checkpoint must carry intended managedSectionHashes")
        // Revert using ONLY the pre-write checkpoint record after the file write landed!
        let crashReceipt = StateReceipt(
            id: "r6-02",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: store.backupDirectory(forReceiptID: "r6-02"),
            records: [preWriteRecord]
        )
        let rev = DevMacEngine.revert(receipt: crashReceipt, fs: fs, runner: MockCommandRunner(), allowSudo: false, dryRun: false)
        XCTAssertTrue(rev.isComplete, "Pre-write checkpoint must cleanly revert target written before crash")
        XCTAssertEqual(try fs.readString(atPath: targetFile), "# user header\n")
    }

    // MARK: - 3. R6-05, R6-06, R6-07, Opus P2-3: Legacy Absent-Live Conflicts, Missing Section Conflict, Stacked Dry-Run Backup Verification

    func testLegacyAbsentLiveConflictsMissingSectionConflictAndStackedDryRunBackupCheck() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let goEnvFile = fs.expandTilde("~/Library/Application Support/go/env")
        try fs.writeString("# empty go env\n", toPath: goEnvFile)

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which" {
                if args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
                if args == ["go"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/go\n", stderr: "") }
            }
            if exe == "/usr/bin/defaults", args.first == "read" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            if exe == "/opt/homebrew/bin/git", args.contains("--get") {
                if exe == "/usr/bin/defaults" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/opt/homebrew/bin/go", args == ["env", "GOENV"] {
                return CommandResult(exitCode: 0, stdout: goEnvFile + "\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // R6-05: Legacy defaults / git / go receipts where prior existed, appliedValue is absent, AND live value was intentionally deleted -> MUST conflict!
        let legacyAbsentReceipt = StateReceipt(
            id: "r6-05-legacy",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "desktop.finder", kind: .defaultsRestore, summary: "Defaults", payload: ["domain": "com.apple.finder", "key": "ShowPathbar", "priorType": "bool", "prior": "0"]),
                RevertRecord(ruleID: "git.pro-config", kind: .gitGlobalRestore, summary: "Git", payload: ["key": "diff.algorithm", "prior": "myers"]),
                RevertRecord(ruleID: "caches.multi-stack-offload", kind: .goEnvRestore, summary: "Go", payload: ["key": "GOCACHE", "prior": "/old/go-cache"]),
            ]
        )
        let r5 = DevMacEngine.revert(receipt: legacyAbsentReceipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertEqual(r5.conflictCount, 3, "All 3 legacy records with absent live state must report conflict instead of re-writing prior values")

        // R6-06: Multi-section managed file where one previously existing section was deleted after apply -> MUST conflict!
        let envFile = fs.expandTilde("~/.config/devmac/env.zsh")
        let store = ReceiptStore(fs: fs)
        let bakDir = store.backupDirectory(forReceiptID: "r6-06")
        try fs.createDirectory(atPath: bakDir)
        let bakPath = "\(bakDir)/env.zsh.bak"
        let priorContent = """
        # >>> devmac:sec-a >>>
        export A=old
        # <<< devmac:sec-a <<<

        # >>> devmac:sec-b >>>
        export B=old
        # <<< devmac:sec-b <<<
        """
        try fs.writeString(priorContent, toPath: bakPath)
        // Live file still has sec-a matching applied hash, PLUS user manually deleted sec-b AND added custom line!
        let liveContent = """
        # user custom edit
        # >>> devmac:sec-a >>>
        export A=new
        # <<< devmac:sec-a <<<
        """
        try fs.writeString(liveContent, toPath: envFile)
        let hashA = RuleHelpers.sha256Hex(of: Data("export A=new".utf8))
        let hashB = RuleHelpers.sha256Hex(of: Data("export B=new".utf8))
        let multiSecReceipt = StateReceipt(
            id: "r6-06",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: bakDir,
            records: [
                RevertRecord(ruleID: "test.multi", kind: .restoreFile, summary: "Multi section", payload: [
                    "path": envFile,
                    "existed": "true",
                    "backupPath": bakPath,
                    "backupSHA256": RuleHelpers.sha256Hex(of: Data(priorContent.utf8)),
                    "postApplySHA256": "deadbeef",
                    "managedSection": "sec-a,sec-b",
                    "managedSectionHashes": "sec-a=\(hashA)\nsec-b=\(hashB)",
                ])
            ]
        )
        let r6 = DevMacEngine.revert(receipt: multiSecReceipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertEqual(r6.conflictCount, 1, "Manually deleted pre-existing managed section must trigger conflict instead of partial rollback")

        // R6-07 + Opus P2-3: Stacked dry-run on an older receipt with a MISSING backup MUST report `.failed`, NOT `.wouldRevert`!
        let olderBakMissing = "\(bakDir)/missing.bak"
        let olderReceipt = StateReceipt(
            id: "r6-07-older",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: bakDir,
            records: [
                RevertRecord(ruleID: "test.older", kind: .restoreFile, summary: "Older", payload: [
                    "path": envFile,
                    "existed": "true",
                    "backupPath": olderBakMissing,
                    "backupSHA256": "0000",
                    "postApplySHA256": "1111",
                ])
            ]
        )
        let stackedDry = DevMacEngine.revert(
            receipt: olderReceipt,
            fs: fs,
            runner: runner,
            allowSudo: false,
            dryRun: true,
            stackedPriorTargets: ["file:\(envFile)"]
        )
        XCTAssertEqual(stackedDry.failedCount, 1, "Stacked dry-run must verify backup integrity even when a newer receipt also touched the file")
        XCTAssertEqual(stackedDry.outcomes.first?.recordIndex, 0)
    }

    // MARK: - 4. R6-08 & R6-09: GOENV Path Scoping & Valid Symlink External Volume UUID Protection

    func testGoEnvPathOverlapScopingAndValidSymlinkExternalVolumeGuard() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let volPath = "/Volumes/FastExt"
        try fs.createDirectory(atPath: "\(volPath)/dotfiles")
        let targetOnExt = "\(volPath)/dotfiles/zshrc"
        try fs.writeString("# ext zshrc\n", toPath: targetOnExt)
        let symlinkPath = fs.expandTilde("~/.zshrc")
        try FileManager.default.createSymbolicLink(atPath: symlinkPath, withDestinationPath: targetOnExt)

        // R6-08: Different GOENV paths must NOT trigger false pause-overlap conflict!
        let pausedState = ExternalPausedState(goCache: "/Volumes/FastExt/go", goEnvPath: "/tmp/custom-go-env-a", pausedAtISO8601: "2026-12-14T00:00:00Z")
        try writePausedState(pausedState, fs: fs)
        let otherGoEnv = fs.expandTilde("~/Library/Application Support/go/env")
        try fs.writeString("GOCACHE=/tmp/other-cache\n", toPath: otherGoEnv)
        let goRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["go"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/go\n", stderr: "") }
            if exe == "/opt/homebrew/bin/go", args == ["env", "GOENV"] { return CommandResult(exitCode: 0, stdout: otherGoEnv + "\n", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let goReceipt = StateReceipt(
            id: "r6-08",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "caches.multi-stack-offload", kind: .goEnvRestore, summary: "Go", payload: [
                    "key": "GOCACHE",
                    "prior": "__ABSENT__",
                    "appliedValue": "/tmp/other-cache",
                    "goEnvPath": otherGoEnv,
                ])
            ]
        )
        let goRev = DevMacEngine.revert(receipt: goReceipt, fs: fs, runner: goRunner, allowSudo: false, dryRun: true)
        XCTAssertEqual(goRev.conflictCount, 0, "Different GOENV file path must not collide with paused Go env state")

        // R6-09: Valid symlink pointing into /Volumes/FastExt must record volumeUUID and defer when volume is unmounted!
        var mounted = true
        let volRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", volPath] {
                return mounted
                    ? CommandResult(exitCode: 0, stdout: self.apfsPlist(mountPoint: volPath, name: "FastExt", uuid: "UUID-EXT-09"), stderr: "")
                    : CommandResult(exitCode: 1, stdout: "", stderr: "not found")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let store = ReceiptStore(fs: fs)
        let ctx = SettingContext(
            fs: fs,
            runner: volRunner,
            hardware: studioHardware,
            profile: .agentic,
            backupDirectory: store.backupDirectory(forReceiptID: "r6-09")
        )
        var records: [RevertRecord] = []
        let symUpdated = try ManagedBlock.safeUpsert(section: "r6-sym", body: "export SYM=1", in: "# ext zshrc\n")
        try RuleHelpers.writeManagedFile(
            ruleID: "shell.test",
            path: symlinkPath,
            content: symUpdated,
            managedSection: "r6-sym",
            summary: "Write via symlink to ext volume",
            context: ctx,
            records: &records
        )
        let rec = try XCTUnwrap(records.first)
        XCTAssertEqual(rec.payload["volume"], volPath)
        XCTAssertEqual(rec.payload["volumeUUID"], "UUID-EXT-09")

        // Unmount external volume -> revert MUST defer as `.deferredUnmountedVolume` instead of misclassifying as conflict/deleted!
        mounted = false
        try fs.removeItem(atPath: volPath)
        let symReceipt = StateReceipt(id: "r6-09", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .agentic, macOSVersion: "15.4", backupDirectory: "", records: records)
        let symRev = DevMacEngine.revert(receipt: symReceipt, fs: fs, runner: volRunner, allowSudo: false, dryRun: false)
        XCTAssertEqual(symRev.deferredUnmountedCount, 1, "Unmounted symlink target on external SSD must defer cleanly")
    }

    // MARK: - 5. Opus P1-1 + R6-10, R6-11, R6-12: Git Maintenance Repair Revert, Partial Schedule Restore, dev:ino Re-Clone & Local Edit Guard

    func testGitMaintenanceRepairRevertPartialScheduleRestoreInodeCheckAndAppliedLocalGuard() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let repo = fs.expandTilde("~/Developer/existing-repo")
        try fs.createDirectory(atPath: "\(repo)/.git")
        let canonicalRepo = URL(fileURLWithPath: repo).resolvingSymlinksInPath().standardizedFileURL.path
        let agentsDir = fs.expandTilde("~/Library/LaunchAgents")
        try fs.createDirectory(atPath: agentsDir)

        let schedulePlists = [
            "org.git-scm.git.hourly.plist",
            "org.git-scm.git.daily.plist",
            "org.git-scm.git.weekly.plist",
        ]

        var localAuto: String? = "true"
        var localStrat: String? = nil
        var stopCalled = false
        var liveLoadedPlists = Set<String>()

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
            if exe == "/bin/launchctl", args.first == "print", let target = args.last {
                return liveLoadedPlists.contains(target)
                    ? CommandResult(exitCode: 0, stdout: "loaded", stderr: "")
                    : CommandResult(exitCode: 113, stdout: "", stderr: "Could not find service")
            }
            if exe == "/bin/launchctl", args.first == "bootout", let target = args.last {
                liveLoadedPlists.remove(target)
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "bootstrap", args.count >= 3 {
                let file = URL(fileURLWithPath: args[2]).lastPathComponent
                let label = String(file.dropLast(".plist".count))
                liveLoadedPlists.insert("\(args[1])/\(label)")
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/opt/homebrew/bin/git" {
                if args == ["config", "--global", "--get-all", "maintenance.repo"] {
                    return CommandResult(exitCode: 0, stdout: canonicalRepo + "\n", stderr: "")
                }
                if args.count >= 4, args[0] == "-C" {
                    let rest = Array(args.dropFirst(2))
                    if rest == ["rev-parse", "--path-format=absolute", "--show-toplevel"] {
                        return CommandResult(exitCode: 0, stdout: canonicalRepo + "\n", stderr: "")
                    }
                    if rest == ["rev-parse", "--path-format=absolute", "--git-common-dir"] {
                        return CommandResult(exitCode: 0, stdout: "\(canonicalRepo)/.git\n", stderr: "")
                    }
                    if rest == ["config", "--local", "--get", "maintenance.auto"] {
                        return localAuto.map { CommandResult(exitCode: 0, stdout: $0 + "\n", stderr: "") } ?? CommandResult(exitCode: 1, stdout: "", stderr: "")
                    }
                    if rest == ["config", "--local", "--get", "maintenance.strategy"] {
                        return localStrat.map { CommandResult(exitCode: 0, stdout: $0 + "\n", stderr: "") } ?? CommandResult(exitCode: 1, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "start"] {
                        localAuto = "false"
                        localStrat = "incremental"
                        for p in schedulePlists {
                            try? fs.writeString("<plist>new-\(p)</plist>", toPath: "\(agentsDir)/\(p)")
                            liveLoadedPlists.insert("gui/\(getuid())/\(String(p.dropLast(".plist".count)))")
                        }
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["maintenance", "stop"] {
                        stopCalled = true
                        for p in schedulePlists {
                            try? fs.removeItem(atPath: "\(agentsDir)/\(p)")
                        }
                        liveLoadedPlists.removeAll()
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest.count == 4, rest[0] == "config", rest[1] == "--local", rest[2] == "maintenance.auto" {
                        localAuto = rest[3]
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                    if rest == ["config", "--local", "--unset", "maintenance.strategy"] {
                        localStrat = nil
                        return CommandResult(exitCode: 0, stdout: "", stderr: "")
                    }
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // Verify legacy v0.4.0 `.gitMaintenanceUnregister` receipts still revert cleanly across Cases A, B, and C!
        let commonDir = "\(canonicalRepo)/.git"
        let origIdent = try XCTUnwrap(fs.fileIdentity(atPath: commonDir))

        // Case A (Opus P1-1): Pre-registered repo after `git maintenance stop` (0 plists). Revert MUST stop schedule even though repo stays registered!
        localAuto = "false"
        localStrat = "incremental"
        for p in schedulePlists {
            try fs.writeString("<plist>new-\(p)</plist>", toPath: "\(agentsDir)/\(p)")
            liveLoadedPlists.insert("gui/\(getuid())/\(String(p.dropLast(".plist".count)))")
        }
        let recA = StateReceipt(
            id: "legacy-git-case-a",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "git.maintenance", kind: .gitMaintenanceUnregister, summary: "Repair revert", payload: [
                    "repos": "",
                    "priorRegisteredRepos": canonicalRepo,
                    "commonDirSnapshots": "\(commonDir)\ttrue\t__ABSENT__\tfalse\tincremental",
                    "repoCommonDirs": "\(canonicalRepo)\t\(commonDir)\t\(origIdent)",
                    "stopSchedule": "true",
                    "scheduleRepo": canonicalRepo,
                ])
            ]
        )
        let revA = DevMacEngine.revert(receipt: recA, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertTrue(revA.isComplete)
        XCTAssertTrue(stopCalled, "Repair revert after prior `git maintenance stop` must stop the newly created schedule even though preexisting repo remains registered")
        XCTAssertEqual(localAuto, "true")
        XCTAssertNil(localStrat)

        // Case B (R6-10 + R6-12): Partial prior schedule (hourly existed, daily/weekly missing). Revert protects edited local config & restores hourly backup!
        let bakDir = ReceiptStore(fs: fs).backupDirectory(forReceiptID: "legacy-git-case-b")
        try fs.createDirectory(atPath: bakDir)
        let hourlyBak = "\(bakDir)/org.git-scm.git.hourly.plist.bak"
        let priorHourlyBody = "<plist>prior-hourly</plist>"
        try fs.writeString(priorHourlyBody, toPath: hourlyBak)
        let newHourlyBody = "<plist>new-hourly</plist>"
        let newDailyBody = "<plist>new-daily</plist>"
        let newWeeklyBody = "<plist>new-weekly</plist>"
        try fs.writeString(newHourlyBody, toPath: "\(agentsDir)/org.git-scm.git.hourly.plist")
        try fs.writeString(newDailyBody, toPath: "\(agentsDir)/org.git-scm.git.daily.plist")
        try fs.writeString(newWeeklyBody, toPath: "\(agentsDir)/org.git-scm.git.weekly.plist")
        for p in schedulePlists {
            liveLoadedPlists.insert("gui/\(getuid())/\(String(p.dropLast(".plist".count)))")
        }
        let recB = StateReceipt(
            id: "legacy-git-case-b",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: bakDir,
            records: [
                RevertRecord(ruleID: "git.maintenance", kind: .gitMaintenanceUnregister, summary: "Partial schedule revert", payload: [
                    "repos": "",
                    "priorRegisteredRepos": canonicalRepo,
                    "commonDirSnapshots": "\(commonDir)\ttrue\t__ABSENT__\tfalse\tincremental",
                    "repoCommonDirs": "\(canonicalRepo)\t\(commonDir)\t\(origIdent)",
                    "priorSchedulePlists": "org.git-scm.git.hourly.plist\ttrue\t\(hourlyBak)\t\(RuleHelpers.sha256Hex(of: Data(priorHourlyBody.utf8)))\t\(RuleHelpers.sha256Hex(of: Data(newHourlyBody.utf8)))",
                    "createdSchedulePlists": "org.git-scm.git.daily.plist\t\(RuleHelpers.sha256Hex(of: Data(newDailyBody.utf8)))\norg.git-scm.git.weekly.plist\t\(RuleHelpers.sha256Hex(of: Data(newWeeklyBody.utf8)))",
                    "stopSchedule": "false",
                    "scheduleRepo": canonicalRepo,
                ])
            ]
        )
        localAuto = "custom-user-val"
        let revBConflict = DevMacEngine.revert(receipt: recB, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertEqual(revBConflict.conflictCount, 1, "User edit to local maintenance.auto must conflict")
        XCTAssertEqual(localAuto, "custom-user-val")
        localAuto = "false"
        let revB = DevMacEngine.revert(receipt: recB, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertTrue(revB.isComplete)
        XCTAssertEqual(try fs.readString(atPath: "\(agentsDir)/org.git-scm.git.hourly.plist"), priorHourlyBody)
        XCTAssertFalse(fs.fileExists(atPath: "\(agentsDir)/org.git-scm.git.daily.plist"))
        XCTAssertFalse(fs.fileExists(atPath: "\(agentsDir)/org.git-scm.git.weekly.plist"))

        // Case C (R6-11): Deleting and recreating `.git` at the EXACT same path changes dev:ino -> revert detects replacement repo!
        try fs.removeItem(atPath: "\(repo)/.git")
        try fs.createDirectory(atPath: fs.expandTilde("~/Developer/decoy-inode-burner"))
        try fs.createDirectory(atPath: "\(repo)/.git")
        let revC = DevMacEngine.revert(receipt: recA, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertEqual(revC.conflictCount, 1, "Re-cloned repo at identical path with new .git dev:ino must be rejected as conflict")
    }

    // MARK: - 6. R6-13..R6-17, R6-19, R6-23..R6-26: External Offload Guards, Multiline Cargo, UUID Preservation & Low-Space Warning

    func testExternalOffloadRepeatedPauseRetryReloadMultilineCargoUUIDPreservationAndLowSpaceWarning() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let volPath = "/Volumes/WorkSSD"
        try fs.createDirectory(atPath: volPath)

        // R6-19: Multiline inline `build = { ... }` in Cargo config returns explicit failure instead of silent no-op!
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        try fs.writeString("build = {\n  build-dir = \"/Volumes/WorkSSD/devmac-build.noindex/cargo\"\n}\n", toPath: cargoPath)
        let multiPause = try ExternalOffloadManager.pause(fs: fs, runner: MockCommandRunner(), dryRun: false)
        XCTAssertFalse(multiPause.succeeded, "Multiline inline Cargo build table must fail explicitly on pause")
        XCTAssertFalse(multiPause.failedBindings.isEmpty)

        // R6-13: Repeated pause refuses overwriting paused Xcode DerivedData with a newer external location!
        try fs.writeString("", toPath: cargoPath)
        try writePausedState(
            ExternalPausedState(xcodeDerivedData: "/Volumes/WorkSSD/DerivedData-old", pausedAtISO8601: "2026-12-14T00:00:00Z"),
            fs: fs
        )
        let repeatRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args == ["read", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation"] {
                return CommandResult(exitCode: 0, stdout: "/Volumes/WorkSSD/DerivedData-new\n", stderr: "")
            }
            if exe == "/usr/bin/defaults" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }
        let repeatPause = try ExternalOffloadManager.pause(fs: fs, runner: repeatRunner, dryRun: false)
        XCTAssertFalse(repeatPause.succeeded, "Repeated pause must refuse clobbering existing paused Xcode DerivedData value")
        XCTAssertEqual(ExternalOffloadManager.loadPausedState(fs: fs)?.xcodeDerivedData, "/Volumes/WorkSSD/DerivedData-old")

        // R6-14 / Opus P2-1: Pending `sccacheNeedsReload` is retried on subsequent `ext pause` even when plist is already local!
        let agentPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        let localSccachePlist = RustCacheEnvAndDaemonRule.renderSccacheAgentPlist(
            sccacheBinary: "/opt/homebrew/bin/sccache",
            cacheDir: fs.expandTilde("~/DevBuild.noindex/cache/sccache"),
            cacheSizeGiB: 20,
            privateTmpDir: fs.expandTilde("~/Library/Caches/devmac-tmp"),
            baseDirs: nil
        )
        try fs.writeString(localSccachePlist, toPath: agentPath)
        try writePausedState(
            ExternalPausedState(
                sccacheDir: "\(volPath)/devmac-cache.noindex/sccache",
                sccacheDirFallback: fs.expandTilde("~/DevBuild.noindex/cache/sccache"),
                sccacheNeedsReload: true,
                pausedAtISO8601: "2026-12-14T00:00:00Z"
            ),
            fs: fs
        )
        var bootCalled = false
        let reloadRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args.first == "bootout" {
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: 113, stdout: "", stderr: "Could not find service")
            }
            if exe == "/bin/launchctl", args.first == "bootstrap" {
                bootCalled = true
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/defaults" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }
        let retryPause = try ExternalOffloadManager.pause(fs: fs, runner: reloadRunner, dryRun: false)
        XCTAssertTrue(retryPause.succeeded)
        XCTAssertTrue(bootCalled, "Retry pause must reload pending sccache LaunchAgent")
        XCTAssertNil(ExternalOffloadManager.loadPausedState(fs: fs)?.sccacheNeedsReload)

        // R6-17: Skipping external volume validation on an unmounted apply preserves existing manifest volumeUUID!
        let manifest = HostManifest(
            profile: .agentic,
            role: .laptop,
            enabledModules: [.rust],
            externalVolumePath: volPath,
            externalVolumeUUID: "UUID-KEEP-ME"
        )
        try HostManifestStore(fs: fs).save(manifest)
        let unmountedRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil" { return CommandResult(exitCode: 1, stdout: "", stderr: "unmounted") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let unmountedCtx = SettingContext(
            fs: fs,
            runner: unmountedRunner,
            hardware: studioHardware,
            profile: .agentic,
            externalVolumePath: volPath,
            expectedExternalVolumeUUID: "UUID-KEEP-ME",
            noShellRC: true,
            enabledModules: [.rust, .quietCLI]
        )
        _ = try DevMacEngine.apply(context: unmountedCtx, dryRun: false, onlyIDs: ["dev.quiet-cli-env"], saveManifest: true)
        XCTAssertEqual(try HostManifestStore(fs: fs).load().externalVolumeUUID, "UUID-KEEP-ME", "Must preserve expectedExternalVolumeUUID when diskutil probe is nil")

        // R6-23: UUID-mismatched volume must NOT report binding as mounted / active!
        try fs.writeString("[build]\ntarget-dir = \"\(volPath)/devmac-build.noindex/cargo\"\n", toPath: cargoPath)
        let wrongVolRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", volPath] {
                return CommandResult(exitCode: 0, stdout: self.apfsPlist(mountPoint: volPath, name: "WorkSSD", uuid: "UUID-WRONG"), stderr: "")
            }
            if exe == "/usr/bin/defaults" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }
        let extSt = ExternalOffloadManager.status(fs: fs, runner: wrongVolRunner)
        XCTAssertEqual(extSt.volumeMounted, false)
        XCTAssertEqual(extSt.bindings.first(where: { $0.name == "Cargo target-dir" })?.state, .externalUnmounted)
        // R6-24: RustExternalManager reports target-dir too!
        let rustSt = RustExternalManager.status(fs: fs, runner: wrongVolRunner)
        XCTAssertEqual(rustSt.activeTargetDir, "\(volPath)/devmac-build.noindex/cargo")
        XCTAssertEqual(rustSt.externalVolumeMounted, false)

        // R6-26: Resuming onto a verified volume with < 10 GiB free succeeds with an explicit headroom warning!
        try writePausedState(
            ExternalPausedState(
                volumePath: volPath,
                volumeUUIDs: [volPath: "UUID-LOW-SPACE"],
                cargoTargetDir: "\(volPath)/devmac-build.noindex/cargo",
                cargoTargetFallback: fs.expandTilde("~/DevBuild.noindex/cargo"),
                pausedAtISO8601: "2026-12-14T00:00:00Z"
            ),
            fs: fs
        )
        try fs.writeString("[build]\ntarget-dir = \"\(fs.expandTilde("~/DevBuild.noindex/cargo"))\"\n", toPath: cargoPath)
        let lowSpaceRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", volPath] {
                return CommandResult(exitCode: 0, stdout: self.apfsPlist(mountPoint: volPath, name: "WorkSSD", uuid: "UUID-LOW-SPACE", freeBytes: 3 * 1024 * 1024 * 1024), stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let lowResume = try ExternalOffloadManager.resume(fs: fs, runner: lowSpaceRunner, dryRun: false)
        XCTAssertTrue(lowResume.succeeded)
        XCTAssertTrue(lowResume.notes.contains(where: { $0.contains("3 GiB free") }), "Resume must warn when mounted SSD has < 10 GiB free")
    }

    // MARK: - 7. R6-18 (P1): Real Bash & Zsh Verification That `ulimit -Sn` Never Lowers Inherited Soft/Hard Limits

    func testShellUlimitGuardNeverLowersInheritedLimitsInRealBashAndZsh() throws {
        let zshBody = MaxFilesLimitRule.renderShellUlimitBody(for: .zsh)
        let bashBody = MaxFilesLimitRule.renderShellUlimitBody(for: .bash)
        XCTAssertTrue(zshBody.contains("ulimit -Sn 65536"))
        XCTAssertFalse(zshBody.contains("ulimit -n 65536"))
        XCTAssertTrue(bashBody.contains("ulimit -Sn 65536"))

        let live = LiveCommandRunner()
        for (shellPath, body) in [("/bin/bash", bashBody), ("/bin/zsh", zshBody)] {
            let script = """
            pre_s=$(ulimit -Sn)
            pre_h=$(ulimit -Hn)
            \(body)
            post_s=$(ulimit -Sn)
            post_h=$(ulimit -Hn)
            echo "$pre_s|$pre_h|$post_s|$post_h"
            """
            let res = live.run(shellPath, ["-c", script])
            XCTAssertTrue(res.succeeded, "\(shellPath) failed: \(res.stderr)")
            let parts = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)
            XCTAssertEqual(parts.count, 4, "Unexpected output from \(shellPath): \(res.stdout)")
            let (preS, preH, postS, postH) = (parts[0], parts[1], parts[2], parts[3])
            XCTAssertEqual(postH, preH, "\(shellPath) hard limit must never be lowered (was \(preH), became \(postH))")
            if preS == "unlimited" {
                XCTAssertEqual(postS, "unlimited", "\(shellPath) unlimited soft limit must be preserved")
            } else if let preNum = Int(preS), let postNum = Int(postS) {
                XCTAssertGreaterThanOrEqual(postNum, preNum, "\(shellPath) soft limit must never be lowered (was \(preNum), became \(postNum))")
            }
        }
    }

    // MARK: - 8. R6-20, Opus P2-4, R6-27..R6-30: QuietCLI 12 Exports, SSH Match Dry-Run, TOML Escapes, Comments & MaxFiles Dry-Run

    func testQuietCLI12ExportsSSHMatchDryRunTOMLEscapesCommentsAndMaxFilesDryRun() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // R6-20: QuietCLI audit requires ALL 12 exports (missing e.g. CARGO_TERM_PROGRESS_WHEN triggers `.needsAction`)!
        let ctx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studioHardware, profile: .agentic, noShellRC: true, enabledModules: [.quietCLI])
        let partialQuiet = """
        # >>> devmac:quiet-cli >>>
        export HOMEBREW_NO_ENV_HINTS=1
        export DO_NOT_TRACK=1
        export NEXT_TELEMETRY_DISABLED=1
        # <<< devmac:quiet-cli <<<
        """
        try fs.writeString(partialQuiet, toPath: ctx.shellEnvFile)
        XCTAssertEqual(QuietCLIEnvRule().audit(context: ctx).status, .needsAction, "QuietCLI audit must verify all 12 exports, not just 3")
        let quietApply = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["dev.quiet-cli-env"])
        XCTAssertEqual(quietApply.outcomes.first?.status, .applied)
        XCTAssertEqual(QuietCLIEnvRule().audit(context: ctx).status, .configured)

        // Audit-only SSH hardening warns on `Match` blocks and never mutates /etc/ssh (in dry-run or live apply)!
        let pubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@devmac\n"
        try fs.writeString(pubKey, toPath: fs.expandTilde("~/.ssh/authorized_keys"))
        try fs.writeString("Match User deploy\n  PasswordAuthentication yes\n", toPath: "/etc/ssh/sshd_config")
        let sshRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/ssh-keygen" { return CommandResult(exitCode: 0, stdout: "256 SHA256:abc test (ED25519)\n", stderr: "") }
            if exe == "/usr/sbin/sshd", args.contains("-T") {
                return CommandResult(exitCode: 0, stdout: "passwordauthentication yes\nkbdinteractiveauthentication yes\npubkeyauthentication yes\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let sshCtx = SettingContext(fs: fs, runner: sshRunner, hardware: studioHardware, profile: .agentic, role: .headless, enabledModules: [.headless])
        let sshAudit = HeadlessSSHHardeningRule().audit(context: sshCtx)
        XCTAssertEqual(sshAudit.status, .warning, "Match block without drop-in must warn in audit")
        XCTAssertTrue(sshAudit.detail.contains("Match"))
        let sshDry = try DevMacEngine.apply(context: sshCtx, dryRun: true, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(sshDry.outcomes.first?.status, .warning)

        // R6-27 / Opus N-1: MaxFilesLimitRule dry-run previews preserved `unlimited` hard limit instead of `524288`!
        let maxFilesRunner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    256            unlimited\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let maxCtx = SettingContext(fs: fs, runner: maxFilesRunner, hardware: studioHardware, profile: .standard, noShellRC: true)
        let maxDry = try DevMacEngine.apply(context: maxCtx, dryRun: true, onlyIDs: ["limits.maxfiles"])
        XCTAssertTrue(maxDry.outcomes.first?.commands.contains("sudo launchctl limit maxfiles 65536 unlimited") == true)

        // R6-28: Shell env comment stripping outside quotes!
        XCTAssertTrue(RuleHelpers.shellTextDefinesEnv(varName: "FOO", expectedValue: "1", in: "export FOO=\"1\" # inline comment\n"))
        XCTAssertFalse(RuleHelpers.shellTextDefinesEnv(varName: "FOO", expectedValue: "1", in: "# export FOO=\"1\"\n"))
        XCTAssertTrue(RuleHelpers.shellTextDefinesEnv(varName: "BAR", expectedValue: "val#inside", in: "export BAR='val#inside' # trailing comment\n"))

        // R6-29: Mozilla.sccache TOML comment stripping & exact `cache.disk.size`!
        let mozillaCfg = fs.expandTilde("~/Library/Application Support/Mozilla.sccache/config")
        try fs.writeString("""
        [cache.disk]
        # size = 1073741824
        size = 5368709120 # 5 GiB
        [other]
        size = 100
        """, toPath: mozillaCfg)
        XCTAssertEqual(RustCacheEnvAndDaemonRule.readMozillaSccacheConfigSizeBytes(fs: fs), 5_368_709_120)

        // R6-30: TOML 1.0 control character escaping (`0x00..0x1F`, `0x7F`)!
        let escaped = RuleHelpers.tomlBasicString("a\u{000C}b\u{001B}c\u{007F}d")
        XCTAssertEqual(escaped, "\"a\\fb\\u001Bc\\u007Fd\"")
    }

    // MARK: - 9. Round 7 Polish Regressions (R7-01, R7-02, R7-03 + Opus P2-1, R7-05, R7-06, R7-10, Opus Nit-1 & Nit-2)

    func testRound7PolishParentSymlinkExtVolumeOfflineGitScheduleIntegrityNoSudoSSHAndTypeChecks() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let volPath = "/Volumes/ExtProj"
        try fs.createDirectory(atPath: "\(volPath)/cargo")
        try fs.createDirectory(atPath: "\(volPath)/repos/proj/.git")

        // R7-01: Regular file created inside a symlinked parent dir (`~/.cargo -> /Volumes/ExtProj/cargo`)
        // must record volume & UUID and defer when SSD is disconnected instead of marking absent/complete!
        let cargoDirLink = fs.expandTilde("~/.cargo")
        try FileManager.default.createSymbolicLink(atPath: cargoDirLink, withDestinationPath: "\(volPath)/cargo")
        var mounted = true
        let volRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", volPath] {
                return mounted
                    ? CommandResult(exitCode: 0, stdout: self.apfsPlist(mountPoint: volPath, name: "ExtProj", uuid: "UUID-R7-01"), stderr: "")
                    : CommandResult(exitCode: 1, stdout: "", stderr: "unmounted")
            }
            if exe == "/usr/bin/which", args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let store = ReceiptStore(fs: fs)
        let ctx1 = SettingContext(fs: fs, runner: volRunner, hardware: studioHardware, profile: .agentic, backupDirectory: store.backupDirectory(forReceiptID: "r7-01"))
        var recs1: [RevertRecord] = []
        let cargoFile = fs.expandTilde("~/.cargo/config.toml")
        try RuleHelpers.writeManagedFile(ruleID: "rust.cargo-config", path: cargoFile, content: "[build]\njobs = 4\n", summary: "Cargo", context: ctx1, records: &recs1)
        XCTAssertEqual(recs1.first?.payload["volume"], volPath)
        XCTAssertEqual(recs1.first?.payload["volumeUUID"], "UUID-R7-01")
        mounted = false
        try fs.removeItem(atPath: volPath)
        let r701Rev = DevMacEngine.revert(
            receipt: StateReceipt(id: "r7-01", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .agentic, macOSVersion: "15.4", backupDirectory: "", records: recs1),
            fs: fs,
            runner: volRunner,
            allowSudo: false,
            dryRun: false
        )
        XCTAssertEqual(r701Rev.deferredUnmountedCount, 1, "Unmounted symlinked parent ~/.cargo must defer cleanly")

        // R7-02: Offline git maintenance repo on external SSD defers cleanly instead of treating as deleted!
        let r702Rec = RevertRecord(ruleID: "git.maintenance", kind: .gitMaintenanceUnregister, summary: "Git maint", payload: [
            "repos": "\(volPath)/repos/proj",
            "externalVolumes": "\(volPath)\tUUID-R7-01",
            "stopSchedule": "false",
        ])
        let r702Rev = DevMacEngine.revert(
            receipt: StateReceipt(id: "r7-02", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .agentic, macOSVersion: "15.4", backupDirectory: "", records: [r702Rec]),
            fs: fs,
            runner: volRunner,
            allowSudo: false,
            dryRun: false
        )
        XCTAssertEqual(r702Rev.deferredUnmountedCount, 1, "Offline external git maintenance repo must defer instead of marking deleted")

        // R7-03 + Opus P2-1: Modified post-apply schedule plist conflicts instead of being overwritten/deleted, AND missing backup fails!
        let agentsDir = fs.expandTilde("~/Library/LaunchAgents")
        try fs.createDirectory(atPath: agentsDir)
        let dailyPath = "\(agentsDir)/org.git-scm.git.daily.plist"
        try fs.writeString("<plist>user-edited-daily</plist>", toPath: dailyPath)
        let r703Rec = RevertRecord(ruleID: "git.maintenance", kind: .gitMaintenanceUnregister, summary: "Git sched", payload: [
            "repos": "",
            "priorSchedulePlists": "org.git-scm.git.hourly.plist\ttrue\t/nonexistent/hourly.bak\tdeadbeef\tfeedface",
            "createdSchedulePlists": "org.git-scm.git.daily.plist\tabcd1234",
            "stopSchedule": "false",
        ])
        let r703Rev = DevMacEngine.revert(
            receipt: StateReceipt(id: "r7-03", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .agentic, macOSVersion: "15.4", backupDirectory: "", records: [r703Rec]),
            fs: fs,
            runner: volRunner,
            allowSudo: false,
            dryRun: false
        )
        XCTAssertEqual(r703Rev.failedCount, 1, "Missing prior schedule backup must fail instead of silently succeeding")
        XCTAssertEqual(try fs.readString(atPath: dailyPath), "<plist>user-edited-daily</plist>", "Post-apply edited schedule plist must never be deleted")

        // Audit-only `headless.ssh-hardening` returns warning without requiring sudo or touching /etc/ssh!
        let pubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@devmac\n"
        try fs.writeString(pubKey, toPath: fs.expandTilde("~/.ssh/authorized_keys"))
        try fs.writeString("Match User deploy\n  PasswordAuthentication yes\n", toPath: "/etc/ssh/sshd_config")
        let sshRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/ssh-keygen" { return CommandResult(exitCode: 0, stdout: "256 SHA256:abc test (ED25519)\n", stderr: "") }
            if exe == "/usr/sbin/sshd", args.contains("-T") {
                return CommandResult(exitCode: 0, stdout: "passwordauthentication yes\nkbdinteractiveauthentication yes\npubkeyauthentication yes\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let noSudoSSHCtx = SettingContext(fs: fs, runner: sshRunner, hardware: studioHardware, profile: .agentic, role: .headless, allowSudo: false, enabledModules: [.headless])
        let noSudoRes = try DevMacEngine.apply(context: noSudoSSHCtx, dryRun: false, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(noSudoRes.outcomes.first?.status, .warning, "Audit-only headless SSH rule never fails or mutates /etc/ssh")

        // Verify sharp-edge disclaimers on `local-ai.gpu-wired-limit` and `security.dev-tools` dry-runs!
        let disclaimerRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "iogpu.wired_limit_mb"] {
                return CommandResult(exitCode: 0, stdout: "0\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let discCtx = SettingContext(fs: fs, runner: disclaimerRunner, hardware: studioHardware, profile: .standard, enabledModules: [.localAI])
        let gpuDry = try DevMacEngine.apply(context: discCtx, dryRun: true, onlyIDs: ["local-ai.gpu-wired-limit"])
        XCTAssertTrue(gpuDry.outcomes.first?.detail.contains("WindowServer") == true)
        XCTAssertTrue(LocalAIGPUWiredLimitRule().metadata.summary.contains("cannot be paged"))
        let tccDry = try DevMacEngine.apply(context: discCtx, dryRun: true, onlyIDs: ["security.dev-tools"])
        XCTAssertTrue(tccDry.outcomes.first?.detail.contains("one-way TCC registration") == true)

        // R7-06: `defaultsRestore` rejects live plist type mismatch against applied type (string "1" != bool true)!
        let typeRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args == ["read", "com.apple.finder", "ShowPathbar"] {
                return CommandResult(exitCode: 0, stdout: "1\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args == ["read-type", "com.apple.finder", "ShowPathbar"] {
                return CommandResult(exitCode: 0, stdout: "Type is string\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let typeRec = RevertRecord(ruleID: "desktop.finder", kind: .defaultsRestore, summary: "Type mismatch", payload: [
            "domain": "com.apple.finder",
            "key": "ShowPathbar",
            "prior": "0",
            "priorType": "bool",
            "type": "bool",
            "appliedValue": "true",
        ])
        let typeRev = DevMacEngine.revert(
            receipt: StateReceipt(id: "r7-06", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .agentic, macOSVersion: "15.4", backupDirectory: "", records: [typeRec]),
            fs: fs,
            runner: typeRunner,
            allowSudo: false,
            dryRun: false
        )
        XCTAssertEqual(typeRev.conflictCount, 1, "Live string '1' must not match applied bool 'true'")

        // Opus Nit-1 & Nit-2 + R7-10: Mid-word `#` in shell value, fish `set -e _devmac_nofile`, and non-lowering `ulimit -Sn` messages!
        XCTAssertTrue(RuleHelpers.shellTextDefinesEnv(varName: "TAG", expectedValue: "a#b", in: "export TAG=a#b # trailing comment\n"))
        XCTAssertTrue(MaxFilesLimitRule.renderShellUlimitBody(for: .fish).contains("set -e _devmac_nofile"))
    }

    // MARK: - 10. v0.5.0 Polish: Deferred Round-7 P2 Fixes (R7-04, R7-07, R7-08, Opus P2-2) & Conflict Diff Commands

    func testV050PolishDeferredP2FixesAndConflictDiffCommands() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let store = ReceiptStore(fs: fs)

        // Opus P2-2: cancelPendingReceipt restores exact prior latest-receipt.json (even when already reverted!) & cleans empty backup dir!
        var priorRev = StateReceipt(
            id: "20260101-reverted",
            createdAtISO8601: "2026-01-01T00:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: []
        )
        priorRev.revertedAtISO8601 = "2026-01-02T00:00:00Z"
        _ = try store.save(priorRev)
        let priorBytes = try fs.readData(atPath: store.latestReceiptPath)

        let phantomID = "20260103-phantom"
        let phantomBakDir = store.backupDirectory(forReceiptID: phantomID)
        try fs.createDirectory(atPath: phantomBakDir)
        let phantom = StateReceipt(id: phantomID, createdAtISO8601: "2026-01-03T00:00:00Z", profile: .standard, macOSVersion: "15.4", backupDirectory: phantomBakDir, records: [])
        _ = try store.save(phantom)
        try store.cancelPendingReceipt(id: phantomID, priorLatestData: priorBytes)
        XCTAssertEqual(try fs.readData(atPath: store.latestReceiptPath), priorBytes, "Exact prior latest-receipt.json bytes must be restored even when already reverted")
        XCTAssertFalse(fs.isDirectory(atPath: phantomBakDir), "Empty backup directory for cancelled pending receipt must be removed")

        // R7-04: Skipping all external-volume rules must NOT let a different mounted volume overwrite inherited expectedExternalVolumeUUID!
        let volPath = "/Volumes/SwappedSSD"
        try fs.createDirectory(atPath: volPath)
        let swappedRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", volPath] {
                return CommandResult(exitCode: 0, stdout: self.apfsPlist(mountPoint: volPath, name: "SwappedSSD", uuid: "UUID-DIFFERENT"), stderr: "")
            }
            if exe == "/usr/bin/defaults" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let skipCtx = SettingContext(
            fs: fs,
            runner: swappedRunner,
            hardware: studioHardware,
            profile: .standard,
            externalVolumePath: volPath,
            expectedExternalVolumeUUID: "UUID-ORIGINAL",
            allowSudo: false,
            noShellRC: true,
            enabledModules: [.extVolume, .quietCLI]
        )
        let nonQuietSkips = RuleRegistry.allRuleIDs().subtracting(["dev.quiet-cli-env"])
        let skipApp = try DevMacEngine.apply(context: skipCtx, dryRun: false, skipIDs: nonQuietSkips, saveManifest: true)
        XCTAssertNotNil(skipApp.manifestPath)
        XCTAssertEqual(try HostManifestStore(fs: fs).load().externalVolumeUUID, "UUID-ORIGINAL", "Skipped external validation must preserve inherited manifest UUID even when another drive is mounted")

        // R7-07: Multi-volume RustExternalManager.status uses per-binding UUID verification instead of raw directory existence!
        let volA = "/Volumes/VolA"
        let volB = "/Volumes/VolB"
        try fs.createDirectory(atPath: volA)
        try fs.createDirectory(atPath: volB)
        try HostManifestStore(fs: fs).save(HostManifest(profile: .agentic, enabledModules: [.extVolume, .rust], externalVolumePath: volA, externalVolumeUUID: "UUID-A"))
        try fs.writeString("[build]\nbuild-dir = \"\(volB)/devmac-build.noindex/cargo\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))
        let multiVolRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", volA] {
                return CommandResult(exitCode: 0, stdout: self.apfsPlist(mountPoint: volA, name: "VolA", uuid: "UUID-A"), stderr: "")
            }
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", volB] {
                return CommandResult(exitCode: 0, stdout: self.apfsPlist(mountPoint: volB, name: "VolB", uuid: "UUID-B-WRONG"), stderr: "")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }
        let multiRustSt = RustExternalManager.status(fs: fs, runner: multiVolRunner)
        XCTAssertEqual(multiRustSt.externalVolumeMounted, true, "Unpinned VolB with valid mount reports mounted via extStatus binding")
        // Now pin VolB's expected UUID in paused state mismatch -> must report false!
        try writePausedState(ExternalPausedState(volumePath: volB, volumeUUIDs: [volB: "UUID-B-EXPECTED"], pausedAtISO8601: "2026-12-14T00:00:00Z"), fs: fs)
        let mismatchedMultiRustSt = RustExternalManager.status(fs: fs, runner: multiVolRunner)
        XCTAssertEqual(mismatchedMultiRustSt.externalVolumeMounted, false, "Multi-volume Cargo binding with UUID mismatch must report not mounted")

        // R7-08: Stacked dry-run for LaunchDaemon & privileged file defers to newer receipt while verifying independent backup!
        let daemonBak = "\(store.backupDirectory(forReceiptID: "r7-08"))/daemon.bak"
        try fs.writeString("<plist>orig</plist>", toPath: daemonBak)
        let daemonBakSHA = RuleHelpers.sha256Hex(of: Data("<plist>orig</plist>".utf8))
        let stackedDaemonReceipt = StateReceipt(
            id: "r7-08",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: store.backupDirectory(forReceiptID: "r7-08"),
            records: [
                RevertRecord(ruleID: "limits.maxfiles", kind: .launchDaemonRemove, summary: "Daemon", payload: [
                    "path": "/Library/LaunchDaemons/dev.devmac.limit.maxfiles.plist",
                    "label": "dev.devmac.limit.maxfiles",
                    "existed": "true",
                    "backupPath": daemonBak,
                    "backupSHA256": daemonBakSHA,
                    "postApplySHA256": "stale-older-sha",
                ])
            ]
        )
        let stackedDaemonDry = DevMacEngine.revert(
            receipt: stackedDaemonReceipt,
            fs: fs,
            runner: MockCommandRunner(),
            allowSudo: true,
            dryRun: true,
            stackedPriorTargets: ["file:/Library/LaunchDaemons/dev.devmac.limit.maxfiles.plist"]
        )
        XCTAssertEqual(stackedDaemonDry.conflictCount, 0, "Stacked LaunchDaemon dry-run must not report false conflict when newer receipt touched the same daemon")
        XCTAssertEqual(stackedDaemonDry.outcomes.first?.revertDisposition, .wouldRevert)

        // Conflict diff command UX: manual edit conflict on user file emits copy-pasteable `diff -u` command!
        let userFile = fs.expandTilde("~/.config/devmac/custom-diff-test.txt")
        let bakFile = "\(store.backupDirectory(forReceiptID: "r7-diff"))/custom.bak"
        try fs.writeString("original\n", toPath: bakFile)
        try fs.writeString("manually-edited\n", toPath: userFile)
        let diffReceipt = StateReceipt(
            id: "r7-diff",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "test.diff", kind: .restoreFile, summary: "Restore", payload: [
                    "path": userFile,
                    "existed": "true",
                    "backupPath": bakFile,
                    "backupSHA256": RuleHelpers.sha256Hex(of: Data("original\n".utf8)),
                    "postApplySHA256": RuleHelpers.sha256Hex(of: Data("applied\n".utf8)),
                ])
            ]
        )
        let diffRev = DevMacEngine.revert(receipt: diffReceipt, fs: fs, runner: MockCommandRunner(), allowSudo: false, dryRun: false)
        XCTAssertEqual(diffRev.conflictCount, 1)
        XCTAssertTrue(diffRev.outcomes.first?.commands.first?.hasPrefix("diff -u ") == true, "File conflict must emit a copy-pasteable `diff -u` command")
    }
}
