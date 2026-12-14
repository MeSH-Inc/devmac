import Foundation

public struct DesktopFinderRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "desktop.finder",
        category: .desktop,
        title: "Developer Finder defaults (extensions, hidden dotfiles, path bar)",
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
        for s in specs {
            let cur = RuleHelpers.readDefault(domain: s.domain, key: s.key, runner: context.runner)
            let expected = s.value ? ["1", "true"] : ["0", "false"]
            if cur == nil || !expected.contains(cur!.lowercased()) {
                missing.append("\(s.domain).\(s.key)")
            }
        }
        if missing.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Developer Finder visibility defaults configured.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Not yet set: \(missing.joined(separator: ", "))",
            remediation: "Run `yolomac apply --desktop-qol` (or `--only desktop.finder`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        var cmds: [String] = []
        for s in specs {
            cmds.append("defaults write \(s.domain) \(s.key) -bool \(s.value)")
            let res = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: s.domain, key: s.key, value: s.value, context: context, dryRun: dryRun, records: &records)
            if !res.succeeded {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
            }
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would apply developer Finder defaults." : "Applied developer Finder defaults (restart Finder for full effect).",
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
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "NSGlobalDomain.ApplePressAndHoldEnabled is not set to false (macOS press-and-hold accent popup active).",
            remediation: "Run `yolomac apply --desktop-qol` (or `--only desktop.key-repeat`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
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
