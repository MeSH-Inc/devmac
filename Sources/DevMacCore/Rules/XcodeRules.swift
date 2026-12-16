import Foundation

public struct XcodeDerivedDataRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "xcode.derived-data",
        category: .xcode,
        title: "Relocate Xcode DerivedData (.noindex / ext APFS), show build duration & exclude Xcode caches from TM",
        summary: "Moves DerivedData to a Spotlight-excluded .noindex path (or external APFS SSD), enables build duration display, and excludes SwiftPM/CoreSimulator/Previews caches from Time Machine.",
        module: .xcode,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public static func targetDerivedDataPath(context: SettingContext) -> String {
        if let ext = context.externalVolumePath {
            return "\(ext)/devmac-build.noindex/xcode/DerivedData"
        }
        return "\(context.localBuildRoot)/DerivedData"
    }

    private func extraXcodeTMCaches(fs: FileSystemProviding) -> [String] {
        let candidates = [
            "~/Library/Developer/Xcode/DerivedData",
            "~/Library/Developer/Xcode/UserData/Previews",
            "~/Library/Developer/CoreSimulator/Caches",
            "~/Library/Caches/org.swift.swiftpm",
            "~/Library/org.swift.swiftpm",
        ]
        return candidates.map { fs.expandTilde($0) }.filter { fs.isDirectory(atPath: $0) }
    }

    private func probeXcodeTMCaches(context: SettingContext) -> (included: [String], unknown: [(path: String, reason: String)]) {
        var included: [String] = []
        var unknown: [(String, String)] = []
        for path in extraXcodeTMCaches(fs: context.fs) {
            switch RuleHelpers.probeTimeMachineExclusion(path, runner: context.runner) {
            case .excluded: break
            case .included: included.append(path)
            case .unknown(let err): unknown.append((path, err))
            }
        }
        return (included, unknown)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let target = Self.targetDerivedDataPath(context: context)
        let curLoc = RuleHelpers.readDefault(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: context.runner)
        let curDur = RuleHelpers.readDefault(domain: "com.apple.dt.Xcode", key: "ShowBuildOperationDuration", runner: context.runner)
        let durOn = curDur == "1" || curDur?.lowercased() == "true"
        let (tmMissing, tmUnknown) = probeXcodeTMCaches(context: context)

        if curLoc == target && durOn && tmMissing.isEmpty && tmUnknown.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Xcode DerivedData routed to \(target), build duration enabled, and Xcode caches excluded from Time Machine."
            )
        }
        if curLoc == target && durOn && tmMissing.isEmpty && !tmUnknown.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "DerivedData configured, but Time Machine exclusion status unknown for \(tmUnknown.count) Xcode cache dir(s).",
                remediation: "Inspect `tmutil isexcluded` on the affected Xcode cache directories.",
                suggestedItems: tmUnknown.map(\.path)
            )
        }
        var gaps: [String] = []
        var mdmForced: [String] = []
        if curLoc != target {
            if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: context.runner) {
                mdmForced.append("com.apple.dt.Xcode.IDECustomDerivedDataLocation")
            } else {
                gaps.append("IDECustomDerivedDataLocation -> \(target)")
            }
        }
        if !durOn {
            if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "ShowBuildOperationDuration", runner: context.runner) {
                mdmForced.append("com.apple.dt.Xcode.ShowBuildOperationDuration")
            } else {
                gaps.append("ShowBuildOperationDuration=YES")
            }
        }
        if !tmMissing.isEmpty { gaps.append("exclude \(tmMissing.count) Xcode/SwiftPM cache dir(s) from TM") }
        if gaps.isEmpty && !mdmForced.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Xcode defaults are enforced by an MDM profile (\(mdmForced.joined(separator: ", "))) and cannot be overridden locally.",
                remediation: "Skip with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Pending: \(gaps.joined(separator: "; "))" + (mdmForced.isEmpty ? "." : " (MDM-managed: \(mdmForced.joined(separator: ", ")))."),
            remediation: "Run `devmac apply --xcode`.",
            suggestedItems: tmMissing
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let target = Self.targetDerivedDataPath(context: context)
        let curLoc = RuleHelpers.readDefault(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: context.runner)
        let curDur = RuleHelpers.readDefault(domain: "com.apple.dt.Xcode", key: "ShowBuildOperationDuration", runner: context.runner)
        let durOn = curDur == "1" || curDur?.lowercased() == "true"
        let locMDM = curLoc != target && RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: context.runner)
        let durMDM = !durOn && RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "ShowBuildOperationDuration", runner: context.runner)
        let locNeedsWrite = curLoc != target && !locMDM
        let durNeedsWrite = !durOn && !durMDM
        let (tmMissing, tmUnknown) = probeXcodeTMCaches(context: context)

        if !locNeedsWrite && !durNeedsWrite && tmMissing.isEmpty {
            if !tmUnknown.isEmpty {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Could not verify prior Time Machine status for \(tmUnknown.count) Xcode cache dir(s) (\(tmUnknown.prefix(2).map { "\($0.path): \($0.reason)" }.joined(separator: "; "))); refusing to mutate without exact rollback state.",
                    suggestedItems: tmUnknown.map(\.path)
                )
            }
            var mdmForced: [String] = []
            if locMDM { mdmForced.append("com.apple.dt.Xcode.IDECustomDerivedDataLocation") }
            if durMDM { mdmForced.append("com.apple.dt.Xcode.ShowBuildOperationDuration") }
            if !mdmForced.isEmpty {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .warning,
                    detail: "Xcode defaults are enforced by an MDM profile (\(mdmForced.joined(separator: ", "))) and cannot be overridden locally."
                )
            }
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Xcode DerivedData & build duration already configured.")
        }

        // DM-19: Fail consistently in both dry-run and live mode if any Xcode cache directory has unknown Time Machine state,
        // so dry-run never promises a clean apply that live execution would fail after mutating preferences.
        if !tmUnknown.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not verify prior Time Machine status for \(tmUnknown.count) Xcode cache dir(s) (\(tmUnknown.prefix(2).map { "\($0.path): \($0.reason)" }.joined(separator: "; "))); refusing to mutate without exact rollback state.",
                suggestedItems: tmUnknown.map(\.path)
            )
        }

        if let ext = context.externalVolumePath {
            if case .rejected(let reason, _) = VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
            }
        }

        let xcodeRunning = !RuleHelpers.runningProcesses(matchingNames: ["Xcode"], runner: context.runner).isEmpty
        let xcodeRunningNote = xcodeRunning
            ? " Warning: Xcode is currently running — quit and reopen Xcode so DerivedData changes take effect and are not overwritten by Xcode on exit."
            : ""
        var cmds: [String] = []
        if locNeedsWrite {
            cmds.append("mkdir -p \"\(target)\"")
            cmds.append("defaults write com.apple.dt.Xcode IDECustomDerivedDataLocation -string \"\(target)\"")
        }
        if durNeedsWrite {
            cmds.append("defaults write com.apple.dt.Xcode ShowBuildOperationDuration -bool true")
        }
        for p in tmMissing {
            cmds.append("tmutil addexclusion \"\(p)\"")
        }
        var mdmSkipped: [String] = []
        if locMDM { mdmSkipped.append("IDECustomDerivedDataLocation") }
        if durMDM { mdmSkipped.append("ShowBuildOperationDuration") }
        let mdmNote = mdmSkipped.isEmpty ? "" : " (skipped MDM-managed: \(mdmSkipped.joined(separator: ", ")))"

        if dryRun {
            var dryParts: [String] = []
            if locNeedsWrite { dryParts.append("route Xcode DerivedData to \(target)") }
            if durNeedsWrite { dryParts.append("enable build duration display") }
            if !tmMissing.isEmpty { dryParts.append("exclude \(tmMissing.count) cache dir(s) from Time Machine") }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would \(dryParts.joined(separator: ", "))\(mdmNote).\(xcodeRunningNote)",
                commands: cmds
            )
        }

        if locNeedsWrite {
            do {
                if !context.fs.isDirectory(atPath: target) {
                    try context.fs.createDirectory(atPath: target)
                    records.append(RuleHelpers.makeDirectoryRevertRecord(
                        ruleID: metadata.id,
                        path: target,
                        summary: "Remove \(target) if empty",
                        context: context
                    ))
                    try context.persistRecords(records)
                }
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }

            let r1 = RuleHelpers.writeDefaultString(
                ruleID: metadata.id,
                domain: "com.apple.dt.Xcode",
                key: "IDECustomDerivedDataLocation",
                value: target,
                context: context,
                dryRun: false,
                records: &records
            )
            guard r1.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: r1.stderr.isEmpty ? r1.stdout : r1.stderr)
            }
        }
        if durNeedsWrite {
            let r2 = RuleHelpers.writeDefaultBool(
                ruleID: metadata.id,
                domain: "com.apple.dt.Xcode",
                key: "ShowBuildOperationDuration",
                value: true,
                context: context,
                dryRun: false,
                records: &records
            )
            guard r2.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: r2.stderr.isEmpty ? r2.stdout : r2.stderr)
            }
        }

        var excluded: [String] = []
        var tmErrors: [String] = []
        var tmRecIdx: Int? = nil
        for path in tmMissing {
            let res = context.runner.run("/usr/bin/tmutil", ["addexclusion", path])
            if res.succeeded {
                excluded.append(path)
                if let idx = tmRecIdx {
                    records[idx].payload["paths"] = excluded.joined(separator: "\n")
                } else {
                    tmRecIdx = records.count
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .tmutilRemoveExclusions,
                        summary: "Remove Time Machine exclusions from Xcode/SwiftPM caches",
                        payload: ["paths": excluded.joined(separator: "\n")]
                    ))
                }
                do {
                    try context.persistRecords(records)
                } catch {
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Excluded \(path) from Time Machine but failed persisting receipt checkpoint: \(error.localizedDescription)", commands: cmds)
                }
            } else {
                tmErrors.append("\(path): \(res.stderr.isEmpty ? res.stdout : res.stderr)")
            }
        }
        if !tmErrors.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Applied Xcode preference update(s), but failed excluding \(tmErrors.count) Xcode cache dir(s) from Time Machine: \(tmErrors.joined(separator: "; "))",
                commands: cmds
            )
        }

        var appliedParts: [String] = []
        if locNeedsWrite { appliedParts.append("configured Xcode DerivedData at \(target)") }
        if durNeedsWrite { appliedParts.append("enabled build duration display") }
        if !excluded.isEmpty { appliedParts.append("excluded \(excluded.count) Xcode cache dir(s) from Time Machine") }
        let summaryText = appliedParts.isEmpty ? "Updated Xcode settings" : appliedParts.joined(separator: ", ")
        let capitalizedSummary = summaryText.prefix(1).uppercased() + summaryText.dropFirst()
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "\(capitalizedSummary)\(mdmNote).\(xcodeRunningNote)",
            commands: cmds
        )
    }
}

public struct XcodeCompileConcurrencyRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "xcode.compile-concurrency",
        category: .xcode,
        title: "Cap Xcode Swift/Clang concurrent compile tasks by RAM & P-cores",
        summary: "Sets IDEBuildOperationMaxNumberOfConcurrentCompileTasks so parallel swift-frontend processes (1-2 GB each) never trigger swap storms alongside coding agents.",
        module: .xcode,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let target = context.hardware.xcodeCompileTasks(agentic: context.profile.includes(.agentic))
        let cur = RuleHelpers.readDefault(domain: "com.apple.dt.Xcode", key: "IDEBuildOperationMaxNumberOfConcurrentCompileTasks", runner: context.runner)
        if cur == "\(target)" {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Xcode max concurrent compile tasks capped at \(target) (sized for \(context.hardware.performanceCores)P cores, \(context.hardware.memoryGiB) GiB RAM)."
            )
        }
        if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDEBuildOperationMaxNumberOfConcurrentCompileTasks", runner: context.runner) {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "com.apple.dt.Xcode.IDEBuildOperationMaxNumberOfConcurrentCompileTasks is enforced by an MDM profile and cannot be overridden locally.",
                remediation: "Skip with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "IDEBuildOperationMaxNumberOfConcurrentCompileTasks is '\(cur ?? "unbounded")' (recommended: \(target)).",
            remediation: "defaults write com.apple.dt.Xcode IDEBuildOperationMaxNumberOfConcurrentCompileTasks -int \(target)"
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
        let target = context.hardware.xcodeCompileTasks(agentic: context.profile.includes(.agentic))
        let cmd = "defaults write com.apple.dt.Xcode IDEBuildOperationMaxNumberOfConcurrentCompileTasks -int \(target)"
        let xcodeRunningNote = RuleHelpers.runningProcesses(matchingNames: ["Xcode"], runner: context.runner).isEmpty
            ? ""
            : " Warning: Xcode is currently running — restart Xcode so compile-task caps take effect and are not overwritten on exit."
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would cap Xcode concurrent compile tasks at \(target).\(xcodeRunningNote)",
                commands: [cmd]
            )
        }
        let res = RuleHelpers.writeDefaultInt(
            ruleID: metadata.id,
            domain: "com.apple.dt.Xcode",
            key: "IDEBuildOperationMaxNumberOfConcurrentCompileTasks",
            value: target,
            context: context,
            dryRun: false,
            records: &records
        )
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "Capped Xcode concurrent compile tasks at \(target).\(xcodeRunningNote)",
            commands: [cmd]
        )
    }
}

public struct XcodeStorageAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "xcode.storage-audit",
        category: .xcode,
        title: "Audit Xcode simulators, unavailable runtimes & iOS DeviceSupport bloat",
        summary: "Detects unavailable CoreSimulator devices and bulky iOS/watchOS DeviceSupport folders without deleting user simulators.",
        module: .xcode,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.fs.isDirectory(atPath: "/Applications/Xcode.app") || context.runner.which("xcodebuild") != nil else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Xcode.app is not installed.")
        }
        var findings: [String] = []
        let simRes = context.runner.run("/usr/bin/xcrun", ["simctl", "list", "devices", "unavailable"])
        if simRes.succeeded {
            let unavailableCount = simRes.stdout.components(separatedBy: .newlines).filter {
                $0.contains("(") && $0.contains(")") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("--")
            }.count
            if unavailableCount > 0 {
                findings.append("\(unavailableCount) unavailable CoreSimulator device(s) — prune via `xcrun simctl delete unavailable`")
            }
        }

        let devSupport = context.fs.expandTilde("~/Library/Developer/Xcode/iOS DeviceSupport")
        let supportEntries = context.fs.listDirectory(atPath: devSupport)
        if supportEntries.count > 3 {
            findings.append("\(supportEntries.count) cached iOS DeviceSupport symbol versions in \(devSupport)")
        }

        let simVolumes = context.fs.expandTilde("~/Library/Developer/CoreSimulator/Volumes")
        let volEntries = context.fs.listDirectory(atPath: simVolumes)
        if volEntries.count > 4 {
            findings.append("\(volEntries.count) mounted simulator runtime volumes in \(simVolumes)")
        }

        if findings.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "No obvious Xcode simulator or DeviceSupport bloat detected.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Found \(findings.count) Xcode storage hygiene item(s).",
            remediation: "Run `xcrun simctl delete unavailable` or `devmac disk-audit` to inspect reclaimable Xcode space.",
            suggestedItems: findings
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
