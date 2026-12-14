import Foundation

public enum RuleRegistry {
    public static func allRules() -> [SettingRule] {
        [
            // Spotlight
            SpotlightNoIndexRootRule(),
            SpotlightPrivacyGuideRule(),
            SpotlightGlobalDisableRule(),
            // Security, Gatekeeper & TCC
            DeveloperToolsTCCRule(),
            DevToolsSecurityRule(),
            TouchIDSudoRule(),
            LocalNetworkPreflightRule(),
            TCCPreflightRule(),
            BrewNoQuarantineRule(),
            FirewallAuditRule(),
            LSQuarantineOffRule(),
            // Storage, Time Machine & iCloud
            TimeMachineExclusionsRule(),
            ICloudWorkspaceAuditRule(),
            DisableDSStoreRule(),
            DevFinderQoLRule(),
            // Limits, Concurrency & Sleep
            MaxFilesLimitRule(),
            CrashReporterDialogRule(),
            AppNapDisableRule(),
            PowerACAwakeRule(),
            // Git & Homebrew Hygiene
            GitMacOSPerfRule(),
            HomebrewAgentEnvRule(),
            // Optional External-SSD & Agentic Rust Module
            RustExternalVolumePrepRule(),
            RustCargoConfigRule(),
            RustCacheEnvAndDaemonRule(),
            RustToolingAuditRule(),
        ]
    }

    public static func selectRules(
        profile: Profile,
        rustEnabled: Bool,
        onlyIDs: Set<String> = [],
        skipIDs: Set<String> = [],
        explicitOptIns: Set<String> = []
    ) -> [SettingRule] {
        allRules().filter { rule in
            let meta = rule.metadata
            if !onlyIDs.isEmpty {
                return onlyIDs.contains(meta.id) && !skipIDs.contains(meta.id)
            }
            if skipIDs.contains(meta.id) {
                return false
            }
            if meta.category == .rust {
                return rustEnabled
            }
            if meta.explicitOptInOnly {
                return explicitOptIns.contains(meta.id)
            }
            return profile.includes(meta.profile)
        }
    }
}
