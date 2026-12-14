import Foundation
import Darwin
import YoloMacCore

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

    static func run(fs: FileSystemProviding, runner: CommandRunner, hardware: HardwareProfile, noShellRC: Bool = false) -> Int32 {
        guard isatty(STDIN_FILENO) != 0 else {
            fputs("Error: `yolomac wizard` requires an interactive terminal (TTY). For non-interactive runs, use `yolomac apply --profile agentic --yes` (or `--dry-run`).\n", stderr)
            return 2
        }
        TerminalUI.printBanner(hardware: hardware)
        print("Welcome to the one-time macOS developer & agentic setup wizard.")
        print("Every change is previewed in dry-run first and recorded in a revertible receipt.")
        print("")

        // 1. Base profile selection (zero security weakening in either profile)
        print(TerminalUI.bold("Step 1/4: Choose a base profile"))
        print("  1) \(TerminalUI.cyan("standard")) — \(Profile.standard.tagline)")
        print("  2) \(TerminalUI.cyan("agentic"))  — \(Profile.agentic.tagline)")
        let profileChoice = prompt("Select profile (1/2)", defaultValue: "2")
        let profile: Profile
        switch profileChoice {
        case "1", "standard": profile = .standard
        default: profile = .agentic
        }
        print("")

        // 2. Orthogonal opt-in modules (pick only what matches host role & personal taste)
        print(TerminalUI.bold("Step 2/4: Optional add-on modules (pick only what fits this Mac)"))
        var enabledModules: Set<OptInModule> = []

        if promptYesNo("Keep Mac awake on AC power for docked/overnight runs (pmset -c sleep 0; battery untouched)?", defaultYes: false) {
            enabledModules.insert(.alwaysOn)
        }
        if promptYesNo("Apply developer Finder & Vim key-repeat defaults (shows dotfiles; disables press-and-hold accents)?", defaultYes: false) {
            enabledModules.insert(.desktopQoL)
        }
        print(TerminalUI.dim("  Note: headless boot-Spotlight disable (`--disable-boot-spotlight`) is CLI-only because it breaks Cmd+Space & Settings search."))
        print("")

        var rustOptions = RustOptions()
        if promptYesNo("Configure Rust build caching, concurrency limits, and/or external APFS build volume?", defaultYes: runner.which("cargo") != nil) {
            rustOptions.enabled = true
            enabledModules.insert(.rust)
            let volumes = VolumeInspector.listExternalVolumes(runner: runner, fs: fs)
            let apfsVolumes = volumes.filter { $0.isAPFS && $0.isWritable && $0.freeGiB >= 10 }

            if !volumes.isEmpty {
                TerminalUI.printVolumes(volumes)
                print("")
            }

            if !apfsVolumes.isEmpty && promptYesNo("Route Rust builds & compiler cache to an external APFS SSD?", defaultYes: true) {
                for (idx, vol) in apfsVolumes.enumerated() {
                    print("  \(idx + 1)) \(vol.mountPoint) (\(vol.freeGiB) GiB free, recommended cache \(vol.recommendedCacheGiB) GiB)")
                }
                let volChoice = prompt("Select volume number (or enter custom /Volumes/... path)", defaultValue: "1")
                if let idx = Int(volChoice), idx >= 1 && idx <= apfsVolumes.count {
                    rustOptions.externalVolumePath = apfsVolumes[idx - 1].mountPoint
                } else if volChoice.hasPrefix("/") {
                    rustOptions.externalVolumePath = volChoice
                }
            } else if apfsVolumes.isEmpty {
                print(TerminalUI.dim("No external APFS SSD detected; Rust cache will use Spotlight-excluded ~/DevBuild.noindex/cache."))
            }

            print("")
            print("Select Rust compiler cache backend:")
            print("  1) \(TerminalUI.cyan("sccache")) — Best default: Homebrew-bottled, Rust + C/C++ -sys crates, stable-TMPDIR LaunchAgent")
            print("  2) \(TerminalUI.cyan("kache"))   — Best for heavy git worktrees: blake3 + SQLite + zero-copy APFS reflinks/hardlinks")
            print("  3) \(TerminalUI.cyan("zccache")) — Experimental: persistent daemon + redb + FS watcher + APFS reflinks")
            print("  4) \(TerminalUI.cyan("none"))    — Rely on Cargo build-dir + incremental compilation only")
            let cacheChoice = prompt("Cache backend (1/2/3/4)", defaultValue: "1")
            switch cacheChoice {
            case "2", "kache": rustOptions.cacheBackend = .kache
            case "3", "zccache": rustOptions.cacheBackend = .zccache
            case "4", "none": rustOptions.cacheBackend = .none
            default: rustOptions.cacheBackend = .sccache
            }
            if let bin = rustOptions.cacheBackend.binaryName, runner.which(bin) == nil {
                print(TerminalUI.yellow("  Note: `\(bin)` is not on PATH yet — yolomac will configure env dirs cleanly and omit rustc-wrapper until you install it:"))
                print(TerminalUI.dim("        \(rustOptions.cacheBackend.installHint)"))
            }

            rustOptions.ssdFriendlyDebugProfile = promptYesNo(
                "Enable SSD-friendly dev debug profile (split-debuginfo=unpacked, line-tables-only, deps debug=false)?",
                defaultYes: true
            )
            rustOptions.agenticConcurrency = promptYesNo(
                "Use multi-agent concurrency caps (prevents swap thrash when 3-5 agents build in parallel)?",
                defaultYes: profile.includes(.agentic)
            )
        }
        print("")

        // 3. Dry-run preview
        print(TerminalUI.bold("Step 3/4: Dry-run plan preview"))
        let allowSudo = promptYesNo("Allow sudo for system-level rules (DevToolsSecurity, Touch ID sudo, maxfiles LaunchDaemon, pmset/mdutil/tmutil)?", defaultYes: true)
        let previewContext = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: profile,
            rustOptions: rustOptions,
            openGuidedPanes: false,
            allowSudo: allowSudo,
            noShellRC: noShellRC,
            enabledModules: enabledModules
        )

        do {
            let preview = try YoloMacEngine.apply(context: previewContext, dryRun: true)
            TerminalUI.printApply(preview, hardware: hardware)
        } catch {
            fputs("Preview failed: \(error.localizedDescription)\n", stderr)
            return 1
        }

        // 4. Confirm & apply
        print("")
        print(TerminalUI.bold("Step 4/4: Confirm & Apply"))
        guard promptYesNo("Apply these changes now (with full backup & `yolomac revert` receipt)?", defaultYes: false) else {
            print(TerminalUI.dim("Cancelled. No changes were made."))
            return 0
        }

        let openPanes = promptYesNo("Automatically open macOS System Settings panes for guided TCC / Spotlight Privacy steps?", defaultYes: true)
        let liveContext = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: profile,
            rustOptions: rustOptions,
            openGuidedPanes: openPanes,
            allowSudo: allowSudo,
            noShellRC: noShellRC,
            enabledModules: enabledModules
        )

        do {
            let result = try YoloMacEngine.apply(context: liveContext, dryRun: false)
            TerminalUI.printApply(result, hardware: hardware)
            let hasFailure = result.outcomes.contains(where: { $0.status == .failed })
            return hasFailure ? 1 : 0
        } catch {
            fputs("Apply failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
