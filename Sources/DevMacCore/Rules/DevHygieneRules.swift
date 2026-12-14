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

    private func hasRealGit(runner: CommandRunner) -> Bool {
        guard let gitPath = runner.which("git") else { return false }
        // On a fresh Mac without Xcode CLT, /usr/bin/git is an Apple shim that triggers a GUI install dialog.
        if gitPath == "/usr/bin/git" {
            return XcodeCLTRule.isInstalled(runner: runner)
        }
        return true
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard hasRealGit(runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .notApplicable,
                detail: "git is not installed yet (install Xcode Command Line Tools via `xcode-select --install` first)."
            )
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
            remediation: "Run `devmac apply` to set global git performance flags."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard hasRealGit(runner: context.runner) else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "git / Xcode Command Line Tools not installed yet (`xcode-select --install`).")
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
        if RuleHelpers.isEnvConfigured(varName: "HOMEBREW_NO_AUTO_UPDATE", expectedSubstring: "1", section: "homebrew", context: context) {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Agent-friendly Homebrew env vars (HOMEBREW_NO_AUTO_UPDATE=1) are active.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "HOMEBREW_NO_AUTO_UPDATE=1 is not configured.",
            remediation: "Run `devmac apply --profile agentic`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Agent-friendly Homebrew env vars are already configured.")
        }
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
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured in \(context.shellEnvFile).")
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: dryRun ? .wouldApply : .applied,
                detail: dryRun ? "Would write Homebrew agent env vars to \(context.shellEnvFile)." : "Configured Homebrew agent env vars in \(context.shellEnvFile).",
                commands: ["export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1"]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct QuietCLIEnvRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "dev.quiet-cli-env",
        category: .devHygiene,
        title: "Suppress cross-ecosystem CLI telemetry pings & update-nag banners",
        summary: "Exports DO_NOT_TRACK=1, Next/Turbo/Nuxt/Astro/Expo/Storybook/.NET/HashiCorp telemetry opt-outs, and disables pip/npm update-notifier/fund noise (opt-in because it exports ~12 env vars).",
        module: .quietCLI,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public static let quietExports: String = """
    export DO_NOT_TRACK=1
    export NEXT_TELEMETRY_DISABLED=1
    export TURBO_TELEMETRY_DISABLED=1
    export NUXT_TELEMETRY_DISABLED=1
    export ASTRO_TELEMETRY_DISABLED=1
    export EXPO_NO_TELEMETRY=1
    export STORYBOOK_DISABLE_TELEMETRY=1
    export DOTNET_CLI_TELEMETRY_OPTOUT=1
    export CHECKPOINT_DISABLE=1
    export PIP_DISABLE_PIP_VERSION_CHECK=1
    export NPM_CONFIG_FUND=false
    export NPM_CONFIG_UPDATE_NOTIFIER=false
    """

    public func audit(context: SettingContext) -> AuditReportItem {
        let configured = RuleHelpers.isEnvConfigured(varName: "DO_NOT_TRACK", expectedSubstring: "1", section: "quiet-cli", context: context)
            && RuleHelpers.shellEnvContains(section: "quiet-cli", expectedSubstring: "NPM_CONFIG_UPDATE_NOTIFIER", context: context)
        if configured {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Cross-ecosystem CLI telemetry & update-nag suppression is active.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Cross-ecosystem CLI telemetry/banner opt-out env block is not configured.",
            remediation: "Run `devmac apply --quiet-cli`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        do {
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "quiet-cli",
                body: Self.quietExports,
                context: context,
                dryRun: dryRun,
                records: &records
            )
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: dryRun ? .wouldApply : .applied,
                detail: dryRun
                    ? "Would write 12 CLI telemetry & update-banner opt-out env vars to \(context.shellEnvFile)."
                    : "Configured cross-ecosystem CLI telemetry & update-banner opt-outs in \(context.shellEnvFile).",
                commands: ["Write quiet-cli env block (DO_NOT_TRACK=1, NEXT/TURBO/DOTNET/pip/npm) to \(context.shellEnvFile)"]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}
