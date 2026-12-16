import XCTest
import Foundation
import Darwin
@testable import DevMacCore

final class Round2HardeningTests: XCTestCase {
    private let studioHardware = HardwareProfile(
        performanceCores: 12,
        efficiencyCores: 4,
        totalCores: 16,
        memoryGiB: 64,
        architecture: "arm64",
        macOSVersion: "15.4",
        hasBattery: false,
        supportsHighPowerMode: true
    )

    private func makeAPFSPlist(mountPoint: String, name: String, uuid: String? = "UUID-APFS-9999", freeGiB: Int64 = 200) -> String {
        let freeBytes = freeGiB * 1024 * 1024 * 1024
        let totalBytes = 500 * 1024 * 1024 * 1024 as Int64
        let uuidEntry = uuid.map { "<key>VolumeUUID</key><string>\($0)</string>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>VolumeName</key><string>\(name)</string>
            \(uuidEntry)
            <key>FilesystemName</key><string>APFS</string>
            <key>Internal</key><false/>
            <key>WritableVolume</key><true/>
            <key>APFSContainerFree</key><integer>\(freeBytes)</integer>
            <key>APFSContainerSize</key><integer>\(totalBytes)</integer>
        </dict>
        </plist>
        """
    }

    func testPostApplyEditConflictPreservesUserChangesAndStripsOnlyManagedBlocks() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        let zshrcPath = fs.expandTilde("~/.zshrc")
        try fs.writeString("# original zshrc\n", toPath: zshrcPath)

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.netDev, .quietCLI])
        _ = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["dev.quiet-cli-env", "net.ssh-mux"])

        // 1. User edits managed-block file (~/.zshrc) AFTER apply
        let afterZshrc = try fs.readString(atPath: zshrcPath)
        try fs.writeString(afterZshrc + "\nalias my_custom_post_apply='echo hi'\n", toPath: zshrcPath)

        // 2. User edits non-managed created file (~/.config/devmac/ssh_mux.conf) AFTER apply
        let dropInPath = fs.expandTilde("~/.config/devmac/ssh_mux.conf")
        let afterDropIn = try fs.readString(atPath: dropInPath)
        try fs.writeString(afterDropIn + "\n  ForwardAgent no\n", toPath: dropInPath)

        let receipt = try ReceiptStore(fs: fs).loadLatest()
        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)

        // Managed-block file strips ONLY devmac:shell and keeps user's new alias!
        let restoredZshrc = try fs.readString(atPath: zshrcPath)
        XCTAssertFalse(ManagedBlock.contains(section: "shell", in: restoredZshrc))
        XCTAssertTrue(restoredZshrc.contains("my_custom_post_apply"))
        XCTAssertTrue(restoredZshrc.contains("# original zshrc"))

        // Non-managed edited file returns .warning and is NOT deleted!
        XCTAssertTrue(fs.fileExists(atPath: dropInPath))
        XCTAssertTrue(try fs.readString(atPath: dropInPath).contains("ForwardAgent no"))
        XCTAssertTrue(rev.hasFailuresOrConflicts)
        XCTAssertTrue(rev.outcomes.contains(where: { $0.status == .warning && $0.detail.contains("modified after apply") }))
    }

    func testRevertUsesUnlinkAndAtomicRmdirSoNonEmptyDirsAndReplacedFilesAreProtected() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard, enabledModules: [.netDev])
        _ = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["spotlight.noindex-root", "net.ssh-mux"])

        // Populate ~/DevBuild.noindex so it is non-empty
        let devBuild = fs.expandTilde("~/DevBuild.noindex")
        try fs.writeString("important artifact", toPath: "\(devBuild)/keep.txt")

        // Replace created file ~/.config/devmac/ssh_mux.conf with a non-empty directory!
        let dropInPath = fs.expandTilde("~/.config/devmac/ssh_mux.conf")
        try fs.removeItem(atPath: dropInPath)
        try fs.createDirectory(atPath: dropInPath)
        try fs.writeString("user dir content", toPath: "\(dropInPath)/precious.txt")

        let receipt = try ReceiptStore(fs: fs).loadLatest()
        // Clear postApplySHA256 on ssh_mux.conf record to specifically exercise the non-recursive unlink(2) guard
        var tampered = receipt
        for idx in tampered.records.indices where tampered.records[idx].payload["path"] == dropInPath {
            tampered.records[idx].payload.removeValue(forKey: "postApplySHA256")
        }

        let rev = DevMacEngine.revert(receipt: tampered, fs: fs, runner: runner, allowSudo: false, dryRun: false)

        // Non-empty directory preserved via rmdir(2)
        XCTAssertTrue(fs.fileExists(atPath: "\(devBuild)/keep.txt"))
        // Directory that replaced a created file MUST NOT be recursively deleted!
        XCTAssertTrue(fs.fileExists(atPath: "\(dropInPath)/precious.txt"))
        XCTAssertTrue(rev.outcomes.contains(where: { $0.status == .warning && $0.revertDisposition == .conflict && $0.detail.contains("directory") }))
        XCTAssertThrowsError(try fs.removeRegularFile(atPath: dropInPath), "unlink(2) defense-in-depth must refuse directories")
    }

    func testSymlinkedDotfilePreservesSymlinkAcrossApplyAndRevert() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        let realTarget = fs.expandTilde("~/dotfiles/zshrc")
        try fs.writeString("# managed in git dotfiles\n", toPath: realTarget)
        let zshrcPath = fs.expandTilde("~/.zshrc")
        let linkResult = symlink(realTarget, zshrcPath)
        XCTAssertEqual(linkResult, 0)
        XCTAssertTrue(fs.isSymlink(atPath: zshrcPath))

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.quietCLI])
        _ = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["dev.quiet-cli-env"])

        // Symlink MUST remain a symlink after apply!
        XCTAssertTrue(fs.isSymlink(atPath: zshrcPath))
        XCTAssertTrue(try fs.readString(atPath: realTarget).contains("devmac:shell"))

        let receipt = try ReceiptStore(fs: fs).loadLatest()
        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertFalse(rev.hasFailuresOrConflicts)

        // Symlink MUST still be a symlink after revert, with original target bytes restored!
        XCTAssertTrue(fs.isSymlink(atPath: zshrcPath))
        XCTAssertEqual(try fs.readString(atPath: realTarget), "# managed in git dotfiles\n")
    }

    func testCLIResolverMergesSavedManifestRespectsNoManifestAndAutoEnablesRustOnly() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let savedManifest = HostManifest(
            profile: .agentic,
            role: .workstation,
            preset: .agentWorkstation,
            enabledModules: [.workstation, .extVolume, .rust, .caches],
            externalVolumePath: "/Volumes/DevSSD",
            rustOptions: RustOptions(enabled: true, externalVolumePath: "/Volumes/DevSSD", cacheBackend: .kache)
        )
        _ = try HostManifestStore(fs: fs).save(savedManifest)

        // 1. Incremental `apply --git-pro` merges saved manifest instead of wiping it
        let addGit = try CLIParser.parse(["apply", "--git-pro", "--dry-run"])
        let resolvedGit = try CLIResolver.resolveEffectiveInvocation(addGit, fs: fs)
        XCTAssertNotNil(resolvedGit.manifestSource)
        XCTAssertTrue(resolvedGit.invocation.enabledModules.contains(.rust))
        XCTAssertTrue(resolvedGit.invocation.enabledModules.contains(.caches))
        XCTAssertTrue(resolvedGit.invocation.enabledModules.contains(.gitPro))
        XCTAssertEqual(resolvedGit.invocation.externalVolumePath, "/Volumes/DevSSD")
        XCTAssertEqual(resolvedGit.invocation.rustOptions.cacheBackend, .kache)

        // 2. Targeted `--only rust.cargo-config` inherits saved ext-volume & auto-enables rustOptions.enabled
        let onlyRust = try CLIParser.parse(["apply", "--only", "rust.cargo-config", "--dry-run"])
        let resolvedOnly = try CLIResolver.resolveEffectiveInvocation(onlyRust, fs: fs)
        XCTAssertTrue(resolvedOnly.invocation.rustOptions.enabled)
        XCTAssertEqual(resolvedOnly.invocation.externalVolumePath, "/Volumes/DevSSD")

        // 3. `--no-manifest` ignores saved manifest AND defaults `saveManifest = false`
        let noMan = try CLIParser.parse(["apply", "--no-manifest", "--git-pro", "--dry-run"])
        let resolvedNoMan = try CLIResolver.resolveEffectiveInvocation(noMan, fs: fs)
        XCTAssertNil(resolvedNoMan.manifestSource)
        XCTAssertFalse(resolvedNoMan.invocation.enabledModules.contains(.rust))
        XCTAssertFalse(resolvedNoMan.invocation.saveManifest)
    }

    func testCorruptNewestReceiptBlocksLoadLatestUnrevertedAndPartialRevertCheckpoints() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let store = ReceiptStore(fs: fs)

        // 1. Corrupt newer receipt MUST block loadLatestUnreverted() rather than silently reverting older receipt
        let older = StateReceipt(
            id: "20260101-010000-aaaa",
            createdAtISO8601: "2026-01-01T01:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: "/tmp/b1",
            records: []
        )
        _ = try store.save(older)
        try fs.writeString("{ broken json", toPath: "\(store.receiptsDirectory)/20260201-010000-bbbb.json")
        XCTAssertThrowsError(try store.loadLatestUnreverted()) { err in
            XCTAssertTrue(err.localizedDescription.contains("unreadable receipt history"))
        }

        // Remove corrupt file to test partial-revert checkpointing
        try fs.removeItem(atPath: "\(store.receiptsDirectory)/20260201-010000-bbbb.json")

        let createdFile = fs.expandTilde("~/.config/devmac/test-checkpoint.txt")
        try fs.writeString("hello", toPath: createdFile)
        let mixed = StateReceipt(
            id: "20260301-010000-cccc",
            createdAtISO8601: "2026-03-01T01:00:00Z",
            profile: .standard,
            macOSVersion: "15.4",
            backupDirectory: "/tmp/b2",
            records: [
                RevertRecord(ruleID: "security.devtools-security", kind: .devToolsSecurityRestore, summary: "Restore DevToolsSecurity", payload: ["priorEnabled": "false"]),
                RevertRecord(ruleID: "test.file", kind: .restoreFile, summary: "Remove test file", payload: [
                    "path": createdFile,
                    "existed": "false",
                    "postApplySHA256": RuleHelpers.sha256Hex(of: Data("hello".utf8)),
                ]),
            ]
        )
        let mixedPath = try store.save(mixed)

        let runner = MockCommandRunner()
        // First revert with allowSudo=false: reverts index 1 (file), skips index 0 (sudo) -> checkpoints [1] without marking isReverted!
        let partial = DevMacEngine.revert(receipt: mixed, receiptPath: mixedPath, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertFalse(fs.fileExists(atPath: createdFile))
        XCTAssertTrue(partial.outcomes.contains(where: { $0.status == .skipped }))
        let afterPartial = try store.load(fromPath: mixedPath)
        XCTAssertFalse(afterPartial.isReverted)
        XCTAssertEqual(afterPartial.completedRecordIndices, [1])

        // Second revert with allowSudo=true: skips already-completed index 1, completes index 0, marks receipt reverted!
        let finalRev = DevMacEngine.revert(receipt: afterPartial, receiptPath: mixedPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertFalse(finalRev.hasFailuresOrConflicts)
        let afterFinal = try store.load(fromPath: mixedPath)
        XCTAssertTrue(afterFinal.isReverted)
    }

    func testExternalVolumeUnmountedAuditsWarningAndResumeEnforcesUUIDAndManualEditGuard() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        // 1. Unmounted volume audits as .warning (exit 0), NOT .error!
        let unmountedCtx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studioHardware,
            profile: .agentic,
            externalVolumePath: "/Volumes/UnpluggedSSD",
            enabledModules: [.extVolume]
        )
        XCTAssertEqual(ExternalVolumePrepRule().audit(context: unmountedCtx).status, .warning)

        // 2. Resume enforces UUID presence/equality and protects manual edits made while paused
        try fs.createDirectory(atPath: "/Volumes/DevSSD")
        try fs.writeString("[build]\nbuild-dir = \"/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))

        var currentPlist = makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD", uuid: "UUID-ORIG-1111")
        let extRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: currentPlist, stderr: "")
            }
            if exe == "/usr/bin/which" { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let paused = try ExternalOffloadManager.pause(fs: fs, runner: extRunner, dryRun: false)
        XCTAssertTrue(paused.succeeded)

        // 2a. Missing UUID in diskutil output MUST block resume when expected UUID was recorded
        currentPlist = makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD", uuid: nil)
        let missingUUID = try ExternalOffloadManager.resume(fs: fs, runner: extRunner, dryRun: false)
        XCTAssertFalse(missingUUID.succeeded)
        XCTAssertTrue(missingUUID.failedBindings.first?.contains("Cannot verify volume UUID") == true)

        // 2b. Manual edit to build-dir while paused MUST block overwrite
        currentPlist = makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD", uuid: "UUID-ORIG-1111")
        try fs.writeString("[build]\nbuild-dir = \"/Users/dev/custom-target\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))
        let manualEdit = try ExternalOffloadManager.resume(fs: fs, runner: extRunner, dryRun: false)
        XCTAssertFalse(manualEdit.succeeded)
        XCTAssertTrue(manualEdit.failedBindings.first?.contains("modified while paused") == true)
        XCTAssertTrue(try fs.readString(atPath: fs.expandTilde("~/.cargo/config.toml")).contains("/Users/dev/custom-target"))

        // 2c. Already-restored value MUST succeed cleanly and clear paused state (no stuck state!)
        try fs.writeString("[build]\nbuild-dir = \"/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))
        let alreadyDone = try ExternalOffloadManager.resume(fs: fs, runner: extRunner, dryRun: false)
        XCTAssertTrue(alreadyDone.succeeded)
        XCTAssertNil(ExternalOffloadManager.loadPausedState(fs: fs))
    }

    func testGradleConflictProtectionPreservesUserFileAndWritesRecommendedSnippet() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()

        let gradlePath = fs.expandTilde("~/.gradle/gradle.properties")
        let userContent = "org.gradle.jvmargs=-Xmx8g -Dfile.encoding=UTF-8\n"
        try fs.writeString(userContent, toPath: gradlePath)

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.jvmMobile])
        XCTAssertEqual(JVMGradleTuningRule().audit(context: ctx).status, .warning)

        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["jvm.gradle-tuning"])
        XCTAssertEqual(applied.outcomes.first?.status, .warning)
        XCTAssertEqual(try fs.readString(atPath: gradlePath), userContent, "User gradle.properties must stay untouched on conflict")

        let recPath = fs.expandTilde("~/.config/devmac/gradle-recommended.properties")
        XCTAssertTrue(fs.fileExists(atPath: recPath))
        XCTAssertTrue(try fs.readString(atPath: recPath).contains("org.gradle.workers.max="))
    }

    func testDevToolsSecurityRevertsDeveloperGroupAndLimitsMaxfilesBacksUpPriorPlist() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let priorPlist = "<!-- preexisting maxfiles plist -->\n"
        try fs.writeString(priorPlist, toPath: MaxFilesLimitRule.launchDaemonPath)

        var inDevGroup = false
        var dtsEnabled = false
        var liveMaxfiles = "256            unlimited"
        var restoredLimits: [String] = []
        var restoredGroup = false

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/DevToolsSecurity" {
                return CommandResult(exitCode: 0, stdout: dtsEnabled ? "Developer mode is currently enabled.\n" : "Developer mode is currently disabled.\n", stderr: "")
            }
            if exe == "/usr/sbin/dseditgroup" {
                return CommandResult(exitCode: inDevGroup ? 0 : 67, stdout: inDevGroup ? "yes \(fs.currentUser) is a member of _developer\n" : "no \(fs.currentUser) is NOT a member of _developer\n", stderr: "")
            }
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    \(liveMaxfiles)\n", stderr: "")
            }
            if exe == "/usr/bin/sudo" {
                if args.contains("/usr/bin/install"), args.count >= 10 {
                    if let srcData = try? fs.readData(atPath: args[8]) {
                        try? fs.writeData(srcData, toPath: args[9])
                    }
                }
                if args.contains("/usr/sbin/DevToolsSecurity") { dtsEnabled = args.contains("-enable") }
                if args.contains("/usr/sbin/dseditgroup") && args.contains("-a") { inDevGroup = true }
                if args.contains("/usr/sbin/dseditgroup") && args.contains("-d") {
                    inDevGroup = false
                    restoredGroup = true
                }
                if args.contains("/bin/launchctl") && args.contains("limit") && args.contains("maxfiles") {
                    let pair = args.suffix(2).joined(separator: " ")
                    liveMaxfiles = pair
                    restoredLimits.append(pair)
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .standard)
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["security.devtools-security", "limits.maxfiles"])
        XCTAssertTrue(applied.outcomes.allSatisfy { $0.status == .applied })
        XCTAssertTrue(inDevGroup)

        let receipt = try ReceiptStore(fs: fs).loadLatest()
        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertFalse(rev.hasFailuresOrConflicts)
        XCTAssertTrue(restoredGroup, "Revert must remove user from _developer group when DevToolsSecurityRule added them")
        XCTAssertTrue(restoredLimits.contains("256 unlimited"), "Revert must restore prior soft/hard maxfiles limits")
    }

    func testSccacheUsesColonBaseDirsDetectsUnloadedAgentAndStorageGCOmitsCargoSweep() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: fs.expandTilde("~/Developer"))
        try fs.createDirectory(atPath: fs.expandTilde("~/src"))

        var agentLoaded = false
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which" {
                if args == ["sccache"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/sccache\n", stderr: "") }
                if args == ["cargo-sweep"] { return CommandResult(exitCode: 0, stdout: "/Users/dev/.cargo/bin/cargo-sweep\n", stderr: "") }
                if args == ["uv"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/uv\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "print" {
                return CommandResult(exitCode: agentLoaded ? 0 : 113, stdout: "", stderr: "")
            }
            if exe == "/bin/launchctl", args.first == "bootstrap" {
                agentLoaded = true
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // 1. StorageGC must NEVER invoke broken `cargo-sweep` even if installed on PATH
        let gcScript = StorageGCAgentRule.renderGCScript(logPath: "/tmp/gc.log")
        XCTAssertFalse(gcScript.contains("cargo-sweep"))
        let gcDry = StorageGCManager.run(fs: fs, runner: runner, dryRun: true)
        XCTAssertEqual(gcDry.tasks.map(\.command), ["uv cache prune"])

        // 2. sccache LaunchAgent & env use colon-delimited SCCACHE_BASEDIRS and detect unloaded agent in audit
        let rustOpts = RustOptions(enabled: true, cacheBackend: .sccache)
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, rustOptions: rustOpts, enabledModules: [.rust])
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["rust.cache-env"])
        XCTAssertEqual(applied.outcomes.first?.status, .applied)

        let envContent = try fs.readString(atPath: ctx.shellEnvFile)
        XCTAssertTrue(envContent.contains("SCCACHE_BASEDIRS="))
        XCTAssertTrue(envContent.contains(":"))
        XCTAssertFalse(envContent.contains("Developer,"))

        // If agent unloads, audit MUST report .needsAction (not .configured)!
        agentLoaded = false
        XCTAssertEqual(RustCacheEnvAndDaemonRule().audit(context: ctx).status, .needsAction)
    }

    func testHeadlessSSHAuditWarnsWhenNonSudoSSHDUnavailableAndDryRunNoSudoSkips() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.writeString(HeadlessSSHHardeningRule.dropInContent() + "\n", toPath: HeadlessSSHHardeningRule.dropInPath)

        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["print", "system/com.openssh.sshd"] {
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            if exe == "/usr/sbin/sshd" {
                // Real macOS non-root `sshd -T` fails with "no hostkeys available"
                return CommandResult(exitCode: 1, stdout: "", stderr: "sshd: no hostkeys available -- exiting.\n")
            }
            if exe == "/usr/sbin/DevToolsSecurity" {
                return CommandResult(exitCode: 0, stdout: "Developer mode is currently disabled.\n", stderr: "")
            }
            if exe == "/usr/sbin/dseditgroup" {
                return CommandResult(exitCode: 67, stdout: "no user is NOT a member of _developer\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // Audit cannot verify sshd -T without root -> MUST report .warning, NOT .configured!
        let sshCtx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, role: .headless, allowSudo: false)
        XCTAssertEqual(HeadlessSSHHardeningRule().audit(context: sshCtx).status, .warning)

        // Dry-run + --no-sudo MUST skip sudo-only rules instead of printing .wouldApply with sudo commands!
        let dryNoSudo = try DevMacEngine.apply(context: sshCtx, dryRun: true, onlyIDs: ["security.devtools-security", "net.socket-tuning", "local-ai.gpu-wired-limit"])
        for outcome in dryNoSudo.outcomes {
            XCTAssertEqual(outcome.status, .skipped, "Expected \(outcome.ruleID) to report .skipped under --dry-run --no-sudo")
        }
    }
}
