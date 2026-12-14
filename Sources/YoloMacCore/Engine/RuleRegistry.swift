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
            // Developer Security & Permissions
            DeveloperToolsTCCRule(),
            DevToolsSecurityRule(),
            TouchIDSudoRule(),
            LocalNetworkPreflightRule(),
            TCCPreflightRule(),
            FirewallAuditRule(),
            // Storage, Time Machine & iCloud
            TimeMachineExclusionsRule(),
            ICloudWorkspaceAuditRule(),
            DisableDSStoreRule(),
            // Limits, Concurrency & Power
            MaxFilesLimitRule(),
            CrashReporterDialogRule(),
            AppNapDisableRule(),
            PowerACAwakeRule(),
            // Tooling Hygiene (Git & Homebrew)
            GitMacOSPerfRule(),
            HomebrewAgentEnvRule(),
            // Desktop & Keyboard UX (--desktop-qol)
            DesktopFinderRule(),
            DesktopKeyRepeatRule(),
            // Optional External-SSD & Agentic Rust Module (--rust)
            RustExternalVolumePrepRule(),
            RustCargoConfigRule(),
            RustCacheEnvAndDaemonRule(),
            RustToolingAuditRule(),
        ]
    }

    public static func allRuleIDs() -> Set<String> {
        Set(allRules().map(\.metadata.id))
    }

    /// Migration hints for renamed or retired v0.1.0 rule IDs.
    public static let retiredRuleHints: [String: String] = [
        "limits.pmset-ac-awake": "Renamed to 'power.ac-awake' (enabled via `--always-on`).",
        "storage.dev-finder-qol": "Split into 'desktop.finder' and 'desktop.key-repeat' (enabled via `--desktop-qol`).",
        "security.brew-no-quarantine": "Removed: Homebrew 5.0+ dropped `--no-quarantine`. Use `yolomac unquarantine <path>` for specific tools instead.",
        "security.ls-quarantine-off": "Removed: `LSQuarantine=false` is ignored on modern macOS (14–26). Use `yolomac unquarantine <path>` for specific binaries instead.",
    ]

    /// Returns any unknown rule IDs along with a suggested valid ID or retirement notice.
    public static func validateRuleIDs(_ ids: Set<String>) -> [(unknown: String, suggestion: String?, retiredNote: String?)] {
        let valid = allRuleIDs().sorted()
        let validSet = Set(valid)
        return ids.sorted().compactMap { id in
            guard !validSet.contains(id) else { return nil }
            if let note = retiredRuleHints[id] {
                return (id, nil, note)
            }
            let suggestion = valid.first(where: { $0.contains(id) || id.contains($0) })
                ?? valid.min(by: { levenshtein($0, id) < levenshtein($1, id) })
            return (id, suggestion, nil)
        }
    }

    public static func selectRules(
        profile: Profile,
        enabledModules: Set<OptInModule> = [],
        onlyIDs: Set<String> = [],
        skipIDs: Set<String> = [],
        includeAll: Bool = false
    ) -> [SettingRule] {
        allRules().filter { rule in
            let meta = rule.metadata
            if includeAll {
                return !skipIDs.contains(meta.id)
            }
            if !onlyIDs.isEmpty {
                return onlyIDs.contains(meta.id) && !skipIDs.contains(meta.id)
            }
            if skipIDs.contains(meta.id) {
                return false
            }
            if let module = meta.module {
                return enabledModules.contains(module)
            }
            if let ruleProfile = meta.profile {
                return profile.includes(ruleProfile)
            }
            return false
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
