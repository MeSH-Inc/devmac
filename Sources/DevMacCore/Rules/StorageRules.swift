import Foundation

public struct TimeMachineExclusionsRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "storage.tm-exclusions",
        category: .storage,
        title: "Exclude dev caches & build roots from Time Machine snapshots",
        summary: "Prevents hourly APFS local snapshots from pinning deleted 50-200 GB build/cache trees on your internal SSD for 24h.",
        profile: .standard,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private func probePaths(context: SettingContext) -> (all: [String], included: [String], unknown: [(path: String, reason: String)]) {
        let targets = AppDetector.detectTimeMachineCacheDirectories(fs: context.fs)
        var included: [String] = []
        var unknown: [(String, String)] = []
        for path in targets {
            switch RuleHelpers.probeTimeMachineExclusion(path, runner: context.runner) {
            case .excluded:
                break
            case .included:
                included.append(path)
            case .unknown(let reason):
                unknown.append((path, reason))
            }
        }
        return (targets, included, unknown)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (all, included, unknown) = probePaths(context: context)
        if all.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "No existing cache/build roots detected to exclude yet.")
        }
        if included.isEmpty && unknown.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "All \(all.count) detected build/cache directories are excluded from Time Machine.")
        }
        if included.isEmpty && !unknown.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Could not verify Time Machine exclusion status for \(unknown.count) directory(s): \(unknown.prefix(2).map { "\($0.path) (\($0.reason))" }.joined(separator: "; ")).",
                remediation: "Inspect `tmutil isexcluded` on the affected directories.",
                suggestedItems: unknown.map(\.path)
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "\(included.count) of \(all.count) build/cache directories are still included in Time Machine local snapshots" + (unknown.isEmpty ? "." : " (\(unknown.count) unknown)."),
            remediation: "Run `devmac apply` to run `tmutil addexclusion` on each cache/build directory.",
            suggestedItems: included
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let (_, missing, unknown) = probePaths(context: context)
        if missing.isEmpty && unknown.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "All detected dev cache/build roots already excluded from Time Machine.")
        }
        if missing.isEmpty && !unknown.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not verify prior Time Machine status for \(unknown.count) directory(s) (\(unknown.prefix(2).map { "\($0.path): \($0.reason)" }.joined(separator: "; "))); refusing to mutate without exact rollback state."
            )
        }
        let cmds = missing.map { "tmutil addexclusion \"\($0)\"" }
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would exclude \(missing.count) build/cache directories from Time Machine.",
                commands: cmds,
                suggestedItems: missing
            )
        }
        var excluded: [String] = []
        var errors: [String] = unknown.map { "\($0.path): prior TM state unknown (\($0.reason))" }
        for path in missing {
            let res = context.runner.run("/usr/bin/tmutil", ["addexclusion", path])
            if res.succeeded {
                excluded.append(path)
            } else {
                errors.append("\(path): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        if !excluded.isEmpty {
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .tmutilRemoveExclusions,
                summary: "Remove Time Machine exclusions from \(excluded.count) dev cache directories",
                payload: ["paths": excluded.joined(separator: "\n")]
            ))
        }
        if !errors.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Excluded \(excluded.count) dir(s), failed on \(errors.count): \(errors.joined(separator: "; "))",
                commands: cmds,
                suggestedItems: excluded
            )
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "Excluded \(excluded.count) cache/build directories from Time Machine.",
            commands: cmds,
            suggestedItems: excluded
        )
    }
}

public struct ICloudWorkspaceAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "storage.icloud-audit",
        category: .storage,
        title: "Audit iCloud Drive Desktop & Documents dev hazard",
        summary: "Warns if git repos live inside iCloud-synced Desktop/Documents where bird/cloudd corrupt .git objects and thrash SSD/network.",
        profile: .standard,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let mobileDocs = context.fs.expandTilde("~/Library/Mobile Documents/com~apple~CloudDocs")
        var hazards: [String] = []
        for folder in ["Desktop", "Documents"] {
            let cloudMirror = "\(mobileDocs)/\(folder)"
            let localFolder = context.fs.expandTilde("~/\(folder)")
            guard context.fs.isDirectory(atPath: cloudMirror) && context.fs.isDirectory(atPath: localFolder) else { continue }
            for child in context.fs.listDirectory(atPath: localFolder) {
                let gitDir = "\(localFolder)/\(child)/.git"
                if context.fs.fileExists(atPath: gitDir) {
                    hazards.append("\(localFolder)/\(child)")
                }
            }
        }
        if hazards.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "No git repositories detected inside iCloud-synced Desktop/Documents.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Found \(hazards.count) git repo(s) inside iCloud-synced Desktop/Documents — iCloud sync corrupts .git and thrashes node_modules/target/.",
            remediation: "Move active repos to ~/Developer or ~/src outside iCloud Drive.",
            suggestedItems: hazards
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let item = audit(context: context)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: item.status == .warning ? .warning : .alreadyConfigured,
            detail: item.detail,
            suggestedItems: item.suggestedItems
        )
    }
}

public struct DisableDSStoreRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "storage.dsstore-off",
        category: .storage,
        title: "Disable .DS_Store creation on USB & network volumes",
        summary: "Stops Finder from scattering .DS_Store metadata files onto external build SSDs and mounted network shares.",
        profile: .standard,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let net = RuleHelpers.readDefault(domain: "com.apple.desktopservices", key: "DSDontWriteNetworkStores", runner: context.runner)
        let usb = RuleHelpers.readDefault(domain: "com.apple.desktopservices", key: "DSDontWriteUSBStores", runner: context.runner)
        let netOn = net == "1" || net?.lowercased() == "true"
        let usbOn = usb == "1" || usb?.lowercased() == "true"
        if netOn && usbOn {
            return AuditReportItem(metadata: metadata, status: .configured, detail: ".DS_Store creation disabled for USB and network volumes.")
        }
        var pendingPairs: [(domain: String, key: String)] = []
        if !netOn { pendingPairs.append(("com.apple.desktopservices", "DSDontWriteNetworkStores")) }
        if !usbOn { pendingPairs.append(("com.apple.desktopservices", "DSDontWriteUSBStores")) }
        let mdmForced = RuleHelpers.mdmManagedKeys(pendingPairs, runner: context.runner)
        if !mdmForced.isEmpty && mdmForced.count == pendingPairs.count {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Enforced by MDM profile (\(mdmForced.joined(separator: ", "))); cannot be overridden locally.",
                remediation: "Skip this rule with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Finder currently creates .DS_Store files on USB and/or network volumes.",
            remediation: "Set DSDontWriteNetworkStores=true and DSDontWriteUSBStores=true."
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
        let keys = ["DSDontWriteNetworkStores", "DSDontWriteUSBStores"]
        var skippedMDM: [String] = []
        for key in keys {
            let cur = RuleHelpers.readDefault(domain: "com.apple.desktopservices", key: key, runner: context.runner)
            if cur == "1" || cur?.lowercased() == "true" { continue }
            if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.desktopservices", key: key, runner: context.runner) {
                skippedMDM.append(key)
                continue
            }
            cmds.append("defaults write com.apple.desktopservices \(key) -bool true")
            let res = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: "com.apple.desktopservices", key: key, value: true, context: context, dryRun: dryRun, records: &records)
            guard res.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
            }
        }
        let mdmNote = skippedMDM.isEmpty ? "" : " (skipped MDM-managed: \(skippedMDM.joined(separator: ", ")))"
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would disable .DS_Store on USB and network volumes\(mdmNote)." : "Disabled .DS_Store creation on USB and network volumes\(mdmNote).",
            commands: cmds
        )
    }
}
