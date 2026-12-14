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
    default:
        break
    }

    let fs = LiveFileSystem()
    let runner = LiveCommandRunner()
    let hardware = HardwareInspector.detect(runner: runner)

    switch invocation.subcommand {
    case .wizard:
        return InteractiveWizard.run(fs: fs, runner: runner, hardware: hardware)

    case .list:
        let rules = RuleRegistry.selectRules(
            profile: invocation.profile,
            rustEnabled: invocation.rustOptions.enabled,
            onlyIDs: invocation.onlyIDs,
            skipIDs: invocation.skipIDs,
            explicitOptIns: invocation.explicitOptIns
        )
        if invocation.jsonOutput {
            TerminalUI.printJSON(rules.map(\.metadata))
        } else {
            TerminalUI.printRuleList(rules)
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

    case .audit:
        let context = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: invocation.profile,
            rustOptions: invocation.rustOptions,
            openGuidedPanes: false,
            allowSudo: invocation.allowSudo,
            explicitOptIns: invocation.explicitOptIns
        )
        let summary = YoloMacEngine.audit(
            context: context,
            onlyIDs: invocation.onlyIDs,
            skipIDs: invocation.skipIDs
        )
        if invocation.jsonOutput {
            TerminalUI.printJSON(summary)
        } else {
            TerminalUI.printAudit(summary)
        }
        return summary.errorCount > 0 ? 1 : 0

    case .apply:
        let context = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: invocation.profile,
            rustOptions: invocation.rustOptions,
            openGuidedPanes: invocation.openPanes,
            allowSudo: invocation.allowSudo,
            explicitOptIns: invocation.explicitOptIns
        )

        if !invocation.dryRun && !invocation.assumeYes && !invocation.jsonOutput {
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
        let receipt: StateReceipt
        do {
            if let path = invocation.receiptPath {
                receipt = try store.load(fromPath: path)
            } else {
                receipt = try store.loadLatest()
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }

        let summary = YoloMacEngine.revert(
            receipt: receipt,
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
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = ["-dims", "--"] + invocation.positionalArgs
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            fputs("Failed to launch caffeinate: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case .help, .version:
        return 0
    }
}

exit(runMain())
