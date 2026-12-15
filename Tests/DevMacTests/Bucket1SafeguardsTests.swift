import XCTest
import Foundation
@testable import DevMacCore

final class Bucket1SafeguardsTests: XCTestCase {
    private let studio32Hardware = HardwareProfile(
        performanceCores: 10,
        efficiencyCores: 4,
        totalCores: 14,
        memoryGiB: 32,
        architecture: "arm64",
        macOSVersion: "15.4",
        hasBattery: false,
        supportsHighPowerMode: true
    )

    // MARK: - 1. Process Locking (`flock`)

    func testProcessLockBlocksConcurrentContentionAndReleasesCleanly() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let lockPath = DevMacProcessLock.defaultLockPath(fs: fs)

        let first = try DevMacProcessLock.acquire(atPath: lockPath, command: "apply", timeoutSeconds: 0.2)
        defer { first.release() }

        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath))
        let lockContents = try String(contentsOfFile: lockPath, encoding: .utf8)
        XCTAssertTrue(lockContents.contains("pid="))
        XCTAssertTrue(lockContents.contains("command=apply"))

        // Second concurrent acquire on a separate file descriptor must fail with ProcessLockError.alreadyLocked!
        XCTAssertThrowsError(try DevMacProcessLock.acquire(atPath: lockPath, command: "revert", timeoutSeconds: 0.1)) { error in
            guard case ProcessLockError.alreadyLocked(let holder, let path) = error else {
                return XCTFail("Expected ProcessLockError.alreadyLocked, got \(error)")
            }
            XCTAssertEqual(path, lockPath)
            XCTAssertTrue(holder?.contains("command=apply") == true)
        }

        // Releasing first lock must allow immediate re-acquisition without unlinking the lock inode.
        first.release()
        let second = try DevMacProcessLock.acquire(atPath: lockPath, command: "revert", timeoutSeconds: 0.2)
        defer { second.release() }
        let updatedContents = try String(contentsOfFile: lockPath, encoding: .utf8)
        XCTAssertTrue(updatedContents.contains("command=revert"))
    }

    // MARK: - 2. Touch ID PAM Root-Ownership & Hazard Audit

    func testTouchIDSudoAuditsUnsafeAndMissingPamModulesInExistingSudoLocal() throws {
        // Case A: Existing /etc/pam.d/sudo_local points to user-owned Homebrew pam_reattach.so -> MUST warn!
        let fsUnsafe = try SandboxFileSystem()
        defer { fsUnsafe.cleanup() }
        try fsUnsafe.writeString("binary", toPath: "/opt/homebrew/lib/pam/pam_reattach.so", posixPermissions: 0o644)
        try fsUnsafe.writeString("""
        # sudo_local
        auth       optional       /opt/homebrew/lib/pam/pam_reattach.so
        auth       sufficient     pam_tid.so
        """, toPath: TouchIDSudoRule.sudoLocalPath)

        let runner = MockCommandRunner()
        let ctxUnsafe = SettingContext(fs: fsUnsafe, runner: runner, hardware: studio32Hardware, profile: .standard)
        let auditUnsafe = TouchIDSudoRule().audit(context: ctxUnsafe)
        XCTAssertEqual(auditUnsafe.status, .warning)
        XCTAssertTrue(auditUnsafe.suggestedItems.contains(where: { $0.contains("escalate to root") }))

        // Apply must also report warning without silently overwriting existing custom sudo_local.
        var records: [RevertRecord] = []
        let applyUnsafe = TouchIDSudoRule().apply(context: ctxUnsafe, dryRun: false, records: &records)
        XCTAssertEqual(applyUnsafe.status, .warning)
        XCTAssertTrue(records.isEmpty)

        // Case B: Existing sudo_local points to a missing module (e.g. after `brew uninstall pam-reattach`) -> MUST warn!
        let fsMissing = try SandboxFileSystem()
        defer { fsMissing.cleanup() }
        try fsMissing.writeString("""
        auth       optional       /opt/homebrew/lib/pam/pam_reattach.so
        auth       sufficient     pam_tid.so
        """, toPath: TouchIDSudoRule.sudoLocalPath)
        let ctxMissing = SettingContext(fs: fsMissing, runner: runner, hardware: studio32Hardware, profile: .standard)
        let auditMissing = TouchIDSudoRule().audit(context: ctxMissing)
        XCTAssertEqual(auditMissing.status, .warning)
        XCTAssertTrue(auditMissing.suggestedItems.contains(where: { $0.contains("Missing PAM module") }))

        // Case C: Root-owned non-writable /Library/PAM/pam_reattach.so -> MUST pass as .configured!
        let fsSafe = try SandboxFileSystem()
        defer { fsSafe.cleanup() }
        try fsSafe.writeString("binary", toPath: TouchIDSudoRule.safePamReattachPath, posixPermissions: 0o444)
        fsSafe.rootOwnedPaths.insert(TouchIDSudoRule.safePamReattachPath)
        try fsSafe.writeString("""
        auth       optional       \(TouchIDSudoRule.safePamReattachPath)
        auth       sufficient     pam_tid.so
        """, toPath: TouchIDSudoRule.sudoLocalPath)
        let ctxSafe = SettingContext(fs: fsSafe, runner: runner, hardware: studio32Hardware, profile: .standard)
        let auditSafe = TouchIDSudoRule().audit(context: ctxSafe)
        XCTAssertEqual(auditSafe.status, .configured)
    }

    func testTouchIDRejectsGroupWritableRootOwnedPamFileOrParentDir() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.writeString("binary", toPath: TouchIDSudoRule.safePamReattachPath, posixPermissions: 0o664)
        fs.rootOwnedPaths.insert("/Library/PAM")
        fs.statOverrides[TouchIDSudoRule.safePamReattachPath] = PosixPathStat(
            uid: 0, gid: 0, mode: 0o664, isDirectory: false, isSymlink: false, isRegularFile: true
        )

        let safety = TouchIDSudoRule.inspectPAMModulePath(TouchIDSudoRule.safePamReattachPath, fs: fs)
        guard case .unsafePermissions(_, let failing, let reason) = safety else {
            return XCTFail("Expected group-writable root file to be rejected, got \(safety)")
        }
        XCTAssertEqual(failing, TouchIDSudoRule.safePamReattachPath)
        XCTAssertTrue(reason.contains("group/world-writable"))
    }

    // MARK: - 3. UnquarantineGuard Path & Code-Signature Checks

    func testUnquarantineGuardRejectsBroadPathsAndClassifiesSignatures() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Broad system, user, and volume roots must be rejected.
        for bad in ["/", "/Applications", "/Users", "/Library", "~", "~/Downloads", "~/Desktop", "/Volumes/DevSSD"] {
            if case .rejectedBroadPath = UnquarantineGuard.validatePath(bad, fs: fs) {
                // expected
            } else {
                XCTFail("Expected broad path '\(bad)' to be rejected")
            }
        }

        // Symlink pointing to ~/Downloads must also be rejected!
        try fs.createDirectory(atPath: fs.expandTilde("~/Downloads"))
        let linkPath = fs.expandTilde("~/trick-link")
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: fs.expandTilde("~/Downloads"))
        if case .rejectedBroadPath = UnquarantineGuard.validatePath(linkPath, fs: fs) {
            // expected
        } else {
            XCTFail("Symlink resolving to ~/Downloads must be rejected")
        }

        // Specific executable under ~/Downloads/mytool is allowed.
        let toolPath = fs.expandTilde("~/Downloads/mytool")
        try fs.writeString("#!/bin/sh\necho hi\n", toPath: toolPath, posixPermissions: 0o755)
        guard case .allowed(let canonical) = UnquarantineGuard.validatePath(toolPath, fs: fs) else {
            return XCTFail("Expected specific tool path to be allowed")
        }

        // Unsigned binary inspection requires confirmation.
        let unsignedRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr", args.first == "-p" {
                return CommandResult(exitCode: 0, stdout: "0081;65a00000;Safari;UUID\n", stderr: "")
            }
            if exe == "/usr/bin/codesign", args.first == "-dv" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "\(canonical): code object is not signed at all\n")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let inspUnsigned = UnquarantineGuard.inspect(inputPath: toolPath, canonicalPath: canonical, fs: fs, runner: unsignedRunner)
        XCTAssertTrue(inspUnsigned.hasQuarantineAttribute)
        XCTAssertEqual(inspUnsigned.signature, .unsigned)
        XCTAssertTrue(inspUnsigned.signature.requiresExplicitConfirmation)

        // Valid Developer ID signed binary does not require extra warning confirmation.
        let signedRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr", args.first == "-p" {
                return CommandResult(exitCode: 0, stdout: "0081;65a00000;Safari;UUID\n", stderr: "")
            }
            if exe == "/usr/bin/codesign", args.first == "-dv" {
                return CommandResult(exitCode: 0, stdout: "", stderr: "Executable=\(canonical)\nAuthority=Developer ID Application: Example Corp (TEAM123)\n")
            }
            if exe == "/usr/bin/codesign", args.first == "--verify" {
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let inspSigned = UnquarantineGuard.inspect(inputPath: toolPath, canonicalPath: canonical, fs: fs, runner: signedRunner)
        XCTAssertEqual(inspSigned.signature, .validSigned(authority: "Developer ID Application: Example Corp (TEAM123)"))
        XCTAssertFalse(inspSigned.signature.requiresExplicitConfirmation)

        // Tampered binary (`codesign --verify` fails) -> .invalidSignature requiring confirmation!
        let tamperedRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr", args.first == "-p" {
                return CommandResult(exitCode: 0, stdout: "0081;65a00000;Safari;UUID\n", stderr: "")
            }
            if exe == "/usr/bin/codesign", args.first == "-dv" {
                return CommandResult(exitCode: 0, stdout: "", stderr: "Authority=Developer ID Application: Example Corp\n")
            }
            if exe == "/usr/bin/codesign", args.first == "--verify" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "invalid signature (code or signature have been modified)")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let inspTampered = UnquarantineGuard.inspect(inputPath: toolPath, canonicalPath: canonical, fs: fs, runner: tamperedRunner)
        if case .invalidSignature(let msg) = inspTampered.signature {
            XCTAssertTrue(msg.contains("modified"))
            XCTAssertTrue(inspTampered.signature.requiresExplicitConfirmation)
        } else {
            XCTFail("Expected .invalidSignature, got \(inspTampered.signature)")
        }
    }

    // MARK: - 4. GC Agent Env Sourcing, Active-Process Guard & Log Rotation

    func testGCScriptSourcesEnvRotatesLogAndSkipsActiveBuildProcesses() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let logPath = fs.expandTilde(StorageGCAgentRule.logRelPath)
        let script = StorageGCAgentRule.renderGCScript(logPath: logPath)

        XCTAssertTrue(script.contains(". \"$HOME/.config/devmac/env.zsh\""))
        XCTAssertTrue(script.contains(". \"$HOME/.config/devmac/env.sh\""))
        XCTAssertTrue(script.contains("mv -f \"$LOG_FILE\" \"${LOG_FILE}.1\""))
        XCTAssertTrue(script.contains("/usr/bin/pgrep -x uv"))
        XCTAssertTrue(script.contains("/usr/bin/pgrep -x pnpm"))

        // Pre-fill gc.log over 1 MiB to verify StorageGCManager rotates to gc.log.1
        let oversized = String(repeating: "x", count: StorageGCAgentRule.maxLogBytes + 64)
        try fs.writeString(oversized, toPath: logPath)

        var ranPrunes: [String] = []
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["uv"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/uv\n", stderr: "")
            }
            if exe == "/usr/bin/which", args == ["pnpm"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/pnpm\n", stderr: "")
            }
            if exe == "/usr/bin/which" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/bin/ps", args == ["-axo", "comm="] {
                // `uv` is actively running; `pnpm` is idle.
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/uv\n/bin/zsh\n", stderr: "")
            }
            ranPrunes.append(([exe] + args).joined(separator: " "))
            return CommandResult(exitCode: 0, stdout: "ok\n", stderr: "")
        }

        let summary = StorageGCManager.run(fs: fs, runner: runner, dryRun: false)
        let uvTask = try XCTUnwrap(summary.tasks.first(where: { $0.command == "uv cache prune" }))
        let pnpmTask = try XCTUnwrap(summary.tasks.first(where: { $0.command == "pnpm store prune" }))
        XCTAssertEqual(uvTask.status, "skipped", "Must skip uv prune while active uv process is running")
        XCTAssertEqual(pnpmTask.status, "ran", "Idle pnpm store prune must still run")
        XCTAssertEqual(ranPrunes, ["/opt/homebrew/bin/pnpm store prune"])

        // Verify log rotation happened
        XCTAssertTrue(fs.fileExists(atPath: "\(logPath).1"))
        let rotatedSize = try fs.readData(atPath: "\(logPath).1").count
        XCTAssertEqual(rotatedSize, oversized.utf8.count)
        let freshLog = try fs.readString(atPath: logPath)
        XCTAssertLessThan(freshLog.utf8.count, 1024)
        XCTAssertTrue(freshLog.contains("pnpm store prune"))
    }

    // MARK: - 5. MDM Managed-Preference Detection & Running-App Warnings

    func testMDMManagedPreferencesWarnAndNeverMutateOrWriteBogusReceipts() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args.first == "read" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        runner.forcedPreferences = [
            "com.apple.SoftwareUpdate::AutomaticallyInstallMacOSUpdates",
            "com.apple.CrashReporter::DialogType",
            "NSGlobalDomain::ApplePressAndHoldEnabled",
            "com.apple.dt.Xcode::IDEBuildOperationMaxNumberOfConcurrentCompileTasks",
        ]

        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studio32Hardware,
            profile: .standard,
            role: .headless,
            enabledModules: [.headless, .desktopQoL, .xcode]
        )

        for rule: any SettingRule in [
            HeadlessUpdateGuardRule(),
            CrashReporterDialogRule(),
            DesktopKeyRepeatRule(),
            XcodeCompileConcurrencyRule(),
        ] {
            let auditItem = rule.audit(context: ctx)
            XCTAssertEqual(auditItem.status, .warning, "MDM-forced \(rule.metadata.id) must audit as .warning")
            XCTAssertTrue(auditItem.detail.contains("MDM"))

            var records: [RevertRecord] = []
            let outcome = rule.apply(context: ctx, dryRun: false, records: &records)
            XCTAssertEqual(outcome.status, .warning, "MDM-forced \(rule.metadata.id) must not mutate in apply")
            XCTAssertTrue(records.isEmpty, "MDM-forced \(rule.metadata.id) must record zero revert entries")
        }

        // Direct writeDefaultBool safety net must also refuse MDM-forced writes!
        var directRecs: [RevertRecord] = []
        let direct = RuleHelpers.writeDefaultBool(
            ruleID: "test",
            domain: "NSGlobalDomain",
            key: "ApplePressAndHoldEnabled",
            value: false,
            context: ctx,
            dryRun: false,
            records: &directRecs
        )
        XCTAssertFalse(direct.succeeded)
        XCTAssertTrue(direct.stderr.contains("MDM"))
        XCTAssertTrue(directRecs.isEmpty)
    }

    func testRunningAppWarningsSurfaceForXcodeFinderDockAndExternalPause() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.writeString("[build]\nbuild-dir = \"/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))

        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/ps", args == ["-axo", "comm="] {
                return CommandResult(exitCode: 0, stdout: "/Applications/Xcode.app/Contents/MacOS/Xcode\n/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder\n/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock\n/Users/dev/.cargo/bin/cargo\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args.first == "read" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            if exe == "/usr/bin/tmutil", args.first == "isexcluded" {
                return CommandResult(exitCode: 0, stdout: "[Excluded]\n", stderr: "")
            }
            if exe == "/usr/bin/which" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .standard, enabledModules: [.xcode, .desktopQoL])
        var records: [RevertRecord] = []

        let xcodeDry = XcodeDerivedDataRule().apply(context: ctx, dryRun: true, records: &records)
        XCTAssertTrue(xcodeDry.detail.contains("Xcode is currently running"))

        let finderApp = DesktopFinderRule().apply(context: ctx, dryRun: false, records: &records)
        XCTAssertTrue(finderApp.detail.contains("Finder is running"))

        let dockApp = DesktopSnappyUIRule().apply(context: ctx, dryRun: false, records: &records)
        XCTAssertTrue(dockApp.detail.contains("Dock is running"))

        let pauseDry = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: true)
        XCTAssertTrue(pauseDry.notes.contains(where: { $0.contains("active build/IDE process") && $0.contains("cargo") && $0.contains("Xcode") }))
    }

    // MARK: - 6. Cross-Module Host Memory Budget Analyzer

    func testCrossModuleMemoryBudgetFlagsOvercommitAcrossGPUContainersAndGradle() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Docker Desktop configured with 12 GiB static VM RAM + Gradle 4 GiB heap on a 32 GiB Mac!
        let dockerSettings = fs.expandTilde("~/Library/Group Containers/group.com.docker/settings-store.json")
        try fs.writeString("{\"UseVirtualizationFrameworkVirtioFS\": true, \"MemoryMiB\": 12288}\n", toPath: dockerSettings)
        try fs.writeString("org.gradle.jvmargs=-Xmx4096m -XX:MaxMetaspaceSize=768m\n", toPath: fs.expandTilde("~/.gradle/gradle.properties"))
        try fs.createDirectory(atPath: "/Applications/Docker.app")

        // Planned GPU wired limit on 32 GiB Mac = min(24 GiB, 32 - 8) = 24 GiB (24576 MiB).
        // Combined = 24 + 12 + 4 = 40 GiB > 32 GiB RAM!
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "iogpu.wired_limit_mb"] {
                return CommandResult(exitCode: 0, stdout: "24576\n", stderr: "")
            }
            if exe == "/usr/bin/which" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        try fs.writeString(try LocalAIGPUWiredLimitRule.plistContent(limitMiB: 24576), toPath: LocalAIGPUWiredLimitRule.launchDaemonPath)

        let report = HostMemoryBudget.inspect(hardware: studio32Hardware, fs: fs, runner: runner, plannedGPUWiredLimitMiB: 24576)
        XCTAssertTrue(report.isOvercommitted)
        XCTAssertEqual(report.consumers.count, 3)
        XCTAssertEqual(report.totalReservedMiB, 24576 + 12288 + 4096)
        XCTAssertTrue(report.warningSummary?.contains("Docker Desktop VM") == true)
        XCTAssertTrue(report.warningSummary?.contains("Gradle JVM heap") == true)

        // Both LocalAIGPUWiredLimitRule and ContainerRuntimeAuditRule must surface the cross-module warning!
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .agentic, enabledModules: [.localAI, .containers, .jvmMobile])
        let gpuAudit = LocalAIGPUWiredLimitRule().audit(context: ctx)
        XCTAssertEqual(gpuAudit.status, .warning)
        XCTAssertTrue(gpuAudit.detail.contains("cross-module RAM budget"))

        let containerAudit = ContainerRuntimeAuditRule().audit(context: ctx)
        XCTAssertEqual(containerAudit.status, .warning)
        XCTAssertTrue(containerAudit.suggestedItems.contains(where: { $0.contains("Combined memory budget") }))
    }

    // MARK: - 7. Non-Interactive Zsh (.zshenv) & SSH Mux Socket-Length / Recursive Include

    func testZshNonInteractiveGuardDetectionInAgentConcurrencyRule() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .agentic, enabledModules: [.agentBudget])

        // Put an early non-interactive return guard at top of ~/.zshrc BEFORE applying.
        try fs.writeString("[[ $- != *i* ]] && return\n", toPath: fs.expandTilde("~/.zshrc"))
        var records: [RevertRecord] = []
        let applied = AgentConcurrencyEnvRule().apply(context: ctx, dryRun: false, records: &records)
        XCTAssertEqual(applied.status, .applied)

        // Audit must warn that ~/.zshrc exits early before the devmac block!
        let auditWarn = AgentConcurrencyEnvRule().audit(context: ctx)
        XCTAssertEqual(auditWarn.status, .warning)
        XCTAssertTrue(auditWarn.detail.contains("exits early for non-interactive shells"))
        XCTAssertTrue(auditWarn.remediation?.contains(".zshenv") == true)

        // Once ~/.zshenv sources ~/.config/devmac/env.zsh, audit becomes cleanly .configured!
        try fs.writeString("[ -f \"$HOME/.config/devmac/env.zsh\" ] && . \"$HOME/.config/devmac/env.zsh\"\n", toPath: fs.expandTilde("~/.zshenv"))
        let auditClean = AgentConcurrencyEnvRule().audit(context: ctx)
        XCTAssertEqual(auditClean.status, .configured)
        XCTAssertFalse(auditClean.detail.contains("source ~/.config/devmac/env.zsh from ~/.zshenv"))
    }

    func testSSHMuxSocketLengthGuardAndRecursiveIncludeIgnoreUnknown() throws {
        // 1. Socket path resolution across normal, boundary (38-40 bytes), and too-long (>40 bytes) $HOME paths.
        XCTAssertEqual(
            NetSSHMuxRule.resolveControlPath(homeDirectory: "/Users/dev"),
            .ok(configValue: "~/.ssh/cm-%C", estimatedMaxBytes: 10 + 9 + 57)
        )
        let boundaryHome = "/Users/" + String(repeating: "a", count: 32) // 39 bytes -> ~/.ssh/cm-%C is 105 (>103), ~/.ssh/%C is 102 (<=103)
        XCTAssertEqual(
            NetSSHMuxRule.resolveControlPath(homeDirectory: boundaryHome),
            .ok(configValue: "~/.ssh/%C", estimatedMaxBytes: 39 + 6 + 57)
        )
        let tooLongHome = "/Users/alexander.bartholomew.smith-contractor" // 45 bytes -> 45 + 63 = 108 > 103
        if case .tooLong(let homeBytes, let est, let limit) = NetSSHMuxRule.resolveControlPath(homeDirectory: tooLongHome) {
            XCTAssertEqual(homeBytes, 45)
            XCTAssertEqual(est, 108)
            XCTAssertEqual(limit, 103)
        } else {
            XCTFail("Expected .tooLong for 45-byte home directory")
        }

        // End-to-end: sandbox with too-long homeDirectory refuses to write broken ControlPath!
        let longFS = try SandboxFileSystem(homeSubpath: "very-long-corporate-username-exceeding-sun-path")
        defer { longFS.cleanup() }
        let longCtx = SettingContext(fs: longFS, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .standard, enabledModules: [.netDev])
        XCTAssertEqual(NetSSHMuxRule().audit(context: longCtx).status, .warning)
        var longRecs: [RevertRecord] = []
        XCTAssertEqual(NetSSHMuxRule().apply(context: longCtx, dryRun: false, records: &longRecs).status, .warning)
        XCTAssertFalse(longFS.fileExists(atPath: longFS.expandTilde(NetSSHMuxRule.dropInRelPath)))

        // 2. Recursive `Include config.d/*.conf` (plus cycle!) detects IgnoreUnknown in included sub-file and omits UseKeychain!
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let sshDir = fs.expandTilde("~/.ssh")
        try fs.writeString("Include config.d/*.conf\n", toPath: "\(sshDir)/config", posixPermissions: 0o600)
        try fs.writeString("Include ../config\nIgnoreUnknown SomeCustomOption\n", toPath: "\(sshDir)/config.d/10-custom.conf", posixPermissions: 0o600)

        let ctx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .standard, enabledModules: [.netDev])
        var recs: [RevertRecord] = []
        let applied = NetSSHMuxRule().apply(context: ctx, dryRun: false, records: &recs)
        XCTAssertEqual(applied.status, .applied)

        let dropIn = try fs.readString(atPath: fs.expandTilde(NetSSHMuxRule.dropInRelPath))
        XCTAssertFalse(dropIn.contains("UseKeychain"), "Must omit UseKeychain when an Included file sets a conflicting IgnoreUnknown")
        XCTAssertTrue(dropIn.contains("ControlPath ~/.ssh/cm-%C"))
        XCTAssertEqual(NetSSHMuxRule().audit(context: ctx).status, .configured)
    }
}
