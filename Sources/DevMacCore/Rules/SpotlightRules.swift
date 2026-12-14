import Foundation

public struct SpotlightNoIndexRootRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "spotlight.noindex-root",
        category: .spotlight,
        title: "Create Spotlight-skipped ~/DevBuild.noindex root",
        summary: "Creates ~/DevBuild.noindex — modern APFS Spotlight skips *.noindex directories natively with no sudo or GUI.",
        profile: .standard,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let dir = context.fs.expandTilde("~/DevBuild.noindex")
        if context.fs.isDirectory(atPath: dir) {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "\(dir) exists (natively excluded from Spotlight).")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "\(dir) does not exist yet.",
            remediation: "Run `devmac apply` to create a Spotlight-exempt local build/cache root."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let dir = context.fs.expandTilde("~/DevBuild.noindex")
        if context.fs.isDirectory(atPath: dir) {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "\(dir) already exists.")
        }
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would create \(dir)",
                commands: ["mkdir -p \(dir)"]
            )
        }
        do {
            try context.fs.createDirectory(atPath: dir)
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .removeDirectoryIfEmpty,
                summary: "Remove ~/DevBuild.noindex if empty",
                payload: ["path": dir]
            ))
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Created \(dir) (Spotlight skips *.noindex natively on APFS).",
                commands: ["mkdir -p \(dir)"]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct SpotlightPrivacyGuideRule: SettingRule {
    public static let settingsURL = "x-apple.systempreferences:com.apple.Spotlight-Settings.extension"

    public let metadata = SettingMetadata(
        id: "spotlight.privacy-guide",
        category: .spotlight,
        title: "Exclude existing dev & cache folders from Spotlight Privacy",
        summary: "Modern macOS ignores .metadata_never_index and sandboxes Spotlight Privacy; guides adding detected dev/cache dirs cleanly in System Settings.",
        profile: .standard,
        automation: .guidedGUI,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let detected = AppDetector.detectDevAndCacheDirectories(fs: context.fs)
        let detail = detected.isEmpty
            ? "No standard dev/cache folders found yet; add future workspace roots in System Settings > Spotlight > Search Privacy."
            : "Detected \(detected.count) dev/cache directories that should be in Spotlight > Search Privacy (macOS restricts CLI reads/writes of the privacy list)."
        return AuditReportItem(
            metadata: metadata,
            status: .guidedRequired,
            detail: detail,
            remediation: "Run `devmac open-panes spotlight --copy` (in the folder picker press Cmd+Shift+. to show dotfiles or Cmd+Shift+G to paste hidden paths like ~/.cargo).",
            guidedURLs: [Self.settingsURL],
            suggestedItems: detected
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let detected = AppDetector.detectDevAndCacheDirectories(fs: context.fs)
        RuleHelpers.openSystemSettingsURL(Self.settingsURL, context: context, dryRun: dryRun)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .guided,
            detail: "Add these \(detected.count) detected dev/cache directories under System Settings > Spotlight > Search Privacy (tip: press Cmd+Shift+. or Cmd+Shift+G in the file dialog for hidden paths like ~/.cargo; or run `devmac open-panes spotlight --copy`).",
            commands: ["open \"\(Self.settingsURL)\""],
            guidedURLs: [Self.settingsURL],
            suggestedItems: detected
        )
    }
}

public struct SpotlightGlobalDisableRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "spotlight.global-disable",
        category: .spotlight,
        title: "Disable Spotlight indexing globally on boot volume (/)",
        summary: "Headless/SSH build-box opt-in only: halts all mds indexing on / (breaks Cmd+Space app launch, Finder, Mail, and System Settings search).",
        module: .disableBootSpotlight,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let res = context.runner.run("/usr/bin/mdutil", ["-s", "/"])
        let out = (res.stdout + "\n" + res.stderr).lowercased()
        if out.contains("indexing disabled") {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Spotlight indexing on / is disabled.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .notApplicable,
            detail: "Spotlight indexing on / is enabled (recommended for daily-driver Macs; pass --disable-boot-spotlight only on headless/CI hosts)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard context.enabledModules.contains(.disableBootSpotlight) else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .skipped,
                detail: "Skipped (requires explicit --disable-boot-spotlight flag because it breaks Cmd+Space, Finder, Mail, and Settings search)."
            )
        }
        let status = context.runner.run("/usr/bin/mdutil", ["-s", "/"])
        let statusOut = (status.stdout + "\n" + status.stderr).lowercased()
        if status.succeeded && statusOut.contains("indexing disabled") {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Boot volume Spotlight indexing already disabled.")
        }
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        guard status.succeeded && statusOut.contains("indexing enabled") else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not verify prior Spotlight state on / via `mdutil -s /`; refusing to disable without exact rollback state."
            )
        }
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would disable Spotlight indexing on / via sudo mdutil -i off /",
                commands: ["sudo mdutil -i off /"]
            )
        }
        let res = context.runner.runSudo("/usr/bin/mdutil", ["-i", "off", "/"])
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
        records.append(RevertRecord(
            ruleID: metadata.id,
            kind: .mdutilRestore,
            summary: "Re-enable Spotlight indexing on /",
            payload: ["volume": "/", "priorState": "on"]
        ))
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "Disabled Spotlight indexing on /.",
            commands: ["sudo mdutil -i off /"]
        )
    }
}
