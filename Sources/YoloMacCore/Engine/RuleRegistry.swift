import Foundation

public enum RuleRegistry {
    public static func allRules() -> [SettingRule] {
        [
            // Prerequisites
            XcodeCLTRule(),
            Rosetta2AuditRule(),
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

    public static func allRuleIDs() -> Set<String> {
        Set(allRules().map(\.metadata.id))
    }

    /// Returns any unknown rule IDs along with a suggested valid ID if a close prefix/substring match exists.
    public static func validateRuleIDs(_ ids: Set<String>) -> [(unknown: String, suggestion: String?)] {
        let valid = allRuleIDs().sorted()
        let validSet = Set(valid)
        return ids.sorted().compactMap { id in
            guard !validSet.contains(id) else { return nil }
            let suggestion = valid.first(where: { $0.contains(id) || id.contains($0) })
                ?? valid.min(by: { levenshtein($0, id) < levenshtein($1, id) })
            return (id, suggestion)
        }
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

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let s = Array(a), t = Array(b)
        if s.isEmpty { return t.count }
        if t.isEmpty { return s.count }
        var prev = Array(0...t.count)
        for (i, sc) in s.enumerated() {
            var cur = [i + 1]
            for (j, tc) in t.enumerated() {
                let cost = sc == tc ? 0 : 1
                cur.append(min(prev[j + 1] + 1, cur[j] + 1, prev[j] + cost))
            }
            prev = cur
        }
        return prev[t.count]
    }
}
