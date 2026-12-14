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

    private func readGitGlobal(_ key: String, gitBin: String, runner: CommandRunner) -> String? {
        let res = runner.run(gitBin, ["config", "--global", "--get", key])
        guard res.succeeded else { return nil }
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let gitBin = RuleHelpers.resolveUsableGit(runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .notApplicable,
                detail: "git is not installed yet (install Xcode Command Line Tools via `xcode-select --install` first)."
            )
        }
        var missing: [String] = []
        for entry in keys {
            if readGitGlobal(entry.key, gitBin: gitBin, runner: context.runner)?.lowercased() != entry.value {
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
        guard let gitBin = RuleHelpers.resolveUsableGit(runner: context.runner) else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "git / Xcode Command Line Tools not installed yet (`xcode-select --install`).")
        }
        var pending: [(key: String, value: String, prior: String?)] = []
        for entry in keys {
            let prior = readGitGlobal(entry.key, gitBin: gitBin, runner: context.runner)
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
            let res = context.runner.run(gitBin, ["config", "--global", entry.key, entry.value])
            guard res.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
            }
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .gitGlobalRestore,
                summary: "Restore git config --global \(entry.key)",
                payload: ["key": entry.key, "prior": entry.prior ?? "__ABSENT__", "appliedValue": entry.value]
            ))
            do {
                try context.persistRecords(records)
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Set git \(entry.key) but failed persisting receipt checkpoint: \(error.localizedDescription)")
            }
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
        let autoOff = RuleHelpers.isEnvConfigured(varName: "HOMEBREW_NO_AUTO_UPDATE", expectedSubstring: "1", section: "homebrew", context: context)
        let analyticsOff = RuleHelpers.isEnvConfigured(varName: "HOMEBREW_NO_ANALYTICS", expectedSubstring: "1", section: "homebrew", context: context)
        let hintsOff = RuleHelpers.isEnvConfigured(varName: "HOMEBREW_NO_ENV_HINTS", expectedSubstring: "1", section: "homebrew", context: context)
        if autoOff && analyticsOff && hintsOff {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "All 3 agent-friendly Homebrew env vars (HOMEBREW_NO_AUTO_UPDATE, HOMEBREW_NO_ANALYTICS, HOMEBREW_NO_ENV_HINTS) are active.")
        }
        var missing: [String] = []
        if !autoOff { missing.append("HOMEBREW_NO_AUTO_UPDATE=1") }
        if !analyticsOff { missing.append("HOMEBREW_NO_ANALYTICS=1") }
        if !hintsOff { missing.append("HOMEBREW_NO_ENV_HINTS=1") }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Missing Homebrew agent env var(s): \(missing.joined(separator: ", ")).",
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

    public static let quietExportSpecs: [(key: String, value: String)] = [
        ("DO_NOT_TRACK", "1"),
        ("NEXT_TELEMETRY_DISABLED", "1"),
        ("TURBO_TELEMETRY_DISABLED", "1"),
        ("NUXT_TELEMETRY_DISABLED", "1"),
        ("ASTRO_TELEMETRY_DISABLED", "1"),
        ("EXPO_NO_TELEMETRY", "1"),
        ("STORYBOOK_DISABLE_TELEMETRY", "1"),
        ("DOTNET_CLI_TELEMETRY_OPTOUT", "1"),
        ("CHECKPOINT_DISABLE", "1"),
        ("PIP_DISABLE_PIP_VERSION_CHECK", "1"),
        ("NPM_CONFIG_FUND", "false"),
        ("NPM_CONFIG_UPDATE_NOTIFIER", "false"),
    ]

    public static let quietExports: String = quietExportSpecs
        .map { "export \($0.key)=\($0.value)" }
        .joined(separator: "\n")

    public func audit(context: SettingContext) -> AuditReportItem {
        let exactSection = RuleHelpers.shellEnvSectionMatches(section: "quiet-cli", expectedBody: Self.quietExports, preFormatted: false, context: context)
        let allConfiguredExternally = Self.quietExportSpecs.allSatisfy { spec in
            RuleHelpers.isEnvConfigured(varName: spec.key, expectedSubstring: spec.value, section: "quiet-cli", context: context)
        }
        if exactSection || allConfiguredExternally {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Cross-ecosystem CLI telemetry & update-nag suppression is active (all \(Self.quietExportSpecs.count) exports verified).")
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
