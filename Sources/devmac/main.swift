import Foundation
import Darwin
import DevMacCore

func acquireMutationLock(command: String, fs: FileSystemProviding) -> DevMacProcessLock? {
    do {
        return try DevMacProcessLock.acquire(atPath: DevMacProcessLock.defaultLockPath(fs: fs), command: command)
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return nil
    }
}

func runMain() -> Int32 {
    let rawArgs = Array(CommandLine.arguments.dropFirst())
    let parsedInvocation: CLIInvocation
    do {
        parsedInvocation = try CLIParser.parse(rawArgs)
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 2
    }

    switch parsedInvocation.subcommand {
    case .help:
        if parsedInvocation.showAgentGuide {
            print(AgentGuide.markdown)
        } else {
            print(CLIParser.usageText(advanced: parsedInvocation.showAdvancedHelp || parsedInvocation.listAll))
        }
        return 0
    case .guide:
        print(AgentGuide.markdown)
        return 0
    case .version:
        print("devmac \(CLIParser.versionString)")
        return 0
    case .completions:
        let rawShell = parsedInvocation.positionalArgs.first ?? URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh").lastPathComponent
        guard let shell = DetectedShell(rawValue: rawShell.lowercased()) else {
            fputs("Error: unsupported shell '\(rawShell)'. Supported: zsh, bash, fish\n", stderr)
            return 2
        }
        print(ShellCompletions.generate(for: shell))
        return 0
    default:
        break
    }

    // Refuse accidental `sudo devmac` so user dotfiles/preferences aren't written as root
    // and broad-path home checks (`unquarantine`) never resolve against `/var/root`.
    let mutatingSubcommands: Set<CLISubcommand> = [.wizard, .apply, .revert, .ext, .gc, .ack, .unquarantine]
    if geteuid() == 0 && ProcessInfo.processInfo.environment["SUDO_USER"] != nil && !parsedInvocation.allowRoot && mutatingSubcommands.contains(parsedInvocation.subcommand) {
        fputs("Error: Do not run `devmac` with `sudo` — running as root writes root-owned files into your home directory and targets /var/root defaults.\n", stderr)
        fputs("Run `devmac` as your normal user; it will prompt for `sudo` automatically when needed (or pass `--allow-root` in headless root CI).\n", stderr)
        return 2
    }

    let fs = LiveFileSystem()
    let runner = LiveCommandRunner()
    let hardware = HardwareInspector.detect(runner: runner)

    switch parsedInvocation.subcommand {
    case .wizard:
        let wizardSaveManifest = parsedInvocation.saveManifest
            && (parsedInvocation.useSavedManifest || parsedInvocation.saveManifestExplicitlySet)
        return InteractiveWizard.run(
            fs: fs,
            runner: runner,
            hardware: hardware,
            noShellRC: parsedInvocation.noShellRC,
            dryRunOnly: parsedInvocation.dryRun,
            allowSudoDefault: parsedInvocation.allowSudo,
            saveManifest: wizardSaveManifest
        )

    case .status:
        let manifestStore = HostManifestStore(fs: fs)
        let resolved: (invocation: CLIInvocation, manifestSource: String?)
        do {
            resolved = try CLIResolver.resolveEffectiveInvocation(parsedInvocation, fs: fs)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }
        let inv = resolved.invocation
        let loadedManifest: HostManifest? = resolved.manifestSource.flatMap { try? manifestStore.load(fromPath: $0) }
        let context = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: inv.profile,
            role: inv.role,
            preset: inv.preset,
            externalVolumePath: inv.externalVolumePath,
            expectedExternalVolumeUUID: inv.expectedExternalVolumeUUID,
            gpuWiredLimitGiB: inv.gpuWiredLimitGiB,
            rustOptions: inv.rustOptions,
            openGuidedPanes: false,
            allowSudo: inv.allowSudo,
            noShellRC: inv.noShellRC,
            enabledModules: inv.enabledModules
        )
        let auditSummary = DevMacEngine.audit(context: context, onlyIDs: inv.onlyIDs, skipIDs: inv.skipIDs)
        let extStatus = ExternalOffloadManager.status(
            fs: fs,
            runner: runner,
            configuredExternalVolume: inv.externalVolumePath,
            manifestPath: parsedInvocation.configPath,
            useSavedManifest: parsedInvocation.useSavedManifest
        )
        let bootVol = VolumeInspector.inspectVolume(atPath: "/", runner: runner, fs: fs)
        let snapRes = runner.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"])
        let snapCount: Int? = snapRes.succeeded
            ? snapRes.stdout.components(separatedBy: .newlines).filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("com.apple.TimeMachine.") }.count
            : nil
        let (allReceipts, receiptDecodeErrors) = ReceiptStore(fs: fs).listReceiptsWithErrors()
        let activeReceipts = allReceipts.filter { !$0.receipt.isReverted }
        let plannedGPU = inv.enabledModules.contains(.localAI)
            ? hardware.recommendedGPUWiredLimitMiB(overrideGiB: inv.gpuWiredLimitGiB)
            : nil
        let plannedGradle = inv.enabledModules.contains(.jvmMobile)
            ? hardware.gradleHeapMiB(agentic: inv.profile.includes(.agentic))
            : nil
        let memBudget = HostMemoryBudget.inspect(
            hardware: hardware,
            fs: fs,
            runner: runner,
            plannedGPUWiredLimitMiB: plannedGPU,
            plannedGradleHeapMiB: plannedGradle
        )

        let snapshot = HostStatusSnapshot(
            hardware: hardware,
            manifestPath: resolved.manifestSource,
            manifest: loadedManifest,
            audit: auditSummary,
            externalOffload: extStatus,
            bootVolumeFreeGiB: bootVol?.freeGiB ?? 0,
            bootVolumeTotalGiB: bootVol?.totalGiB ?? 0,
            bootVolumeFreePercent: bootVol?.freePercent ?? 0,
            lowHeadroomWarning: (bootVol?.totalGiB ?? 0) > 0 && (bootVol?.freePercent ?? 100) < 15.0,
            localSnapshotCount: snapCount,
            activeReceiptCount: activeReceipts.count,
            latestReceiptID: activeReceipts.first?.receipt.id,
            receiptErrors: receiptDecodeErrors.map { "\($0.path): \($0.message)" },
            memoryBudget: memBudget.consumers.isEmpty ? nil : memBudget
        )
        if inv.jsonOutput {
            TerminalUI.printJSON(snapshot)
        } else {
            TerminalUI.printStatus(snapshot)
        }
        let hasStateError = auditSummary.errorCount > 0 || extStatus.stateWarning != nil || !receiptDecodeErrors.isEmpty
        return hasStateError ? 1 : 0

    case .list:
        let rules = RuleRegistry.selectRules(
            profile: parsedInvocation.profile,
            enabledModules: parsedInvocation.enabledModules,
            onlyIDs: parsedInvocation.onlyIDs,
            skipIDs: parsedInvocation.skipIDs,
            includeAll: parsedInvocation.listAll
        )
        if parsedInvocation.jsonOutput {
            TerminalUI.printJSON(rules.map(\.metadata))
        } else {
            TerminalUI.printRuleList(rules, showingAll: parsedInvocation.listAll)
        }
        return 0

    case .volumes:
        let volumes = VolumeInspector.listExternalVolumes(runner: runner, fs: fs)
        if parsedInvocation.jsonOutput {
            TerminalUI.printJSON(volumes)
        } else {
            TerminalUI.printVolumes(volumes)
        }
        return 0

    case .ext:
        let action = parsedInvocation.positionalArgs.first?.lowercased() ?? "status"
        switch action {
        case "status":
            let st = ExternalOffloadManager.status(
                fs: fs,
                runner: runner,
                configuredExternalVolume: parsedInvocation.externalVolumePath,
                manifestPath: parsedInvocation.configPath,
                useSavedManifest: parsedInvocation.useSavedManifest
            )
            if parsedInvocation.jsonOutput {
                TerminalUI.printJSON(st)
            } else {
                TerminalUI.printExternalStatus(st)
            }
            return st.stateWarning == nil ? 0 : 1
        case "pause":
            var lock: DevMacProcessLock? = nil
            if !parsedInvocation.dryRun {
                guard let acquired = acquireMutationLock(command: "ext pause", fs: fs) else { return 1 }
                lock = acquired
            }
            defer { lock?.release() }
            do {
                let res = try ExternalOffloadManager.pause(
                    fs: fs,
                    runner: runner,
                    dryRun: parsedInvocation.dryRun,
                    manifestPath: parsedInvocation.configPath,
                    useSavedManifest: parsedInvocation.useSavedManifest
                )
                if parsedInvocation.jsonOutput {
                    TerminalUI.printJSON(res)
                } else {
                    TerminalUI.printExternalTransition(res)
                }
                return res.succeeded ? 0 : 1
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                return 1
            }
        case "resume":
            var lock: DevMacProcessLock? = nil
            if !parsedInvocation.dryRun {
                guard let acquired = acquireMutationLock(command: "ext resume", fs: fs) else { return 1 }
                lock = acquired
            }
            defer { lock?.release() }
            do {
                let res = try ExternalOffloadManager.resume(fs: fs, runner: runner, dryRun: parsedInvocation.dryRun)
                if parsedInvocation.jsonOutput {
                    TerminalUI.printJSON(res)
                } else {
                    TerminalUI.printExternalTransition(res)
                }
                return res.succeeded ? 0 : 1
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                return 1
            }
        default:
            fputs("Unknown ext action '\(action)'. Usage: `devmac ext <status|pause|resume>`\n", stderr)
            return 2
        }

    case .discover:
        let report = HostDiscoveryEngine.run(fs: fs, runner: runner, hardware: hardware)
        if parsedInvocation.jsonOutput {
            TerminalUI.printJSON(report)
        } else {
            TerminalUI.printDiscovery(report)
        }
        return 0

    case .diskAudit:
        let report = DiskAuditEngine.run(fs: fs, runner: runner)
        if parsedInvocation.jsonOutput {
            TerminalUI.printJSON(report)
        } else {
            TerminalUI.printDiskAudit(report)
        }
        return 0

    case .gc:
        // Safe default: bare `devmac gc` runs in dry-run mode unless `--apply` is explicitly passed.
        let isDryRun = parsedInvocation.dryRun || !parsedInvocation.explicitApply
        var lock: DevMacProcessLock? = nil
        if !isDryRun {
            guard let acquired = acquireMutationLock(command: "gc", fs: fs) else { return 1 }
            lock = acquired
        }
        defer { lock?.release() }
        let gcShell = DetectedShell.from(loginShellPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        let summary = StorageGCManager.run(
            fs: fs,
            runner: runner,
            dryRun: isDryRun,
            includeExtended: parsedInvocation.gcIncludeExtended,
            preferredShell: gcShell
        )
        if parsedInvocation.jsonOutput {
            TerminalUI.printJSON(summary)
        } else {
            TerminalUI.printGC(summary)
        }
        let anyFailed = summary.tasks.contains { $0.status == "failed" }
        return anyFailed ? 1 : 0

    case .receipts:
        let (receipts, errors) = ReceiptStore(fs: fs).listReceiptsWithErrors()
        if parsedInvocation.jsonOutput {
            TerminalUI.printJSON(receipts)
            for err in errors {
                fputs("Warning: unreadable receipt \(err.path): \(err.message)\n", stderr)
            }
        } else {
            TerminalUI.printReceipts(receipts, errors: errors)
        }
        return errors.isEmpty ? 0 : 1

    case .ack:
        let store = AckStore(fs: fs)
        if parsedInvocation.clearState {
            if parsedInvocation.dryRun {
                print("Dry-run: would clear all acknowledged manual GUI checks.")
                return 0
            }
            guard let lock = acquireMutationLock(command: "ack --clear", fs: fs) else { return 1 }
            defer { lock.release() }
            do {
                try store.clear()
                print("Cleared all acknowledged manual GUI checks.")
                return 0
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if parsedInvocation.positionalArgs.isEmpty {
            let current = store.loadAcknowledgedIDs().sorted()
            if parsedInvocation.jsonOutput {
                TerminalUI.printJSON(current)
            } else if current.isEmpty {
                print("No manual GUI checks acknowledged yet. Usage: `devmac ack security.dev-tools spotlight.privacy-guide`")
            } else {
                print("Acknowledged manual GUI checks:")
                for id in current { print("  • \(id)") }
            }
            return 0
        }
        if let bad = RuleRegistry.validateRuleIDs(Set(parsedInvocation.positionalArgs)).first {
            let hint = bad.suggestion.map { " Did you mean '\($0)'?" } ?? ""
            fputs("Error: Unknown rule ID '\(bad.unknown)'.\(hint)\n", stderr)
            return 2
        }
        if parsedInvocation.dryRun {
            print("Dry-run: would acknowledge \(parsedInvocation.positionalArgs.joined(separator: ", ")).")
            return 0
        }
        guard let lock = acquireMutationLock(command: "ack", fs: fs) else { return 1 }
        defer { lock.release() }
        do {
            let updated = try store.acknowledge(parsedInvocation.positionalArgs)
            print("Acknowledged \(parsedInvocation.positionalArgs.count) rule(s). Total acknowledged: \(updated.count).")
            return 0
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case .rust:
        let action = parsedInvocation.positionalArgs.first?.lowercased() ?? "status"
        switch action {
        case "status":
            let st = RustExternalManager.status(
                fs: fs,
                runner: runner,
                manifestPath: parsedInvocation.configPath,
                useSavedManifest: parsedInvocation.useSavedManifest
            )
            if parsedInvocation.jsonOutput {
                TerminalUI.printJSON(st)
            } else {
                TerminalUI.printRustStatus(st)
            }
            return st.stateWarning == nil ? 0 : 1
        case "pause", "resume":
            fputs("Error: `devmac rust \(action)` has moved to `devmac ext \(action)` (unified external APFS offload lifecycle).\n", stderr)
            return 2
        default:
            fputs("Unknown rust action '\(action)'. Usage: `devmac rust [status]` (for pause/resume use `devmac ext <pause|resume>`).\n", stderr)
            return 2
        }

    case .audit:
        let resolved: (invocation: CLIInvocation, manifestSource: String?)
        do {
            resolved = try CLIResolver.resolveEffectiveInvocation(parsedInvocation, fs: fs)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }
        let inv = resolved.invocation
        let context = SettingContext(
            fs: fs,
            runner: runner,
            hardware: hardware,
            profile: inv.profile,
            role: inv.role,
            preset: inv.preset,
            externalVolumePath: inv.externalVolumePath,
            expectedExternalVolumeUUID: inv.expectedExternalVolumeUUID,
            gpuWiredLimitGiB: inv.gpuWiredLimitGiB,
            rustOptions: inv.rustOptions,
            openGuidedPanes: false,
            allowSudo: inv.allowSudo,
            noShellRC: inv.noShellRC,
            enabledModules: inv.enabledModules
        )
        let summary = DevMacEngine.audit(
            context: context,
            onlyIDs: inv.onlyIDs,
            skipIDs: inv.skipIDs
        )
        let showHint = resolved.manifestSource == nil && !parsedInvocation.hasExplicitPostureFlags
        if inv.jsonOutput {
            TerminalUI.printJSON(summary)
        } else {
            TerminalUI.printAudit(
                summary,
                manifestSource: resolved.manifestSource,
                showProfileHint: showHint,
                verbose: inv.verbose || inv.listAll
            )
        }
        if summary.errorCount > 0 { return 1 }
        if inv.strictExit && summary.needsActionCount > 0 { return 1 }
        return 0

    case .apply:
        // Authorization is independent of output format: `--json` NEVER bypasses confirmation!
        if !parsedInvocation.dryRun && !parsedInvocation.assumeYes {
            if parsedInvocation.jsonOutput || isatty(STDIN_FILENO) == 0 {
                fputs("Error: `devmac apply` requires confirmation on an interactive terminal. Pass `--yes` to apply non-interactively or with `--json`, or pass `--dry-run` to preview.\n", stderr)
                return 2
            }
        }

        var lock: DevMacProcessLock? = nil
        // Acquire the process lock BEFORE reading profile.json on non-interactive live applies so
        // concurrent `apply --yes` invocations cannot race on profile merge/persistence.
        if !parsedInvocation.dryRun && parsedInvocation.assumeYes {
            guard let acquired = acquireMutationLock(command: "apply", fs: fs) else { return 1 }
            lock = acquired
        }
        defer { lock?.release() }

        func buildApplyState() -> (invocation: CLIInvocation, context: SettingContext)? {
            do {
                let resolved = try CLIResolver.resolveEffectiveInvocation(parsedInvocation, fs: fs)
                let inv = resolved.invocation
                let ctx = SettingContext(
                    fs: fs,
                    runner: runner,
                    hardware: hardware,
                    profile: inv.profile,
                    role: inv.role,
                    preset: inv.preset,
                    externalVolumePath: inv.externalVolumePath,
                    expectedExternalVolumeUUID: inv.expectedExternalVolumeUUID,
                    gpuWiredLimitGiB: inv.gpuWiredLimitGiB,
                    rustOptions: inv.rustOptions,
                    openGuidedPanes: inv.openPanes,
                    allowSudo: inv.allowSudo,
                    noShellRC: inv.noShellRC,
                    enabledModules: inv.enabledModules
                )
                return (inv, ctx)
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                return nil
            }
        }

        guard var applyState = buildApplyState() else { return 1 }

        if !applyState.invocation.dryRun && !applyState.invocation.assumeYes {
            do {
                let preview = try DevMacEngine.apply(
                    context: applyState.context,
                    dryRun: true,
                    onlyIDs: applyState.invocation.onlyIDs,
                    skipIDs: applyState.invocation.skipIDs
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

            // Acquire lock after interactive confirmation and re-resolve profile.json under the lock.
            // Opus P2-4 / Astra DM-03: Abort if the effective apply plan drifted while waiting at the prompt
            // so the user never unknowingly authorizes modules, roles, or external targets they did not preview!
            guard let acquired = acquireMutationLock(command: "apply", fs: fs) else { return 1 }
            lock = acquired
            guard let refreshed = buildApplyState() else { return 1 }
            let previewInv = applyState.invocation
            let lockedInv = refreshed.invocation
            let planChanged = previewInv.profile != lockedInv.profile
                || previewInv.role != lockedInv.role
                || previewInv.preset != lockedInv.preset
                || previewInv.enabledModules != lockedInv.enabledModules
                || previewInv.externalVolumePath != lockedInv.externalVolumePath
                || previewInv.expectedExternalVolumeUUID != lockedInv.expectedExternalVolumeUUID
                || previewInv.gpuWiredLimitGiB != lockedInv.gpuWiredLimitGiB
                || previewInv.rustOptions != lockedInv.rustOptions
                || previewInv.allowSudo != lockedInv.allowSudo
                || previewInv.noShellRC != lockedInv.noShellRC
                || previewInv.onlyIDs != lockedInv.onlyIDs
                || previewInv.skipIDs != lockedInv.skipIDs
            if planChanged {
                fputs("Error: Host posture (`profile.json`) changed while awaiting confirmation; aborting so unreviewed changes are not applied. Re-run `devmac apply` to preview the updated plan.\n", stderr)
                return 1
            }
            applyState = refreshed
        }

        let inv = applyState.invocation
        let context = applyState.context

        do {
            let summary = try DevMacEngine.apply(
                context: context,
                dryRun: inv.dryRun,
                onlyIDs: inv.onlyIDs,
                skipIDs: inv.skipIDs,
                saveManifest: inv.saveManifest
            )
            if inv.jsonOutput {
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
        var lock: DevMacProcessLock? = nil
        if !parsedInvocation.dryRun {
            guard let acquired = acquireMutationLock(command: parsedInvocation.revertAll ? "revert --all" : "revert", fs: fs) else { return 1 }
            lock = acquired
        }
        defer { lock?.release() }
        let store = ReceiptStore(fs: fs)
        if parsedInvocation.revertAll {
            let (allReceipts, receiptErrors) = store.listReceiptsWithErrors()
            if !receiptErrors.isEmpty {
                fputs("Error: Refusing to run `devmac revert --all` while unreadable/corrupt receipt file(s) exist:\n", stderr)
                for err in receiptErrors {
                    fputs("  • \(err.path): \(err.message)\n", stderr)
                }
                fputs("Inspect with `devmac receipts` or revert a specific receipt with `devmac revert --receipt <path>`.\n", stderr)
                return 1
            }
            let active = allReceipts.filter { !$0.receipt.isReverted }
            guard !active.isEmpty else {
                fputs("Error: No active unreverted receipts found. Run `devmac receipts` to inspect history.\n", stderr)
                return 1
            }
            var summaries: [RevertSummary] = []
            var anyIncomplete = false
            var stackedDryRunTargets = Set<String>()
            var dryRunBlocked = false
            for stored in active {
                let summary = DevMacEngine.revert(
                    receipt: stored.receipt,
                    receiptPath: stored.path,
                    fs: fs,
                    runner: runner,
                    allowSudo: parsedInvocation.allowSudo,
                    dryRun: parsedInvocation.dryRun,
                    stackedPriorTargets: (parsedInvocation.dryRun && !dryRunBlocked) ? stackedDryRunTargets : []
                )
                summaries.append(summary)
                if !summary.isComplete {
                    anyIncomplete = true
                    if parsedInvocation.dryRun {
                        // Opus P2-3: Stop projecting stacked rollback targets past the first incomplete receipt!
                        dryRunBlocked = true
                    } else {
                        // Stop immediately in live mode: never revert older receipts out of order beneath an incomplete newer receipt!
                        break
                    }
                } else if parsedInvocation.dryRun && !dryRunBlocked {
                    stackedDryRunTargets.formUnion(DevMacEngine.dryRunTargetKeys(for: summary, receipt: stored.receipt))
                }
            }
            if parsedInvocation.jsonOutput {
                TerminalUI.printJSON(summaries)
            } else {
                for s in summaries {
                    TerminalUI.printRevert(s)
                    print("")
                }
                if anyIncomplete && !parsedInvocation.dryRun && summaries.count < active.count {
                    fputs("Stopped revert --all after incomplete receipt '\(summaries.last?.receiptID ?? "")' to preserve rollback ordering.\n", stderr)
                }
            }
            return anyIncomplete ? 1 : 0
        }

        let target: StoredReceipt
        do {
            if let path = parsedInvocation.receiptPath {
                let canonical = try store.loadCanonical(fromPath: path)
                if canonical.receipt.isReverted {
                    throw ReceiptStoreError.alreadyReverted(canonical.receipt.id)
                }
                target = canonical
            } else {
                target = try store.loadLatestUnreverted()
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }

        let summary = DevMacEngine.revert(
            receipt: target.receipt,
            receiptPath: target.path,
            fs: fs,
            runner: runner,
            allowSudo: parsedInvocation.allowSudo,
            dryRun: parsedInvocation.dryRun
        )
        if parsedInvocation.jsonOutput {
            TerminalUI.printJSON(summary)
        } else {
            TerminalUI.printRevert(summary)
        }
        return summary.isComplete ? 0 : 1

    case .openPanes:
        let requested = parsedInvocation.positionalArgs.isEmpty ? ["all"] : parsedInvocation.positionalArgs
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
                if parsedInvocation.dryRun {
                    print("Dry-run: would open \(item.label): \(item.url)")
                } else {
                    print("Opening \(item.label): \(item.url)")
                    _ = runner.run("/usr/bin/open", [item.url])
                }
                if item.key == "spotlight" {
                    let dirs = AppDetector.detectDevAndCacheDirectories(fs: fs)
                    if !dirs.isEmpty {
                        print("  Tip: in the Spotlight Privacy dialog press Cmd+Shift+. (show dotfiles) or Cmd+Shift+G (paste path):")
                        for d in dirs { print("    • \(d)") }
                        if parsedInvocation.copyToClipboard {
                            if parsedInvocation.dryRun {
                                print("  Dry-run: would copy \(dirs.count) detected dev/cache path(s) to clipboard via pbcopy.")
                            } else {
                                let pb = Process()
                                pb.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
                                let pipe = Pipe()
                                pb.standardInput = pipe
                                do {
                                    try pb.run()
                                    let payload = (dirs.joined(separator: "\n") + "\n").data(using: .utf8) ?? Data()
                                    try pipe.fileHandleForWriting.write(contentsOf: payload)
                                    try pipe.fileHandleForWriting.close()
                                    pb.waitUntilExit()
                                    if pb.terminationStatus == 0 {
                                        print("  Copied \(dirs.count) detected dev/cache path(s) to clipboard via pbcopy.")
                                    } else {
                                        fputs("  Warning: pbcopy exited with status \(pb.terminationStatus).\n", stderr)
                                    }
                                } catch {
                                    try? pipe.fileHandleForWriting.close()
                                    fputs("  Warning: failed to copy paths to clipboard via pbcopy: \(error.localizedDescription)\n", stderr)
                                }
                            }
                        }
                        if parsedInvocation.revealInFinder {
                            if parsedInvocation.dryRun {
                                print("  Dry-run: would reveal up to \(min(dirs.count, 6)) directory(s) in Finder.")
                            } else {
                                for d in dirs.prefix(6) {
                                    _ = runner.run("/usr/bin/open", ["-R", d])
                                }
                            }
                        }
                    }
                }
                opened += 1
                if !parsedInvocation.dryRun && matches.count > 1 {
                    usleep(400_000)
                }
            }
        }
        return opened > 0 ? 0 : 1

    case .unquarantine:
        guard !parsedInvocation.positionalArgs.isEmpty else {
            fputs("Usage: devmac unquarantine [--dry-run] [--yes] <path> [path...]\n", stderr)
            return 2
        }
        var exitCode: Int32 = 0
        for rawPath in parsedInvocation.positionalArgs {
            let canonical: String
            switch UnquarantineGuard.validatePath(rawPath, fs: fs) {
            case .rejectedBroadPath(_, let reason):
                fputs("Error: \(reason)\n", stderr)
                exitCode = 2
                continue
            case .notFound(let path):
                fputs("Path not found: \(path)\n", stderr)
                if exitCode == 0 { exitCode = 1 }
                continue
            case .allowed(let resolved):
                canonical = resolved
            }

            let inspection = UnquarantineGuard.inspect(inputPath: rawPath, canonicalPath: canonical, fs: fs, runner: runner)
            let sigNote = "[\(inspection.signature.summary)]"

            if case .unknown(let err) = inspection.quarantineStatus {
                fputs("Error: Could not inspect com.apple.quarantine on \(canonical): \(err)\n", stderr)
                if exitCode == 0 { exitCode = 1 }
                continue
            }

            if parsedInvocation.dryRun {
                if !inspection.hasQuarantineAttribute {
                    print("Dry-run: no com.apple.quarantine attribute found on \(canonical) \(sigNote)")
                } else if inspection.signature.requiresExplicitConfirmation {
                    print("Dry-run: would require confirmation before removing com.apple.quarantine from \(canonical) \(sigNote)")
                } else {
                    print("Dry-run: would remove com.apple.quarantine recursively from \(canonical) \(sigNote)")
                }
                continue
            }

            if !inspection.hasQuarantineAttribute {
                print("No com.apple.quarantine attribute found on \(canonical) \(sigNote)")
                continue
            }

            if inspection.signature.requiresExplicitConfirmation && !parsedInvocation.assumeYes {
                if isatty(STDIN_FILENO) != 0 {
                    print("\(TerminalUI.yellow("Warning:")) \(canonical) is \(inspection.signature.summary).")
                    print("Remove com.apple.quarantine anyway? \(TerminalUI.dim("(y/N)")): ", terminator: "")
                    fflush(stdout)
                    let ans = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                    guard ans == "y" || ans == "yes" else {
                        print("Skipped \(canonical).")
                        continue
                    }
                } else {
                    fputs("Error: Refusing to remove com.apple.quarantine from '\(canonical)' (\(inspection.signature.summary)) without confirmation. Inspect the binary and pass `--yes` if trusted.\n", stderr)
                    exitCode = 2
                    continue
                }
            }

            // Opus P2-1: Pass `-s` so `xattr -d -r -s` acts on symlinks themselves rather than stripping quarantine
            // from targets outside the inspected directory tree!
            let res = runner.run("/usr/bin/xattr", arguments: ["-d", "-r", "-s", "com.apple.quarantine", canonical], environment: nil, timeoutSeconds: nil)
            if res.succeeded {
                print("Removed com.apple.quarantine from \(canonical) \(sigNote)")
            } else {
                fputs("Failed on \(canonical): \(res.stderr)\n", stderr)
                if exitCode == 0 { exitCode = 1 }
            }
        }
        return exitCode

    case .awake:
        guard !parsedInvocation.positionalArgs.isEmpty else {
            fputs("Usage: devmac awake -- <command> [args...]\n", stderr)
            return 2
        }
        return LiveCommandRunner.runForeground("/usr/bin/caffeinate", arguments: ["-dims", "--"] + parsedInvocation.positionalArgs)

    case .help, .guide, .version, .completions:
        return 0
    }
}

exit(runMain())
