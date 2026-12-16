import Foundation
import Darwin
import DevMacCore

struct HostStatusSnapshot: Codable, Sendable {
    let hardware: HardwareProfile
    let manifestPath: String?
    let manifest: HostManifest?
    let audit: AuditSummary
    let externalOffload: ExternalOffloadStatus
    let bootVolumeFreeGiB: Int
    let bootVolumeTotalGiB: Int
    let bootVolumeFreePercent: Double
    let lowHeadroomWarning: Bool
    let localSnapshotCount: Int?
    let activeReceiptCount: Int
    let latestReceiptID: String?
    let receiptErrors: [String]
    let memoryBudget: HostMemoryBudgetReport?
}

enum TerminalUI {
    static var useColor: Bool {
        if ProcessInfo.processInfo.environment["NO_COLOR"] != nil { return false }
        return isatty(STDOUT_FILENO) != 0
    }

    static func style(_ text: String, _ code: String) -> String {
        guard useColor else { return text }
        return "\u{001B}[\(code)m\(text)\u{001B}[0m"
    }

    static func bold(_ s: String) -> String { style(s, "1") }
    static func dim(_ s: String) -> String { style(s, "2") }
    static func green(_ s: String) -> String { style(s, "32") }
    static func yellow(_ s: String) -> String { style(s, "33") }
    static func red(_ s: String) -> String { style(s, "31") }
    static func cyan(_ s: String) -> String { style(s, "36") }
    static func magenta(_ s: String) -> String { style(s, "35") }

    static func badge(for status: AuditStatus) -> String {
        switch status {
        case .configured: return green("[OK]    ")
        case .needsAction: return yellow("[FIX]   ")
        case .guidedRequired: return cyan("[GUI]   ")
        case .warning: return magenta("[WARN]  ")
        case .notApplicable: return dim("[N/A]   ")
        case .error: return red("[ERR]   ")
        }
    }

    static func badge(for status: ActionStatus) -> String {
        switch status {
        case .applied: return green("[APPLIED]")
        case .wouldApply: return yellow("[DRY-RUN]")
        case .alreadyConfigured: return dim("[OK]     ")
        case .guided: return cyan("[GUI]    ")
        case .warning: return magenta("[WARN]   ")
        case .skipped: return dim("[SKIP]   ")
        case .failed: return red("[FAIL]   ")
        case .reverted: return green("[REVERT] ")
        }
    }

    static func formatBytesFromKiB(_ kib: Int64) -> String {
        let gib = Double(kib) / (1024.0 * 1024.0)
        if gib >= 1.0 {
            return String(format: "%.2f GiB", gib)
        }
        let mib = Double(kib) / 1024.0
        if mib >= 1.0 {
            return String(format: "%.1f MiB", mib)
        }
        return "\(kib) KiB"
    }

    static func printBanner(hardware: HardwareProfile) {
        let form = hardware.hasBattery ? "laptop" : "desktop"
        let hp = hardware.supportsHighPowerMode ? " | HighPower supported" : ""
        print(bold("devmac \(CLIParser.versionString)") + dim(" — macOS developer, workstation & agentic setup"))
        print(dim("Host: macOS \(hardware.macOSVersion) (\(hardware.architecture), \(form)) | \(hardware.performanceCores)P+\(hardware.efficiencyCores)E cores | \(hardware.memoryGiB) GiB RAM\(hp)"))
        print("")
    }

    static func printStatus(_ snap: HostStatusSnapshot) {
        printBanner(hardware: snap.hardware)

        print(bold("== Effective Host Posture =="))
        if let path = snap.manifestPath {
            print("  Manifest:   \(green(path))")
        } else {
            print("  Manifest:   \(dim("none loaded (run `devmac wizard` or `devmac apply` to save ~/.config/devmac/profile.json)"))")
        }
        let presetTag = snap.audit.preset.map { "  preset=\(cyan($0.rawValue))" } ?? ""
        print("  Profile:    \(cyan(snap.audit.profile.rawValue))  role=\(cyan(snap.audit.role.rawValue))\(presetTag)")
        let modList = snap.audit.enabledModules.isEmpty ? dim("(none)") : yellow(snap.audit.enabledModules.map(\.cliFlag).joined(separator: ", "))
        print("  Modules:    \(modList)")
        if let ext = snap.externalOffload.configuredVolume {
            print("  Ext APFS:   \(cyan(ext))")
        }
        if let m = snap.manifest, !m.skipIDs.isEmpty {
            print("  Skipped:    \(dim(m.skipIDs.joined(separator: ", ")))")
        }

        print("")
        print(bold("== Drift & Health Summary =="))
        let driftLine = green("\(snap.audit.configuredCount) ok") + " · "
            + (snap.audit.needsActionCount > 0 ? yellow("\(snap.audit.needsActionCount) needs-fix") : dim("0 needs-fix")) + " · "
            + (snap.audit.warningCount > 0 ? magenta("\(snap.audit.warningCount) warnings") : dim("0 warnings")) + " · "
            + (snap.audit.errorCount > 0 ? red("\(snap.audit.errorCount) errors") : dim("0 errors")) + " · "
            + (snap.audit.guidedCount > 0 ? cyan("\(snap.audit.guidedCount) manual GUI") : dim("0 GUI"))
        print("  Rules:      \(driftLine)")
        let pending = snap.audit.items.filter { $0.status == .needsAction || $0.status == .error }
        for item in pending.prefix(5) {
            print("    \(badge(for: item.status)) \(bold(item.metadata.id)) — \(item.detail)")
        }
        if pending.count > 5 {
            print("    \(dim("… and \(pending.count - 5) more (run `devmac audit` for full details)"))")
        }

        print("")
        print(bold("== External APFS Offload =="))
        if let warn = snap.externalOffload.stateWarning {
            print("  \(red("Warning:"))    \(red(warn))")
        }
        if let vol = snap.externalOffload.configuredVolume {
            let mountBadge = snap.externalOffload.volumeMounted ? green("MOUNTED") : red("UNMOUNTED")
            let pauseNote = snap.externalOffload.isPaused ? yellow(" [PAUSED -> local fallback]") : ""
            print("  Volume:     \(bold(vol))  [\(mountBadge)]\(pauseNote)")
            for b in snap.externalOffload.bindings {
                print("    • \(b.name): \(dim(b.state.rawValue)) (\(b.activePath))")
            }
        } else {
            print("  Volume:     \(dim("not configured (inspect drives with `devmac volumes`)"))")
        }

        print("")
        print(bold("== Boot APFS Headroom & Receipts =="))
        if snap.bootVolumeTotalGiB == 0 {
            print("  Boot APFS:  \(yellow("UNKNOWN")) (could not read boot volume stats from diskutil)")
        } else {
            let pctStr = String(format: "%.1f%%", snap.bootVolumeFreePercent)
            let headroomBadge = snap.lowHeadroomWarning ? red("LOW HEADROOM (<15%)") : green("HEALTHY")
            print("  Boot APFS:  \(snap.bootVolumeFreeGiB) GiB free / \(snap.bootVolumeTotalGiB) GiB total (\(pctStr))  [\(headroomBadge)]")
        }
        if let snapCount = snap.localSnapshotCount {
            print("  Snapshots:  \(snapCount) local Time Machine APFS snapshot(s) on /")
        } else {
            print("  Snapshots:  \(yellow("UNKNOWN")) (could not query `tmutil listlocalsnapshots /`)")
        }
        if let latest = snap.latestReceiptID {
            print("  Receipts:   \(snap.activeReceiptCount) active (latest: \(bold(latest)))")
        } else {
            print("  Receipts:   \(dim("0 active receipts"))")
        }
        if !snap.receiptErrors.isEmpty {
            print("  \(red("Corrupt:"))    \(red("\(snap.receiptErrors.count) unreadable receipt(s) — run `devmac receipts` to inspect"))")
        }
        if let budget = snap.memoryBudget, budget.isOvercommitted, let warn = budget.warningSummary {
            print("  \(magenta("RAM Budget:")) \(magenta(warn))")
        }

        // Actionable next-step hints (omitted when the Mac is completely healthy & synced).
        var nextSteps: [String] = []
        if let vol = snap.externalOffload.configuredVolume {
            if !snap.externalOffload.volumeMounted && !snap.externalOffload.isPaused {
                nextSteps.append("External SSD '\(vol)' is unmounted: run `devmac ext pause` to switch persistent bindings to local fallback")
            } else if snap.externalOffload.isPaused && snap.externalOffload.volumeMounted {
                nextSteps.append("External SSD '\(vol)' is reconnected: run `devmac ext resume` to restore external bindings")
            }
        }
        if snap.audit.needsActionCount > 0 {
            nextSteps.append("Drift detected (\(snap.audit.needsActionCount) rule(s)): preview fixes with `devmac apply --dry-run`")
        }
        if snap.audit.guidedCount > 0 {
            nextSteps.append("Manual GUI checks pending (\(snap.audit.guidedCount)): run `devmac open-panes`, then `devmac ack <rule-id>`")
        }
        if snap.lowHeadroomWarning {
            nextSteps.append("Low boot APFS headroom (<15%): inspect with `devmac disk-audit` and preview cleanup with `devmac gc`")
        }
        if !snap.receiptErrors.isEmpty {
            nextSteps.append("Inspect unreadable receipt(s) with `devmac receipts`")
        }
        if let budget = snap.memoryBudget, budget.isOvercommitted {
            nextSteps.append("Cross-module RAM budget is tight: lower `--gpu-wired-gb` or container VM / Gradle memory caps")
        }
        if snap.manifestPath == nil {
            nextSteps.append("No host manifest saved yet: run `devmac wizard` or `devmac apply`")
        }
        if !nextSteps.isEmpty {
            print("")
            print(bold("== Next Steps =="))
            for step in nextSteps {
                print("  • \(step)")
            }
        }
    }

    static func printAudit(_ summary: AuditSummary, manifestSource: String? = nil, showProfileHint: Bool = false, verbose: Bool = false) {
        printBanner(hardware: summary.hardware)
        if let src = manifestSource {
            print(bold("Manifest:      ") + green(src))
        }
        let presetSuffix = summary.preset.map { "  " + bold("Preset: ") + cyan($0.rawValue) } ?? ""
        let roleSuffix = "  " + bold("Role: ") + cyan(summary.role.rawValue)
        let modulesSuffix = summary.enabledModules.isEmpty
            ? ""
            : "  " + bold("Modules: ") + yellow(summary.enabledModules.map(\.cliFlag).joined(separator: ", "))
        print(bold("Audit Profile: ") + cyan(summary.profile.rawValue) + roleSuffix + presetSuffix + modulesSuffix)
        print("")

        let displayedItems: [AuditReportItem]
        if verbose {
            displayedItems = summary.items
        } else {
            displayedItems = summary.items.filter { $0.status != .configured && $0.status != .notApplicable }
        }
        let hiddenCount = summary.items.count - displayedItems.count

        if displayedItems.isEmpty {
            print(green("All \(summary.configuredCount) active rule(s) are configured cleanly."))
        } else {
            var lastCategory: SettingCategory? = nil
            for item in displayedItems {
                if item.metadata.category != lastCategory {
                    if lastCategory != nil { print("") }
                    print(bold("== \(item.metadata.category.rawValue) =="))
                    lastCategory = item.metadata.category
                }
                print("\(badge(for: item.status)) \(bold(item.metadata.id))  \(item.metadata.title) \(dim("[\(item.metadata.automation.badge)]"))")
                print("         \(item.detail)")
                if let rem = item.remediation, item.status != .configured && item.status != .notApplicable {
                    print("         \(dim("Fix: \(rem)"))")
                }
                if !item.suggestedItems.isEmpty && item.status != .configured {
                    let preview = item.suggestedItems.prefix(8)
                    for s in preview {
                        print("           • \(s)")
                    }
                    if item.suggestedItems.count > preview.count {
                        print("           \(dim("… and \(item.suggestedItems.count - preview.count) more"))")
                    }
                }
            }
        }

        print("")
        print(bold("Automated: ")
            + green("\(summary.configuredCount) ok") + " · "
            + yellow("\(summary.needsActionCount) needs-fix") + " · "
            + magenta("\(summary.warningCount) warnings") + " · "
            + red("\(summary.errorCount) errors"))
        if hiddenCount > 0 {
            print(dim("  (\(hiddenCount) passing / n/a rule(s) hidden — pass `--verbose` to list all)"))
        }
        if summary.guidedCount > 0 {
            print(bold("Manual GUI: ")
                + cyan("\(summary.guidedCount) one-time check(s)")
                + dim(" (verify via `devmac open-panes`, then silence with `devmac ack <rule-id>`)"))
        }
        if summary.needsActionCount > 0 {
            print(bold("Next step: ") + "preview automated fixes with `devmac apply --dry-run`")
        } else if summary.guidedCount > 0 {
            print(bold("Next step: ") + "review manual GUI panes with `devmac open-panes`")
        }
        if showProfileHint {
            print(dim("Tip: run `devmac list --all` to inspect all 3 optional layers & presets, or `devmac wizard` to configure and save ~/.config/devmac/profile.json."))
        }
    }

    static func printReceipts(_ receipts: [StoredReceipt], errors: [(path: String, message: String)] = []) {
        print(bold("devmac Saved Receipts (\(receipts.count)):"))
        print("")
        if receipts.isEmpty && errors.isEmpty {
            print("  No receipts saved yet.")
            return
        }
        for item in receipts {
            let r = item.receipt
            let state = r.isReverted ? dim("[REVERTED \(r.revertedAtISO8601 ?? "")]") : green("[ACTIVE]")
            let mods = r.enabledModules.isEmpty ? "" : "  modules=\(r.enabledModules.map(\.rawValue).joined(separator: ","))"
            print("  \(state) \(bold(r.id))  v\(r.schemaVersion)  profile=\(cyan(r.profile.rawValue))  role=\(cyan(r.role.rawValue))  records=\(r.records.count)\(mods)  created=\(r.createdAtISO8601)")
            print("          \(dim(item.path))")
        }
        for err in errors {
            print("  \(red("[CORRUPT]")) \(bold(err.path))")
            print("          \(red(err.message))")
        }
        print("")
        print(dim("Revert latest active receipt: `devmac revert`  |  Revert all active: `devmac revert --all`"))
    }

    static func printExternalStatus(_ st: ExternalOffloadStatus) {
        print(bold("devmac Shared External APFS Offload Status"))
        print("")
        if let vol = st.configuredVolume {
            let mountBadge = st.volumeMounted ? green("mounted") : red("NOT mounted")
            print("  External volume:  \(bold(vol)) (\(mountBadge))")
        } else {
            print("  External volume:  \(dim("(none configured)"))")
        }
        if let warn = st.stateWarning {
            print("  \(red("Warning:"))          \(red(warn))")
        }
        print("  Paused state:     \(st.isPaused ? yellow("PAUSED (using local ~/DevBuild.noindex fallback)") : green("active"))")
        print("")
        if st.bindings.isEmpty {
            print("  No external offload bindings detected yet.")
            return
        }
        print(bold("  Bindings:"))
        for b in st.bindings {
            let stateBadge: String
            switch b.state {
            case .externalMounted: stateBadge = green("[EXT OK]  ")
            case .externalUnmounted: stateBadge = red("[UNMOUNT] ")
            case .pausedLocal: stateBadge = yellow("[PAUSED]  ")
            case .autoFallbackEnv: stateBadge = cyan("[AUTO-ENV]")
            case .localOnly: stateBadge = dim("[LOCAL]   ")
            }
            print("    \(stateBadge) \(bold(b.name))")
            print("               active: \(b.activePath)")
            if let paused = b.pausedExternalPath {
                print("               paused: \(yellow(paused))")
            }
        }
    }

    static func printExternalTransition(_ res: ExternalTransitionResult) {
        let badge = res.dryRun ? yellow("[DRY-RUN]") : (res.succeeded ? green("[OK]     ") : red("[PARTIAL]"))
        print("\(badge) \(bold("devmac ext \(res.action)")) — \(res.message)")
        for change in res.changedBindings {
            print("  • \(change)")
        }
        for failure in res.failedBindings {
            print("  \(red("✗ \(failure)"))")
        }
        for note in res.notes {
            print("  \(dim("Note: \(note)"))")
        }
    }

    static func printRustStatus(_ st: RustExternalStatus) {
        print(bold("devmac Rust Routing & Cache Status"))
        print("")
        print("  Cargo version:       \(st.cargoVersion ?? "not found")")
        print("  Cargo config:        \(st.cargoConfigPath)")
        print("  Active build-dir:    \(st.activeBuildDir ?? dim("(default per-workspace target/ or symlink)"))")
        if let targetDir = st.activeTargetDir {
            print("  Active target-dir:   \(targetDir)")
        }
        if let warn = st.stateWarning {
            print("  \(red("Warning:"))             \(red(warn))")
        }
        if let paused = st.pausedExternalBuildDir {
            print("  Paused build-dir:    \(yellow(paused)) \(dim("(run `devmac ext resume` when reconnected)"))")
        }
        if let pausedTarget = st.pausedExternalTargetDir {
            print("  Paused target-dir:   \(yellow(pausedTarget)) \(dim("(run `devmac ext resume` when reconnected)"))")
        }
        if let mounted = st.externalVolumeMounted {
            print("  External volume:     \(mounted ? green("mounted") : red("NOT mounted"))")
        }
        if let stats = st.sccacheStats, !stats.isEmpty {
            print("")
            print(bold("  sccache telemetry:"))
            for line in stats.components(separatedBy: .newlines) where !line.isEmpty {
                print("    \(line)")
            }
        }
    }

    static func printDiskAudit(_ report: DiskAuditReport) {
        print(bold("devmac Disk & APFS Snapshot Audit (Read-Only)"))
        print("")
        if report.bootVolumeTotalGiB == 0 {
            print("  Boot APFS (/):     \(yellow("UNKNOWN")) (could not read boot volume stats from diskutil)")
        } else {
            let pctStr = String(format: "%.1f%%", report.bootVolumeFreePercent)
            let statusStr = report.lowHeadroomWarning ? red("LOW HEADROOM (<15% free)") : green("OK")
            print("  Boot APFS (/):     \(bold("\(report.bootVolumeFreeGiB) GiB free")) / \(report.bootVolumeTotalGiB) GiB total (\(pctStr))  [\(statusStr)]")
        }
        if let snapCount = report.localSnapshotCount {
            print("  Local snapshots:   \(snapCount) Time Machine APFS snapshot(s) on /")
            if snapCount > 0 {
                for snap in report.localSnapshots.prefix(5) {
                    print("    • \(dim(snap))")
                }
                if snapCount > 5 {
                    print("    \(dim("… and \(snapCount - 5) more"))")
                }
            }
        } else {
            print("  Local snapshots:   \(yellow("UNKNOWN")) (`tmutil listlocalsnapshots /` probe failed)")
        }
        print("")
        if report.categories.isEmpty {
            print("  No standard developer cache or build directories found.")
            return
        }
        print(bold("  Detected Developer Storage Footprint (total: \(formatBytesFromKiB(report.totalScannedKiB))):"))
        for cat in report.categories {
            let sizeStr = formatBytesFromKiB(cat.sizeKiB).padding(toLength: 11, withPad: " ", startingAt: 0)
            let styledSize = cat.sizeGiB >= 10.0 ? yellow(sizeStr) : cyan(sizeStr)
            let partialTag = cat.isPartial ? yellow(" (partial)") : ""
            print("    \(styledSize) \(bold(cat.label.padding(toLength: 26, withPad: " ", startingAt: 0))) \(dim(cat.path))\(partialTag)")
            print("                \(dim("Hint: \(cat.cleanupHint)"))")
        }
        print("")
        print(dim("Run `devmac gc --dry-run` to preview safe cache-only pruning, or `devmac gc --apply` to execute."))
    }

    static func printGC(_ summary: GCRunSummary) {
        let mode = summary.dryRun ? yellow("DRY-RUN (default; pass `--apply` to execute)") : green("LIVE PRUNE")
        print(bold("devmac gc") + "  " + mode)
        print("")
        if summary.tasks.isEmpty {
            print("  No supported cache-pruning tools (uv, pnpm, or extended brew / Xcode simctl) detected on PATH.")
            return
        }
        for task in summary.tasks {
            let badge: String
            switch task.status {
            case "would-run": badge = yellow("[DRY-RUN]")
            case "ran": badge = green("[PRUNED] ")
            case "failed": badge = red("[FAIL]   ")
            default: badge = dim("[SKIP]   ")
            }
            print("  \(badge) \(bold(task.name))")
            print("            \(dim("$ \(task.command)"))")
            print("            \(task.detail)")
        }
        if !summary.includeExtended {
            print("")
            print(dim("Only strictly disposable caches (uv, pnpm store) are included by default. Add `--include-extended` to also run `brew cleanup --prune=14` and `xcrun simctl delete unavailable`."))
        }
        if !summary.dryRun {
            print("")
            print(dim("GC log appended to \(summary.logPath)"))
        }
    }

    static func printApply(_ summary: ApplySummary, hardware: HardwareProfile) {
        printBanner(hardware: hardware)
        let mode = summary.dryRun ? yellow("DRY-RUN PREVIEW (no changes made)") : green("LIVE APPLY")
        let presetSuffix = summary.preset.map { "  " + bold("Preset: ") + cyan($0.rawValue) } ?? ""
        let modulesSuffix = summary.enabledModules.isEmpty
            ? ""
            : "  " + bold("Modules: ") + yellow(summary.enabledModules.map(\.cliFlag).joined(separator: ", "))
        print(bold("Mode: ") + mode + "  " + bold("Profile: ") + cyan(summary.profile.rawValue) + "  " + bold("Role: ") + cyan(summary.role.rawValue) + presetSuffix + modulesSuffix)
        print("")

        for outcome in summary.outcomes {
            print("\(badge(for: outcome.status)) \(bold(outcome.ruleID))  \(outcome.title)")
            print("          \(outcome.detail)")
            for cmd in outcome.commands {
                print("          \(dim("$ \(cmd)"))")
            }
            for url in outcome.guidedURLs {
                print("          \(cyan("Pane: \(url)"))")
            }
            if !outcome.suggestedItems.isEmpty {
                for item in outcome.suggestedItems.prefix(10) {
                    print("            • \(item)")
                }
                if outcome.suggestedItems.count > 10 {
                    print("            \(dim("… and \(outcome.suggestedItems.count - 10) more"))")
                }
            }
        }

        print("")
        if summary.dryRun {
            print(yellow("Dry-run complete. Re-run without --dry-run to apply."))
        } else {
            if let receiptPath = summary.receiptPath {
                print(green("State receipt saved: ") + receiptPath)
                print(dim("To undo all changes recorded in this run: `devmac revert`"))
            } else {
                let hadNonReversibleAction = summary.outcomes.contains { $0.status == .applied || $0.status == .guided }
                if hadNonReversibleAction {
                    print(dim("No reversible changes were recorded; no new revert receipt created."))
                } else {
                    print(dim("No system mutations were needed; no new revert receipt created."))
                }
            }
            if let manifestPath = summary.manifestPath {
                print(green("Host manifest saved: ") + manifestPath)
                print(dim("Bare `devmac status` and `devmac audit` will now track this Mac's declared posture."))
            }
            if let sudoCmd = summary.followUpSudoCommand {
                print("")
                print(yellow("Remaining sudo rules (\(summary.pendingSudoRuleIDs.count)) — run in an interactive terminal:"))
                print("  \(bold(sudoCmd))")
            }
            if let panesCmd = summary.followUpPanesCommand {
                print("")
                print(cyan("Manual System Settings panes — open with:"))
                print("  \(bold(panesCmd))")
            }
        }
    }

    static func printRevert(_ summary: RevertSummary) {
        let mode: String
        if summary.dryRun {
            mode = yellow("DRY-RUN REVERT PREVIEW")
        } else if summary.failedCount > 0 {
            mode = red("REVERT FAILED")
        } else if summary.conflictCount > 0 {
            mode = magenta("REVERT INCOMPLETE (manual edit conflict)")
        } else if summary.deferredSudoCount > 0 && summary.deferredUnmountedCount > 0 {
            mode = yellow("REVERT PARTIAL (sudo & unmounted volume steps deferred)")
        } else if summary.deferredSudoCount > 0 {
            mode = yellow("REVERT PARTIAL (sudo steps deferred)")
        } else if summary.deferredUnmountedCount > 0 {
            mode = yellow("REVERT PARTIAL (unmounted volume steps deferred)")
        } else if summary.preservedDirectoryCount > 0 {
            mode = green("REVERT COMPLETE") + dim(" (\(summary.preservedDirectoryCount) non-empty dir preserved)")
        } else {
            mode = green("REVERT COMPLETE")
        }
        print(bold("devmac revert") + "  " + mode + dim(" (receipt: \(summary.receiptID))"))
        print("")
        for outcome in summary.outcomes {
            print("\(badge(for: outcome.status)) \(bold(outcome.ruleID))  \(outcome.title)")
            print("          \(outcome.detail)")
            for cmd in outcome.commands {
                print("          \(dim("$ \(cmd)"))")
            }
        }
    }

    static func printRuleList(_ rules: [SettingRule], showingAll: Bool = false) {
        let heading = showingAll
            ? "devmac Settings Matrix (\(rules.count) rules — 2 base profiles + 3 optional layers)"
            : "devmac Settings Matrix (\(rules.count) rules)"
        print(bold(heading))
        print("")

        if showingAll {
            let baseRules = rules.filter { !$0.metadata.isOptInModule }
            print(bold("=== BASE PROFILES (Zero Security Weakening, Zero Lifestyle Tradeoffs) ==="))
            printRuleGroup(baseRules)

            for layer in OptionalLayer.allCases {
                let layerModules = OptInModule.allCases.filter { $0.layer == layer }
                print("")
                print(bold("=== \(layer.displayTitle.uppercased()) ==="))
                for mod in layerModules {
                    let modRules = rules.filter { $0.metadata.module == mod }
                    let flagBadge = yellow(mod.cliFlag)
                    print("  \(bold(flagBadge))  \(mod.tagline)")
                    print("    \(dim("Tradeoff: \(mod.tradeoff)"))")
                    for rule in modRules {
                        let m = rule.metadata
                        print("      • \(bold(m.id.padding(toLength: 27, withPad: " ", startingAt: 0))) \(dim(m.automation.badge.padding(toLength: 11, withPad: " ", startingAt: 0))) \(m.title)")
                    }
                }
            }

            print("")
            print(bold("=== TRANSPARENT COMPOSABLE PRESETS (`--preset <name>`) ==="))
            for preset in Preset.allCases {
                let extraMods = preset.modules.subtracting(preset.role.impliedModules).sorted().map(\.cliFlag).joined(separator: " ")
                print("  \(cyan("--preset \(preset.rawValue)".padding(toLength: 28, withPad: " ", startingAt: 0))) \(preset.summary)")
                print("    \(dim("Expands to: --profile \(preset.profile.rawValue) --role \(preset.role.rawValue) \(extraMods)"))")
            }
            return
        }

        printRuleGroup(rules)
        print("")
        print(dim("Tip: run `devmac list --all` to inspect all 3 optional layers, explicit tradeoffs, and transparent presets."))
    }

    private static func printRuleGroup(_ rules: [SettingRule]) {
        var lastCat: SettingCategory? = nil
        for rule in rules {
            let m = rule.metadata
            if m.category != lastCat {
                if lastCat != nil { print("") }
                print(bold("== \(m.category.rawValue) =="))
                lastCat = m.category
            }
            let paddedScope = m.scopeLabel.padding(toLength: 24, withPad: " ", startingAt: 0)
            let styledScope: String
            if m.module != nil {
                styledScope = yellow(paddedScope)
            } else {
                styledScope = cyan(paddedScope)
            }
            print("  \(bold(m.id.padding(toLength: 28, withPad: " ", startingAt: 0))) \(styledScope) \(dim(m.automation.badge.padding(toLength: 11, withPad: " ", startingAt: 0))) \(m.title)")
            print("    \(dim(m.summary))")
        }
    }

    static func printVolumes(_ volumes: [VolumeInfo]) {
        print(bold("Mounted External Volumes:"))
        print("")
        if volumes.isEmpty {
            print("  No external volumes currently mounted under /Volumes.")
            return
        }
        for vol in volumes {
            let badge = vol.isAPFS && vol.isWritable && vol.freeGiB >= 10
                ? green("[APFS OK]")
                : red("[UNSUITABLE]")
            print("  \(badge) \(bold(vol.mountPoint))  (\(vol.fileSystemPersonality), \(vol.freeGiB) GiB free / \(vol.totalGiB) GiB total)")
            if !vol.isAPFS {
                print("            \(red("Rejected for APFS offload: format as APFS (ExFAT/FAT32 breaks symlinks, perms, hardlinks & clones)."))")
            } else if !vol.isWritable {
                print("            \(red("Rejected for APFS offload: volume is not writable (read-only or Time Machine backup destination)."))")
            } else if vol.freeGiB < 10 {
                print("            \(red("Rejected for APFS offload: less than 10 GiB free (\(vol.freeGiB) GiB available)."))")
            }
        }
    }

    static func printDiscovery(_ report: HostDiscoveryReport) {
        printBanner(hardware: report.hardware)
        print(bold("Host Discovery (read-only):"))
        let formFactor = report.hardware.hasBattery ? "Laptop (battery)" : "Desktop (AC-only)"
        print("  Form factor:    \(formFactor)\(report.hardware.supportsHighPowerMode ? " · High Power Mode supported" : "")")
        print("  Boot APFS:      \(report.bootVolumeFreeGiB) GiB free / \(report.bootVolumeTotalGiB) GiB total")
        print("  Shell:          \(report.shell.detectedShell) (env: \(report.shell.shellEnvFile)\(report.shell.zdotdir.map { ", ZDOTDIR=\($0)" } ?? ""))")
        if !report.shell.declarativeDotfileHints.isEmpty {
            print("  Dotfiles:       \(yellow(report.shell.declarativeDotfileHints.joined(separator: ", "))) \(dim("(recommend --no-shell-rc)"))")
        }
        print("  sudo cached:    \(report.sudoCached ? green("yes") : yellow("no (use --no-sudo split in non-TTY shells)"))")
        if !report.detectedToolchains.isEmpty {
            let stackList = report.detectedToolchains.map { "\($0.cliFlag) (\($0.evidence))" }.joined(separator: ", ")
            print("  Toolchains:     \(green(stackList))")
        } else {
            print("  Toolchains:     \(dim("none auto-detected"))")
        }
        if !report.qualifiedExternalVolumes.isEmpty {
            let vols = report.qualifiedExternalVolumes.map { "\($0.mountPoint) (\($0.freeGiB) GiB free)" }.joined(separator: ", ")
            print("  External APFS:  \(green(vols))")
        } else {
            print("  External APFS:  \(dim("none mounted"))")
        }
        if !report.otherExternalVolumes.isEmpty {
            let bad = report.otherExternalVolumes.map { "\($0.mountPoint) (\($0.fileSystemPersonality), \($0.freeGiB) GiB free)" }.joined(separator: ", ")
            print("  Unsuitable vol: \(yellow(bad))")
        }
        if let warn = report.memoryBudget.warningSummary {
            print("  Memory budget:  \(yellow(warn))")
        }
        print("  Actionable:     \(report.actionableAuditItems.count) item(s) against \(report.savedManifest != nil ? "saved profile.json" : "standard baseline")")
        print("")
        print(dim("Tip: pass `--json` for structured agent output, or run `devmac guide` for the agent interview playbook."))
    }

    static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }
}
