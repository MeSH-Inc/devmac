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

    private func unexcludedPaths(context: SettingContext) -> (all: [String], missing: [String]) {
        let targets = AppDetector.detectTimeMachineCacheDirectories(fs: context.fs)
        var missing: [String] = []
        for path in targets {
            let res = context.runner.run("/usr/bin/tmutil", ["isexcluded", path])
            if !res.stdout.contains("[Excluded]") {
                missing.append(path)
            }
        }
        return (targets, missing)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (all, missing) = unexcludedPaths(context: context)
        if all.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "No existing cache/build roots detected to exclude yet.")
        }
        if missing.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "All \(all.count) detected build/cache directories are excluded from Time Machine.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "\(missing.count) of \(all.count) build/cache directories are still included in Time Machine local snapshots.",
            remediation: "Run `yolomac apply` to run `tmutil addexclusion` on each cache/build directory.",
            suggestedItems: missing
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let (_, missing) = unexcludedPaths(context: context)
        if missing.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "All detected dev cache/build roots already excluded from Time Machine.")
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
        var errors: [String] = []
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
        if !errors.isEmpty && excluded.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: errors.joined(separator: "; "))
        }
        let suffix = errors.isEmpty ? "" : " (\(errors.count) failed)"
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "Excluded \(excluded.count) cache/build directories from Time Machine\(suffix).",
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
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Finder currently creates .DS_Store files on USB and/or network volumes.",
            remediation: "Set DSDontWriteNetworkStores=true and DSDontWriteUSBStores=true."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let cmds = [
            "defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true",
            "defaults write com.apple.desktopservices DSDontWriteUSBStores -bool true",
        ]
        let r1 = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: "com.apple.desktopservices", key: "DSDontWriteNetworkStores", value: true, context: context, dryRun: dryRun, records: &records)
        let r2 = RuleHelpers.writeDefaultBool(ruleID: metadata.id, domain: "com.apple.desktopservices", key: "DSDontWriteUSBStores", value: true, context: context, dryRun: dryRun, records: &records)
        guard r1.succeeded && r2.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: r1.stderr + " " + r2.stderr)
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would disable .DS_Store on USB and network volumes." : "Disabled .DS_Store creation on USB and network volumes.",
            commands: cmds
        )
    }
}

public struct DevFinderQoLRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "storage.dev-finder-qol",
        category: .storage,
        title: "Developer Finder & keyboard defaults (dotfiles, extensions, key-repeat)",
        summary: "Shows all filename extensions, hidden dotfiles, and Finder path bar; disables accent press-and-hold for Vim/editor key-repeat.",
        profile: .yolo,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private let specs: [(domain: String, key: String, value: Bool)] = [
        ("NSGlobalDomain", "AppleShowAllExtensions", true),
        ("NSGlobalDomain", "ApplePressAndHoldEnabled", false),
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
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Developer Finder & key-repeat defaults configured.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Not yet set: \(missing.joined(separator: ", "))",
            remediation: "Run `yolomac apply --profile yolo`."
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
            detail: dryRun ? "Would apply developer Finder & key-repeat defaults." : "Applied developer Finder & key-repeat defaults (restart Finder or log out/in for full effect).",
            commands: cmds
        )
    }
}
