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
            // Tooling Hygiene (Git & Homebrew)
            GitMacOSPerfRule(),
            HomebrewAgentEnvRule(),
            // Layer 1 · Host Role & Compute
            WorkstationPowerRule(),
            HighPowerModeRule(),
            HeadlessPowerResilienceRule(),
            HeadlessUpdateGuardRule(),
            HeadlessFileVaultAuditRule(),
            HeadlessSSHHardeningRule(),
            // Layer 2 · Toolchains & Shared APFS Offload
            ExternalVolumePrepRule(),
            RustCargoConfigRule(),
            RustCacheEnvAndDaemonRule(),
            RustToolingAuditRule(),
            XcodeDerivedDataRule(),
            XcodeCompileConcurrencyRule(),
            XcodeStorageAuditRule(),
            MultiStackCacheOffloadRule(),
            CMakeCompilerLauncherRule(),
            ContainerVMTMExclusionsRule(),
            ContainerRuntimeAuditRule(),
            ContainerBuildKitEnvRule(),
            LocalAIGPUWiredLimitRule(),
            LocalAIModelOffloadRule(),
            LocalAIOllamaTuningRule(),
            JVMCacheOffloadRule(),
            JVMGradleTuningRule(),
            JVMMobileAuditRule(),
            // Layer 3 · Craft, Ergonomics & System Tuning
            AgentConcurrencyEnvRule(),
            AgentWorktreesRootRule(),
            AgentProcessAuditRule(),
            NetSocketTuningRule(),
            NetSSHMuxRule(),
            NetMDNSAuditRule(),
            GitWorkflowProRule(),
            GitMaintenanceRule(),
            GitAuthAuditRule(),
            DesktopFinderRule(),
            DesktopKeyRepeatRule(),
            DesktopTypingRule(),
            DesktopSaveLocalRule(),
            DesktopSnappyUIRule(),
            QuietCLIEnvRule(),
            StorageGCAgentRule(),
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
