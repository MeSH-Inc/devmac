import Foundation

public struct GitMacOSPerfRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "dev.git-macos-perf",
        category: .devHygiene,
        title: "Enable Git macOS performance & Unicode defaults",
        summary: "Turns on core.fsmonitor, core.untrackedCache, core.precomposeUnicode, and feature.manyFiles globally for fast git status across large repos & worktrees.",
        profile: .standard,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private let keys: [(key: String, value: String)] = [
        ("core.fsmonitor", "true"),
        ("core.untrackedCache", "true"),
        ("core.precomposeUnicode", "true"),
        ("feature.manyFiles", "true"),
    ]

    private func readGitGlobal(_ key: String, runner: CommandRunner) -> String? {
        let res = runner.run("/usr/bin/git", ["config", "--global", "--get", key])
        guard res.succeeded else { return nil }
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.runner.which("git") != nil else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "git is not installed yet.")
        }
        var missing: [String] = []
        for entry in keys {
            if readGitGlobal(entry.key, runner: context.runner)?.lowercased() != entry.value {
                missing.append("\(entry.key)=\(entry.value)")
            }
        }
        if missing.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "All 4 Git macOS performance/Unicode settings are enabled.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Missing global git settings: \(missing.joined(separator: ", "))",
            remediation: "Run `yolomac apply` to set global git performance flags."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard context.runner.which("git") != nil else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "git not found on PATH.")
        }
        var pending: [(key: String, value: String, prior: String?)] = []
        for entry in keys {
            let prior = readGitGlobal(entry.key, runner: context.runner)
            if prior?.lowercased() != entry.value {
                pending.append((entry.key, entry.value, prior))
            }
        }
        if pending.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "All Git macOS perf defaults already enabled.")
        }
        let cmds = pending.map { "git config --global \($0.key) \($0.value)" }
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would set \(pending.count) global git performance settings.", commands: cmds)
        }
        for entry in pending {
            let res = context.runner.run("/usr/bin/git", ["config", "--global", entry.key, entry.value])
            guard res.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
            }
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .gitGlobalRestore,
                summary: "Restore git config --global \(entry.key)",
                payload: ["key": entry.key, "prior": entry.prior ?? "__ABSENT__"]
            ))
        }
        return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .applied, detail: "Enabled \(pending.count) Git macOS performance settings.", commands: cmds)
    }
}

public struct HomebrewAgentEnvRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "dev.homebrew-agent-env",
        category: .devHygiene,
        title: "Configure agent-friendly Homebrew environment",
        summary: "Sets HOMEBREW_NO_AUTO_UPDATE=1, HOMEBREW_NO_ANALYTICS=1, and HOMEBREW_NO_ENV_HINTS=1 so agents never stall on surprise brew updates.",
        profile: .agentic,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        if RuleHelpers.shellEnvContains(section: "homebrew", expectedSubstring: "HOMEBREW_NO_AUTO_UPDATE=1", context: context) {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Agent-friendly Homebrew env vars configured in ~/.config/yolomac/env.zsh.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "HOMEBREW_NO_AUTO_UPDATE=1 is not configured in yolomac shell env.",
            remediation: "Run `yolomac apply --profile agentic`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let body = """
        export HOMEBREW_NO_AUTO_UPDATE=1
        export HOMEBREW_NO_ANALYTICS=1
        export HOMEBREW_NO_ENV_HINTS=1
        """
        do {
            let changed = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "homebrew",
                body: body,
                context: context,
                dryRun: dryRun,
                records: &records
            )
            if !changed {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured in ~/.config/yolomac/env.zsh.")
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: dryRun ? .wouldApply : .applied,
                detail: dryRun ? "Would write Homebrew agent env vars to ~/.config/yolomac/env.zsh." : "Configured Homebrew agent env vars in ~/.config/yolomac/env.zsh.",
                commands: ["export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1"]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}
