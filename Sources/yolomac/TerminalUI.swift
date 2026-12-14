import Foundation
import Darwin
import YoloMacCore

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

    static func printBanner(hardware: HardwareProfile) {
        print(bold("yolomac \(CLIParser.versionString)") + dim(" — macOS developer & agentic workflow setup"))
        print(dim("Host: macOS \(hardware.macOSVersion) (\(hardware.architecture)) | \(hardware.performanceCores)P+\(hardware.efficiencyCores)E cores | \(hardware.memoryGiB) GiB RAM"))
        print("")
    }

    static func printAudit(_ summary: AuditSummary, showProfileHint: Bool = false) {
        printBanner(hardware: summary.hardware)
        let modulesSuffix = summary.enabledModules.isEmpty
            ? ""
            : "  " + bold("Modules: ") + yellow(summary.enabledModules.map(\.cliFlag).joined(separator: ", "))
        print(bold("Audit Profile: ") + cyan(summary.profile.rawValue) + modulesSuffix)
        print("")

        var lastCategory: SettingCategory? = nil
        for item in summary.items {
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

        print("")
        print(bold("Automated: ")
            + green("\(summary.configuredCount) ok") + " · "
            + yellow("\(summary.needsActionCount) needs-fix") + " · "
            + magenta("\(summary.warningCount) warnings") + " · "
            + red("\(summary.errorCount) errors"))
        if summary.guidedCount > 0 {
            print(bold("Manual GUI: ")
                + cyan("\(summary.guidedCount) one-time check(s)")
                + dim(" (verify via `yolomac open-panes`, then silence with `yolomac ack <rule-id>`)"))
        }
        if showProfileHint {
            print(dim("Tip: run `yolomac audit --profile agentic --rust` to also check agentic and Rust rules, or `yolomac list --all` to see all profiles and optional modules."))
        }
    }

    static func printReceipts(_ receipts: [StoredReceipt]) {
        print(bold("yolomac Saved Receipts (\(receipts.count)):"))
        print("")
        if receipts.isEmpty {
            print("  No receipts saved yet.")
            return
        }
        for item in receipts {
            let r = item.receipt
            let state = r.isReverted ? dim("[REVERTED \(r.revertedAtISO8601 ?? "")]") : green("[ACTIVE]")
            print("  \(state) \(bold(r.id))  profile=\(cyan(r.profile.rawValue))  records=\(r.records.count)  created=\(r.createdAtISO8601)")
            print("          \(dim(item.path))")
        }
        print("")
        print(dim("Revert latest active receipt: `yolomac revert`  |  Revert all active: `yolomac revert --all`"))
    }

    static func printRustStatus(_ st: RustExternalStatus) {
        print(bold("yolomac Rust Routing & Cache Status"))
        print("")
        print("  Cargo version:       \(st.cargoVersion ?? "not found")")
        print("  Cargo config:        \(st.cargoConfigPath)")
        print("  Active build-dir:    \(st.activeBuildDir ?? dim("(default per-workspace target/ or symlink)"))")
        if let paused = st.pausedExternalBuildDir {
            print("  Paused external dir: \(yellow(paused)) \(dim("(run `yolomac rust resume` when reconnected)"))")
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

    static func printApply(_ summary: ApplySummary, hardware: HardwareProfile) {
        printBanner(hardware: hardware)
        let mode = summary.dryRun ? yellow("DRY-RUN PREVIEW (no changes made)") : green("LIVE APPLY")
        let modulesSuffix = summary.enabledModules.isEmpty
            ? ""
            : "  " + bold("Modules: ") + yellow(summary.enabledModules.map(\.cliFlag).joined(separator: ", "))
        print(bold("Mode: ") + mode + "  " + bold("Profile: ") + cyan(summary.profile.rawValue) + modulesSuffix)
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
        } else if let receiptPath = summary.receiptPath {
            print(green("State receipt saved: ") + receiptPath)
            print(dim("To undo all changes recorded in this run: `yolomac revert`"))
        } else {
            print(dim("No system mutations were needed; no new revert receipt created."))
        }
    }

    static func printRevert(_ summary: RevertSummary) {
        let mode = summary.dryRun ? yellow("DRY-RUN REVERT PREVIEW") : green("REVERT COMPLETE")
        print(bold("yolomac revert") + "  " + mode + dim(" (receipt: \(summary.receiptID))"))
        print("")
        for outcome in summary.outcomes {
            print("\(badge(for: outcome.status)) \(bold(outcome.ruleID))  \(outcome.title)")
            print("          \(outcome.detail)")
        }
    }

    static func printRuleList(_ rules: [SettingRule], showingAll: Bool = false) {
        let heading = showingAll
            ? "yolomac Settings Matrix (\(rules.count) rules — all profiles & opt-in modules)"
            : "yolomac Settings Matrix (\(rules.count) rules)"
        print(bold(heading))
        print("")
        var lastCat: SettingCategory? = nil
        for rule in rules {
            let m = rule.metadata
            if m.category != lastCat {
                if lastCat != nil { print("") }
                print(bold("== \(m.category.rawValue) =="))
                lastCat = m.category
            }
            let paddedScope = m.scopeLabel.padding(toLength: 25, withPad: " ", startingAt: 0)
            let styledScope: String
            if let module = m.module {
                styledScope = module == .disableBootSpotlight ? red(paddedScope) : yellow(paddedScope)
            } else {
                styledScope = cyan(paddedScope)
            }
            print("  \(bold(m.id.padding(toLength: 28, withPad: " ", startingAt: 0))) \(styledScope) \(dim(m.automation.badge.padding(toLength: 11, withPad: " ", startingAt: 0))) \(m.title)")
            print("    \(dim(m.summary))")
        }
        if !showingAll {
            print("")
            print(dim("Tip: run `yolomac list --all` to inspect all profiles and orthogonal opt-in modules (--always-on, --desktop-qol, --rust, --disable-boot-spotlight)."))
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
                print("            \(red("Rejected for Rust builds: format as APFS (ExFAT/FAT32 breaks symlinks, perms, hardlinks & clones)."))")
            } else if !vol.isWritable {
                print("            \(red("Rejected for Rust builds: volume is not writable (read-only or Time Machine backup destination)."))")
            } else if vol.freeGiB < 10 {
                print("            \(red("Rejected for Rust builds: less than 10 GiB free (\(vol.freeGiB) GiB available)."))")
            }
        }
    }

    static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }
}
