import Foundation
import Darwin
import YoloMacCore

func runMain() -> Int32 {
    let rawArgs = Array(CommandLine.arguments.dropFirst())
    let invocation: CLIInvocation
    do {
        invocation = try CLIParser.parse(rawArgs)
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 2
    }

    switch invocation.subcommand {
    case .help:
        print(CLIParser.usageText())
        return 0
    case .version:
        print("yolomac \(CLIParser.versionString)")
        return 0
    case .completions:
        let rawShell = invocation.positionalArgs.first ?? URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh").lastPathComponent
        guard let shell = DetectedShell(rawValue: rawShell.lowercased()) else {
            fputs("Error: unsupported shell '\(rawShell)'. Supported: zsh, bash, fish\n", stderr)
            return 2
        }
        print(ShellCompletions.generate(for: shell))
        return 0
    default:
        break
    }

    // P0.2 Guard: refuse accidental `sudo yolomac` so user dotfiles/preferences aren't written as root.
    let mutatingSubcommands: Set<CLISubcommand> = [.wizard, .apply, .revert, .rust, .ack]
    if geteuid() == 0 && ProcessInfo.processInfo.environment["SUDO_USER"] != nil && !invocation.allowRoot && mutatingSubcommands.contains(invocation.subcommand) {
        fputs("Error: Do not run `yolomac` with `sudo` — running as root writes root-owned files into your home directory and targets /var/root defaults.\n", stderr)
        fputs("Run `yolomac` as your normal user; it will prompt for `sudo` automatically when needed (or pass `--allow-root` in headless root CI).\n", stderr)
        return 2
    }

    let fs = LiveFileSystem()
    let runner = LiveCommandRunner()
    let hardware = HardwareInspector.detect(runner: runner)

    switch invocation.subcommand {
    case .wizard:
        return InteractiveWizard.run(fs: fs, runner: runner, hardware: hardware, noShellRC: invocation.noShellRC)

    case .list:
        let rules = RuleRegistry.selectRules(
            profile: invocation.profile,
            enabledModules: invocation.enabledModules,
            onlyIDs: invocation.onlyIDs,
            skipIDs: invocation.skipIDs,
            includeAll: invocation.listAll
        )
        if invocation.jsonOutput {
            TerminalUI.printJSON(rules.map(\.metadata))
        } else {
            TerminalUI.printRuleList(rules, showingAll: invocation.listAll)
        }
        return 0

    case .volumes:
        let volumes = VolumeInspector.listExternalVolumes(runner: runner, fs: fs)
        if invocation.jsonOutput {
            TerminalUI.printJSON(volumes)
        } else {
            TerminalUI.printVolumes(volumes)
        }
        return 0

    case .receipts:
        let receipts = ReceiptStore(fs: fs).listReceipts()
        if invocation.jsonOutput {
            TerminalUI.printJSON(receipts)
        } else {
            TerminalUI.printReceipts(receipts)
        }
        return 0

    case .ack:
        let store = AckStore(fs: fs)
        if invocation.clearState {
            do {
                try store.clear()
                print("Cleared all acknowledged manual GUI checks.")
                return 0
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if invocation.positionalArgs.isEmpty {
            let current = store.loadAcknowledgedIDs().sorted()
            if invocation.jsonOutput {
                TerminalUI.printJSON(current)
            } else if current.isEmpty {
                print("No manual GUI checks acknowledged yet. Usage: `yolomac ack security.dev-tools spotlight.privacy-guide`")
            } else {
                print("Acknowledged manual GUI checks:")
                for id in current { print("  • \(id)") }
            }
            return 0
        }
        if let bad = RuleRegistry.validateRuleIDs(Set(invocation.positionalArgs)).first {
            if let note = bad.retiredNote {
                fputs("Error: Rule ID '\(bad.unknown)' is no longer present. \(note)\n", stderr)
            } else {
                let hint = bad.suggestion.map { " Did you mean '\($0)'?" } ?? ""
                fputs("Error: Unknown rule ID '\(bad.unknown)'.\(hint)\n", stderr)
            }
            return 2
        }
        do {
            let updated = try store.acknowledge(invocation.positionalArgs)
            print("Acknowledged \(invocation.positionalArgs.count) rule(s). Total acknowledged: \(updated.count).")
            return 0
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case .rust:
        let action = invocation.positionalArgs.first?.lowercased() ?? "status"
        switch action {
        case "status":
            let st = RustExternalManager.status(fs: fs, runner: runner)
            if invocation.jsonOutput {
                TerminalUI.printJSON(st)
            } else {
                TerminalUI.printRustStatus(st)
            }
            return 0
        case "pause":
            do {
                let msg = try RustExternalManager.pauseExternalBuildDir(fs: fs, dryRun: invocation.dryRun)
                print(msg)
                return 0
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                return 1
            }
        case "resume":
            do {
                let msg = try RustExternalManager.resumeExternalBuildDir(fs: fs, dryRun: invocation.dryRun)
                print(msg)
                return 0
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                return 1
            }
        default:
            fputs("Unknown rust action '\(action)'. Usage: `yolomac rust <status|pause|resume>`\n", stderr)
            return 2
        }

    case .audit:
        let context = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: invocation.profile,
            rustOptions: invocation.rustOptions,
            openGuidedPanes: false,
            allowSudo: invocation.allowSudo,
            noShellRC: invocation.noShellRC,
            enabledModules: invocation.enabledModules
        )
        let summary = YoloMacEngine.audit(
            context: context,
            onlyIDs: invocation.onlyIDs,
            skipIDs: invocation.skipIDs
        )
        let showHint = !invocation.profileExplicitlySet && invocation.enabledModules.isEmpty && invocation.onlyIDs.isEmpty
        if invocation.jsonOutput {
            TerminalUI.printJSON(summary)
        } else {
            TerminalUI.printAudit(summary, showProfileHint: showHint)
        }
        if summary.errorCount > 0 { return 1 }
        if invocation.strictExit && summary.needsActionCount > 0 { return 1 }
        return 0

    case .apply:
        let context = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: invocation.profile,
            rustOptions: invocation.rustOptions,
            openGuidedPanes: invocation.openPanes,
            allowSudo: invocation.allowSudo,
            noShellRC: invocation.noShellRC,
            enabledModules: invocation.enabledModules
        )

        if !invocation.dryRun && !invocation.assumeYes && !invocation.jsonOutput {
            guard isatty(STDIN_FILENO) != 0 else {
                fputs("Error: `yolomac apply` requires confirmation on an interactive terminal. Pass `--yes` to apply non-interactively or `--dry-run` to preview.\n", stderr)
                return 2
            }
            do {
                let preview = try YoloMacEngine.apply(
                    context: context,
                    dryRun: true,
                    onlyIDs: invocation.onlyIDs,
                    skipIDs: invocation.skipIDs
                )
                TerminalUI.printApply(preview, hardware: hardware)
                print("")
                print("\(TerminalUI.bold("Proceed with live apply?")) \(TerminalUI.dim("(y/N)")): ", terminator: "")
                fflush(stdout)
                let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                guard answer == "y" || answer == "yes" else {
                    print(TerminalUI.dim("Aborted. No changes were made."))
                    return 0
                }
            } catch {
                fputs("Error generating dry-run preview: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }

        do {
            let summary = try YoloMacEngine.apply(
                context: context,
                dryRun: invocation.dryRun,
                onlyIDs: invocation.onlyIDs,
                skipIDs: invocation.skipIDs
            )
            if invocation.jsonOutput {
                TerminalUI.printJSON(summary)
            } else {
                TerminalUI.printApply(summary, hardware: hardware)
            }
            let failed = summary.outcomes.contains(where: { $0.status == .failed })
            return failed ? 1 : 0
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case .revert:
        let store = ReceiptStore(fs: fs)
        if invocation.revertAll {
            let active = store.listReceipts().filter { !$0.receipt.isReverted }
            guard !active.isEmpty else {
                fputs("Error: No active unreverted receipts found. Run `yolomac receipts` to inspect history.\n", stderr)
                return 1
            }
            var summaries: [RevertSummary] = []
            var anyFailed = false
            for stored in active {
                let summary = YoloMacEngine.revert(
                    receipt: stored.receipt,
                    receiptPath: stored.path,
                    fs: fs,
                    runner: runner,
                    allowSudo: invocation.allowSudo,
                    dryRun: invocation.dryRun
                )
                summaries.append(summary)
                if summary.outcomes.contains(where: { $0.status == .failed }) {
                    anyFailed = true
                }
            }
            if invocation.jsonOutput {
                TerminalUI.printJSON(summaries)
            } else {
                for s in summaries {
                    TerminalUI.printRevert(s)
                    print("")
                }
            }
            return anyFailed ? 1 : 0
        }

        let target: StoredReceipt
        do {
            if let path = invocation.receiptPath {
                let receipt = try store.load(fromPath: path)
                if receipt.isReverted {
                    throw ReceiptStoreError.alreadyReverted(receipt.id)
                }
                target = StoredReceipt(path: path, receipt: receipt)
            } else {
                target = try store.loadLatestUnreverted()
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }

        let summary = YoloMacEngine.revert(
            receipt: target.receipt,
            receiptPath: target.path,
            fs: fs,
            runner: runner,
            allowSudo: invocation.allowSudo,
            dryRun: invocation.dryRun
        )
        if invocation.jsonOutput {
            TerminalUI.printJSON(summary)
        } else {
            TerminalUI.printRevert(summary)
        }
        let failed = summary.outcomes.contains(where: { $0.status == .failed })
        return failed ? 1 : 0

    case .openPanes:
        let requested = invocation.positionalArgs.isEmpty ? ["all"] : invocation.positionalArgs
        let paneMap: [(key: String, label: String, url: String)] = [
            ("spotlight", "Spotlight > Search Privacy", SpotlightPrivacyGuideRule.settingsURL),
            ("devtools", "Privacy & Security > Developer Tools", DeveloperToolsTCCRule.settingsURL),
            ("local-network", "Privacy & Security > Local Network", LocalNetworkPreflightRule.settingsURL),
            ("fda", "Privacy & Security > Full Disk Access", TCCPreflightRule.fullDiskURL),
            ("accessibility", "Privacy & Security > Accessibility", TCCPreflightRule.accessibilityURL),
            ("automation", "Privacy & Security > Automation", TCCPreflightRule.automationURL),
        ]
        var opened = 0
        for req in requested {
            let key = req.lowercased()
            let matches = key == "all" ? paneMap : paneMap.filter { $0.key == key }
            if matches.isEmpty {
                fputs("Unknown pane '\(req)'. Available: spotlight, devtools, local-network, fda, accessibility, automation, all\n", stderr)
                return 2
            }
            for item in matches {
                print("Opening \(item.label): \(item.url)")
                _ = runner.run("/usr/bin/open", [item.url])
                if item.key == "spotlight" {
                    let dirs = AppDetector.detectDevAndCacheDirectories(fs: fs)
                    if !dirs.isEmpty {
                        print("  Tip: in the Spotlight Privacy dialog press Cmd+Shift+. (show dotfiles) or Cmd+Shift+G (paste path):")
                        for d in dirs { print("    • \(d)") }
                        if invocation.copyToClipboard {
                            let pb = Process()
                            pb.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
                            let pipe = Pipe()
                            pb.standardInput = pipe
                            try? pb.run()
                            pipe.fileHandleForWriting.write((dirs.joined(separator: "\n") + "\n").data(using: .utf8) ?? Data())
                            try? pipe.fileHandleForWriting.close()
                            pb.waitUntilExit()
                            print("  Copied \(dirs.count) detected dev/cache path(s) to clipboard via pbcopy.")
                        }
                        if invocation.revealInFinder {
                            for d in dirs.prefix(6) {
                                _ = runner.run("/usr/bin/open", ["-R", d])
                            }
                        }
                    }
                }
                opened += 1
                if matches.count > 1 {
                    usleep(400_000)
                }
            }
        }
        return opened > 0 ? 0 : 1

    case .unquarantine:
        guard !invocation.positionalArgs.isEmpty else {
            fputs("Usage: yolomac unquarantine <path> [path...]\n", stderr)
            return 2
        }
        var exitCode: Int32 = 0
        for rawPath in invocation.positionalArgs {
            let path = fs.expandTilde(rawPath)
            guard fs.fileExists(atPath: path) else {
                fputs("Path not found: \(path)\n", stderr)
                exitCode = 1
                continue
            }
            let res = runner.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", path])
            if res.succeeded {
                print("Removed com.apple.quarantine from \(path)")
            } else {
                fputs("Failed on \(path): \(res.stderr)\n", stderr)
                exitCode = 1
            }
        }
        return exitCode

    case .awake:
        guard !invocation.positionalArgs.isEmpty else {
            fputs("Usage: yolomac awake -- <command> [args...]\n", stderr)
            return 2
        }
        return LiveCommandRunner.runForeground("/usr/bin/caffeinate", arguments: ["-dims", "--"] + invocation.positionalArgs)

    case .help, .version, .completions:
        return 0
    }
}

exit(runMain())
