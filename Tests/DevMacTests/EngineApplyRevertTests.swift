import XCTest
@testable import DevMacCore

final class EngineApplyRevertTests: XCTestCase {
    private let sampleHardware = HardwareProfile(
        performanceCores: 8,
        efficiencyCores: 4,
        totalCores: 12,
        memoryGiB: 32,
        architecture: "arm64",
        macOSVersion: "26.7.4"
    )

    private func makeAPFSPlist(mountPoint: String, name: String) -> String {
        let dict: [String: Any] = [
            "MountPoint": mountPoint,
            "VolumeName": name,
            "FilesystemName": "APFS",
            "Internal": false,
            "WritableVolume": true,
            "APFSContainerFree": NSNumber(value: Int64(300) * 1024 * 1024 * 1024),
            "APFSContainerSize": NSNumber(value: Int64(1000) * 1024 * 1024 * 1024),
        ]
        let data = try! PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        return String(data: data, encoding: .utf8)!
    }

    func testDryRunNeverMutatesFilesystemOrWritesReceipt() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let originalZshrc = "export EDITOR=vim\n"
        try fs.writeString(originalZshrc, toPath: fs.expandTilde("~/.zshrc"))
        try fs.createDirectory(atPath: fs.expandTilde("~/.cache"))

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["git"] { return CommandResult(exitCode: 0, stdout: "/usr/bin/git\n", stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            if exe == "/usr/bin/git", args.contains("--get") { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/usr/bin/tmutil", args.first == "isexcluded" { return CommandResult(exitCode: 0, stdout: "[Included] path\n", stderr: "") }
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] { return CommandResult(exitCode: 0, stdout: "\tmaxfiles    256            unlimited\n", stderr: "") }
            if exe == "/usr/sbin/DevToolsSecurity" { return CommandResult(exitCode: 0, stdout: "Developer mode is currently disabled.\n", stderr: "") }
            if exe == "/usr/sbin/dseditgroup" { return CommandResult(exitCode: 67, stdout: "no testdev is NOT a member of _developer\n", stderr: "") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .agentic)
        let summary = try DevMacEngine.apply(context: ctx, dryRun: true)

        XCTAssertTrue(summary.dryRun)
        XCTAssertNil(summary.receiptPath)
        XCTAssertFalse(fs.isDirectory(atPath: fs.expandTilde("~/DevBuild.noindex")))
        XCTAssertEqual(try fs.readString(atPath: fs.expandTilde("~/.zshrc")), originalZshrc)
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.config/devmac/latest-receipt.json")))
        // Verify no mutating defaults/git/sudo commands were executed
        XCTAssertFalse(runner.calls.contains(where: { $0.executable == "/usr/bin/sudo" }))
        XCTAssertFalse(runner.calls.contains(where: { $0.executable == "/usr/bin/defaults" && $0.arguments.first == "write" }))
    }

    func testApplyAndFullRevertRoundTripRestoresExactOriginalState() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        let originalZshrc = "# My custom zshrc\nexport FOO=bar\n"
        try fs.writeString(originalZshrc, toPath: fs.expandTilde("~/.zshrc"))
        try fs.createDirectory(atPath: fs.expandTilde("~/.cache"))
        try fs.writeString("# template\n#auth sufficient pam_tid.so\n", toPath: TouchIDSudoRule.sudoTemplatePath)

        // Track mutable mocked system state for defaults & git
        var defaultsStore: [String: String] = [:]
        var gitStore: [String: String] = [:]
        var tmExcluded: Set<String> = []
        var devToolsEnabled = false

        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/xcode-select", args == ["-p"] { return CommandResult(exitCode: 0, stdout: "/Library/Developer/CommandLineTools\n", stderr: "") }
            if exe == "/usr/bin/which" {
                if args == ["git"] { return CommandResult(exitCode: 0, stdout: "/usr/bin/git\n", stderr: "") }
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/defaults" {
                if args.count >= 3, args[0] == "read-type" {
                    let key = "\(args[1])::\(args[2])"
                    if defaultsStore[key] != nil { return CommandResult(exitCode: 0, stdout: "Type is string\n", stderr: "") }
                    return CommandResult(exitCode: 1, stdout: "", stderr: "not found")
                }
                if args.count >= 3, args[0] == "read" {
                    let key = "\(args[1])::\(args[2])"
                    if let v = defaultsStore[key] { return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "") }
                    return CommandResult(exitCode: 1, stdout: "", stderr: "not found")
                }
                if args.count >= 5, args[0] == "write" {
                    defaultsStore["\(args[1])::\(args[2])"] = args[4]
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if args.count >= 3, args[0] == "delete" {
                    defaultsStore.removeValue(forKey: "\(args[1])::\(args[2])")
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
            }
            if exe == "/usr/bin/git" {
                if args.count == 4, args[2] == "--get" {
                    if let v = gitStore[args[3]] { return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "") }
                    return CommandResult(exitCode: 1, stdout: "", stderr: "")
                }
                if args.count == 4, args[2] == "--unset" {
                    gitStore.removeValue(forKey: args[3])
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if args.count == 4, args[1] == "--global" {
                    gitStore[args[2]] = args[3]
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
            }
            if exe == "/usr/bin/tmutil" {
                if args.count == 2, args[0] == "isexcluded" {
                    return CommandResult(exitCode: 0, stdout: tmExcluded.contains(args[1]) ? "[Excluded] \(args[1])\n" : "[Included] \(args[1])\n", stderr: "")
                }
                if args.count == 2, args[0] == "addexclusion" {
                    tmExcluded.insert(args[1])
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if args.count == 2, args[0] == "removeexclusion" {
                    tmExcluded.remove(args[1])
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
            }
            if exe == "/usr/sbin/DevToolsSecurity" {
                return CommandResult(exitCode: 0, stdout: devToolsEnabled ? "Developer mode is currently enabled.\n" : "Developer mode is currently disabled.\n", stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/sbin/DevToolsSecurity") {
                devToolsEnabled = args.contains("-enable")
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/usr/sbin/dseditgroup" {
                return CommandResult(exitCode: 0, stdout: "yes testdev is a member of _developer\n", stderr: "")
            }
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    256            unlimited\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .agentic)
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false)

        let receiptPath = try XCTUnwrap(applied.receiptPath)
        XCTAssertTrue(fs.fileExists(atPath: receiptPath))
        XCTAssertTrue(fs.isDirectory(atPath: fs.expandTilde("~/DevBuild.noindex")))
        XCTAssertTrue(try fs.readString(atPath: fs.expandTilde("~/.zshrc")).contains("devmac:shell"))
        XCTAssertTrue(try fs.readString(atPath: fs.expandTilde("~/.config/devmac/env.zsh")).contains("HOMEBREW_NO_AUTO_UPDATE=1"))
        XCTAssertEqual(defaultsStore["com.apple.CrashReporter::DialogType"], "none")
        XCTAssertEqual(gitStore["core.fsmonitor"], "true")
        XCTAssertTrue(devToolsEnabled)
        XCTAssertTrue(tmExcluded.contains(fs.expandTilde("~/.cache")))

        // Now revert via saved receipt!
        let store = ReceiptStore(fs: fs)
        let loaded = try store.loadLatest()
        let reverted = DevMacEngine.revert(receipt: loaded, fs: fs, runner: runner, allowSudo: true, dryRun: false)

        XCTAssertFalse(reverted.outcomes.contains(where: { $0.status == .failed }))
        XCTAssertEqual(try fs.readString(atPath: fs.expandTilde("~/.zshrc")), originalZshrc)
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.config/devmac/env.zsh")))
        XCTAssertFalse(fs.isDirectory(atPath: fs.expandTilde("~/DevBuild.noindex")))
        XCTAssertNil(defaultsStore["com.apple.CrashReporter::DialogType"])
        XCTAssertNil(gitStore["core.fsmonitor"])
        XCTAssertFalse(devToolsEnabled)
        XCTAssertFalse(tmExcluded.contains(fs.expandTilde("~/.cache")))
    }

    func testRustExternalAPFSWithCargo199AndSccachePlusConflictProtection() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/DevSSD")

        let apfsPlist = makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD")
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: apfsPlist, stderr: "")
            }
            if exe == "cargo", args == ["--version"] {
                return CommandResult(exitCode: 0, stdout: "cargo 1.99.1 (5f94df478 2026-08-27)\n", stderr: "")
            }
            if exe == "/usr/bin/which", args == ["sccache"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/sccache\n", stderr: "")
            }
            if exe == "/usr/bin/which", args == ["cargo-nextest"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/cargo-nextest\n", stderr: "")
            }
            if exe == "/usr/bin/mdutil", args == ["-s", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: "/Volumes/DevSSD:\n\tIndexing enabled.\n", stderr: "")
            }
            if exe == "/usr/bin/tmutil", args == ["isexcluded", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: "[Included] /Volumes/DevSSD\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let rustOpts = RustOptions(
            enabled: true,
            externalVolumePath: "/Volumes/DevSSD",
            routingMode: .auto,
            cacheBackend: .sccache,
            ssdFriendlyDebugProfile: true,
            agenticConcurrency: true
        )

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard, externalVolumePath: "/Volumes/DevSSD", rustOptions: rustOpts)
        let result = try DevMacEngine.apply(
            context: ctx,
            dryRun: false,
            onlyIDs: ["ext.volume-prep", "rust.cargo-config", "rust.cache-env", "rust.tooling-audit"]
        )

        XCTAssertFalse(result.outcomes.contains(where: { $0.status == .failed }))
        XCTAssertTrue(fs.isDirectory(atPath: "/Volumes/DevSSD/devmac-build.noindex"))
        XCTAssertTrue(fs.isDirectory(atPath: "/Volumes/DevSSD/devmac-cache.noindex"))

        let cargoToml = try fs.readString(atPath: fs.expandTilde("~/.cargo/config.toml"))
        XCTAssertTrue(cargoToml.contains("build-dir = \"/Volumes/DevSSD/devmac-build.noindex/cargo/{workspace-path-hash}\""))
        XCTAssertTrue(cargoToml.contains("rustc-wrapper = \"/opt/homebrew/bin/sccache\""))
        XCTAssertTrue(cargoToml.contains("auto-clean-frequency = \"1 day\""))
        XCTAssertTrue(cargoToml.contains("split-debuginfo = \"unpacked\""))
        XCTAssertTrue(cargoToml.contains("debug = \"line-tables-only\""))

        // Verify stable-TMPDIR sccache LaunchAgent was written
        let agentPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        let agentPlist = try fs.readString(atPath: agentPath)
        XCTAssertTrue(agentPlist.contains("<key>TMPDIR</key>"))
        XCTAssertTrue(agentPlist.contains("/Volumes/DevSSD/devmac-cache.noindex/sccache"))

        // Verify revert removes everything cleanly
        let receipt = try ReceiptStore(fs: fs).loadLatest()
        let rev = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: true, dryRun: false)
        XCTAssertFalse(rev.outcomes.contains(where: { $0.status == .failed }))
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.cargo/config.toml")))
        XCTAssertFalse(fs.fileExists(atPath: agentPath))

        // Now verify TOML duplicate-table protection preserves user's existing ~/.cargo/config.toml!
        let userCargo = "[build]\njobs = 3\n"
        try fs.writeString(userCargo, toPath: fs.expandTilde("~/.cargo/config.toml"))
        let protected = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["rust.cargo-config"])
        XCTAssertEqual(protected.outcomes.first?.status, .warning)
        XCTAssertEqual(try fs.readString(atPath: fs.expandTilde("~/.cargo/config.toml")), userCargo)
        XCTAssertTrue(fs.fileExists(atPath: fs.expandTilde("~/.config/devmac/cargo-recommended.toml")))
    }

    func testOrthogonalModulesAreOptInAndSpotlightGlobalRequiresExplicitFlag() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }

        // Base `agentic` profile must NOT include any opt-in module rules or removed quarantine rules.
        let baseSelected = RuleRegistry.selectRules(profile: .agentic)
        let baseIDs = Set(baseSelected.map(\.metadata.id))
        XCTAssertFalse(baseIDs.contains("spotlight.global-disable"))
        XCTAssertFalse(baseIDs.contains("power.ac-awake"))
        XCTAssertFalse(baseIDs.contains("desktop.finder"))
        XCTAssertFalse(baseIDs.contains("desktop.key-repeat"))
        XCTAssertFalse(baseIDs.contains("rust.cargo-config"))
        XCTAssertFalse(RuleRegistry.allRuleIDs().contains("security.brew-no-quarantine"))
        XCTAssertFalse(RuleRegistry.allRuleIDs().contains("security.ls-quarantine-off"))

        // Enabling `--role workstation` and `--desktop-qol` selects their exact rules without enabling boot Spotlight disable.
        let withModules = RuleRegistry.selectRules(
            profile: .agentic,
            enabledModules: [.workstation, .desktopQoL],
            skipIDs: ["desktop.key-repeat"]
        )
        let moduleIDs = Set(withModules.map(\.metadata.id))
        XCTAssertTrue(moduleIDs.contains("power.ac-awake"))
        XCTAssertTrue(moduleIDs.contains("desktop.finder"))
        XCTAssertFalse(moduleIDs.contains("desktop.key-repeat"))
        // Cut sharp-edge rule `spotlight.global-disable` must not exist anywhere in RuleRegistry.
        XCTAssertFalse(RuleRegistry.allRuleIDs().contains("spotlight.global-disable"))
    }

    func testDesktopQoLSplitApplyAndRevertRoundTrip() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        var defaultsStore: [String: String] = [:]
        var defaultsTypes: [String: String] = [:]
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args.first == "read-type", args.count >= 3 {
                let k = "\(args[1])::\(args[2])"
                if defaultsStore[k] != nil {
                    let t = defaultsTypes[k] ?? "string"
                    return CommandResult(exitCode: 0, stdout: "Type is \(t)\n", stderr: "")
                }
                return CommandResult(exitCode: 1, stdout: "", stderr: "missing")
            }
            if exe == "/usr/bin/defaults", args.first == "read", args.count >= 3 {
                if let v = defaultsStore["\(args[1])::\(args[2])"] {
                    return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "")
                }
                return CommandResult(exitCode: 1, stdout: "", stderr: "missing")
            }
            if exe == "/usr/bin/defaults", args.first == "write", args.count >= 5 {
                let k = "\(args[1])::\(args[2])"
                defaultsStore[k] = args[4]
                switch args[3] {
                case "-bool": defaultsTypes[k] = "boolean"
                case "-int": defaultsTypes[k] = "integer"
                case "-float": defaultsTypes[k] = "float"
                default: defaultsTypes[k] = "string"
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/defaults", args.first == "delete", args.count >= 3 {
                defaultsStore.removeValue(forKey: "\(args[1])::\(args[2])")
                defaultsTypes.removeValue(forKey: "\(args[1])::\(args[2])")
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: sampleHardware,
            profile: .standard,
            enabledModules: [.desktopQoL]
        )
        let applied = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["desktop.finder", "desktop.key-repeat"])
        XCTAssertFalse(applied.outcomes.contains(where: { $0.status == .failed }))
        XCTAssertEqual(defaultsStore["com.apple.finder::AppleShowAllFiles"], "true")
        XCTAssertEqual(defaultsStore["NSGlobalDomain::ApplePressAndHoldEnabled"], "false")

        let receipt = try ReceiptStore(fs: fs).loadLatest()
        let reverted = DevMacEngine.revert(receipt: receipt, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertFalse(reverted.outcomes.contains(where: { $0.status == .failed }))
        XCTAssertNil(defaultsStore["com.apple.finder::AppleShowAllFiles"])
        XCTAssertNil(defaultsStore["NSGlobalDomain::ApplePressAndHoldEnabled"])
    }

    func testOlderCargoFallsBackToWorkspaceWrapperAndOmitsMissingCacheBinary() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/DevSSD")

        let apfsPlist = makeAPFSPlist(mountPoint: "/Volumes/DevSSD", name: "DevSSD")
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: apfsPlist, stderr: "")
            }
            if exe == "cargo", args == ["--version"] {
                return CommandResult(exitCode: 0, stdout: "cargo 1.86.0 (abc 2025-04-01)\n", stderr: "")
            }
            if exe == "/usr/bin/which", args == ["kache"] {
                return CommandResult(exitCode: 1, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let rustOpts = RustOptions(
            enabled: true,
            externalVolumePath: "/Volumes/DevSSD",
            routingMode: .auto,
            cacheBackend: .kache,
            ssdFriendlyDebugProfile: false,
            agenticConcurrency: true
        )

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard, rustOptions: rustOpts)
        let result = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["rust.cargo-config", "rust.cache-env"])

        XCTAssertFalse(result.outcomes.contains(where: { $0.status == .failed }))
        let cargoToml = try fs.readString(atPath: fs.expandTilde("~/.cargo/config.toml"))
        // Missing `kache` must NOT write a broken rustc-wrapper line
        XCTAssertFalse(cargoToml.contains("rustc-wrapper"))
        // Older Cargo < 1.91 installs per-workspace wrapper instead of build-dir
        XCTAssertFalse(cargoToml.contains("build-dir"))
        let wrapperPath = fs.expandTilde("~/.local/bin/devmac-cargo")
        XCTAssertTrue(fs.fileExists(atPath: wrapperPath))
        let wrapperScript = try fs.readString(atPath: wrapperPath)
        XCTAssertTrue(wrapperScript.contains("/Volumes/DevSSD"))
        // Mount-aware KACHE_DIR set in shell env without sccache LaunchAgent
        let envZsh = try fs.readString(atPath: fs.expandTilde("~/.config/devmac/env.zsh"))
        XCTAssertTrue(envZsh.contains("/Volumes/DevSSD/devmac-cache.noindex"))
        XCTAssertTrue(envZsh.contains("export KACHE_DIR=\"${_DEVMAC_RUST_CACHE}/kache\""))
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)))
    }

    func testAppDetectorReadsRealInfoPlistBundleID() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let appDir = "/Applications/Cursor.app"
        let infoDict: [String: Any] = ["CFBundleIdentifier": "com.cursor.real.bundleid"]
        let plistData = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .xml, options: 0)
        try fs.createDirectory(atPath: "\(appDir)/Contents")
        try fs.writeData(plistData, toPath: "\(appDir)/Contents/Info.plist")

        let detected = AppDetector.detectInstalledApps(fs: fs, runner: MockCommandRunner { _, _ in CommandResult(exitCode: 1, stdout: "", stderr: "") })
        let cursor = try XCTUnwrap(detected.first(where: { $0.name == "Cursor" }))
        XCTAssertEqual(cursor.bundleID, "com.cursor.real.bundleid")
    }

    func testRustToolingAuditSurfacesMissingBinstallHakariSweep() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner { exe, args in
            if exe == "cargo", args == ["--version"] {
                return CommandResult(exitCode: 0, stdout: "cargo 1.99.1 (5f94df478 2026-08-27)\n", stderr: "")
            }
            if exe == "/usr/bin/which", args == ["sccache"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/sccache\n", stderr: "")
            }
            if exe == "/usr/bin/which", args == ["cargo-nextest"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/cargo-nextest\n", stderr: "")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }
        let ctx = SettingContext(
            fs: fs,
            runner: runner,
            hardware: sampleHardware,
            profile: .standard,
            rustOptions: RustOptions(enabled: true, cacheBackend: .sccache)
        )
        let report = RustToolingAuditRule().audit(context: ctx)
        XCTAssertEqual(report.status, .warning)
        XCTAssertTrue(report.suggestedItems.contains(where: { $0.contains("cargo-binstall") }))
        XCTAssertTrue(report.suggestedItems.contains(where: { $0.contains("cargo-hakari") }))
        XCTAssertTrue(report.suggestedItems.contains(where: { $0.contains("cargo-sweep") }))
    }

    func testInteractiveSudoWarmupCalledOnceAndAbortsCleanlyOnFailure() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner { exe, _ in
            if exe == "/usr/sbin/DevToolsSecurity" {
                return CommandResult(exitCode: 0, stdout: "Developer mode is currently disabled.\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard)

        // Dry-run must never prompt for sudo.
        _ = try DevMacEngine.apply(context: ctx, dryRun: true, onlyIDs: ["security.devtools-security"])
        XCTAssertEqual(runner.sudoAuthCalls, 0)

        // Failed sudo auth aborts cleanly before mutating anything.
        runner.sudoAuthSucceeds = false
        let failed = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["security.devtools-security"])
        XCTAssertEqual(runner.sudoAuthCalls, 1)
        XCTAssertEqual(failed.outcomes.first?.ruleID, "sudo.auth")
        XCTAssertEqual(failed.outcomes.first?.status, .failed)
        XCTAssertFalse(runner.calls.contains(where: { $0.executable == "/usr/bin/sudo" }))
    }

    func testMaxFilesRespectsExistingZshConfDUlimitWithoutTouchingZshrc() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let originalZshrc = "# managed by modular zsh conf.d\n"
        try fs.writeString(originalZshrc, toPath: fs.expandTilde("~/.zshrc"))
        try fs.writeString("ulimit -n 65536 2>/dev/null || true\n", toPath: fs.expandTilde("~/.config/zsh/conf.d/25-dev-hygiene.zsh"))

        let runner = MockCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["limit", "maxfiles"] {
                return CommandResult(exitCode: 0, stdout: "\tmaxfiles    256            unlimited\n", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard)
        let res = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["limits.maxfiles"])
        XCTAssertEqual(res.outcomes.first?.status, .applied)
        // ~/.zshrc stayed completely untouched!
        XCTAssertEqual(try fs.readString(atPath: fs.expandTilde("~/.zshrc")), originalZshrc)
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.config/devmac/env.zsh")))
    }

    func testForegroundSpawnPreservesParentProcessGroupForTTYAuth() throws {
        let tmpOut = NSTemporaryDirectory() + "devmac-pgid-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: tmpOut) }
        let script = "import os; open(\(String(reflecting: tmpOut)), 'w').write(str(os.getpgrp()))"
        let exitCode = LiveCommandRunner.runForeground("/usr/bin/python3", arguments: ["-c", script])
        XCTAssertEqual(exitCode, 0)
        let childPgid = Int32(try String(contentsOfFile: tmpOut, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(childPgid, getpgrp())
    }

    func testFreshMacWithoutXcodeCLTSkipsAppleGitStubWithoutCallingGit() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["git"] {
                return CommandResult(exitCode: 0, stdout: "/usr/bin/git\n", stderr: "")
            }
            if exe == "/usr/bin/xcode-select", args == ["-p"] {
                return CommandResult(exitCode: 2, stdout: "", stderr: "unable to get active developer directory")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard)
        let audit = GitMacOSPerfRule().audit(context: ctx)
        XCTAssertEqual(audit.status, .notApplicable)
        XCTAssertFalse(runner.calls.contains(where: { $0.executable == "/usr/bin/git" }))
    }

    func testMultiRunReceiptStackAdvancesLatestOnRevert() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        var defaultsStore: [String: String] = [:]
        var defaultsTypes: [String: String] = [:]
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/defaults", args.first == "read-type", args.count >= 3 {
                let k = "\(args[1])::\(args[2])"
                if defaultsStore[k] != nil {
                    let t = defaultsTypes[k] ?? "string"
                    return CommandResult(exitCode: 0, stdout: "Type is \(t)\n", stderr: "")
                }
                return CommandResult(exitCode: 1, stdout: "", stderr: "missing")
            }
            if exe == "/usr/bin/defaults", args.first == "read", args.count >= 3 {
                if let v = defaultsStore["\(args[1])::\(args[2])"] {
                    return CommandResult(exitCode: 0, stdout: v + "\n", stderr: "")
                }
                return CommandResult(exitCode: 1, stdout: "", stderr: "missing")
            }
            if exe == "/usr/bin/defaults", args.first == "write", args.count >= 5 {
                let k = "\(args[1])::\(args[2])"
                defaultsStore[k] = args[4]
                switch args[3] {
                case "-bool": defaultsTypes[k] = "boolean"
                case "-int": defaultsTypes[k] = "integer"
                case "-float": defaultsTypes[k] = "float"
                default: defaultsTypes[k] = "string"
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            if exe == "/usr/bin/defaults", args.first == "delete", args.count >= 3 {
                defaultsStore.removeValue(forKey: "\(args[1])::\(args[2])")
                defaultsTypes.removeValue(forKey: "\(args[1])::\(args[2])")
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard)
        // Same-second consecutive applies must sort strictly in creation order (no sleep needed!)
        let run1 = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["limits.crash-reporter"])
        let run2 = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["storage.dsstore-off"])

        XCTAssertNotNil(run1.receiptPath)
        XCTAssertNotNil(run2.receiptPath)

        let store = ReceiptStore(fs: fs)
        XCTAssertEqual(store.listReceipts().count, 2)

        // First revert unwinds run2 and advances active pointer to run1
        let top1 = try store.loadLatestUnreverted()
        XCTAssertEqual(top1.path, run2.receiptPath)
        _ = DevMacEngine.revert(receipt: top1.receipt, receiptPath: top1.path, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertNil(defaultsStore["com.apple.desktopservices::DSDontWriteUSBStores"])
        XCTAssertEqual(defaultsStore["com.apple.CrashReporter::DialogType"], "none")

        // Second revert unwinds run1
        let top2 = try store.loadLatestUnreverted()
        XCTAssertEqual(top2.path, run1.receiptPath)
        _ = DevMacEngine.revert(receipt: top2.receipt, receiptPath: top2.path, fs: fs, runner: runner, allowSudo: false, dryRun: false)
        XCTAssertNil(defaultsStore["com.apple.CrashReporter::DialogType"])

        // Third load reports all receipts reverted
        XCTAssertThrowsError(try store.loadLatestUnreverted())
    }

    func testFishShellNoShellRCAndLiveEnvDetection() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        fs.loginShellPath = "/opt/homebrew/bin/fish"
        let runner = MockCommandRunner()

        let fishCtx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .agentic)
        let res = try DevMacEngine.apply(context: fishCtx, dryRun: false, onlyIDs: ["dev.homebrew-agent-env"])
        XCTAssertEqual(res.outcomes.first?.status, .applied)
        let fishFile = try fs.readString(atPath: fs.expandTilde("~/.config/fish/conf.d/devmac.fish"))
        XCTAssertTrue(fishFile.contains("set -gx HOMEBREW_NO_AUTO_UPDATE 1"))
        XCTAssertFalse(fs.fileExists(atPath: fs.expandTilde("~/.zshrc")))

        // Live env var should satisfy audit only when ALL 3 required Homebrew vars are set!
        let fs2 = try SandboxFileSystem()
        defer { fs2.cleanup() }
        fs2.envVars["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        let ctx2 = SettingContext(fs: fs2, runner: runner, hardware: sampleHardware, profile: .agentic)
        XCTAssertEqual(HomebrewAgentEnvRule().audit(context: ctx2).status, .needsAction)
        fs2.envVars["HOMEBREW_NO_ANALYTICS"] = "1"
        fs2.envVars["HOMEBREW_NO_ENV_HINTS"] = "1"
        XCTAssertEqual(HomebrewAgentEnvRule().audit(context: ctx2).status, .configured)
    }

    func testTouchIDSudoIncludesPamReattachAndPrivateStaging() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.writeString("# template\n", toPath: TouchIDSudoRule.sudoTemplatePath)
        // User-owned Homebrew pam_reattach.so must be skipped to prevent local root privilege escalation.
        try fs.writeString("binary", toPath: "/opt/homebrew/lib/pam/pam_reattach.so")

        var stagedSource: String? = nil
        var capturedContent: String? = nil
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["tmux"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/tmux\n", stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install") {
                // args: ["-n", "/usr/bin/install", "-m", "0444", "-o", "root", "-g", "wheel", tempPath, dest]
                if args.count >= 9 {
                    stagedSource = args[8]
                    capturedContent = try? fs.readString(atPath: args[8])
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard)
        let resUnsafe = try DevMacEngine.apply(context: ctx, dryRun: false, onlyIDs: ["security.touchid-sudo"])
        XCTAssertEqual(resUnsafe.outcomes.first?.status, .applied)
        XCTAssertTrue(stagedSource?.contains("/.config/devmac/tmp/") == true, "Must stage in user-private 0700 dir, never /tmp")
        XCTAssertFalse(capturedContent?.contains("pam_reattach.so") == true, "Must NOT wire user-owned Homebrew pam_reattach.so into root PAM")
        XCTAssertTrue(capturedContent?.contains("pam_tid.so") == true)
        XCTAssertTrue(resUnsafe.outcomes.first?.detail.contains("root-escalation risk") == true)

        // When pam_reattach.so is installed in a root-owned non-writable path (/Library/PAM/pam_reattach.so), it IS wired cleanly.
        let fs2 = try SandboxFileSystem()
        defer { fs2.cleanup() }
        try fs2.writeString("# template\n", toPath: TouchIDSudoRule.sudoTemplatePath)
        try fs2.writeString("binary", toPath: TouchIDSudoRule.safePamReattachPath, posixPermissions: 0o444)
        fs2.rootOwnedPaths.insert(TouchIDSudoRule.safePamReattachPath)

        var stagedSource2: String? = nil
        var capturedContent2: String? = nil
        let runner2 = MockCommandRunner { exe, args in
            if exe == "/usr/bin/which", args == ["tmux"] {
                return CommandResult(exitCode: 0, stdout: "/opt/homebrew/bin/tmux\n", stderr: "")
            }
            if exe == "/usr/bin/sudo", args.contains("/usr/bin/install") {
                if args.count >= 9 {
                    stagedSource2 = args[8]
                    capturedContent2 = try? fs2.readString(atPath: args[8])
                }
            }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let ctx2 = SettingContext(fs: fs2, runner: runner2, hardware: sampleHardware, profile: .standard)
        let resSafe = try DevMacEngine.apply(context: ctx2, dryRun: false, onlyIDs: ["security.touchid-sudo"])
        XCTAssertEqual(resSafe.outcomes.first?.status, .applied)
        XCTAssertTrue(stagedSource2?.contains("/.config/devmac/tmp/") == true)
        XCTAssertTrue(capturedContent2?.contains(TouchIDSudoRule.safePamReattachPath) == true)
        XCTAssertTrue(capturedContent2?.contains("pam_tid.so") == true)
    }

    func testAckStoreAndRustPauseResumeRoundTrip() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        let runner = MockCommandRunner()
        let ctx = SettingContext(fs: fs, runner: runner, hardware: sampleHardware, profile: .standard)

        // Before ack, security.dev-tools is guidedRequired
        let before = DevMacEngine.audit(context: ctx, onlyIDs: ["security.dev-tools"])
        XCTAssertEqual(before.items.first?.status, .guidedRequired)

        _ = try AckStore(fs: fs).acknowledge(["security.dev-tools"])
        let after = DevMacEngine.audit(context: ctx, onlyIDs: ["security.dev-tools"])
        XCTAssertEqual(after.items.first?.status, .configured)

        // Rust external pause & resume (unified with ExternalOffloadManager + APFS/UUID validation)
        try fs.createDirectory(atPath: "/Volumes/DevSSD")
        try fs.writeString("[build]\nbuild-dir = \"/Volumes/DevSSD/devmac-build.noindex/{workspace-path-hash}\"\n", toPath: fs.expandTilde("~/.cargo/config.toml"))
        let apfsPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>MountPoint</key><string>/Volumes/DevSSD</string>
            <key>VolumeName</key><string>DevSSD</string>
            <key>VolumeUUID</key><string>UUID-RUST-1234</string>
            <key>FilesystemName</key><string>APFS</string>
            <key>Internal</key><false/>
            <key>WritableVolume</key><true/>
            <key>APFSContainerFree</key><integer>200000000000</integer>
            <key>APFSContainerSize</key><integer>500000000000</integer>
        </dict></plist>
        """
        let extRunner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: apfsPlist, stderr: "")
            }
            if exe == "/usr/bin/which" { return CommandResult(exitCode: 1, stdout: "", stderr: "") }
            if exe == "/usr/bin/defaults", args.first == "read" { return CommandResult(exitCode: 1, stdout: "", stderr: "does not exist") }
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let paused = try RustExternalManager.pauseExternalBuildDir(fs: fs, runner: extRunner, dryRun: false)
        XCTAssertTrue(paused.succeeded)
        XCTAssertTrue(try fs.readString(atPath: fs.expandTilde("~/.cargo/config.toml")).contains("DevBuild.noindex/cargo/{workspace-path-hash}"))

        let resumed = try RustExternalManager.resumeExternalBuildDir(fs: fs, runner: extRunner, dryRun: false)
        XCTAssertTrue(resumed.succeeded)
        XCTAssertTrue(try fs.readString(atPath: fs.expandTilde("~/.cargo/config.toml")).contains("/Volumes/DevSSD/devmac-build.noindex/{workspace-path-hash}"))
    }
}
