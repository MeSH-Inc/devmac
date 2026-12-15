import XCTest
@testable import DevMacCore

final class V04OptionalLayersTests: XCTestCase {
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

    private func makeAPFSPlist(mountPoint: String, name: String, freeGiB: Int = 300, totalGiB: Int = 1000, isExternal: Bool? = nil, uuid: String = "11111111-2222-3333-4444-555555555555") -> String {
        let external = isExternal ?? (mountPoint != "/")
        let dict: [String: Any] = [
            "MountPoint": mountPoint,
            "VolumeName": name,
            "VolumeUUID": uuid,
            "FilesystemName": "APFS",
            "Internal": !external,
            "WritableVolume": true,
            "APFSContainerFree": NSNumber(value: Int64(freeGiB) * 1024 * 1024 * 1024),
            "APFSContainerSize": NSNumber(value: Int64(totalGiB) * 1024 * 1024 * 1024),
        ]
        let data = try! PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        return String(data: data, encoding: .utf8)!
    }

    // MARK: - P0: Backward-Compatible v1 Receipt Decoding & Corrupt Receipt Surfacing

    func testV1ReceiptDecodingMixedHistoryAndCorruptSurfacing() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let store = ReceiptStore(fs: fs)
        try fs.createDirectory(atPath: store.receiptsDirectory)

        // Literal v1 receipt JSON (lacks `role` and `enabledModules` added in v2)
        let v1JSON = """
        {
          "backupDirectory": "\(fs.homeDirectory)/.config/devmac/backups/20261214-010000-aaaaaaaa",
          "createdAtISO8601": "2026-12-14T01:00:00Z",
          "id": "20261214-010000-aaaaaaaa",
          "macOSVersion": "26.7.4",
          "profile": "agentic",
          "records": [
            {
              "kind": "defaults-restore",
              "payload": {
                "domain": "com.apple.CrashReporter",
                "key": "DialogType",
                "prior": "__ABSENT__",
                "type": "string"
              },
              "ruleID": "limits.crash-reporter",
              "summary": "Restore defaults com.apple.CrashReporter DialogType"
            }
          ],
          "schemaVersion": 1
        }
        """
        let v1Path = "\(store.receiptsDirectory)/20261214-010000-aaaaaaaa.json"
        try fs.writeString(v1JSON, toPath: v1Path)

        // Unsupported future schema v99 must be surfaced in errors, not silently dropped
        let v99Path = "\(store.receiptsDirectory)/20261214-020000-bbbbbbbb.json"
        try fs.writeString("{\"schemaVersion\": 99, \"id\": \"future\"}", toPath: v99Path)

        let listed = store.listReceiptsWithErrors()
        XCTAssertEqual(listed.receipts.count, 1)
        XCTAssertEqual(listed.receipts.first?.receipt.schemaVersion, 1)
        XCTAssertEqual(listed.receipts.first?.receipt.role, .laptop)
        XCTAssertEqual(listed.receipts.first?.receipt.enabledModules, [])
        XCTAssertEqual(listed.errors.count, 1)
        XCTAssertEqual(listed.errors.first?.path, v99Path)

        // Verify v1 receipt lacking appliedValue protects live value (conflict) and cleanly completes when already absent!
        var liveDialog: String? = "none"
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args == ["read", "com.apple.CrashReporter", "DialogType"] {
                if let v = liveDialog { return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            if exe == "/usr/bin/defaults", args == ["read-type", "com.apple.CrashReporter", "DialogType"] {
                if liveDialog != nil { return CommandResult(exitCode: 0, stdout: "Type is string\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let revConflict = DevMacEngine.revert(receipt: listed.receipts[0].receipt, receiptPath: v1Path, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertEqual(revConflict.conflictCount, 1, "Legacy v1 defaults receipt lacking appliedValue must not clobber live default")

        liveDialog = nil
        let revClean = DevMacEngine.revert(receipt: listed.receipts[0].receipt, receiptPath: v1Path, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertTrue(revClean.isComplete, "Legacy v1 defaults receipt completes cleanly when target is already absent")
    }

    // MARK: - P0: SSH Hardening Real Key Validation & Effective Config Verification

    func testHeadlessSSHHardeningValidatesKeyWithSSHKeygenAndChecksEffectiveConfig() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Generate a genuinely valid Ed25519 public key via real ssh-keygen so fixture is cryptographically valid!
        let keyBase = fs.rootDir + "/test-id-ed25519"
        let liveRunner = LiveCommandRunner()
        let gen = liveRunner.run("/usr/bin/ssh-keygen", ["-t", "ed25519", "-N", "", "-f", keyBase, "-q"])
        XCTAssertTrue(gen.succeeded)
        let validPubKey = try String(contentsOfFile: keyBase + ".pub", encoding: .utf8)

        var installedDropIn: String? = nil
        var sshdEffectiveOutput = "pubkeyauthentication yes\npasswordauthentication no\nkbdinteractiveauthentication no\npermitrootlogin no\n"

        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["print", "system/com.openssh.sshd"] {
                return CommandResult(exitCode: 0, stdout: "state = running\n", stderr: "")
            }
            if exe == "/usr/bin/ssh-keygen", args.first == "-lf", args.count == 2 {
                // Delegate to real ssh-keygen on the sandbox-mapped authorized_keys file!
                let realPath = fs.rootDir + "/home/.ssh/authorized_keys"
                return liveRunner.run("/usr/bin/ssh-keygen", ["-lf", realPath])
            }
            if (exe == "/usr/sbin/sshd" && args.first == "-T")
                || (exe == "/usr/bin/sudo" && args.contains("/usr/sbin/sshd") && args.contains("-T")) {
                return CommandResult(exitCode: 0, stdout: sshdEffectiveOutput, stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install"), args.count >= 9 {
                installedDropIn = try? fs.readString(atPath: args[8])
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, role: .headless)

        // 1. Malformed key with valid-looking prefix MUST audit as warning and never write /etc/ssh!
        try fs.writeString("ssh-ed25519 NOT_A_REAL_BASE64_KEY user@host\n", toPath: fs.expandTilde("~/.ssh/authorized_keys"), posixPermissions: 0o600)
        XCTAssertEqual(HeadlessSSHHardeningRule().audit(context: ctx).status, .warning)
        let blocked = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(blocked.outcomes.first?.status, .warning)
        XCTAssertNil(installedDropIn)

        // 2. Even with a real valid Ed25519 key, headless.ssh-hardening is audit-only (never modifies /etc/ssh automatically)!
        try fs.writeString(validPubKey, toPath: fs.expandTilde("~/.ssh/authorized_keys"), posixPermissions: 0o600)
        let auditValid = HeadlessSSHHardeningRule().audit(context: ctx)
        XCTAssertEqual(auditValid.status, .warning)
        XCTAssertTrue(auditValid.remediation?.contains("private key") == true)
        XCTAssertTrue(auditValid.remediation?.contains("second shell") == true)
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["headless.ssh-hardening"])
        XCTAssertEqual(applied.outcomes.first?.status, .warning)
        XCTAssertNil(installedDropIn)

        // 3. Shadowed effective sshd -T surfaces warning even when drop-in file exists; valid sshd -T audits configured!
        try fs.writeString(HeadlessSSHHardeningRule.dropInContent() + "\n", toPath: HeadlessSSHHardeningRule.dropInPath)
        XCTAssertEqual(HeadlessSSHHardeningRule().audit(context: ctx).status, .configured)
        sshdEffectiveOutput = "passwordauthentication yes\nkbdinteractiveauthentication no\npermitrootlogin no\n"
        XCTAssertEqual(HeadlessSSHHardeningRule().audit(context: ctx).status, .warning)
    }

    // MARK: - P1: Role Override Accumulation & Manifest Authorization Hygiene

    func testRoleOverridesStripSupersededRoleModulesAndManifestNeverPersistsDangerousFlags() throws {
        // Explicit `--role laptop` after `--preset ci-mini` or `--role headless` MUST drop .headless and .workstation!
        let fromPreset = try CLIParser.parse(["apply", "--preset", "ci-mini", "--role", "laptop", "--dry-run"])
        XCTAssertEqual(fromPreset.role, .laptop)
        XCTAssertFalse(fromPreset.enabledModules.contains(.headless))
        XCTAssertFalse(fromPreset.enabledModules.contains(.workstation))
        XCTAssertTrue(fromPreset.enabledModules.contains(.agentBudget))

        let reversedOrder = try CLIParser.parse(["apply", "--role", "laptop", "--preset", "ci-mini", "--dry-run"])
        XCTAssertEqual(reversedOrder.role, .laptop)
        XCTAssertFalse(reversedOrder.enabledModules.contains(.headless))

        let roleFlip = try CLIParser.parse(["apply", "--role", "headless", "--role", "laptop", "--dry-run"])
        XCTAssertEqual(roleFlip.role, .laptop)
        XCTAssertFalse(roleFlip.enabledModules.contains(.headless))
        XCTAssertFalse(roleFlip.enabledModules.contains(.workstation))

        // Manifest persists clean posture and allows `--role laptop` override while preserving unrelated Rust choices
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let store = HostManifestStore(fs: fs)
        let rawManifest = HostManifest(
            profile: .agentic,
            role: .headless,
            enabledModules: [.gitPro, .rust],
            externalVolumePath: "/Volumes/DevSSD",
            rustOptions: RustOptions(enabled: true, cacheBackend: .kache, cacheSizeGiB: 40)
        )
        _ = try store.save(rawManifest)
        let loaded = try store.load()

        // Explicit `--role laptop` + single Rust flag preserves other manifest Rust choices while dropping headless!
        let merged = try CLIParser.parse(["apply", "--role", "laptop", "--rust-no-incremental", "--dry-run"]).applyingManifest(loaded)
        XCTAssertEqual(merged.role, .laptop)
        XCTAssertFalse(merged.enabledModules.contains(.headless))
        XCTAssertEqual(merged.rustOptions.cacheBackend, .kache)
        XCTAssertEqual(merged.rustOptions.cacheSizeGiB, 40)
        XCTAssertTrue(merged.rustOptions.ephemeralNonIncremental)
    }

    // MARK: - P1: Transactional LaunchDaemon Failure & Missing Backup Protection

    func testTransactionalLaunchDaemonInstallRecordsRevertOnSysctlFailureAndMissingBackupRefusesDelete() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Preexisting daemon plist must be backed up and restored (not deleted!) on revert
        let priorPlist = "<!-- original iogpu plist -->\n"
        try fs.writeString(priorPlist, toPath: LocalAIGPUWiredLimitRule.launchDaemonPath)

        var sysctlShouldFail = true
        var installedData: Data? = nil
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/sysctl", args == ["-n", "iogpu.wired_limit_mb"] {
                return CommandResult(exitCode: 0, stdout: "0\n", stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install"), args.count >= 10 {
                if let srcData = try? fs.readData(atPath: args[8]) {
                    installedData = srcData
                    try? fs.writeData(srcData, toPath: args[9])
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/sbin/sysctl") {
                return sysctlShouldFail
                    ? CommandResult(exitCode: 1, stdout: "", stderr: "sysctl denied")
                    : CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.localAI])
        let res = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["local-ai.gpu-wired-limit"])
        XCTAssertEqual(res.outcomes.first?.status, .failed)
        // Receipt MUST still be created because `sudo install` already mutated the daemon plist!
        let receiptPath = try XCTUnwrap(res.receiptPath)
        let receipt = try ReceiptStore(fs: fs).load(fromPath: receiptPath)
        XCTAssertEqual(receipt.records.count, 1)
        XCTAssertEqual(receipt.records.first?.payload["existed"], "true")

        // Revert restores preexisting plist from backup via private staging!
        sysctlShouldFail = false
        let rev = DevMacEngine.revert(receipt: receipt, receiptPath: receiptPath, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertFalse(rev.outcomes.contains(where: { $0.status == .failed }))
        XCTAssertEqual(String(data: installedData ?? Data(), encoding: .utf8), priorPlist)

        // Missing backup on `.sudoFileRestore` MUST fail without deleting the target file!
        let corruptRecord = RevertRecord(
            ruleID: "headless.ssh-hardening",
            kind: .sudoFileRestore,
            summary: "Restore existing drop-in",
            payload: ["path": HeadlessSSHHardeningRule.dropInPath, "existed": "true", "backupPath": "/nonexistent/backup.bak", "mode": "0644"]
        )
        let badReceipt = StateReceipt(id: "bad-bak", createdAtISO8601: "2026-12-14T00:00:00Z", profile: .agentic, macOSVersion: "26.7.4", backupDirectory: "", records: [corruptRecord])
        let badRev = DevMacEngine.revert(receipt: badReceipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertEqual(badRev.outcomes.first?.status, .failed)
        XCTAssertFalse(runner.calls.contains(where: { $0.executable == "/usr/bin/sudo" && $0.arguments.contains("/bin/rm") }))
    }

    // MARK: - P1: Rejected External Drive Blocks ALL Dependent Mutations

    func testRejectedExternalVolumeReceivesZeroDependentMutations() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/BadInternal")
        // Internal volume (isExternal: false) must be rejected!
        let internalPlist = makeAPFSPlist(mountPoint: "/Volumes/BadInternal", name: "BadInternal", isExternal: false)
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/BadInternal"] {
                return CommandResult(exitCode: 0, stdout: internalPlist, stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: studioHardware,
            profile: .agentic,
            externalVolumePath: "/Volumes/BadInternal",
            rustOptions: RustOptions(enabled: true, externalVolumePath: "/Volumes/BadInternal"),
            enabledModules: [.extVolume, .rust, .xcode, .caches, .agentBudget]
        )
        let res = try DevMacEngine.apply(
            context: ctx,
            dryRun: false,
            onlyIDs: ["ext.volume-prep", "rust.cargo-config", "xcode.derived-data", "caches.multi-stack-offload", "agent.worktrees-root"]
        )
        XCTAssertTrue(res.outcomes.allSatisfy { $0.status == .failed })
        XCTAssertNil(res.receiptPath)
        XCTAssertFalse(fs.isDirectory(atPath: "/Volumes/BadInternal/devmac-build.noindex"))
        XCTAssertFalse(fs.isDirectory(atPath: "/Volumes/BadInternal/devmac-worktrees.noindex"))
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.config/devmac/env.zsh")))
    }

    // MARK: - P1: Mount-Aware Shell Quoting & Fish Scope Execution

    func testMountAwareShellEnvHandlesSpacesSpecialCharsAndFishOuterScope() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let extWithSpaces = fs.rootDir + "/Ext Drive $1/devmac-cache.noindex"
        let localFallback = fs.rootDir + "/Local Home's/DevBuild.noindex/cache"
        try fs.createDirectory(atPath: extWithSpaces)

        let live = LiveCommandRunner()

        // 1. Test real /bin/zsh and /bin/bash with mounted external path containing spaces & `$1`
        let posixScript = RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_CACHE_ROOT",
            externalRoot: extWithSpaces,
            localFallbackRoot: localFallback,
            exports: [("UV_CACHE_DIR", "uv")],
            extraStaticExports: [("UV_LINK_MODE", "clone")],
            for: .zsh
        )
        let zshMounted = live.run("/bin/zsh", ["-c", posixScript + "\nprintf '%s|%s' \"$UV_CACHE_DIR\" \"$UV_LINK_MODE\""])
        XCTAssertEqual(zshMounted.stdout, "\(extWithSpaces)/uv|clone")

        let bashMounted = live.run("/bin/bash", ["-c", posixScript + "\nprintf '%s|%s' \"$UV_CACHE_DIR\" \"$UV_LINK_MODE\""])
        XCTAssertEqual(bashMounted.stdout, "\(extWithSpaces)/uv|clone")

        // Unmount (remove dir) -> must cleanly fall back to localFallback (which contains a single quote!)
        try fs.removeItem(atPath: extWithSpaces)
        let zshFallback = live.run("/bin/zsh", ["-c", posixScript + "\nprintf '%s' \"$UV_CACHE_DIR\""])
        XCTAssertEqual(zshFallback.stdout, "\(localFallback)/uv")

        // 2. Verify Fish declares `set -l` OUTSIDE `if` and executes cleanly if fish is installed
        let fishScript = RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_CACHE_ROOT",
            externalRoot: extWithSpaces,
            localFallbackRoot: localFallback,
            exports: [("UV_CACHE_DIR", "uv")],
            for: .fish
        )
        let lines = fishScript.components(separatedBy: .newlines)
        XCTAssertTrue(lines.first?.hasPrefix("set -l _DEVMAC_CACHE_ROOT ") == true, "Fish variable must be declared outside `if` block")
        if let fishBin = live.which("fish") {
            let fishFallback = live.run(fishBin, ["-c", fishScript + "\nprintf '%s' $UV_CACHE_DIR"])
            XCTAssertEqual(fishFallback.stdout, "\(localFallback)/uv")
        }
    }

    // MARK: - P1: Force Cargo Merge Preserves Unrelated User Tables

    func testForceCargoMergePreservesUnrelatedUserTOMLTables() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let existingCargo = """
        [net]
        git-fetch-with-cli = true

        [build]
        jobs = 2

        [alias]
        t = "nextest run"
        """
        try fs.writeString(existingCargo, toPath: fs.expandTilde("~/.cargo/config.toml"))
        let runner = MockCommandRunner { exe, args in
            if exe == "cargo", args == ["--version"] { return CommandResult(exitCode: 0, stdout: "cargo 1.99.1\n", stderr: "") }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }

        let opts = RustOptions(enabled: true, cacheBackend: .none)
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, rustOptions: opts)
        let res = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["rust.cargo-config"])
        XCTAssertEqual(res.outcomes.first?.status, .warning, "Conflicting Cargo tables must never be stripped automatically")

        let untouched = try fs.readString(atPath: fs.expandTilde("~/.cargo/config.toml"))
        XCTAssertEqual(untouched, existingCargo, "Existing Cargo config must remain completely untouched")
        let snippet = try fs.readString(atPath: fs.expandTilde("~/.config/devmac/cargo-recommended.toml"))
        XCTAssertTrue(ManagedBlock.contains(section: "rust", in: snippet))
    }

    // MARK: - P1/P2: Shared External Pause/Resume Partial Failure Retention

    func testSharedExternalOffloadPauseResumeAndPartialFailureRetention() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/DevSSD")

        let apfsPlist = makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD")
        var defaultsStore: [String: String] = [
            "com.apple.dt.Xcode::IDECustomDerivedDataLocation": "/Volumes/DevSSD/devmac-build.noindex/xcode/DerivedData",
        ]
        var goAvailable = true
        var goEnvStore: [String: String] = [
            "GOCACHE": "/Volumes/DevSSD/devmac-cache.noindex/go/build",
            "GOMODCACHE": "/Volumes/DevSSD/devmac-cache.noindex/go/mod",
        ]

        let goEnvFile = fs.expandTilde("~/Library/Application Support/go/env")
        func syncGoEnvFile() {
            let text = goEnvStore.keys.sorted().map { "\($0)=\(goEnvStore[$0]!)" }.joined(separator: "\n") + "\n"
            try? fs.writeString(text, toPath: goEnvFile)
        }
        syncGoEnvFile()

        try fs.writeString("[build]\nbuild-dir=\"/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] { return CommandResult(exitCode: 0, stdout: apfsPlist, stderr: "") }
            if exe == "/usr/bin/which", args == ["go"] { return goAvailable ? CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/go\n", stderr: "") : CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/opt/homebrew/bin/go", args.first == "env" {
                if args == ["env", "GOENV"] { return CommandResult(exitCode: 0, stdout: goEnvFile + "\n", stderr: "") }
                if args.count == 2 { return CommandResult(exitCode: 0, stdout: (goEnvStore[args[1]] ?? "") + "\n", stderr: "") }
                if args.count == 3, args[1] == "-w", let eq = args[2].firstIndex(of: "=") {
                    goEnvStore[String(args[2][..<eq])] = String(args[2][args[2].index(after: eq)...])
                    syncGoEnvFile()
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
            }
            if exe == "/usr/bin/defaults", args.first == "read-type", args.count >= 3 {
                if defaultsStore["\(args[1])::\(args[2])"] != nil { return CommandResult(exitCode: 0, stdout: "Type is string\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            if exe == "/usr/bin/defaults", args.first == "read", args.count >= 3 {
                if let v = defaultsStore["\(args[1])::\(args[2])"] { return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist")
            }
            if exe == "/usr/bin/defaults", args.first == "write", args.count >= 5 {
                defaultsStore["\(args[1])::\(args[2])"] = args[4]
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // Pause works even with compact `build-dir="..."` (no spaces around `=`)!
        let paused = try ExternalOffloadManager.pause(fs: fs, runner: runner, dryRun: false)
        XCTAssertTrue(paused.succeeded)
        XCTAssertEqual(paused.changedBindings.count, 4) // Cargo + Xcode + GOCACHE + GOMODCACHE

        // Simulate partial resume failure: `go` missing on PATH -> Cargo & Xcode resume, Go entries RETAINED in state file!
        goAvailable = false
        let partialResume = try ExternalOffloadManager.resume(fs: fs, runner: runner, dryRun: false)
        XCTAssertFalse(partialResume.succeeded)
        XCTAssertEqual(partialResume.changedBindings.count, 2) // Cargo + Xcode resumed
        XCTAssertEqual(partialResume.failedBindings.count, 1) // Go missing
        let retained = try XCTUnwrap(ExternalOffloadManager.loadPausedState(fs: fs))
        XCTAssertNil(retained.cargoBuildDir)
        XCTAssertNil(retained.xcodeDerivedData)
        XCTAssertNotNil(retained.goCache)

        // Now restore Go -> final resume completes cleanly and deletes state file!
        goAvailable = true
        let finalResume = try ExternalOffloadManager.resume(fs: fs, runner: runner, dryRun: false)
        XCTAssertTrue(finalResume.succeeded)
        XCTAssertEqual(finalResume.changedBindings.count, 2)
        XCTAssertNil(ExternalOffloadManager.loadPausedState(fs: fs))
    }

    // MARK: - P2: High Power Detection, SSH Trailing Host *, Git Maintenance Revert, Disk Audit Dedup, GC & Idempotency

    func testHighPowerRejectsLowPowerModeFalsePositive() {
        let capLowOnly = "Capabilities for AC Power:\n  displaysleep\n  lowpowermode\n  sleep\n"
        let liveWithGenericPowerMode = "System-wide power settings:\n  lowpowermode 0\n  powermode 0\n"
        XCTAssertFalse(HardwareInspector.supportsHighPowerMode(pmsetCapOutput: capLowOnly, pmsetLiveOutput: liveWithGenericPowerMode))

        let capHigh = "Capabilities for AC Power:\n  highpowermode\n  lowpowermode\n"
        XCTAssertTrue(HardwareInspector.supportsHighPowerMode(pmsetCapOutput: capHigh, pmsetLiveOutput: liveWithGenericPowerMode))
    }

    func testNetDevSSHIncludesTrailingHostBoundaryAndIdempotencyAndDiskDedup() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let existingSSH = """
        Host prod-box
          HostName 10.0.0.5
          ControlMaster no
        """
        try fs.writeString(existingSSH, toPath: fs.expandTilde("~/.ssh/config"), posixPermissions: 0o600)

        let runner = MockCommandRunner()
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.netDev, .quietCLI])
        let first = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["net.ssh-mux", "dev.quiet-cli-env"])
        XCTAssertEqual(first.outcomes.filter { $0.status == .applied }.count, 2)

        let updatedSSH = try fs.readString(atPath: fs.expandTilde("~/.ssh/config"))
        let hostProd = try XCTUnwrap(updatedSSH.range(of: "Host prod-box"))
        let hostStar = try XCTUnwrap(updatedSSH.range(of: "Host *"))
        let includeRange = try XCTUnwrap(updatedSSH.range(of: "Include ~/.config/devmac/ssh_mux.conf"))
        XCTAssertLessThan(hostProd.lowerBound, hostStar.lowerBound)
        XCTAssertLessThan(hostStar.lowerBound, includeRange.lowerBound)
        let dropInText = try fs.readString(atPath: fs.expandTilde("~/.config/devmac/ssh_mux.conf"))
        XCTAssertTrue(dropInText.contains("IgnoreUnknown UseKeychain"))
        XCTAssertTrue(dropInText.contains("ControlPath ~/.ssh/cm-%C"))

        // Second run MUST be a clean no-op with zero new receipt records!
        let second = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["net.ssh-mux", "dev.quiet-cli-env"])
        XCTAssertTrue(second.outcomes.allSatisfy { $0.status == .alreadyConfigured })
        XCTAssertNil(second.receiptPath)

        // Disk audit must NOT double-count ~/.cache/huggingface inside ~/.cache!
        try fs.createDirectory(atPath: fs.expandTilde("~/.cache/huggingface"))
        let bootPlist = makeAPFSPlist(mountPoint: "/", name: "Macintosh HD", freeGiB: 50, totalGiB: 500, isExternal: false)
        let diskRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil" { return CommandResult(exitCode: 0, stdout: bootPlist, stderr: "") }
            if exe == "/usr/bin/tmutil" { return CommandResult(exitCode: 0, stdout: "", stderr: "") }
            if exe == "/usr/bin/du", args.count == 2 {
                let kib = args[1].hasSuffix("huggingface") ? "3000000" : "5000000"
                return CommandResult(exitCode: 0, stdout: "\(kib)\t\(args[1])\n", stderr: "")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }
        let report = DiskAuditEngine.run(fs: fs, runner: diskRunner)
        XCTAssertEqual(report.categories.count, 2)
        XCTAssertEqual(report.totalScannedKiB, 5_000_000, "Nested ~/.cache/huggingface must not be double-counted on top of ~/.cache")
    }

    func testGoEnvUnsetOnCleanRevertAndGitMaintenanceRestoresMaintenanceAutoAndSafeGCScope() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: fs.expandTilde("~/Developer/sample-repo/.git"))

        var unsetGoKeys: [String] = []
        var goEnvStore: [String: String] = [:]
        let goEnvFile = fs.expandTilde("~/Library/Application Support/go/env")
        var gitCalls: [[String]] = []
        var registered: [String] = []
        var localMaintenanceConfig: [String: String] = [:]
        let sampleRepo = URL(fileURLWithPath: fs.expandTilde("~/Developer/sample-repo")).standardizedFileURL.path
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xcode-select", args == ["-p"] { return CommandResult(exitCode: 0, stdout: "/Library/Developer/CommandLineTools\n", stderr: "") }
            if exe == "/usr/bin/which" {
                if args == ["git"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/git\n", stderr: "") }
                if args == ["go"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/go\n", stderr: "") }
                if args == ["uv"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/uv\n", stderr: "") }
                if args == ["brew"] { return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/brew\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/opt/homebrew/bin/go" {
                if args == ["env", "GOENV"] { return CommandResult(exitCode: 0, stdout: goEnvFile + "\n", stderr: "") }
                if args.count == 3, args[1] == "-w", let eq = args[2].firstIndex(of: "=") {
                    goEnvStore[String(args[2][..<eq])] = String(args[2][args[2].index(after: eq)...])
                    let body = goEnvStore.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n"
                    try? fs.writeString(body, toPath: goEnvFile)
                }
                if args.count == 3, args[1] == "-u" {
                    unsetGoKeys.append(args[2])
                    goEnvStore.removeValue(forKey: args[2])
                    let body = goEnvStore.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n"
                    try? fs.writeString(body, toPath: goEnvFile)
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/opt/homebrew/bin/git" {
                gitCalls.append(args)
                if args == ["config", "--global", "--get-all", "maintenance.repo"] {
                    return CommandResult(exitCode: 0, stdout: registered.joined(separator: "\n"), stderr: "")
                }
                if args.contains("--show-toplevel") {
                    return CommandResult(exitCode: 0, stdout: sampleRepo + "\n", stderr: "")
                }
                if args.contains("--git-common-dir") {
                    return CommandResult(exitCode: 0, stdout: "\(sampleRepo)/.git\n", stderr: "")
                }
                if args.contains("--get"), let key = args.last, (key == "maintenance.auto" || key == "maintenance.strategy") {
                    if let val = localMaintenanceConfig[key] {
                        return CommandResult(exitCode: 0, stdout: val + "\n", stderr: "")
                    }
                    return CommandResult(exitCode: 1, stdout: "", stderr: "")
                }
                if args.contains("--unset"), let key = args.last {
                    localMaintenanceConfig.removeValue(forKey: key)
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if args.contains("start") || args.contains("register") {
                    registered.append(args[1])
                    localMaintenanceConfig["maintenance.auto"] = "false"
                    localMaintenanceConfig["maintenance.strategy"] = "incremental"
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // Default GC must NOT include `brew cleanup`; `--include-extended` DOES include it!
        let defaultGC = StorageGCManager.run(fs: fs, runner: runner, dryRun: true, includeExtended: false)
        XCTAssertEqual(defaultGC.tasks.map(\.command), ["uv cache prune"])
        let extendedGC = StorageGCManager.run(fs: fs, runner: runner, dryRun: true, includeExtended: true)
        XCTAssertTrue(extendedGC.tasks.contains(where: { $0.command.contains("brew cleanup") }))

        // Apply caches + git maintenance (audit-only!): Go sets GOCACHE/GOMODCACHE, while git.maintenance never calls `start`/`register`!
        let ctx = SettingContext(fs: fs, runner: runner, hardware: studioHardware, profile: .agentic, enabledModules: [.caches, .gitPro])
        let appRes = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["caches.multi-stack-offload", "git.maintenance"])
        XCTAssertEqual(appRes.outcomes.first(where: { $0.ruleID == "git.maintenance" })?.status, .warning)
        XCTAssertFalse(gitCalls.contains(where: { $0.contains("start") || $0.contains("register") }), "Audit-only git.maintenance must never run git maintenance start/register")
        let receipt = try ReceiptStore(fs: fs).loadLatest()
        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertFalse(rev.outcomes.contains(where: { $0.status == .failed }))
        XCTAssertEqual(Set(unsetGoKeys), ["GOCACHE", "GOMODCACHE"])

        // Legacy v0.4.0 `.gitMaintenanceUnregister` receipts still cleanly unset repo-local maintenance.auto & maintenance.strategy!
        localMaintenanceConfig["maintenance.auto"] = "false"
        localMaintenanceConfig["maintenance.strategy"] = "incremental"
        let legacyGitReceipt = StateReceipt(
            id: "legacy-git-maint",
            createdAtISO8601: "2026-12-14T00:00:00Z",
            profile: .agentic,
            macOSVersion: "15.4",
            backupDirectory: "",
            records: [
                RevertRecord(ruleID: "git.maintenance", kind: .gitMaintenanceUnregister, summary: "Unregister", payload: [
                    "repos": sampleRepo,
                    "commonDirSnapshots": "\(sampleRepo)/.git\t__ABSENT__\t__ABSENT__\tfalse\tincremental",
                    "repoCommonDirs": "\(sampleRepo)\t\(sampleRepo)/.git",
                    "stopSchedule": "false",
                ])
            ]
        )
        let gitRev = DevMacEngine.revert(receipt: legacyGitReceipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertTrue(gitRev.isComplete)
        XCTAssertTrue(gitCalls.contains(where: { $0.contains("--unset") && $0.contains("maintenance.auto") }))
        XCTAssertTrue(gitCalls.contains(where: { $0.contains("--unset") && $0.contains("maintenance.strategy") }))
    }
}
