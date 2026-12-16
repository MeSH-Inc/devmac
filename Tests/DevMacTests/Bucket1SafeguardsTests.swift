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
            if exe == "/bin/ps" {
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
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

        // 2. Recursive `Include config.d/*.conf` (plus real OpenSSH relative-to-~/.ssh cycle `Include config`!) detects IgnoreUnknown and omits UseKeychain!
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let sshDir = fs.expandTilde("~/.ssh")
        try fs.writeString("Include config.d/*.conf\n", toPath: "\(sshDir)/config", posixPermissions: 0o600)
        try fs.writeString("Include config\nIgnoreUnknown SomeCustomOption\n", toPath: "\(sshDir)/config.d/10-custom.conf", posixPermissions: 0o600)

        let ctx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .standard, enabledModules: [.netDev])
        var recs: [RevertRecord] = []
        let applied = NetSSHMuxRule().apply(context: ctx, dryRun: false, records: &recs)
        XCTAssertEqual(applied.status, .applied)

        let dropIn = try fs.readString(atPath: fs.expandTilde(NetSSHMuxRule.dropInRelPath))
        XCTAssertFalse(dropIn.contains("UseKeychain"), "Must omit UseKeychain when an Included file sets a conflicting IgnoreUnknown")
        XCTAssertTrue(dropIn.contains("ControlPath ~/.ssh/cm-%C"))
        XCTAssertEqual(NetSSHMuxRule().audit(context: ctx).status, .configured)
    }

    // MARK: - 8. Pre-v0.6.0 Audit Hardening Regressions

    func testTouchIDSudoAutoRemediatesV05ManagedBlockAndAuditsNoTidHazard() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 1. Legacy v0.5.0 devmac-managed sudo_local referencing user-owned Homebrew pam_reattach.so + user line above header
        let legacyV05 = """
        # Custom user comment above devmac block
        # sudo_local: managed by devmac (survives macOS updates)
        auth       optional       /opt/homebrew/lib/pam/pam_reattach.so
        auth       sufficient     pam_tid.so
        """
        try fs.writeString(legacyV05 + "\n", toPath: TouchIDSudoRule.sudoLocalPath)

        // Stage a non-root-owned mock /opt/homebrew/lib/pam/pam_reattach.so (owned by current sandbox uid != 0)
        try fs.writeString("fake-pam\n", toPath: "/opt/homebrew/lib/pam/pam_reattach.so")

        var installedContent: String? = nil
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install"), args.count >= 10 {
                installedContent = try? fs.readString(atPath: args[8])
                if let text = installedContent {
                    try? fs.writeString(text, toPath: args[9])
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .standard, allowSudo: true)

        // Audit must report .needsAction (auto-remediable) instead of leaving users stuck in .warning
        let auditBefore = TouchIDSudoRule().audit(context: ctx)
        XCTAssertEqual(auditBefore.status, .needsAction)
        XCTAssertTrue(auditBefore.suggestedItems.contains(where: { $0.contains("pam_reattach.so") }))

        var recs: [RevertRecord] = []
        let applied = TouchIDSudoRule().apply(context: ctx, dryRun: false, records: &recs)
        XCTAssertEqual(applied.status, .applied)
        XCTAssertTrue(applied.detail.contains("Remediated devmac-managed"))
        XCTAssertFalse(recs.isEmpty)

        let updated = try XCTUnwrap(installedContent)
        XCTAssertTrue(updated.contains("# Custom user comment above devmac block"))
        XCTAssertTrue(updated.contains("pam_tid.so"))
        XCTAssertFalse(updated.contains("/opt/homebrew/lib/pam/pam_reattach.so"))
        XCTAssertEqual(TouchIDSudoRule().audit(context: ctx).status, .configured)

        // 2. Custom user-authored sudo_local WITHOUT pam_tid.so that references an unsafe PAM path must warn & refuse auto-overwrite
        let customUnsafe = "auth optional /opt/homebrew/lib/pam/pam_reattach.so\n"
        try fs.writeString(customUnsafe, toPath: TouchIDSudoRule.sudoLocalPath)
        let customAudit = TouchIDSudoRule().audit(context: ctx)
        XCTAssertEqual(customAudit.status, .warning)
        var customRecs: [RevertRecord] = []
        let customApply = TouchIDSudoRule().apply(context: ctx, dryRun: false, records: &customRecs)
        XCTAssertEqual(customApply.status, .warning)
        XCTAssertTrue(customRecs.isEmpty)
    }

    func testUnquarantineCaseInsensitiveAPFSNestedDirAndPkg() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Case-insensitive APFS broad-path refusals
        for raw in ["/applications", "/SYSTEM/Library", "~/DOWNLOADS", "/volumes/DevSSD", "/opt/homebrew/bin", "~/.cargo"] {
            if case .rejectedBroadPath = UnquarantineGuard.validatePath(raw, fs: fs) {
                // expected
            } else {
                XCTFail("Expected case-insensitive broad-path refusal for '\(raw)'")
            }
        }

        // Plain directory containing an unsigned executable must NOT downgrade to .notCodeObject!
        let bundleDir = fs.expandTilde("~/Downloads/my-cli-release")
        let nestedExec = "\(bundleDir)/bin/helper-tool"
        try fs.writeString("#!/bin/sh\necho hi\n", toPath: nestedExec, posixPermissions: 0o755)

        let dirRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr" {
                return CommandResult(exitCode: 0, stdout: "com.apple.quarantine: 0081;0000;Safari;\n", stderr: "")
            }
            if exe == "/usr/bin/codesign", args.first == "-dv" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "code object is not signed at all\n")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let dirInspect = UnquarantineGuard.inspect(inputPath: bundleDir, canonicalPath: bundleDir, fs: fs, runner: dirRunner)
        XCTAssertEqual(dirInspect.signature, .unsigned)
        XCTAssertTrue(dirInspect.signature.requiresExplicitConfirmation)

        // Plain directory with only non-executable text files -> .notCodeObject
        let textDir = fs.expandTilde("~/Downloads/docs-folder")
        try fs.writeString("hello world\n", toPath: "\(textDir)/readme.txt", posixPermissions: 0o644)
        let textInspect = UnquarantineGuard.inspect(inputPath: textDir, canonicalPath: textDir, fs: fs, runner: dirRunner)
        XCTAssertEqual(textInspect.signature, .notCodeObject)
        XCTAssertFalse(textInspect.signature.requiresExplicitConfirmation)

        // .pkg installer uses pkgutil --check-signature
        let pkgPath = fs.expandTilde("~/Downloads/Tool.pkg")
        try fs.writeString("xar-stub", toPath: pkgPath, posixPermissions: 0o644)
        let signedPkgRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr" {
                return CommandResult(exitCode: 0, stdout: "com.apple.quarantine: 0081;\n", stderr: "")
            }
            if exe == "/usr/sbin/pkgutil", args.first == "--check-signature" {
                return CommandResult(
                    exitCode: 0,
                    stdout: "Package \"Tool.pkg\":\n   Status: signed by a developer certificate issued by Apple for distribution\n   1. Developer ID Installer: Example Corp (TEAMID1234)\n",
                    stderr: ""
                )
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let pkgInspect = UnquarantineGuard.inspect(inputPath: pkgPath, canonicalPath: pkgPath, fs: fs, runner: signedPkgRunner)
        if case .validSigned(let authority) = pkgInspect.signature {
            XCTAssertTrue(authority?.contains("Developer ID Installer") == true)
        } else {
            XCTFail("Expected .validSigned for signed .pkg, got \(pkgInspect.signature)")
        }
        XCTAssertFalse(pkgInspect.signature.requiresExplicitConfirmation)

        let unsignedPkgRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/pkgutil", args.first == "--check-signature" {
                return CommandResult(exitCode: 1, stdout: "   Status: no signature\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let unsignedPkg = UnquarantineGuard.inspect(inputPath: pkgPath, canonicalPath: pkgPath, fs: fs, runner: unsignedPkgRunner)
        XCTAssertEqual(unsignedPkg.signature, .unsigned)
        XCTAssertTrue(unsignedPkg.signature.requiresExplicitConfirmation)
    }

    func testStorageGCManagedEnvActiveBrewRbNodePnpmAndBashScript() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 1. Bash-preferred GC script relaxes nounset (`set +u` ... `set -u`), prefers env.sh, and matches Node pnpm.cjs/.mjs
        let bashScript = StorageGCAgentRule.renderGCScript(logPath: fs.expandTilde(StorageGCAgentRule.logRelPath), preferredShell: .bash)
        XCTAssertTrue(bashScript.contains("set +u"))
        let envShRange = try XCTUnwrap(bashScript.range(of: "env.sh"))
        let envZshRange = try XCTUnwrap(bashScript.range(of: "env.zsh"))
        XCTAssertLessThan(envShRange.lowerBound, envZshRange.lowerBound)
        XCTAssertTrue(bashScript.contains("[p]npm(\\.[cm]?js)?"))

        // 2. Managed caches env in env.zsh resolves mount-aware external vs local fallback
        let extRoot = "/Volumes/FastSSD/devmac-cache.noindex"
        let localRoot = fs.expandTilde("~/DevBuild.noindex/cache")
        try fs.createDirectory(atPath: extRoot)
        let cachesBody = RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_CACHE_ROOT",
            externalRoot: extRoot,
            localFallbackRoot: localRoot,
            exports: [("UV_CACHE_DIR", "uv"), ("HOMEBREW_CACHE", "homebrew")],
            extraStaticExports: [("UV_LINK_MODE", "clone")],
            for: .zsh
        )
        let envZshContent = ManagedBlock.upsert(section: "caches", body: cachesBody, in: "")
        try fs.writeString(envZshContent, toPath: fs.expandTilde("~/.config/devmac/env.zsh"))

        let resolvedMounted = StorageGCManager.resolveManagedCacheEnvironment(fs: fs, preferredShell: .zsh, baseEnvironment: [:])
        XCTAssertEqual(resolvedMounted["UV_CACHE_DIR"], "\(extRoot)/uv")
        XCTAssertEqual(resolvedMounted["HOMEBREW_CACHE"], "\(extRoot)/homebrew")
        XCTAssertEqual(resolvedMounted["UV_LINK_MODE"], "clone")

        // When external volume is unplugged, resolves to local fallback
        try fs.removeItem(atPath: extRoot)
        let resolvedUnplugged = StorageGCManager.resolveManagedCacheEnvironment(fs: fs, preferredShell: .zsh, baseEnvironment: [:])
        XCTAssertEqual(resolvedUnplugged["UV_CACHE_DIR"], "\(localRoot)/uv")
        XCTAssertEqual(resolvedUnplugged["HOMEBREW_CACHE"], "\(localRoot)/homebrew")

        // 3. Active brew.rb (Ruby) and pnpm.cjs (Node) detected via `ps -axo args=` while uv runs with managed env
        // Also verify non-UTF-8 prior log bytes are preserved cleanly when appending!
        let logPath = fs.expandTilde(StorageGCAgentRule.logRelPath)
        let rawPrior = Data([0xFF, 0xFE, 0x0A])
        try fs.writeData(rawPrior, toPath: logPath)

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", let bin = args.first {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/\(bin)\n", stderr: "")
            }
            if exe == "/bin/ps", args == ["-axo", "comm="] {
                return CommandResult(exitCode: 0, stdout: "ruby\nnode\n", stderr: "")
            }
            if exe == "/bin/ps", args == ["-axo", "args="] {
                return CommandResult(
                    exitCode: 0,
                    stdout: """
                    /opt/homebrew/Library/Homebrew/vendor/portable-ruby/current/bin/ruby -W0 -- /opt/homebrew/Library/Homebrew/brew.rb install ripgrep
                    /opt/homebrew/bin/node /Users/dev/.local/share/pnpm/pnpm.cjs install
                    /usr/bin/grep -Eq pnpm /tmp/log
                    """,
                    stderr: ""
                )
            }
            return CommandResult(exitCode: 0, stdout: "Pruned 0 files\n", stderr: "")
        }

        let summary = StorageGCManager.run(
            fs: fs,
            runner: runner,
            dryRun: false,
            includeExtended: true,
            preferredShell: .zsh,
            baseEnvironment: [:]
        )
        let uvTask = summary.tasks.first(where: { $0.command == "uv cache prune" })
        let pnpmTask = summary.tasks.first(where: { $0.command == "pnpm store prune" })
        let brewTask = summary.tasks.first(where: { $0.command.hasPrefix("brew cleanup") })
        XCTAssertEqual(uvTask?.status, "ran")
        XCTAssertEqual(pnpmTask?.status, "skipped")
        XCTAssertEqual(brewTask?.status, "skipped")

        let uvCall = runner.calls.first(where: { $0.executable == "/opt/homebrew/bin/uv" })
        XCTAssertEqual(uvCall?.environment?["UV_CACHE_DIR"], "\(localRoot)/uv")

        let finalLogData = try fs.readData(atPath: logPath)
        XCTAssertEqual(finalLogData.prefix(3), rawPrior, "Non-UTF-8 prior log bytes must be preserved on append")
        XCTAssertGreaterThan(finalLogData.count, rawPrior.count)
    }

    func testLocalAIGPUOvercommitBlocksAutoRaiseAllowsOverrideExactPlistAndNegativeHeadroom() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let dockerSettings = fs.expandTilde("~/Library/Group Containers/group.com.docker/settings-store.json")
        try fs.writeString("{\"MemoryMiB\": 16384}\n", toPath: dockerSettings)
        try fs.writeString("org.gradle.jvmargs=-Xmx4096m\n", toPath: fs.expandTilde("~/.gradle/gradle.properties"))

        // 1. Negative headroom phrasing (24 + 16 + 4 = 44 GiB on 32 GiB host -> exceeds by 12 GiB, never "-12 GiB")
        let budget = HostMemoryBudget.inspect(hardware: studio32Hardware, fs: fs, runner: MockCommandRunner(), plannedGPUWiredLimitMiB: 24576)
        XCTAssertTrue(budget.isOvercommitted)
        XCTAssertTrue(budget.warningSummary?.contains("exceeds 32 GiB RAM by 12 GiB") == true)
        XCTAssertFalse(budget.warningSummary?.contains("-") == true)

        // 2. First-time apply without --gpu-wired-gb MUST hold automatic raise with .warning (both dry-run and live)
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "iogpu.wired_limit_mb"] {
                return CommandResult(exitCode: 0, stdout: "0\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let ctxAuto = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .agentic, allowSudo: true, enabledModules: [.localAI, .containers, .jvmMobile])
        XCTAssertEqual(LocalAIGPUWiredLimitRule().audit(context: ctxAuto).status, .warning)
        var autoRecs: [RevertRecord] = []
        XCTAssertEqual(LocalAIGPUWiredLimitRule().apply(context: ctxAuto, dryRun: true, records: &autoRecs).status, .warning)
        XCTAssertEqual(LocalAIGPUWiredLimitRule().apply(context: ctxAuto, dryRun: false, records: &autoRecs).status, .warning)
        XCTAssertTrue(autoRecs.isEmpty)
        XCTAssertFalse(runner.calls.contains(where: { $0.executable == "/usr/bin/sudo" }))

        // 3. Explicit --gpu-wired-gb override proceeds with warning note
        let ctxExplicit = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .agentic, gpuWiredLimitGiB: 16, allowSudo: true, enabledModules: [.localAI, .containers, .jvmMobile])
        XCTAssertEqual(LocalAIGPUWiredLimitRule().audit(context: ctxExplicit).status, .needsAction)
        var expRecs: [RevertRecord] = []
        let expDry = LocalAIGPUWiredLimitRule().apply(context: ctxExplicit, dryRun: true, records: &expRecs)
        XCTAssertEqual(expDry.status, .wouldApply)
        XCTAssertTrue(expDry.detail.contains("Cross-module RAM warning"))

        // 4. Exact plist matching: 245760 must NOT falsely match target 24576!
        try fs.writeString(try LocalAIGPUWiredLimitRule.plistContent(limitMiB: 245760), toPath: LocalAIGPUWiredLimitRule.launchDaemonPath)
        try fs.removeItem(atPath: dockerSettings)
        try fs.removeItem(atPath: fs.expandTilde("~/.gradle/gradle.properties"))
        let exactRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "iogpu.wired_limit_mb"] {
                return CommandResult(exitCode: 0, stdout: "24576\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let cleanCtx = SettingContext(fs: fs, runner: exactRunner, hardware: studio32Hardware, profile: .agentic, enabledModules: [.localAI])
        XCTAssertEqual(LocalAIGPUWiredLimitRule().audit(context: cleanCtx).status, .needsAction)
    }

    func testMultiKeyDefaultsSkipAlreadySetKeysAndXcodeMDMAndUnknownTM() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 1. DesktopFinderRule skips AppleShowAllExtensions when already true (only 2 writes/records, not 3)
        let finderRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args == ["read", "NSGlobalDomain", "AppleShowAllExtensions"] {
                return CommandResult(exitCode: 0, stdout: "1\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args == ["read-type", "NSGlobalDomain", "AppleShowAllExtensions"] {
                return CommandResult(exitCode: 0, stdout: "Type is boolean\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args.first == "read" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let finderCtx = SettingContext(fs: fs, runner: finderRunner, hardware: studio32Hardware, profile: .standard, enabledModules: [.desktopQoL])
        var finderRecs: [RevertRecord] = []
        let finderOut = DesktopFinderRule().apply(context: finderCtx, dryRun: false, records: &finderRecs)
        XCTAssertEqual(finderOut.status, .applied)
        XCTAssertEqual(finderRecs.count, 2, "Must only record/write keys that actually changed")
        XCTAssertFalse(finderRecs.contains(where: { $0.payload["key"] == "AppleShowAllExtensions" }))

        // 2. XcodeDerivedDataRule: when IDECustomDerivedDataLocation is MDM-forced, apply writes only ShowBuildOperationDuration with accurate detail
        let mdmRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args.first == "read" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        mdmRunner.forcedPreferences.insert("com.apple.dt.Xcode::IDECustomDerivedDataLocation")
        let mdmCtx = SettingContext(fs: fs, runner: mdmRunner, hardware: studio32Hardware, profile: .standard, enabledModules: [.xcode])
        var mdmRecs: [RevertRecord] = []
        let mdmOut = XcodeDerivedDataRule().apply(context: mdmCtx, dryRun: false, records: &mdmRecs)
        XCTAssertEqual(mdmOut.status, .applied)
        XCTAssertFalse(mdmOut.detail.contains("Configured Xcode DerivedData"), "Must not claim DerivedData moved when skipped due to MDM")
        XCTAssertTrue(mdmOut.detail.contains("IDECustomDerivedDataLocation"))
        XCTAssertEqual(mdmRecs.count, 1)

        // 3. XcodeDerivedDataRule: when defaults are already configured and tmutil isexcluded errors, fail without rewriting defaults!
        let ddTarget = XcodeDerivedDataRule.targetDerivedDataPath(context: mdmCtx)
        try fs.createDirectory(atPath: fs.expandTilde("~/Library/Developer/Xcode/DerivedData"))
        let tmFailRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args == ["read", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation"] {
                return CommandResult(exitCode: 0, stdout: "\(ddTarget)\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args == ["read-type", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation"] {
                return CommandResult(exitCode: 0, stdout: "Type is string\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args == ["read", "com.apple.dt.Xcode", "ShowBuildOperationDuration"] {
                return CommandResult(exitCode: 0, stdout: "1\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args == ["read-type", "com.apple.dt.Xcode", "ShowBuildOperationDuration"] {
                return CommandResult(exitCode: 0, stdout: "Type is boolean\n", stderr: "")
            }
            if exe == "/usr/bin/tmutil", args.first == "isexcluded" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "tmutil probe failed")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let tmCtx = SettingContext(fs: fs, runner: tmFailRunner, hardware: studio32Hardware, profile: .standard, enabledModules: [.xcode])
        var tmRecs: [RevertRecord] = []
        let tmOut = XcodeDerivedDataRule().apply(context: tmCtx, dryRun: false, records: &tmRecs)
        XCTAssertEqual(tmOut.status, .failed)
        XCTAssertTrue(tmRecs.isEmpty)
        XCTAssertFalse(tmFailRunner.calls.contains(where: { $0.executable == "/usr/bin/defaults" && $0.arguments.first == "write" }))
    }

    func testSSHMuxIncludeEqualsQuotedSpacesDropInPermsAndTabZshrcGuard() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 1. Include="my dir/custom.conf" with `=` and quoted spaces
        let sshDir = fs.expandTilde("~/.ssh")
        try fs.writeString("Include=\"my dir/custom.conf\"\n", toPath: "\(sshDir)/config", posixPermissions: 0o600)
        try fs.writeString("IgnoreUnknown OnlyFoo\n", toPath: "\(sshDir)/my dir/custom.conf", posixPermissions: 0o600)
        let ctx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .standard, enabledModules: [.netDev])
        var recs: [RevertRecord] = []
        XCTAssertEqual(NetSSHMuxRule().apply(context: ctx, dryRun: false, records: &recs).status, .applied)
        let dropInPath = fs.expandTilde(NetSSHMuxRule.dropInRelPath)
        XCTAssertFalse((try fs.readString(atPath: dropInPath)).contains("UseKeychain"))

        // 2. Group-writable ssh_mux.conf must trigger .warning in audit
        try fs.writeString(try fs.readString(atPath: dropInPath), toPath: dropInPath, posixPermissions: 0o664)
        let permAudit = NetSSHMuxRule().audit(context: ctx)
        XCTAssertEqual(permAudit.status, .warning)
        XCTAssertTrue(permAudit.detail.contains("ssh_mux.conf"))

        // 3. Long-home host with legacy v0.5.0 ssh_mux.conf gets cleanup guidance
        let longFS = try SandboxFileSystem(homeSubpath: "very-long-corporate-username-exceeding-sun-path")
        defer { longFS.cleanup() }
        try longFS.writeString("Host *\n  ControlPath ~/.ssh/cm-%C\n", toPath: longFS.expandTilde(NetSSHMuxRule.dropInRelPath))
        let longCtx = SettingContext(fs: longFS, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .standard, enabledModules: [.netDev])
        let longAudit = NetSSHMuxRule().audit(context: longCtx)
        XCTAssertEqual(longAudit.status, .warning)
        XCTAssertTrue(longAudit.detail.contains("devmac revert"))

        // 4. Tab-indented `[[ -o interactive ]] || return` in ~/.zshrc detected on initial AgentConcurrencyEnvRule.apply
        try fs.writeString("\t[[ -o interactive ]] || return\n", toPath: fs.expandTilde("~/.zshrc"))
        let agentCtx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .agentic, enabledModules: [.agentBudget])
        var agentRecs: [RevertRecord] = []
        let agentApply = AgentConcurrencyEnvRule().apply(context: agentCtx, dryRun: false, records: &agentRecs)
        XCTAssertEqual(agentApply.status, .applied)
        XCTAssertTrue(agentApply.detail.contains("~/.zshenv"), "Initial apply should immediately surface .zshenv note when ~/.zshrc returns early")
    }

    // MARK: - 9. Opus + Astra 6.3 Pre-Bump Audit Regressions

    func testTouchIDSudoRevertRefusesUnsafeBackupAndContiguousStanzaAndStackedDryRunKey() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 1. Remediating legacy v0.5.0 sudo_local and then running `devmac revert` must NOT reinstall /opt/homebrew pam_reattach.so!
        let legacyV05 = """
        # sudo_local: managed by devmac (survives macOS updates)
        auth       optional       /opt/homebrew/lib/pam/pam_reattach.so
        auth       sufficient     pam_tid.so
        """
        try fs.writeString(legacyV05 + "\n", toPath: TouchIDSudoRule.sudoLocalPath)
        try fs.writeString("fake-pam\n", toPath: "/opt/homebrew/lib/pam/pam_reattach.so")

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install"), args.count >= 10 {
                if let data = try? fs.readData(atPath: args[8]) {
                    try? fs.writeData(data, toPath: args[9])
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .standard, allowSudo: true)
        let applySummary = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["security.touchid-sudo"])
        XCTAssertEqual(applySummary.outcomes.first?.status, .applied)
        let receiptPath = try XCTUnwrap(applySummary.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: receiptPath)

        // Stacked dry-run target keys must include /etc/pam.d/sudo_local when a revert would proceed (DM-20).
        let syntheticDrySummary = RevertSummary(
            dryRun: true,
            receiptID: receipt.id,
            outcomes: [
                ActionOutcome(ruleID: "security.touchid-sudo", title: "Restore", status: .wouldApply, detail: "Would restore", revertDisposition: .wouldRevert, recordIndex: 0),
            ]
        )
        XCTAssertTrue(DevMacEngine.dryRunTargetKeys(for: syntheticDrySummary, receipt: receipt).contains("file:\(TouchIDSudoRule.sudoLocalPath)"))

        // Reverting the remediation receipt must refuse to put the unsafe Homebrew line back into /etc/pam.d/sudo_local!
        let revertDry = DevMacEngine.revert(receipt: receipt, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: true)
        XCTAssertEqual(revertDry.outcomes.first?.revertDisposition, RevertDisposition.conflict)
        let revertLive = DevMacEngine.revert(receipt: receipt, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(revertLive.outcomes.first?.revertDisposition, RevertDisposition.conflict)
        let liveAfterRevert = try fs.readString(atPath: TouchIDSudoRule.sudoLocalPath)
        XCTAssertFalse(liveAfterRevert.contains("/opt/homebrew/lib/pam/pam_reattach.so"))
        XCTAssertTrue(liveAfterRevert.contains("pam_tid.so"))

        // 2. DM-13: Admin-authored PAM line AFTER `pam_tid.so` must NOT be treated as devmac-managed!
        let mixedAdmin = """
        # sudo_local: managed by devmac (survives macOS updates)
        auth       sufficient     pam_tid.so
        auth       optional       /opt/custom/missing/pam_reattach.so
        """
        try fs.writeString(mixedAdmin + "\n", toPath: TouchIDSudoRule.sudoLocalPath)
        XCTAssertEqual(TouchIDSudoRule().audit(context: ctx).status, .warning)
    }

    func testUnquarantineUntrustedCertArchivesFirmlinkAndUnknownProbe() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Opus P2-2: /System/Volumes/Data firmlink prefix and other users' Downloads are rejected
        for raw in ["/System/Volumes/Data/Users/alice/Downloads", "/Users/otheruser/Downloads", "/System/Volumes/Data/Applications"] {
            if case .rejectedBroadPath = UnquarantineGuard.validatePath(raw, fs: fs) {
                // expected
            } else {
                XCTFail("Expected broad-path refusal for '\(raw)'")
            }
        }

        // Opus P1-2: Self-signed / Apple Development certificate requires explicit confirmation (.untrustedSigned)
        let toolPath = fs.expandTilde("~/Downloads/selfsigned-cli")
        try fs.writeString("#!/bin/sh\n", toPath: toolPath, posixPermissions: 0o755)
        let selfSignedRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr", args.first == "-p" {
                return CommandResult(exitCode: 0, stdout: "0081;\n", stderr: "")
            }
            if exe == "/usr/bin/codesign", args.first == "-dv" {
                return CommandResult(exitCode: 0, stdout: "", stderr: "Authority=Self-Signed Local Cert\n")
            }
            if exe == "/usr/bin/codesign", args.first == "--verify" {
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let selfInsp = UnquarantineGuard.inspect(inputPath: toolPath, canonicalPath: toolPath, fs: fs, runner: selfSignedRunner)
        XCTAssertEqual(selfInsp.signature, .untrustedSigned(authority: "Self-Signed Local Cert"))
        XCTAssertTrue(selfInsp.signature.requiresExplicitConfirmation)

        // Apple system binary leaf authority (`macOS Software Signing`) passes as .validSigned
        let macOSSignedRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr", args.first == "-p" { return CommandResult(exitCode: 0, stdout: "0081;\n", stderr: "") }
            if exe == "/usr/bin/codesign", args.first == "-dv" { return CommandResult(exitCode: 0, stdout: "", stderr: "Authority=macOS Software Signing\nAuthority=Apple Root CA\n") }
            if exe == "/usr/bin/codesign", args.first == "--verify" { return CommandResult(exitCode: 0, stdout: "", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let macOSInsp = UnquarantineGuard.inspect(inputPath: toolPath, canonicalPath: toolPath, fs: fs, runner: macOSSignedRunner)
        XCTAssertEqual(macOSInsp.signature, .validSigned(authority: "macOS Software Signing"))
        XCTAssertFalse(macOSInsp.signature.requiresExplicitConfirmation)

        // Opus P1-2: Archives (.zip) and unsigned disk images (.dmg) require explicit confirmation
        let zipPath = fs.expandTilde("~/Downloads/release.zip")
        try fs.writeString("PK\u{03}\u{04}", toPath: zipPath, posixPermissions: 0o644)
        let zipInsp = UnquarantineGuard.inspect(inputPath: zipPath, canonicalPath: zipPath, fs: fs, runner: selfSignedRunner)
        XCTAssertEqual(zipInsp.signature, .archiveContainer(kind: "zip"))
        XCTAssertTrue(zipInsp.signature.requiresExplicitConfirmation)

        let dmgPath = fs.expandTilde("~/Downloads/App.dmg")
        try fs.writeString("dmg-stub", toPath: dmgPath, posixPermissions: 0o644)
        let unsignedDmgRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr", args.first == "-p" { return CommandResult(exitCode: 0, stdout: "0081;\n", stderr: "") }
            if exe == "/usr/bin/codesign", args.first == "-dv" { return CommandResult(exitCode: 1, stdout: "", stderr: "code object is not signed at all\n") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let dmgInsp = UnquarantineGuard.inspect(inputPath: dmgPath, canonicalPath: dmgPath, fs: fs, runner: unsignedDmgRunner)
        XCTAssertEqual(dmgInsp.signature, .archiveContainer(kind: "dmg"))
        XCTAssertTrue(dmgInsp.signature.requiresExplicitConfirmation)

        // Opus P1-2: pkgutil untrusted certificate -> .untrustedSigned
        let pkgPath = fs.expandTilde("~/Downloads/SelfSigned.pkg")
        try fs.writeString("xar", toPath: pkgPath, posixPermissions: 0o644)
        let untrustedPkgRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr", args.first == "-p" { return CommandResult(exitCode: 0, stdout: "0081;\n", stderr: "") }
            if exe == "/usr/sbin/pkgutil", args.first == "--check-signature" {
                return CommandResult(exitCode: 0, stdout: "   Status: signed by untrusted certificate\n   1. Rogue Cert\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let pkgInsp = UnquarantineGuard.inspect(inputPath: pkgPath, canonicalPath: pkgPath, fs: fs, runner: untrustedPkgRunner)
        XCTAssertEqual(pkgInsp.signature, .untrustedSigned(authority: "Rogue Cert"))
        XCTAssertTrue(pkgInsp.signature.requiresExplicitConfirmation)

        // DM-14: xattr permission error surfaces as .unknown (never .absent!)
        let permErrRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xattr" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "xattr: [Errno 13] Permission denied")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let errInsp = UnquarantineGuard.inspect(inputPath: zipPath, canonicalPath: zipPath, fs: fs, runner: permErrRunner)
        if case .unknown(let detail) = errInsp.quarantineStatus {
            XCTAssertTrue(detail.contains("Permission denied"))
        } else {
            XCTFail("Expected .unknown quarantine status on xattr permission failure, got \(errInsp.quarantineStatus)")
        }
    }

    func testCoalescedWriteRejectsInterveningEditAndPausedOverlapAndPmsetMDMRevertConflicts() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 1. DM-01: Intervening user edit between two rules writing the same managed file aborts instead of discarding the edit on revert!
        let envPath = fs.expandTilde("~/.config/devmac/env.zsh")
        let ctx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .standard)
        var recs: [RevertRecord] = []
        try RuleHelpers.writeManagedFile(
            ruleID: "rule.one",
            path: envPath,
            content: "# >>> devmac:one >>>\nexport ONE=1\n# <<< devmac:one <<<\n",
            managedSection: "one",
            summary: "Write env.zsh",
            context: ctx,
            records: &recs
        )
        // Simulate external user edit before rule 2 writes the same file
        try fs.writeString((try fs.readString(atPath: envPath)) + "export MY_SECRET=keep\n", toPath: envPath)
        XCTAssertThrowsError(try RuleHelpers.writeManagedFile(
            ruleID: "rule.two",
            path: envPath,
            content: (try fs.readString(atPath: envPath)) + "# >>> devmac:two >>>\nexport TWO=2\n# <<< devmac:two <<<\n",
            managedSection: "two",
            summary: "Write env.zsh",
            context: ctx,
            records: &recs
        ))

        // 2. DM-04: Active `ext pause` for Xcode blocks `devmac apply --only xcode.derived-data` so paused fallback is not stranded!
        let paused = ExternalPausedState(
            volumePath: "/Volumes/DriveA",
            xcodeDerivedData: "/Volumes/DriveA/devmac-build.noindex/xcode/DerivedData",
            xcodeDerivedDataFallback: fs.expandTilde("~/DevBuild.noindex/DerivedData"),
            pausedAtISO8601: "2026-12-15T00:00:00Z"
        )
        try fs.writeData(try JSONEncoder().encode(paused), toPath: ExternalOffloadManager.pausedStatePath(fs: fs))
        let pauseCtx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .standard, externalVolumePath: "/Volumes/DriveB", enabledModules: [.xcode, .extVolume])
        let pauseApply = try DevMacEngine.apply(context: pauseCtx, dryRun: true, onlyIDs: ["xcode.derived-data"])
        XCTAssertEqual(pauseApply.outcomes.first?.status, .warning)
        XCTAssertTrue(pauseApply.outcomes.first?.detail.contains("devmac ext resume") == true)

        // 3. DM-07: pmsetRestore preserves manual post-apply user edits as .conflict!
        let pmsetRec = RevertRecord(
            ruleID: "power.ac-awake",
            kind: .pmsetRestore,
            summary: "Restore AC Power pmset",
            payload: [
                "scope": "-c",
                "sleep": "1",
                "applied_sleep": "0",
                "displaysleep": "10",
                "applied_displaysleep": "30",
            ]
        )
        let pmsetReceipt = StateReceipt(
            id: "test-pmset",
            createdAtISO8601: "2026-12-15T00:00:00Z",
            profile: .standard,
            role: .workstation,
            enabledModules: [.workstation],
            macOSVersion: "15.0",
            backupDirectory: fs.expandTilde("~/.config/devmac/backups/test-pmset"),
            records: [pmsetRec]
        )
        let pmsetRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/pmset", args == ["-g", "custom"] {
                // User manually changed displaysleep from 30 -> 15 after apply; sleep is still 0.
                return CommandResult(exitCode: 0, stdout: "AC Power:\n sleep 0\n displaysleep 15\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let pmsetRev = DevMacEngine.revert(receipt: pmsetReceipt, receiptPath: fs.expandTilde("~/.config/devmac/receipts/test-pmset.json"), fs: fs, runner: pmsetRunner, allowSudo: true, dryRun: false)
        XCTAssertEqual(pmsetRev.outcomes.first?.revertDisposition, RevertDisposition.conflict)
        let pmsetCall = pmsetRunner.calls.first(where: { $0.executable == "/usr/bin/sudo" && $0.arguments.contains("/usr/bin/pmset") })
        XCTAssertTrue(pmsetCall?.arguments.contains("sleep") == true)
        XCTAssertFalse(pmsetCall?.arguments.contains("displaysleep") == true, "Must not overwrite manually edited displaysleep=15")

        // 4. DM-08: defaultsRestore returns .conflict when preference became MDM-managed after apply
        let defRec = RevertRecord(
            ruleID: "desktop.key-repeat",
            kind: .defaultsRestore,
            summary: "Restore key repeat",
            payload: [
                "domain": "NSGlobalDomain",
                "key": "ApplePressAndHoldEnabled",
                "type": "bool",
                "prior": "__ABSENT__",
                "appliedValue": "false",
            ]
        )
        let defReceipt = StateReceipt(
            id: "test-mdm-rev",
            createdAtISO8601: "2026-12-15T00:00:00Z",
            profile: .standard,
            role: .laptop,
            enabledModules: [.desktopQoL],
            macOSVersion: "15.0",
            backupDirectory: fs.expandTilde("~/.config/devmac/backups/test-mdm-rev"),
            records: [defRec]
        )
        let mdmRevRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args == ["read", "NSGlobalDomain", "ApplePressAndHoldEnabled"] {
                return CommandResult(exitCode: 0, stdout: "0\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args == ["read-type", "NSGlobalDomain", "ApplePressAndHoldEnabled"] {
                return CommandResult(exitCode: 0, stdout: "Type is boolean\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        mdmRevRunner.forcedPreferences.insert("NSGlobalDomain::ApplePressAndHoldEnabled")
        let mdmRev = DevMacEngine.revert(receipt: defReceipt, receiptPath: fs.expandTilde("~/.config/devmac/receipts/test-mdm-rev.json"), fs: fs, runner: mdmRevRunner, allowSudo: true, dryRun: false)
        XCTAssertEqual(mdmRev.outcomes.first?.revertDisposition, RevertDisposition.conflict)
    }

    func testSelectedRuleGPUBudgetRevertValidationGCLockfNestedSSHGlobAndZdotdir() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // 1. DM-09: `audit --only local-ai.gpu-wired-limit,jvm.gradle-tuning` includes planned Gradle heap in GPU budget even without `.jvmMobile` module!
        let gpuRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "iogpu.wired_limit_mb"] {
                return CommandResult(exitCode: 0, stdout: "0\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let gpuCtx = SettingContext(fs: fs, runner: gpuRunner, hardware: studio32Hardware, profile: .standard, enabledModules: [])
        let gpuAudit = DevMacEngine.audit(context: gpuCtx, onlyIDs: ["local-ai.gpu-wired-limit", "jvm.gradle-tuning"])
        let gpuItem = try XCTUnwrap(gpuAudit.items.first(where: { $0.metadata.id == "local-ai.gpu-wired-limit" }))
        XCTAssertEqual(gpuItem.status, .warning, "24 GiB GPU + 4 GiB planned Gradle on 32 GiB Mac leaves only 4 GiB (< 8 GiB floor) and must warn")

        // 2. DM-10: Ambiguous `devmac revert` invocations are rejected loudly by CLIParser
        XCTAssertThrowsError(try CLIParser.parse(["revert", "--all", "--receipt", "/tmp/a.json"]))
        XCTAssertThrowsError(try CLIParser.parse(["revert", "--only", "desktop.finder"]))
        XCTAssertThrowsError(try CLIParser.parse(["revert", "--skip", "desktop.finder"]))
        XCTAssertThrowsError(try CLIParser.parse(["revert", "some-receipt.json"]))

        // 3. DM-11: Per-tool fresh busy check in StorageGCManager (pnpm starts DURING uv prune) + lockf serialization in devmac-gc.sh!
        var uvFinished = false
        let gcRunner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", let bin = args.first {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/\(bin)\n", stderr: "")
            }
            if exe == "/opt/homebrew/bin/uv" {
                uvFinished = true
                return CommandResult(exitCode: 0, stdout: "Pruned\n", stderr: "")
            }
            if exe == "/bin/ps", args == ["-axo", "comm="] {
                return CommandResult(exitCode: 0, stdout: uvFinished ? "/opt/homebrew/bin/pnpm\n" : "/bin/zsh\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let gcSummary = StorageGCManager.run(fs: fs, runner: gcRunner, dryRun: false, baseEnvironment: [:])
        XCTAssertEqual(gcSummary.tasks.first(where: { $0.command == "uv cache prune" })?.status, "ran")
        XCTAssertEqual(gcSummary.tasks.first(where: { $0.command == "pnpm store prune" })?.status, "skipped")

        // Real behavioral test: hold DevMacProcessLock and execute rendered devmac-gc.sh under /bin/bash -> must skip cleanly without writing log!
        let lockPath = DevMacProcessLock.defaultLockPath(fs: fs)
        let lock = try DevMacProcessLock.acquire(atPath: lockPath, command: "test-gc-lock")
        defer { lock.release() }
        let gcLogPath = fs.expandTilde(StorageGCAgentRule.logRelPath)
        try? fs.removeItem(atPath: gcLogPath)
        let gcScriptPath = fs.expandTilde(StorageGCAgentRule.scriptRelPath)
        try fs.writeString(StorageGCAgentRule.renderGCScript(logPath: gcLogPath) + "\n", toPath: gcScriptPath, posixPermissions: 0o755)
        let bashRes = LiveCommandRunner().run("/bin/bash", arguments: [gcScriptPath], environment: ["HOME": fs.homeDirectory], timeoutSeconds: 10.0)
        XCTAssertEqual(bashRes.exitCode, 0)
        XCTAssertFalse(fs.fileExists(atPath: gcLogPath), "Locked devmac-gc.sh must exit cleanly without writing/rotating gc.log")

        // 4. DM-12: Multi-component SSH Include glob (`Include teams/*/config`) resolves and omits UseKeychain
        let sshDir = fs.expandTilde("~/.ssh")
        try fs.writeString("Include teams/*/config\n", toPath: "\(sshDir)/config", posixPermissions: 0o600)
        try fs.writeString("IgnoreUnknown CustomOpt\n", toPath: "\(sshDir)/teams/platform/config", posixPermissions: 0o600)
        XCTAssertTrue(NetSSHMuxRule.hasConflictingIgnoreUnknown(rootConfigPath: "\(sshDir)/config", rootConfigText: "Include teams/*/config\n", fs: fs))

        // 5. Opus P2-5 + DM-15: ZDOTDIR resolution + negative .zshenv non-source reference test
        let customZdot = fs.expandTilde("~/.config/zsh")
        try fs.writeString("export ZDOTDIR=\"$HOME/.config/zsh\"\n[ -f \"$HOME/.config/devmac/env.zsh\" ] # comment only, never sources!\n", toPath: fs.expandTilde("~/.zshenv"))
        XCTAssertEqual(RuleHelpers.resolveZshConfigDirectory(fs: fs), customZdot)
        let zdotCtx = SettingContext(fs: fs, runner: MockCommandRunner(), hardware: studio32Hardware, profile: .agentic, enabledModules: [.agentBudget])
        XCTAssertEqual(zdotCtx.shellRCFile, "\(customZdot)/.zshrc")
        try fs.writeString("[[ -o interactive ]] || return\n", toPath: "\(customZdot)/.zshrc")
        var zRecs: [RevertRecord] = []
        XCTAssertEqual(AgentConcurrencyEnvRule().apply(context: zdotCtx, dryRun: false, records: &zRecs).status, .applied)
        XCTAssertEqual(RuleHelpers.inspectZshNonInteractiveEnv(context: zdotCtx), .earlyReturnInZshrc(lineNumber: 1))
    }

    // MARK: - 10. v0.6.1 Agent Ergonomics (guide, discover, follow-up handoffs & doc parity)

    func testHostDiscoveryAndNoSudoFollowUpCommands() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Seed declarative dotfiles hint (chezmoi), Cargo config, and mounted external APFS volume
        try fs.createDirectory(atPath: fs.expandTilde("~/.local/share/chezmoi"))
        try fs.writeString("[build]\njobs = 4\n", toPath: fs.expandTilde("~/.cargo/config.toml"))
        try fs.createDirectory(atPath: "/Volumes/DevSSD")
        try fs.createDirectory(atPath: "/Applications/Xcode.app")
        try fs.writeString("# template\n", toPath: TouchIDSudoRule.sudoTemplatePath)

        let apfsPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>VolumeName</key><string>DevSSD</string>
          <key>MountPoint</key><string>/Volumes/DevSSD</string>
          <key>FilesystemName</key><string>APFS</string>
          <key>WritableVolume</key><true/>
          <key>VolumeUUID</key><string>11111111-2222-3333-4444-555555555555</string>
          <key>TotalSize</key><integer>1073741824000</integer>
          <key>APFSContainerFree</key><integer>536870912000</integer>
        </dict></plist>
        """
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["cargo"] {
                return CommandResult(exitCode: 0, stdout: "/Users/dev/.cargo/bin/cargo\n", stderr: "")
            }
            if exe == "/usr/bin/which" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/sudo", args == ["-n", "true"] {
                return CommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")
            }
            if exe == "/usr/sbin/diskutil", args.last == "/Volumes/DevSSD" {
                return CommandResult(exitCode: 0, stdout: apfsPlist, stderr: "")
            }
            if exe == "/usr/sbin/DevToolsSecurity", args == ["-status"] {
                return CommandResult(exitCode: 0, stdout: "Developer mode is currently disabled.\n", stderr: "")
            }
            if exe == "/usr/bin/defaults", args.first == "read" {
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let report = HostDiscoveryEngine.run(fs: fs, runner: runner, hardware: studio32Hardware)
        XCTAssertEqual(report.version, CLIParser.versionString)
        XCTAssertFalse(report.sudoCached)
        XCTAssertTrue(report.shell.declarativeDotfileHints.contains("chezmoi"))
        XCTAssertTrue(report.detectedToolchains.contains(where: { $0.module == .rust }))
        XCTAssertTrue(report.detectedToolchains.contains(where: { $0.module == .xcode }))
        XCTAssertEqual(report.qualifiedExternalVolumes.map(\.mountPoint), ["/Volumes/DevSSD"])
        XCTAssertTrue(report.existingConfigs.hasCargoConfig)
        XCTAssertFalse(report.actionableAuditItems.isEmpty)

        // Apply with `--no-sudo` must stamp `automation` on outcomes AND emit ready-to-paste `followUpSudoCommand` & `followUpPanesCommand`!
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studio32Hardware, profile: .standard, allowSudo: false)
        let summary = try DevMacEngine.apply(
            context: ctx,
            dryRun: false,
            onlyIDs: ["security.devtools-security", "security.touchid-sudo", "security.dev-tools", "spotlight.privacy-guide"]
        )
        let dtsOutcome = try XCTUnwrap(summary.outcomes.first(where: { $0.ruleID == "security.devtools-security" }))
        XCTAssertEqual(dtsOutcome.automation, .autoSudo)
        XCTAssertEqual(dtsOutcome.status, .skipped)
        XCTAssertEqual(summary.pendingSudoRuleIDs, ["security.devtools-security", "security.touchid-sudo"])
        let sudoCmd = try XCTUnwrap(summary.followUpSudoCommand)
        XCTAssertTrue(sudoCmd.contains("--yes --only security.devtools-security,security.touchid-sudo"))
        let panesCmd = try XCTUnwrap(summary.followUpPanesCommand)
        XCTAssertTrue(panesCmd.contains("devmac open-panes"))
        XCTAssertTrue(panesCmd.contains("devtools"))
        XCTAssertTrue(panesCmd.contains("spotlight"))
        XCTAssertTrue(panesCmd.contains("--copy"))
    }

    func testAgentGuideSkillAndSettingsMatrixStayInSyncWithCode() throws {
        // Resolve repository root relative to this test file (`Tests/DevMacTests/Bucket1SafeguardsTests.swift`).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        // 1. `skills/devmac/SKILL.md` body (after YAML frontmatter) must match `AgentGuide.markdown` verbatim!
        let skillPath = repoRoot.appendingPathComponent("skills/devmac/SKILL.md").path
        let skillText = try String(contentsOfFile: skillPath, encoding: .utf8)
        let parts = skillText.components(separatedBy: "\n---\n")
        XCTAssertGreaterThanOrEqual(parts.count, 2, "skills/devmac/SKILL.md must begin with YAML frontmatter")
        let skillBody = parts.dropFirst().joined(separator: "\n---\n").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(
            skillBody,
            AgentGuide.markdown.trimmingCharacters(in: .whitespacesAndNewlines),
            "skills/devmac/SKILL.md and AgentGuide.markdown must stay identical"
        )

        // 2. Every rule ID in `RuleRegistry.allRules()` must appear in `docs/SETTINGS-MATRIX.md`!
        let matrixPath = repoRoot.appendingPathComponent("docs/SETTINGS-MATRIX.md").path
        let matrixText = try String(contentsOfFile: matrixPath, encoding: .utf8)
        for rule in RuleRegistry.allRules() {
            XCTAssertTrue(
                matrixText.contains("`\(rule.metadata.id)`"),
                "docs/SETTINGS-MATRIX.md is missing rule ID '\(rule.metadata.id)'"
            )
        }
    }
}
