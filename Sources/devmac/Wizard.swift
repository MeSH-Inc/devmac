import Foundation
import Darwin
import DevMacCore

enum InteractiveWizard {
    private static func prompt(_ message: String, defaultValue: String = "") -> String {
        let suffix = defaultValue.isEmpty ? "" : " [\(defaultValue)]"
        print("\(TerminalUI.bold(message))\(TerminalUI.dim(suffix)): ", terminator: "")
        fflush(stdout)
        guard let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return defaultValue
        }
        return line.isEmpty ? defaultValue : line
    }

    private static func promptYesNo(_ message: String, defaultYes: Bool) -> Bool {
        let hint = defaultYes ? "Y/n" : "y/N"
        let ans = prompt("\(message) (\(hint))").lowercased()
        if ans.isEmpty { return defaultYes }
        return ans == "y" || ans == "yes"
    }

    static func run(
        fs: FileSystemProviding,
        runner: CommandRunner,
        hardware: HardwareProfile,
        noShellRC: Bool = false,
        dryRunOnly: Bool = false,
        allowSudoDefault: Bool = true,
        saveManifest: Bool = true
    ) -> Int32 {
        guard isatty(STDIN_FILENO) != 0 else {
            fputs("Error: `devmac wizard` requires an interactive terminal (TTY). For non-interactive runs, use `devmac apply --profile agentic --yes` (or `--dry-run`).\n", stderr)
            return 2
        }
        TerminalUI.printBanner(hardware: hardware)
        let introSuffix: String
        if dryRunOnly {
            introSuffix = "Running in --dry-run preview mode (no changes or manifest will be written)."
        } else if saveManifest {
            introSuffix = "Automated changes are previewed in dry-run, recorded in a revert receipt, and saved to ~/.config/devmac/profile.json (one-way macOS TCC toggles are managed in System Settings)."
        } else {
            introSuffix = "Automated changes are previewed in dry-run and recorded in a revert receipt (--no-save-manifest / --no-manifest active)."
        }
        print("Auto-detect-first setup wizard. \(introSuffix)")
        print("")

        // Upfront auto-detection of hardware, volumes, and Layer 2 toolchains
        let volumes = VolumeInspector.listExternalVolumes(runner: runner, fs: fs)
        let apfsVolumes = volumes.filter { $0.isAPFS && $0.isWritable && $0.freeGiB >= 10 }
        let detectedStacks = AppDetector.detectToolchainModules(fs: fs, runner: runner)

        print(TerminalUI.bold("Detected Environment:"))
        print("  Form factor:  \(hardware.hasBattery ? "MacBook (battery detected)" : "Desktop Mac (AC-only)")")
        if !apfsVolumes.isEmpty {
            print("  APFS SSDs:    \(apfsVolumes.map { "\($0.mountPoint) (\($0.freeGiB) GiB free)" }.joined(separator: ", "))")
        } else {
            print("  APFS SSDs:    \(TerminalUI.dim("none mounted (will use Spotlight-excluded ~/DevBuild.noindex)"))")
        }
        if !detectedStacks.isEmpty {
            let summary = detectedStacks.keys.sorted().map { "\($0.cliFlag) (\(detectedStacks[$0]!))" }.joined(separator: ", ")
            print("  Toolchains:   \(TerminalUI.green(summary))")
        } else {
            print("  Toolchains:   \(TerminalUI.dim("none auto-detected yet"))")
        }
        print("")

        var profile: Profile = .agentic
        var role: HostRole = hardware.hasBattery ? .laptop : .workstation
        var chosenPreset: Preset? = nil
        var enabledModules: Set<OptInModule> = []
        var externalVolumePath: String? = nil
        var rustOptions = RustOptions()

        // Step 1/4: Base Profile & Host Role (or transparent preset)
        print(TerminalUI.bold("Step 1/4: Base Profile & Layer 1 Host Role"))
        print("  Start from a transparent preset, or customize step-by-step:")
        print("    1) \(TerminalUI.cyan("Custom"))             — Choose profile, role & packs explicitly")
        print("    2) \(TerminalUI.cyan("laptop"))             — \(Preset.laptop.summary)")
        print("    3) \(TerminalUI.cyan("agent-workstation"))  — \(Preset.agentWorkstation.summary)")
        print("    4) \(TerminalUI.cyan("ci-mini"))            — \(Preset.ciMini.summary)")
        print("    5) \(TerminalUI.cyan("ai-studio"))          — \(Preset.aiStudio.summary)")
        let defaultStart = hardware.hasBattery ? "2" : "3"
        let startChoice = prompt("Select starting point (1-5)", defaultValue: defaultStart)
        switch startChoice {
        case "2", "laptop":
            chosenPreset = .laptop
        case "3", "agent-workstation":
            chosenPreset = .agentWorkstation
        case "4", "ci-mini":
            chosenPreset = .ciMini
        case "5", "ai-studio":
            chosenPreset = .aiStudio
        default:
            chosenPreset = nil
        }

        if let preset = chosenPreset {
            profile = preset.profile
            role = preset.role
            enabledModules = preset.modules
            let extraMods = enabledModules.subtracting(role.impliedModules).sorted().map(\.cliFlag).joined(separator: " ")
            print(TerminalUI.dim("  Expanded `--preset \(preset.rawValue)` -> --profile \(profile.rawValue) --role \(role.rawValue) \(extraMods)"))
        } else {
            print("  Base profiles:")
            print("    1) \(TerminalUI.cyan("standard")) — \(Profile.standard.tagline)")
            print("    2) \(TerminalUI.cyan("agentic"))  — \(Profile.agentic.tagline)")
            let pChoice = prompt("Select base profile (1/2)", defaultValue: "2")
            profile = (pChoice == "1" || pChoice == "standard") ? .standard : .agentic

            print("  Host role:")
            print("    1) \(TerminalUI.cyan("laptop"))      — \(HostRole.laptop.tagline)")
            print("    2) \(TerminalUI.cyan("workstation")) — \(HostRole.workstation.tagline)")
            print("    3) \(TerminalUI.cyan("headless"))    — \(HostRole.headless.tagline)")
            let rDefault = hardware.hasBattery ? "1" : "2"
            let rChoice = prompt("Select host role (1/2/3)", defaultValue: rDefault)
            switch rChoice {
            case "2", "workstation": role = .workstation
            case "3", "headless": role = .headless
            default: role = .laptop
            }
            enabledModules.formUnion(role.impliedModules)

            if hardware.supportsHighPowerMode {
                if promptYesNo("Enable AC High Power Mode (`pmset -c powermode 2`, louder fans under load)?", defaultYes: !hardware.hasBattery) {
                    enabledModules.insert(.highPower)
                }
            }
        }
        print("")

        // Step 2/4: Shared External APFS Offload & Auto-Detected Layer 2 Packs
        print(TerminalUI.bold("Step 2/4: Layer 2 — Shared External APFS SSD & Toolchain Packs"))
        if !apfsVolumes.isEmpty && promptYesNo("Use a shared external APFS SSD for build/cache/model offload (shell caches auto-fallback; persistent Cargo/Xcode/sccache/Go bindings require `devmac ext pause` before unplugging)?", defaultYes: !hardware.hasBattery) {
            for (idx, vol) in apfsVolumes.enumerated() {
                print("  \(idx + 1)) \(vol.mountPoint) (\(vol.freeGiB) GiB free, recommended cache \(vol.recommendedCacheGiB) GiB)")
            }
            let volChoice = prompt("Select volume number (or /Volumes/... path)", defaultValue: "1")
            if let idx = Int(volChoice), idx >= 1 && idx <= apfsVolumes.count {
                externalVolumePath = apfsVolumes[idx - 1].mountPoint
            } else if volChoice.hasPrefix("/") {
                externalVolumePath = volChoice
            }
            if externalVolumePath != nil {
                enabledModules.insert(.extVolume)
            }
        }

        let layer2Toolchains: [OptInModule] = [.rust, .xcode, .caches, .containers, .localAI, .jvmMobile]
        let detectedList = layer2Toolchains.filter { detectedStacks[$0] != nil || enabledModules.contains($0) }
        let undetectedList = layer2Toolchains.filter { detectedStacks[$0] == nil && !enabledModules.contains($0) }

        for mod in detectedList {
            let tag = detectedStacks[mod].map { TerminalUI.green(" [\($0)]") } ?? ""
            let defYes = enabledModules.contains(mod) || detectedStacks[mod] != nil
            if promptYesNo("Enable \(mod.cliFlag)\(tag) — \(mod.tagline)?", defaultYes: defYes) {
                enabledModules.insert(mod)
            } else {
                enabledModules.remove(mod)
            }
        }
        if !undetectedList.isEmpty && promptYesNo("Show \(undetectedList.count) additional undetected toolchain pack(s) (\(undetectedList.map(\.cliFlag).joined(separator: ", ")))?", defaultYes: false) {
            for mod in undetectedList {
                if promptYesNo("Enable \(mod.cliFlag) — \(mod.tagline)?", defaultYes: false) {
                    enabledModules.insert(mod)
                }
            }
        }

        if enabledModules.contains(.rust) {
            rustOptions.enabled = true
            rustOptions.externalVolumePath = externalVolumePath
            print("")
            print("  Rust compiler cache backend:")
            print("    1) \(TerminalUI.cyan("sccache")) — Homebrew-bottled, Rust + C/C++ -sys crates, stable-TMPDIR LaunchAgent")
            print("    2) \(TerminalUI.cyan("kache"))   — Worktree-first: blake3 + SQLite + zero-copy APFS reflinks")
            print("    3) \(TerminalUI.cyan("zccache")) — Persistent daemon + redb + APFS reflinks")
            print("    4) \(TerminalUI.cyan("none"))    — Cargo build-dir + incremental only")
            let cacheChoice = prompt("  Cache backend (1-4)", defaultValue: "1")
            switch cacheChoice {
            case "2", "kache": rustOptions.cacheBackend = .kache
            case "3", "zccache": rustOptions.cacheBackend = .zccache
            case "4", "none": rustOptions.cacheBackend = .none
            default: rustOptions.cacheBackend = .sccache
            }
            rustOptions.ssdFriendlyDebugProfile = promptYesNo("  Enable SSD-friendly Rust dev debug profile?", defaultYes: true)
            rustOptions.agenticConcurrency = promptYesNo("  Use multi-agent Rust concurrency caps?", defaultYes: profile.includes(.agentic))
        }
        print("")

        // Step 3/4: Layer 3 Craft, Ergonomics & System Tuning (only prompt if customizing or toggling extras)
        print(TerminalUI.bold("Step 3/4: Layer 3 — Craft, Ergonomics & System Tuning"))
        let layer3Packs: [OptInModule] = [.agentBudget, .netDev, .gitPro, .desktopQoL, .quietCLI, .storageGC]
        if chosenPreset == nil || promptYesNo("Customize Layer 3 craft & tuning packs?", defaultYes: false) {
            for mod in layer3Packs {
                let defYes = enabledModules.contains(mod) || (chosenPreset == nil && (mod == .agentBudget || mod == .netDev || mod == .gitPro))
                if promptYesNo("Enable \(mod.cliFlag) — \(mod.tagline)?", defaultYes: defYes) {
                    enabledModules.insert(mod)
                } else {
                    enabledModules.remove(mod)
                }
            }
        } else {
            let activeL3 = layer3Packs.filter { enabledModules.contains($0) }.map(\.cliFlag).joined(separator: ", ")
            print(TerminalUI.dim("  Keeping preset Layer 3 packs: \(activeL3)"))
        }
        print("")

        // Step 4/4: Dry-Run Preview, Confirm & Save Manifest
        print(TerminalUI.bold("Step 4/4: Dry-Run Plan Preview & Confirm"))
        let allowSudo = allowSudoDefault
            ? promptYesNo("Allow sudo for system-level rules (DevToolsSecurity, Touch ID sudo, maxfiles/sysctl LaunchDaemons, pmset/mdutil/tmutil)?", defaultYes: true)
            : false
        let previewContext = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: profile,
            role: role,
            preset: chosenPreset,
            externalVolumePath: externalVolumePath,
            rustOptions: rustOptions,
            openGuidedPanes: false,
            allowSudo: allowSudo,
            noShellRC: noShellRC,
            enabledModules: enabledModules
        )

        do {
            let preview = try DevMacEngine.apply(context: previewContext, dryRun: true)
            TerminalUI.printApply(preview, hardware: hardware)
        } catch {
            fputs("Preview failed: \(error.localizedDescription)\n", stderr)
            return 1
        }

        if dryRunOnly {
            print("")
            print(TerminalUI.yellow("Wizard finished in --dry-run mode. No changes were applied."))
            return 0
        }

        print("")
        let saveHint = saveManifest ? "saves backup receipt + ~/.config/devmac/profile.json" : "saves backup receipt; --no-save-manifest active"
        guard promptYesNo("Apply these changes now (\(saveHint))?", defaultYes: false) else {
            print(TerminalUI.dim("Cancelled. No changes were made."))
            return 0
        }

        let openPanes = promptYesNo("Automatically open macOS System Settings panes for guided TCC / Spotlight Privacy steps?", defaultYes: true)
        let liveContext = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: profile,
            role: role,
            preset: chosenPreset,
            externalVolumePath: externalVolumePath,
            rustOptions: rustOptions,
            openGuidedPanes: openPanes,
            allowSudo: allowSudo,
            noShellRC: noShellRC,
            enabledModules: enabledModules
        )

        let lock: DevMacProcessLock
        do {
            lock = try DevMacProcessLock.acquire(atPath: DevMacProcessLock.defaultLockPath(fs: fs), command: "wizard")
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }
        defer { lock.release() }

        do {
            let result = try DevMacEngine.apply(context: liveContext, dryRun: false, saveManifest: saveManifest)
            TerminalUI.printApply(result, hardware: hardware)
            let hasFailure = result.outcomes.contains(where: { $0.status == .failed })
            return hasFailure ? 1 : 0
        } catch {
            fputs("Apply failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
