import Foundation

public struct DesktopFinderRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "desktop.finder",
        category: .desktop,
        title: "Developer Finder visibility defaults (extensions, hidden dotfiles, path bar)",
        summary: "Shows all filename extensions, hidden dotfiles, and the Finder path bar (tradeoff: shows dotfiles like .DS_Store in Finder).",
        module: .desktopQoL,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private let specs: [(domain: String, key: String, value: Bool)] = [
        ("NSGlobalDomain", "AppleShowAllExtensions", true),
        ("com.apple.finder", "AppleShowAllFiles", true),
        ("com.apple.finder", "ShowPathbar", true),
    ]

    public func audit(context: SettingContext) -> AuditReportItem {
        var missing: [String] = []
        var mdmForced: [String] = []
        for s in specs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            let expected = s.value ? ["1", "true"] : ["0", "false"]
            if cur == nil || !expected.contains(cur!.lowercased()) {
                if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) {
                    mdmForced.append("\(s.domain).\(s.key)")
                } else {
                    missing.append("\(s.domain).\(s.key)")
                }
            }
        }
        if missing.isEmpty && mdmForced.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Developer Finder visibility defaults configured.")
        }
        if missing.isEmpty && !mdmForced.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Finder defaults are enforced by an MDM profile (\(mdmForced.joined(separator: ", "))) and cannot be overridden locally.",
                remediation: "Skip with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Not yet set: \(missing.joined(separator: ", "))" + (mdmForced.isEmpty ? "" : " (MDM-managed: \(mdmForced.joined(separator: ", ")))"),
            remediation: "Run `devmac apply --desktop-qol` (or `--only desktop.finder`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
        }
        var cmds: [String] = []
        for s in specs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            let expected = s.value ? ["1", "true"] : ["0", "false"]
            if let cur, expected.contains(cur.lowercased()) { continue }
            if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) { continue }
            cmds.append("defaults write \(s.domain) \(s.key) -bool \(s.value)")
            let res = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: s.domain, key: s.key, value: s.value, context: context, dryRun: dryRun, records: &records)
            if !res.succeeded {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
            }
        }
        let finderRunning = !RuleHelpers.runningProcesses(matchingNames: ["Finder"], runner: context.runner).isEmpty
        let finderNote = finderRunning ? " (Finder is running — run `killall Finder` for immediate effect)" : " (restart Finder for full effect)"
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would apply developer Finder defaults." : "Applied developer Finder defaults\(finderNote).",
            commands: cmds
        )
    }
}

public struct DesktopKeyRepeatRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "desktop.key-repeat",
        category: .desktop,
        title: "Enable key-repeat in editors (disable press-and-hold accent picker)",
        summary: "Sets ApplePressAndHoldEnabled=false so holding keys repeats in Vim/VS Code/Cursor (tradeoff: disables long-press diacritics like é/ñ; skip with `--skip desktop.key-repeat`).",
        module: .desktopQoL,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let cur = RuleHelpers.readDefault(domain: "NSGlobalDomain", key: "ApplePressAndHoldEnabled", runner: context.runner)
        if cur == "0" || cur?.lowercased() == "false" {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Editor key-repeat enabled (ApplePressAndHoldEnabled=false).")
        }
        if RuleHelpers.isPreferenceManagedByMDM(domain: "NSGlobalDomain", key: "ApplePressAndHoldEnabled", runner: context.runner) {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "NSGlobalDomain.ApplePressAndHoldEnabled is enforced by an MDM profile and cannot be overridden locally.",
                remediation: "Skip with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "NSGlobalDomain.ApplePressAndHoldEnabled is not set to false (macOS press-and-hold accent popup active).",
            remediation: "Run `devmac apply --desktop-qol` (or `--only desktop.key-repeat`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
        }
        let cmd = "defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false"
        let res = RuleHelpers.writeDefaultBool(
            ruleID: metadata.id,
            domain: "NSGlobalDomain",
            key: "ApplePressAndHoldEnabled",
            value: false,
            context: context,
            dryRun: dryRun,
            records: &records
        )
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would set NSGlobalDomain ApplePressAndHoldEnabled=false." : "Enabled editor key-repeat (restart apps or log out/in for full effect).",
            commands: [cmd]
        )
    }
}

public struct DesktopTypingRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "desktop.typing",
        category: .desktop,
        title: "Fast key repeat, disable smart quotes/dashes & enable Full Keyboard Access",
        summary: "Sets KeyRepeat=2, InitialKeyRepeat=15, disables curly quotes/em-dash/auto-period/auto-correct substitutions, and enables Tab across all dialog buttons (skip with `--skip desktop.typing`).",
        module: .desktopQoL,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private let intSpecs: [(domain: String, key: String, value: Int)] = [
        ("NSGlobalDomain", "KeyRepeat", 2),
        ("NSGlobalDomain", "InitialKeyRepeat", 15),
        ("NSGlobalDomain", "AppleKeyboardUIMode", 2),
    ]

    private let boolSpecs: [(domain: String, key: String, value: Bool)] = [
        ("NSGlobalDomain", "NSAutomaticQuoteSubstitutionEnabled", false),
        ("NSGlobalDomain", "NSAutomaticDashSubstitutionEnabled", false),
        ("NSGlobalDomain", "NSAutomaticPeriodSubstitutionEnabled", false),
        ("NSGlobalDomain", "NSAutomaticSpellingCorrectionEnabled", false),
    ]

    public func audit(context: SettingContext) -> AuditReportItem {
        var missing: [String] = []
        var mdmForced: [String] = []
        for s in intSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            if cur != "\(s.value)" {
                if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) {
                    mdmForced.append("\(s.domain).\(s.key)")
                } else {
                    missing.append("\(s.key)=\(s.value)")
                }
            }
        }
        for s in boolSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            let expected = s.value ? ["1", "true"] : ["0", "false"]
            if cur == nil || !expected.contains(cur!.lowercased()) {
                if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) {
                    mdmForced.append("\(s.domain).\(s.key)")
                } else {
                    missing.append("\(s.key)=\(s.value)")
                }
            }
        }
        if missing.isEmpty && mdmForced.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Fast key repeat, anti-smart-text, and Full Keyboard Access configured.")
        }
        if missing.isEmpty && !mdmForced.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Typing defaults are enforced by an MDM profile (\(mdmForced.joined(separator: ", "))) and cannot be overridden locally.",
                remediation: "Skip with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Not yet set: \(missing.joined(separator: ", "))" + (mdmForced.isEmpty ? "" : " (MDM-managed: \(mdmForced.joined(separator: ", ")))"),
            remediation: "Run `devmac apply --desktop-qol` (or `--only desktop.typing`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
        }
        var cmds: [String] = []
        for s in intSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            if cur == "\(s.value)" { continue }
            if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) { continue }
            cmds.append("defaults write \(s.domain) \(s.key) -int \(s.value)")
            let res = RuleHelpers.writeDefaultInt(ruleID: metadata.id, domain: s.domain, key: s.key, value: s.value, context: context, dryRun: dryRun, records: &records)
            if !res.succeeded { return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr) }
        }
        for s in boolSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            let expected = s.value ? ["1", "true"] : ["0", "false"]
            if let cur, expected.contains(cur.lowercased()) { continue }
            if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) { continue }
            cmds.append("defaults write \(s.domain) \(s.key) -bool \(s.value)")
            let res = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: s.domain, key: s.key, value: s.value, context: context, dryRun: dryRun, records: &records)
            if !res.succeeded { return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr) }
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would configure fast key repeat, disable smart quotes/dashes, and enable Full Keyboard Access." : "Configured fast key repeat, anti-smart-text, and Full Keyboard Access.",
            commands: cmds
        )
    }
}

public struct DesktopSaveLocalRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "desktop.save-local",
        category: .desktop,
        title: "Save to disk (not iCloud) by default, expand Save/Print panels, Finder polish & ~/Screenshots",
        summary: "Prevents native apps defaulting Save dialogs to iCloud Drive, expands Save/Print dialogs, scopes Finder search to current folder, sorts folders first, and routes screenshots to ~/Screenshots.",
        module: .desktopQoL,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private let boolSpecs: [(domain: String, key: String, value: Bool)] = [
        ("NSGlobalDomain", "NSDocumentSaveNewDocumentsToCloud", false),
        ("NSGlobalDomain", "NSNavPanelExpandedStateForSaveMode", true),
        ("NSGlobalDomain", "NSNavPanelExpandedStateForSaveMode2", true),
        ("NSGlobalDomain", "PMPrintingExpandedStateForPrint", true),
        ("NSGlobalDomain", "PMPrintingExpandedStateForPrint2", true),
        ("com.apple.finder", "ShowStatusBar", true),
        ("com.apple.finder", "_FXSortFoldersFirst", true),
        ("com.apple.finder", "FXEnableExtensionChangeWarning", false),
    ]

    public func audit(context: SettingContext) -> AuditReportItem {
        var missing: [String] = []
        var mdmForced: [String] = []
        for s in boolSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            let expected = s.value ? ["1", "true"] : ["0", "false"]
            if cur == nil || !expected.contains(cur!.lowercased()) {
                if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) {
                    mdmForced.append("\(s.domain).\(s.key)")
                } else {
                    missing.append("\(s.domain).\(s.key)")
                }
            }
        }
        if RuleHelpers.readDefault(domain: "com.apple.finder", key: "FXDefaultSearchScope", runner: context.runner) != "SCcf" {
            if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.finder", key: "FXDefaultSearchScope", runner: context.runner) {
                mdmForced.append("com.apple.finder.FXDefaultSearchScope")
            } else {
                missing.append("com.apple.finder.FXDefaultSearchScope=SCcf")
            }
        }
        let screenshotsDir = context.fs.expandTilde("~/Screenshots")
        if RuleHelpers.readDefault(domain: "com.apple.screencapture", key: "location", runner: context.runner) != screenshotsDir {
            if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.screencapture", key: "location", runner: context.runner) {
                mdmForced.append("com.apple.screencapture.location")
            } else {
                missing.append("com.apple.screencapture.location=\(screenshotsDir)")
            }
        }
        if missing.isEmpty && mdmForced.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Save-to-disk default, expanded panels, Finder search/sort polish, and ~/Screenshots configured.")
        }
        if missing.isEmpty && !mdmForced.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Save-local / Finder defaults are enforced by an MDM profile (\(mdmForced.joined(separator: ", "))) and cannot be overridden locally.",
                remediation: "Skip with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Pending: \(missing.prefix(5).joined(separator: ", "))" + (missing.count > 5 ? " (+\(missing.count - 5) more)" : "") + (mdmForced.isEmpty ? "" : " (MDM-managed: \(mdmForced.count))"),
            remediation: "Run `devmac apply --desktop-qol` (or `--only desktop.save-local`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
        }
        let screenshotsDir = context.fs.expandTilde("~/Screenshots")
        var cmds: [String] = []
        let curShot = RuleHelpers.readDefault(domain: "com.apple.screencapture", key: "location", runner: context.runner)
        let shotNeedsWrite = curShot != screenshotsDir && !RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.screencapture", key: "location", runner: context.runner)
        if !dryRun && shotNeedsWrite && !context.fs.isDirectory(atPath: screenshotsDir) {
            do {
                try context.fs.createDirectory(atPath: screenshotsDir)
                records.append(RevertRecord(
                    ruleID: metadata.id,
                    kind: .removeDirectoryIfEmpty,
                    summary: "Remove \(screenshotsDir) if empty",
                    payload: ["path": screenshotsDir]
                ))
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }
        }
        for s in boolSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            let expected = s.value ? ["1", "true"] : ["0", "false"]
            if let cur, expected.contains(cur.lowercased()) { continue }
            if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) { continue }
            cmds.append("defaults write \(s.domain) \(s.key) -bool \(s.value)")
            let res = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: s.domain, key: s.key, value: s.value, context: context, dryRun: dryRun, records: &records)
            if !res.succeeded { return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr) }
        }
        let curScope = RuleHelpers.readDefault(domain: "com.apple.finder", key: "FXDefaultSearchScope", runner: context.runner)
        if curScope != "SCcf" && !RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.finder", key: "FXDefaultSearchScope", runner: context.runner) {
            cmds.append("defaults write com.apple.finder FXDefaultSearchScope -string SCcf")
            let rScope = RuleHelpers.writeDefaultString(ruleID: metadata.id, domain: "com.apple.finder", key: "FXDefaultSearchScope", value: "SCcf", context: context, dryRun: dryRun, records: &records)
            if !rScope.succeeded { return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: rScope.stderr) }
        }
        if shotNeedsWrite {
            cmds.append("defaults write com.apple.screencapture location -string \"\(screenshotsDir)\"")
            let rShot = RuleHelpers.writeDefaultString(ruleID: metadata.id, domain: "com.apple.screencapture", key: "location", value: screenshotsDir, context: context, dryRun: dryRun, records: &records)
            if !rShot.succeeded { return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: rShot.stderr) }
        }
        let finderRunning = !RuleHelpers.runningProcesses(matchingNames: ["Finder"], runner: context.runner).isEmpty
        let finderNote = (!dryRun && finderRunning) ? " (Finder is running — run `killall Finder` for immediate effect)" : ""
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would apply save-local, Finder polish, and ~/Screenshots defaults." : "Applied save-local, Finder polish, and ~/Screenshots defaults\(finderNote).",
            commands: cmds
        )
    }
}

public struct DesktopSnappyUIRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "desktop.snappy-ui",
        category: .desktop,
        title: "Snappy Dock auto-hide, faster Mission Control & Ctrl+Cmd window dragging",
        summary: "Removes Dock auto-hide delay (0s, 0.15s slide), speeds Mission Control animation (0.1s), and enables Ctrl+Cmd+Drag anywhere on a window (skip with `--skip desktop.snappy-ui`).",
        module: .desktopQoL,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private let floatSpecs: [(domain: String, key: String, value: Double)] = [
        ("com.apple.dock", "autohide-delay", 0.0),
        ("com.apple.dock", "autohide-time-modifier", 0.15),
        ("com.apple.dock", "expose-animation-duration", 0.1),
    ]

    public func audit(context: SettingContext) -> AuditReportItem {
        var missing: [String] = []
        var mdmForced: [String] = []
        for s in floatSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner).flatMap(Double.init)
            if cur == nil || abs(cur! - s.value) > 0.01 {
                if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) {
                    mdmForced.append("\(s.domain).\(s.key)")
                } else {
                    missing.append("\(s.domain).\(s.key)=\(s.value)")
                }
            }
        }
        let drag = RuleHelpers.readDefault(domain: "NSGlobalDomain", key: "NSWindowShouldDragOnGesture", runner: context.runner)
        if drag != "1" && drag?.lowercased() != "true" {
            if RuleHelpers.isPreferenceManagedByMDM(domain: "NSGlobalDomain", key: "NSWindowShouldDragOnGesture", runner: context.runner) {
                mdmForced.append("NSGlobalDomain.NSWindowShouldDragOnGesture")
            } else {
                missing.append("NSGlobalDomain.NSWindowShouldDragOnGesture=true")
            }
        }
        if missing.isEmpty && mdmForced.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Snappy Dock, Mission Control, and Ctrl+Cmd+Drag window gesture configured.")
        }
        if missing.isEmpty && !mdmForced.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Dock / UI defaults are enforced by an MDM profile (\(mdmForced.joined(separator: ", "))) and cannot be overridden locally.",
                remediation: "Skip with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Pending: \(missing.joined(separator: ", "))" + (mdmForced.isEmpty ? "" : " (MDM-managed: \(mdmForced.joined(separator: ", ")))"),
            remediation: "Run `devmac apply --desktop-qol` (or `--only desktop.snappy-ui`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
        }
        var cmds: [String] = []
        for s in floatSpecs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner).flatMap(Double.init)
            if let cur, abs(cur - s.value) <= 0.01 { continue }
            if RuleHelpers.isPreferenceManagedByMDM(domain: s.domain, key: s.key, runner: context.runner) { continue }
            cmds.append("defaults write \(s.domain) \(s.key) -float \(String(format: "%g", s.value))")
            let res = RuleHelpers.writeDefaultFloat(ruleID: metadata.id, domain: s.domain, key: s.key, value: s.value, context: context, dryRun: dryRun, records: &records)
            if !res.succeeded { return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr) }
        }
        let curDrag = RuleHelpers.readDefault(domain: "NSGlobalDomain", key: "NSWindowShouldDragOnGesture", runner: context.runner)
        let dragAlreadyOn = curDrag == "1" || curDrag?.lowercased() == "true"
        if !dragAlreadyOn && !RuleHelpers.isPreferenceManagedByMDM(domain: "NSGlobalDomain", key: "NSWindowShouldDragOnGesture", runner: context.runner) {
            cmds.append("defaults write NSGlobalDomain NSWindowShouldDragOnGesture -bool true")
            let rDrag = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: "NSGlobalDomain", key: "NSWindowShouldDragOnGesture", value: true, context: context, dryRun: dryRun, records: &records)
            if !rDrag.succeeded { return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: rDrag.stderr) }
        }
        let dockRunning = !RuleHelpers.runningProcesses(matchingNames: ["Dock"], runner: context.runner).isEmpty
        let dockNote = dockRunning ? " (Dock is running — run `killall Dock` for immediate Dock effect)" : " (run `killall Dock` for immediate Dock effect)"
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would apply snappy Dock/Mission Control/window-drag defaults." : "Applied snappy UI defaults\(dockNote).",
            commands: cmds
        )
    }
}
