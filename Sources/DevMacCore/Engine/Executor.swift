import Foundation
import Darwin

public struct AuditSummary: Codable, Sendable {
    public let profile: Profile
    public let role: HostRole
    public let preset: Preset?
    public let enabledModules: [OptInModule]
    public let externalVolumePath: String?
    public let hardware: HardwareProfile
    public let items: [AuditReportItem]

    public var configuredCount: Int { items.filter { $0.status == .configured }.count }
    public var needsActionCount: Int { items.filter { $0.status == .needsAction }.count }
    public var guidedCount: Int { items.filter { $0.status == .guidedRequired }.count }
    public var warningCount: Int { items.filter { $0.status == .warning }.count }
    public var errorCount: Int { items.filter { $0.status == .error }.count }
}

public struct ApplySummary: Codable, Sendable {
    public let dryRun: Bool
    public let profile: Profile
    public let role: HostRole
    public let preset: Preset?
    public let enabledModules: [OptInModule]
    public let externalVolumePath: String?
    public let receiptPath: String?
    public let manifestPath: String?
    public let outcomes: [ActionOutcome]
    public let pendingSudoRuleIDs: [String]
    public let followUpSudoCommand: String?
    public let followUpPanesCommand: String?

    public init(
        dryRun: Bool,
        profile: Profile,
        role: HostRole,
        preset: Preset?,
        enabledModules: [OptInModule],
        externalVolumePath: String?,
        receiptPath: String?,
        manifestPath: String?,
        outcomes: [ActionOutcome],
        pendingSudoRuleIDs: [String] = [],
        followUpSudoCommand: String? = nil,
        followUpPanesCommand: String? = nil
    ) {
        self.dryRun = dryRun
        self.profile = profile
        self.role = role
        self.preset = preset
        self.enabledModules = enabledModules
        self.externalVolumePath = externalVolumePath
        self.receiptPath = receiptPath
        self.manifestPath = manifestPath
        self.outcomes = outcomes
        self.pendingSudoRuleIDs = pendingSudoRuleIDs
        self.followUpSudoCommand = followUpSudoCommand
        self.followUpPanesCommand = followUpPanesCommand
    }
}

public struct RevertSummary: Codable, Sendable {
    public let dryRun: Bool
    public let receiptID: String
    public let outcomes: [ActionOutcome]

    public var failedCount: Int {
        outcomes.filter { $0.revertDisposition == .failed || ($0.revertDisposition == nil && $0.status == .failed) }.count
    }

    public var conflictCount: Int {
        outcomes.filter { $0.revertDisposition == .conflict || ($0.revertDisposition == nil && $0.status == .warning) }.count
    }

    public var deferredSudoCount: Int {
        outcomes.filter { $0.revertDisposition == .deferredSudo }.count
    }

    public var deferredUnmountedCount: Int {
        outcomes.filter { $0.revertDisposition == .deferredUnmountedVolume }.count
    }

    public var preservedDirectoryCount: Int {
        outcomes.filter { $0.revertDisposition == .preservedNonEmptyDirectory }.count
    }

    public var hasFailuresOrConflicts: Bool {
        failedCount > 0 || conflictCount > 0
    }

    /// True when every record completed cleanly (preserved non-empty directories are intentionally complete;
    /// failures, manual-edit conflicts, deferred `--no-sudo`, and unmounted external drives are incomplete).
    public var isComplete: Bool {
        failedCount == 0 && conflictCount == 0 && deferredSudoCount == 0 && deferredUnmountedCount == 0
    }

    public init(dryRun: Bool, receiptID: String, outcomes: [ActionOutcome]) {
        self.dryRun = dryRun
        self.receiptID = receiptID
        self.outcomes = outcomes
    }

    private enum CodingKeys: String, CodingKey {
        case dryRun
        case receiptID
        case outcomes
        case failedCount
        case conflictCount
        case deferredSudoCount
        case deferredUnmountedCount
        case preservedDirectoryCount
        case isComplete
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.dryRun = try c.decode(Bool.self, forKey: .dryRun)
        self.receiptID = try c.decode(String.self, forKey: .receiptID)
        self.outcomes = try c.decode([ActionOutcome].self, forKey: .outcomes)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dryRun, forKey: .dryRun)
        try c.encode(receiptID, forKey: .receiptID)
        try c.encode(outcomes, forKey: .outcomes)
        try c.encode(failedCount, forKey: .failedCount)
        try c.encode(conflictCount, forKey: .conflictCount)
        try c.encode(deferredSudoCount, forKey: .deferredSudoCount)
        try c.encode(deferredUnmountedCount, forKey: .deferredUnmountedCount)
        try c.encode(preservedDirectoryCount, forKey: .preservedDirectoryCount)
        try c.encode(isComplete, forKey: .isComplete)
    }
}

private final class LockedReceiptPath: @unchecked Sendable {
    private let lock = NSLock()
    private var path: String? = nil

    func set(_ newPath: String) {
        lock.lock()
        path = newPath
        lock.unlock()
    }

    func clear() {
        lock.lock()
        path = nil
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return path
    }
}

private final class LockedErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error? = nil

    func set(_ err: Error) {
        lock.lock()
        if error == nil { error = err }
        lock.unlock()
    }

    func get() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }
}

private final class ReceiptSequenceCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return counter
    }
}

public enum DevMacEngine {
    private static let receiptCounter = ReceiptSequenceCounter()

    public static let externalVolumeDependentRuleIDs: Set<String> = [
        "ext.volume-prep",
        "rust.cargo-config",
        "rust.cache-env",
        "xcode.derived-data",
        "caches.multi-stack-offload",
        "caches.cmake-launcher",
        "local-ai.model-offload",
        "jvm.cache-offload",
        "agent.worktrees-root",
    ]

    public static func makeReceiptID(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyyMMdd-HHmmssSSS"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let seq = String(format: "%04llu", receiptCounter.next() % 10_000)
        let short = String(UUID().uuidString.prefix(8)).lowercased()
        return "\(formatter.string(from: date))-\(seq)-\(short)"
    }

    public static func audit(
        context: SettingContext,
        onlyIDs: Set<String> = [],
        skipIDs: Set<String> = []
    ) -> AuditSummary {
        let acked = AckStore(fs: context.fs).loadAcknowledgedIDs()
        let rules = RuleRegistry.selectRules(
            profile: context.profile,
            enabledModules: context.enabledModules,
            onlyIDs: onlyIDs,
            skipIDs: skipIDs
        )
        let auditContext = SettingContext(
            fs: context.fs,
            runner: context.runner,
            hardware: context.hardware,
            profile: context.profile,
            role: context.role,
            preset: context.preset,
            externalVolumePath: context.externalVolumePath,
            expectedExternalVolumeUUID: context.expectedExternalVolumeUUID,
            gpuWiredLimitGiB: context.gpuWiredLimitGiB,
            rustOptions: context.rustOptions,
            openGuidedPanes: context.openGuidedPanes,
            allowSudo: context.allowSudo,
            noShellRC: context.noShellRC,
            enabledModules: context.enabledModules,
            selectedRuleIDs: Set(rules.map(\.metadata.id)),
            backupDirectory: context.backupDirectory,
            checkpointRecords: context.checkpointRecords
        )
        let items = rules.map { rule -> AuditReportItem in
            let item = rule.audit(context: auditContext)
            if item.status == .guidedRequired && acked.contains(item.metadata.id) {
                return AuditReportItem(
                    metadata: item.metadata,
                    status: .configured,
                    detail: "Acknowledged manual GUI check via `devmac ack` (\(item.detail)).",
                    remediation: nil,
                    guidedURLs: item.guidedURLs,
                    suggestedItems: []
                )
            }
            return item
        }
        return AuditSummary(
            profile: context.profile,
            role: context.role,
            preset: context.preset,
            enabledModules: context.enabledModules.sorted(),
            externalVolumePath: context.externalVolumePath,
            hardware: context.hardware,
            items: items
        )
    }

    public static func apply(
        context baseContext: SettingContext,
        dryRun: Bool,
        onlyIDs: Set<String> = [],
        skipIDs: Set<String> = [],
        saveManifest: Bool = false
    ) throws -> ApplySummary {
        let store = ReceiptStore(fs: baseContext.fs)
        let receiptID = makeReceiptID()
        let backupDir = store.backupDirectory(forReceiptID: receiptID)
        let createdISO = ISO8601DateFormatter().string(from: Date())

        let receiptPathBox = LockedReceiptPath()
        let checkpointErrorBox = LockedErrorBox()

        // R5-04 + Opus N-2: Pre-flight verify both `~/.config/devmac/receipts` and `latest-receipt.json` parent/file are writable
        // BEFORE running ANY rule so no mutation can happen when receipts cannot be persisted!
        if !dryRun {
            let receiptsDir = baseContext.fs.expandTilde("~/.config/devmac/receipts")
            try baseContext.fs.createDirectory(atPath: receiptsDir, posixPermissions: 0o700)
            let probePath = "\(receiptsDir)/.devmac-write-probe-\(UUID().uuidString)"
            try baseContext.fs.writeData(Data("ok".utf8), toPath: probePath, posixPermissions: 0o600)
            try? baseContext.fs.removeRegularFile(atPath: probePath)

            let latestPath = baseContext.fs.expandTilde("~/.config/devmac/latest-receipt.json")
            if baseContext.fs.fileExists(atPath: latestPath) && !baseContext.fs.isWritable(atPath: latestPath) {
                throw NSError(domain: "DevMacCore", code: 13, userInfo: [NSLocalizedDescriptionKey: "Receipt pointer '\(latestPath)' is not writable; fix ownership/permissions before running apply."])
            }
            let cfgDir = baseContext.fs.expandTilde("~/.config/devmac")
            let cfgProbe = "\(cfgDir)/.devmac-write-probe-\(UUID().uuidString)"
            try baseContext.fs.writeData(Data("ok".utf8), toPath: cfgProbe, posixPermissions: 0o600)
            try? baseContext.fs.removeRegularFile(atPath: cfgProbe)
        }
        let persistClosure: (@Sendable ([RevertRecord]) throws -> Void)?
        if dryRun {
            persistClosure = nil
        } else {
            let profileVal = baseContext.profile
            let roleVal = baseContext.role
            let modulesVal = baseContext.enabledModules.sorted()
            let macOSVer = baseContext.hardware.macOSVersion
            // Opus P2-2: Snapshot exact prior latest-receipt.json bytes before first save so cancellation restores it verbatim.
            let priorLatestData = try? baseContext.fs.readData(atPath: store.latestReceiptPath)
            persistClosure = { currentRecords in
                if currentRecords.isEmpty {
                    // R6-03 / Opus P2-2: Cancel any pending receipt when its only record was rolled back after a failed write!
                    if receiptPathBox.get() != nil {
                        try store.cancelPendingReceipt(id: receiptID, priorLatestData: priorLatestData)
                        receiptPathBox.clear()
                    }
                    return
                }
                let receipt = StateReceipt(
                    id: receiptID,
                    createdAtISO8601: createdISO,
                    profile: profileVal,
                    role: roleVal,
                    enabledModules: modulesVal,
                    macOSVersion: macOSVer,
                    backupDirectory: backupDir,
                    records: currentRecords
                )
                do {
                    let saved = try store.save(receipt)
                    receiptPathBox.set(saved)
                } catch {
                    checkpointErrorBox.set(error)
                    throw error
                }
            }
        }

        let rules = RuleRegistry.selectRules(
            profile: baseContext.profile,
            enabledModules: baseContext.enabledModules,
            onlyIDs: onlyIDs,
            skipIDs: skipIDs
        )

        let context = SettingContext(
            fs: baseContext.fs,
            runner: baseContext.runner,
            hardware: baseContext.hardware,
            profile: baseContext.profile,
            role: baseContext.role,
            preset: baseContext.preset,
            externalVolumePath: baseContext.externalVolumePath,
            expectedExternalVolumeUUID: baseContext.expectedExternalVolumeUUID,
            gpuWiredLimitGiB: baseContext.gpuWiredLimitGiB,
            rustOptions: baseContext.rustOptions,
            openGuidedPanes: baseContext.openGuidedPanes,
            allowSudo: baseContext.allowSudo,
            noShellRC: baseContext.noShellRC,
            enabledModules: baseContext.enabledModules,
            selectedRuleIDs: Set(rules.map(\.metadata.id)),
            backupDirectory: backupDir,
            checkpointRecords: persistClosure
        )

        // DM-04: Prevent `devmac apply` from overwriting bindings that are currently paused via `devmac ext pause`,
        // which would strand `devmac ext resume` and create a recovery dead end.
        var pausedOverlapByRuleID: [String: String] = [:]
        switch ExternalOffloadManager.loadPausedStateResult(fs: context.fs) {
        case .absent:
            break
        case .corrupt(let err):
            for id in ["rust.cargo-config", "rust.cache-env", "xcode.derived-data", "caches.multi-stack-offload"] {
                pausedOverlapByRuleID[id] = "External offload pause state file is corrupt or unreadable (\(err)); inspect ~/.config/devmac/ext-paused-state.json before modifying offload bindings."
            }
        case .loaded(let paused) where !paused.isEmpty:
            if paused.cargoBuildDir != nil || paused.cargoTargetDir != nil {
                pausedOverlapByRuleID["rust.cargo-config"] = "Cargo external offload is currently paused via `devmac ext pause`; run `devmac ext resume` before re-applying Cargo routing so paused recovery state is not stranded."
            }
            if paused.sccacheDir != nil {
                pausedOverlapByRuleID["rust.cache-env"] = "sccache external offload is currently paused via `devmac ext pause`; run `devmac ext resume` before re-applying sccache routing so paused recovery state is not stranded."
            }
            if paused.xcodeDerivedData != nil {
                pausedOverlapByRuleID["xcode.derived-data"] = "Xcode DerivedData offload is currently paused via `devmac ext pause`; run `devmac ext resume` before re-applying DerivedData routing so paused recovery state is not stranded."
            }
            if paused.goCache != nil || paused.goModCache != nil {
                pausedOverlapByRuleID["caches.multi-stack-offload"] = "Go cache external offload is currently paused via `devmac ext pause`; run `devmac ext resume` before re-applying cache offload so paused recovery state is not stranded."
            }
        case .loaded:
            break
        }

        var externalVolumeRejection: String? = nil
        var validatedExternalVolumeUUID: String? = nil
        if let ext = context.externalVolumePath,
           rules.contains(where: { Self.externalVolumeDependentRuleIDs.contains($0.metadata.id) }) {
            switch VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
            case .rejected(let reason, _):
                externalVolumeRejection = reason
            case .valid(let info):
                if let expectedUUID = context.expectedExternalVolumeUUID, !expectedUUID.isEmpty {
                    if let liveUUID = info.volumeUUID, !liveUUID.isEmpty {
                        if liveUUID != expectedUUID {
                            externalVolumeRejection = "Mounted volume at '\(ext)' has UUID \(liveUUID), which does not match saved manifest UUID \(expectedUUID); refusing silent rebinding (pass `--ext-volume \"\(ext)\"` explicitly to bind this new drive)."
                        } else {
                            validatedExternalVolumeUUID = liveUUID
                        }
                    } else {
                        externalVolumeRejection = "Could not read live UUID for '\(ext)' (expected saved manifest UUID \(expectedUUID)); pass `--ext-volume \"\(ext)\"` explicitly to rebind."
                    }
                } else {
                    validatedExternalVolumeUUID = info.volumeUUID
                }
            }
        }

        let needsSudo = rules.contains { rule in
            if externalVolumeRejection != nil && Self.externalVolumeDependentRuleIDs.contains(rule.metadata.id) {
                return false
            }
            return rule.metadata.automation == .autoSudo || rule.metadata.id == "security.dev-tools"
        }
        if !dryRun && context.allowSudo && needsSudo && !context.runner.isRoot {
            guard context.runner.authenticateSudoInteractively() else {
                let failedOutcome = ActionOutcome(
                    ruleID: "sudo.auth",
                    title: "Administrator authentication (sudo -v)",
                    status: .failed,
                    detail: "Interactive sudo authentication failed or was cancelled. Re-run with `--no-sudo` to apply user-level rules only, or run `sudo -v` first."
                )
                return ApplySummary(
                    dryRun: false,
                    profile: context.profile,
                    role: context.role,
                    preset: context.preset,
                    enabledModules: context.enabledModules.sorted(),
                    externalVolumePath: context.externalVolumePath,
                    receiptPath: nil,
                    manifestPath: nil,
                    outcomes: [failedOutcome]
                )
            }
        }

        var outcomes: [ActionOutcome] = []
        var records: [RevertRecord] = []

        for rule in rules {
            if let pauseReason = pausedOverlapByRuleID[rule.metadata.id] {
                outcomes.append(ActionOutcome(
                    ruleID: rule.metadata.id,
                    title: rule.metadata.title,
                    status: .warning,
                    detail: pauseReason,
                    automation: rule.metadata.automation
                ))
                continue
            }
            // DM-05: Re-verify external volume UUID immediately before mutating any external-volume-dependent
            // rule so a drive disconnect/swap during interactive `sudo -v` or earlier rules never touches the wrong disk.
            if !dryRun,
               externalVolumeRejection == nil,
               Self.externalVolumeDependentRuleIDs.contains(rule.metadata.id),
               let ext = context.externalVolumePath,
               let expectedUUID = validatedExternalVolumeUUID ?? context.expectedExternalVolumeUUID,
               !expectedUUID.isEmpty {
                let liveUUID = VolumeInspector.inspectVolume(atPath: ext, runner: context.runner, fs: context.fs)?.volumeUUID
                if liveUUID != expectedUUID {
                    let got = (liveUUID?.isEmpty == false) ? liveUUID! : "unreadable/unmounted"
                    externalVolumeRejection = "External volume at '\(ext)' changed during apply (expected UUID \(expectedUUID), live UUID \(got)); halting dependent rules to protect the newly mounted disk."
                }
            }
            if let rejection = externalVolumeRejection,
               Self.externalVolumeDependentRuleIDs.contains(rule.metadata.id) {
                outcomes.append(ActionOutcome(
                    ruleID: rule.metadata.id,
                    title: rule.metadata.title,
                    status: .failed,
                    detail: "Blocked by external APFS volume validation: \(rejection)",
                    automation: rule.metadata.automation
                ))
                continue
            }
            let prevRecords = records
            let outcome = rule.apply(context: context, dryRun: dryRun, records: &records).withAutomation(rule.metadata.automation)
            outcomes.append(outcome)

            // If ANY mid-rule durable checkpoint failed, immediately halt apply before touching any further rules!
            if let cpErr = checkpointErrorBox.get() {
                throw cpErr
            }

            // Incrementally persist the receipt after every mutating rule.
            if !dryRun && records != prevRecords {
                try context.persistRecords(records)
            }
        }
        let receiptPath = receiptPathBox.get()

        var manifestPath: String? = nil
        let anyFailed = outcomes.contains(where: { $0.status == .failed })
        if !dryRun && saveManifest && onlyIDs.isEmpty && !anyFailed {
            // R6-17 + R7-04: Never let an unvalidated drive at the saved mount point overwrite an inherited
            // expectedExternalVolumeUUID when all external-dependent rules were skipped!
            let extUUID: String?
            if let validated = validatedExternalVolumeUUID {
                extUUID = validated
            } else if let inherited = context.expectedExternalVolumeUUID, !inherited.isEmpty {
                extUUID = inherited
            } else {
                extUUID = context.externalVolumePath.flatMap {
                    VolumeInspector.inspectVolume(atPath: $0, runner: context.runner, fs: context.fs)?.volumeUUID
                }
            }
            let manifest = HostManifest(
                profile: context.profile,
                role: context.role,
                preset: context.preset,
                enabledModules: context.enabledModules.sorted(),
                externalVolumePath: context.externalVolumePath,
                externalVolumeUUID: extUUID,
                gpuWiredLimitGiB: context.gpuWiredLimitGiB,
                rustOptions: context.rustOptions,
                skipIDs: Array(skipIDs).sorted(),
                noShellRC: context.noShellRC
            )
            manifestPath = try HostManifestStore(fs: context.fs).save(manifest)
        }

        let pendingSudoRuleIDs = outcomes.compactMap { outcome -> String? in
            guard !context.allowSudo,
                  outcome.status == .skipped,
                  outcome.automation == .autoSudo else {
                return nil
            }
            return outcome.ruleID
        }
        let followUpSudoCommand: String?
        if !pendingSudoRuleIDs.isEmpty {
            let idsArg = pendingSudoRuleIDs.joined(separator: ",")
            if manifestPath != nil {
                followUpSudoCommand = "devmac apply --yes --only \(idsArg)"
            } else {
                var parts = ["devmac", "apply", "--profile", context.profile.rawValue]
                if context.role != .laptop {
                    parts.append(contentsOf: ["--role", context.role.rawValue])
                }
                if let ext = context.externalVolumePath {
                    parts.append(contentsOf: ["--ext-volume", RuleHelpers.shellSingleQuoted(ext)])
                }
                if let gpu = context.gpuWiredLimitGiB {
                    parts.append(contentsOf: ["--gpu-wired-gb", "\(gpu)"])
                }
                for mod in context.enabledModules.sorted() where !HostRole.allRoleModules.contains(mod) && mod != .extVolume {
                    parts.append(mod.cliFlag)
                }
                parts.append(contentsOf: ["--yes", "--only", idsArg])
                followUpSudoCommand = parts.joined(separator: " ")
            }
        } else {
            followUpSudoCommand = nil
        }

        var paneKeys: [String] = []
        let paneMapByRule: [String: String] = [
            "security.dev-tools": "devtools",
            "spotlight.privacy-guide": "spotlight",
            "security.local-network": "local-network",
        ]
        for outcome in outcomes {
            let isActionableGuided = outcome.status == .guided
                || (dryRun && outcome.automation == .guidedGUI && outcome.status == .wouldApply)
            if isActionableGuided, let pane = paneMapByRule[outcome.ruleID], !paneKeys.contains(pane) {
                paneKeys.append(pane)
            }
        }
        let followUpPanesCommand: String?
        if !paneKeys.isEmpty {
            let copyFlag = paneKeys.contains("spotlight") ? " --copy" : ""
            followUpPanesCommand = "devmac open-panes \(paneKeys.joined(separator: " "))\(copyFlag)"
        } else {
            followUpPanesCommand = nil
        }

        return ApplySummary(
            dryRun: dryRun,
            profile: context.profile,
            role: context.role,
            preset: context.preset,
            enabledModules: context.enabledModules.sorted(),
            externalVolumePath: context.externalVolumePath,
            receiptPath: receiptPath,
            manifestPath: manifestPath,
            outcomes: outcomes,
            pendingSudoRuleIDs: pendingSudoRuleIDs,
            followUpSudoCommand: followUpSudoCommand,
            followUpPanesCommand: followUpPanesCommand
        )
    }

    public static func revert(
        receipt originalReceipt: StateReceipt,
        receiptPath: String? = nil,
        fs: FileSystemProviding,
        runner: CommandRunner,
        allowSudo: Bool,
        dryRun: Bool,
        stackedPriorTargets: Set<String> = []
    ) -> RevertSummary {
        let store = ReceiptStore(fs: fs)
        var receipt = originalReceipt
        var effectivePath = receiptPath

        // Resolve canonical dated receipt when a caller passes `latest-receipt.json` (or an older copy) so completed indices are never replayed!
        // Opus Nit-1: Never silently swallow a corrupt canonical dated receipt and fall back to stale latest-receipt.json!
        if let path = receiptPath {
            let dated = store.receiptPath(forID: originalReceipt.id)
            if dated != path && fs.fileExists(atPath: dated) {
                do {
                    receipt = try store.load(fromPath: dated)
                    effectivePath = dated
                } catch {
                    return RevertSummary(
                        dryRun: dryRun,
                        receiptID: originalReceipt.id,
                        outcomes: [
                            ActionOutcome(
                                ruleID: "receipt.canonical",
                                title: "Load canonical receipt (\(originalReceipt.id))",
                                status: .failed,
                                detail: "Canonical receipt at \(dated) is corrupt or unreadable (\(error.localizedDescription)); refusing to fall back to potentially stale \(path).",
                                revertDisposition: .failed
                            ),
                        ]
                    )
                }
            }
        }

        var completed = Set(receipt.completedRecordIndices)

        // Opus P2-1: Detect active paused external offload bindings overlapping this receipt so devmac never blames
        // its own `ext pause` rewrites as manual user edits!
        let pendingRecordsForPauseCheck = receipt.records.enumerated()
            .filter { !completed.contains($0.offset) }
            .map(\.element)
        switch ExternalOffloadManager.loadPausedStateResult(fs: fs) {
        case .absent:
            break
        case .corrupt(let err):
            let touchesExternalBind = pendingRecordsForPauseCheck.contains { rec in
                rec.ruleID == "rust.cargo-config" || rec.ruleID == "rust.cache-env"
                    || rec.ruleID == "xcode.derived-data" || rec.ruleID == "caches.multi-stack-offload"
            }
            if touchesExternalBind {
                return RevertSummary(
                    dryRun: dryRun,
                    receiptID: receipt.id,
                    outcomes: [
                        ActionOutcome(
                            ruleID: "ext.paused-state",
                            title: "Inspect external offload pause state",
                            status: .failed,
                            detail: "External offload pause state file is corrupt or unreadable (\(err)); inspect ~/.config/devmac/ext-paused-state.json before reverting offload rules.",
                            revertDisposition: .failed
                        ),
                    ]
                )
            }
        case .loaded(let paused) where !paused.isEmpty:
            var overlappingBindings: [String] = []
            let pausedCargoPath = paused.cargoConfigPath ?? RuleHelpers.resolveCargoConfigPath(fs: fs)
            let sccachePlistPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
            for rec in pendingRecordsForPauseCheck {
                if (paused.cargoBuildDir != nil || paused.cargoTargetDir != nil),
                   rec.kind == .restoreFile,
                   rec.payload["path"] == pausedCargoPath {
                    overlappingBindings.append("Cargo (\(pausedCargoPath))")
                }
                if paused.xcodeDerivedData != nil,
                   rec.kind == .defaultsRestore,
                   rec.payload["domain"] == "com.apple.dt.Xcode",
                   rec.payload["key"] == "IDECustomDerivedDataLocation" {
                    overlappingBindings.append("Xcode DerivedData")
                }
                if paused.sccacheDir != nil,
                   (rec.kind == .launchAgentRemove || rec.kind == .restoreFile),
                   rec.payload["path"] == sccachePlistPath {
                    overlappingBindings.append("sccache LaunchAgent")
                }
                if (paused.goCache != nil && rec.kind == .goEnvRestore && rec.payload["key"] == "GOCACHE")
                    || (paused.goModCache != nil && rec.kind == .goEnvRestore && rec.payload["key"] == "GOMODCACHE") {
                    // R6-08: Match by normalized GOENV path when both are known (conservative fallback when either is absent).
                    let recGoEnv = rec.payload["goEnvPath"].map { canonicalPath($0) }
                    let pausedGoEnv = paused.goEnvPath.map { canonicalPath($0) }
                    if recGoEnv == nil || pausedGoEnv == nil || recGoEnv == pausedGoEnv {
                        overlappingBindings.append("Go (\(rec.payload["key"] ?? "env"))")
                    }
                }
            }
            if !overlappingBindings.isEmpty {
                let unique = Array(Set(overlappingBindings)).sorted().joined(separator: ", ")
                return RevertSummary(
                    dryRun: dryRun,
                    receiptID: receipt.id,
                    outcomes: [
                        ActionOutcome(
                            ruleID: "ext.paused-state",
                            title: "External offload currently paused",
                            status: .warning,
                            detail: "External offload is paused via `devmac ext pause` for \(unique). Run `devmac ext resume` before reverting so paused fallback edits are not misclassified as manual user edits.",
                            revertDisposition: .conflict
                        ),
                    ]
                )
            }
        case .loaded:
            break
        }

        let sudoRevertKinds: Set<RevertActionKind> = [
            .mdutilRestore, .tmutilRemoveVolumeExclusion, .devToolsSecurityRestore,
            .groupMembershipRestore, .sudoLocalRestore, .sudoFileRestore,
            .launchDaemonRemove, .pmsetACRestore, .pmsetRestore,
        ]
        let pendingIndices = receipt.records.indices.filter { !completed.contains($0) }
        let needsSudo = pendingIndices.contains { idx in
            let rec = receipt.records[idx]
            return sudoRevertKinds.contains(rec.kind)
                || (rec.kind == .defaultsRestore && rec.payload["sudo"] == "true")
        }
        if !dryRun && allowSudo && needsSudo && !runner.isRoot {
            guard runner.authenticateSudoInteractively() else {
                return RevertSummary(
                    dryRun: false,
                    receiptID: receipt.id,
                    outcomes: [
                        ActionOutcome(
                            ruleID: "sudo.auth",
                            title: "Administrator authentication (sudo -v)",
                            status: .failed,
                            detail: "Interactive sudo authentication failed or was cancelled. Re-run with `--no-sudo` to revert user-level items only.",
                            revertDisposition: .failed
                        ),
                    ]
                )
            }
        }

        var outcomes: [ActionOutcome] = []
        var unresolvedAgentRuleIDs = Set<String>()

        // Revert in reverse order, skipping indices already checkpointed in a prior partial revert.
        for idx in receipt.records.indices.reversed() {
            if completed.contains(idx) {
                continue
            }
            let record = receipt.records[idx]
            let rawOutcome = revertSingle(
                record: record,
                allRecords: receipt.records,
                unresolvedAgentRuleIDs: unresolvedAgentRuleIDs,
                stackedPriorTargets: stackedPriorTargets,
                fs: fs,
                runner: runner,
                allowSudo: allowSudo,
                dryRun: dryRun
            )
            let outcome = ActionOutcome(
                ruleID: rawOutcome.ruleID,
                title: rawOutcome.title,
                status: rawOutcome.status,
                detail: rawOutcome.detail,
                commands: rawOutcome.commands,
                guidedURLs: rawOutcome.guidedURLs,
                suggestedItems: rawOutcome.suggestedItems,
                revertDisposition: rawOutcome.revertDisposition,
                recordIndex: idx
            )
            outcomes.append(outcome)

            let recordDone = outcome.status == .reverted
                || outcome.status == .alreadyConfigured
                || outcome.revertDisposition == .preservedNonEmptyDirectory

            if record.kind == .launchAgentRemove && !recordDone && outcome.status != .wouldApply {
                unresolvedAgentRuleIDs.insert(record.ruleID)
            }

            if !dryRun && recordDone {
                completed.insert(idx)
                receipt.completedRecordIndices = completed.sorted()
                if let path = effectivePath {
                    do {
                        try store.saveCheckpoint(receipt, toPath: path)
                    } catch {
                        outcomes.append(ActionOutcome(
                            ruleID: "receipt.checkpoint",
                            title: "Persist revert checkpoint (\(receipt.id))",
                            status: .failed,
                            detail: "Stopped rollback because saving checkpoint to \(path) failed: \(error.localizedDescription)",
                            revertDisposition: .failed
                        ))
                        break
                    }
                }
            }
        }

        let interimSummary = RevertSummary(dryRun: dryRun, receiptID: receipt.id, outcomes: outcomes)
        if !dryRun && interimSummary.isComplete, let path = effectivePath {
            do {
                try store.markReverted(receiptPath: path, completedIndices: completed.sorted())
            } catch {
                outcomes.append(ActionOutcome(
                    ruleID: "receipt.mark-reverted",
                    title: "Update receipt state (\(receipt.id))",
                    status: .failed,
                    detail: "All records reverted, but failed to update receipt file \(path): \(error.localizedDescription)",
                    revertDisposition: .failed
                ))
            }
        }

        return RevertSummary(dryRun: dryRun, receiptID: receipt.id, outcomes: outcomes)
    }

    // MARK: - Shared Read-Only Validation Helpers

    private enum TargetFingerprintState {
        case targetAbsent
        case targetIsDirectory
        case danglingSymlink
        case matchesPostApply
        case matchesBackupAlready
        case missingExpectedFingerprint(String)
        case modifiedAfterApply
        case unreadable(String)
    }

    /// Strict post-apply fingerprint inspection shared by dry-run & live revert across user files,
    /// privileged files, LaunchDaemons, and LaunchAgents.
    /// Never treats a legacy receipt lacking `postApplySHA256` as unmodified when the live target exists!
    private static func inspectTargetFingerprint(
        path: String,
        expectedPostSHA: String?,
        expectedBackupSHA: String?,
        backupPath: String?,
        existed: Bool,
        fs: FileSystemProviding
    ) -> TargetFingerprintState {
        guard fs.fileExists(atPath: path) || fs.isSymlink(atPath: path) else {
            return .targetAbsent
        }
        if fs.isDirectory(atPath: path) {
            return .targetIsDirectory
        }
        // Dangling symlink (symlink exists, target absent) — treat as conflict rather than absent so we never follow and overwrite!
        if !fs.fileExists(atPath: path) {
            return .danglingSymlink
        }
        guard let currentData = try? fs.readData(atPath: path) else {
            return .unreadable("Existing target '\(path)' is unreadable; refusing to overwrite or delete.")
        }
        let currentSHA = RuleHelpers.sha256Hex(of: currentData)

        if let expectedPostSHA, !expectedPostSHA.isEmpty {
            if currentSHA == expectedPostSHA {
                return .matchesPostApply
            }
            if existed {
                if let expectedBackupSHA, !expectedBackupSHA.isEmpty {
                    // R6-22: When recorded backup digest is present, rely strictly on it (never fall back to raw backup bytes).
                    if currentSHA == expectedBackupSHA {
                        return .matchesBackupAlready
                    }
                } else if let bp = backupPath, let bakData = try? fs.readData(atPath: bp),
                          RuleHelpers.sha256Hex(of: bakData) == currentSHA {
                    return .matchesBackupAlready
                }
            }
            return .modifiedAfterApply
        }

        // Genuine legacy v0.3.0 receipt lacking `postApplySHA256`:
        // Only safe if preexisting target already matches its recorded/saved backup!
        if existed {
            if let expectedBackupSHA, !expectedBackupSHA.isEmpty {
                if currentSHA == expectedBackupSHA { return .matchesBackupAlready }
            } else if let bp = backupPath, let bakData = try? fs.readData(atPath: bp),
                      RuleHelpers.sha256Hex(of: bakData) == currentSHA {
                return .matchesBackupAlready
            }
        }
        return .missingExpectedFingerprint(
            "Legacy receipt lacks postApplySHA256 fingerprint for \(path); refusing to overwrite or delete existing file without verifying post-apply edits (inspect backup at \(backupPath ?? "none"))."
        )
    }

    private static func conflictDiffCommands(backupPath: String?, targetPath: String, fs: FileSystemProviding) -> [String] {
        guard let bak = backupPath, !bak.isEmpty, fs.fileExists(atPath: bak) else { return [] }
        return ["diff -u \(RuleHelpers.shellDoubleQuoted(bak)) \(RuleHelpers.shellDoubleQuoted(targetPath))"]
    }

    private enum BackupLoadResult {
        case verified(Data)
        case failed(String)
    }

    private static func loadVerifiedBackup(
        backupPath: String?,
        expectedBackupSHA256: String?,
        targetPath: String,
        fs: FileSystemProviding
    ) -> BackupLoadResult {
        guard let backupPath, !backupPath.isEmpty, fs.fileExists(atPath: backupPath) else {
            return .failed("Backup file missing at \(backupPath ?? "none"); refusing to modify or delete \(targetPath).")
        }
        do {
            let data = try fs.readData(atPath: backupPath)
            if let expected = expectedBackupSHA256, !expected.isEmpty {
                let actual = RuleHelpers.sha256Hex(of: data)
                guard actual == expected else {
                    return .failed("Backup integrity mismatch at \(backupPath) (expected SHA-256 \(expected.prefix(12))..., got \(actual.prefix(12))...); refusing to overwrite \(targetPath).")
                }
            }
            return .verified(data)
        } catch {
            return .failed("Could not read backup at \(backupPath): \(error.localizedDescription)")
        }
    }

    private static func sudoInstallData(
        _ data: Data,
        targetPath: String,
        mode: String,
        fs: FileSystemProviding,
        runner: CommandRunner
    ) -> String? {
        do {
            let staged = try RuleHelpers.writePrivateTempData(prefix: "revert", data: data, fs: fs)
            defer { try? fs.removeRegularFile(atPath: staged) }
            let res = runner.runSudo("/usr/bin/install", ["-m", mode, "-o", "root", "-g", "wheel", staged, targetPath])
            if res.succeeded { return nil }
            return res.stderr.isEmpty ? res.stdout : res.stderr
        } catch {
            return error.localizedDescription
        }
    }

    /// Runs `launchctl bootout <target>` and verifies the service is genuinely absent (`launchctl print` exit 113/3 or "Could not find service").
    /// Never treats arbitrary inspection failures (timeout, EPERM, missing binary) as proof of unload!
    private static func verifiedBootout(target: String, useSudo: Bool, runner: CommandRunner) -> String? {
        let res = useSudo
            ? runner.runSudo("/bin/launchctl", ["bootout", target])
            : runner.run("/bin/launchctl", ["bootout", target])
        if res.succeeded { return nil }
        let check = runner.run("/bin/launchctl", ["print", target])
        if check.succeeded {
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "launchctl bootout \(target) failed and service is still loaded (\(err.isEmpty ? "exit \(res.exitCode)" : err))"
        }
        let combined = (check.stderr + " " + check.stdout).lowercased()
        let confirmedAbsent = check.exitCode == 113
            || check.exitCode == 3
            || combined.contains("could not find service")
            || combined.contains("no such process")
        if confirmedAbsent { return nil }
        let checkErr = check.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return "launchctl bootout \(target) failed and `launchctl print` could not confirm service absence (exit \(check.exitCode)\(checkErr.isEmpty ? "" : ": \(checkErr)"))"
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func normalizedDefaultValue(_ raw: String, type: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type.lowercased() {
        case "bool":
            let lower = trimmed.lowercased()
            if lower == "1" || lower == "true" || lower == "yes" { return "1" }
            if lower == "0" || lower == "false" || lower == "no" { return "0" }
            return lower
        case "int":
            return Int(trimmed).map(String.init) ?? trimmed
        case "float":
            return Double(trimmed).map { String($0) } ?? trimmed
        default:
            return trimmed
        }
    }

    private static func defaultValueMatches(_ live: String, expected: String, type: String) -> Bool {
        normalizedDefaultValue(live, type: type) == normalizedDefaultValue(expected, type: type)
    }

    /// Collects target file/setting keys ONLY for pending records whose own dry-run outcome was `.wouldRevert`
    /// (R6-07 / Opus P2-3: never includes completed, skipped, or conflicting records!).
    public static func dryRunTargetKeys(for summary: RevertSummary, receipt: StateReceipt) -> Set<String> {
        var keys = Set<String>()
        for outcome in summary.outcomes {
            guard outcome.revertDisposition == .wouldRevert,
                  let idx = outcome.recordIndex,
                  receipt.records.indices.contains(idx) else { continue }
            let rec = receipt.records[idx]
            switch rec.kind {
            case .restoreFile, .sudoFileRestore, .launchDaemonRemove, .launchAgentRemove:
                if let p = rec.payload["path"] { keys.insert("file:\(p)") }
                if let r = rec.payload["resolvedTargetPath"] { keys.insert("file:\(r)") }
            case .sudoLocalRestore:
                keys.insert("file:\(TouchIDSudoRule.sudoLocalPath)")
            case .defaultsRestore:
                if let d = rec.payload["domain"], let k = rec.payload["key"] { keys.insert("default:\(d)::\(k)") }
            case .gitGlobalRestore:
                if let k = rec.payload["key"] { keys.insert("git:\(k)") }
            case .goEnvRestore:
                if let k = rec.payload["key"] {
                    if let p = rec.payload["goEnvPath"], !p.isEmpty {
                        keys.insert("go:\(canonicalPath(p))::\(k)")
                    } else {
                        keys.insert("go:*::\(k)")
                    }
                }
            default:
                break
            }
        }
        return keys
    }

    private static func parseSectionHashes(_ raw: String?) -> [String: String] {
        guard let raw, !raw.isEmpty else { return [:] }
        var map: [String: String] = [:]
        for line in raw.components(separatedBy: .newlines) where !line.isEmpty {
            if let eq = line.firstIndex(of: "=") {
                map[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
        }
        return map
    }

    private static func parseOctalMode(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty else { return nil }
        return Int(raw, radix: 8)
    }

    private static func volumeRoot(from path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let comps = path.split(separator: "/")
        guard comps.count >= 2 else { return nil }
        return "/Volumes/\(comps[1])"
    }

    private static func revertSingle(
        record: RevertRecord,
        allRecords: [RevertRecord],
        unresolvedAgentRuleIDs: Set<String>,
        stackedPriorTargets: Set<String>,
        fs: FileSystemProviding,
        runner: CommandRunner,
        allowSudo: Bool,
        dryRun: Bool
    ) -> ActionOutcome {
        switch record.kind {
        case .restoreFile:
            guard let path = record.payload["path"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing path in receipt.", revertDisposition: .failed)
            }
            // Preserve scripts/assets that belong to a LaunchAgent preserved due to conflict or failure!
            if record.payload["dependsOnRuleAgent"] == "true" && unresolvedAgentRuleIDs.contains(record.ruleID) {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Preserved \(path) because its associated LaunchAgent (\(record.ruleID)) remained active or unresolved.",
                    revertDisposition: .conflict
                )
            }

            let existed = record.payload["existed"] == "true"
            let wasDanglingSymlink = record.payload["wasDanglingSymlink"] == "true"
            let effectiveTargetPath = (wasDanglingSymlink && !existed)
                ? (record.payload["resolvedTargetPath"] ?? path)
                : path

            // R5-09: If the target file resides on an external volume (/Volumes/...), defer when unmounted
            // and validate recorded volume UUID when mounted!
            if let volRoot = record.payload["volume"] ?? volumeRoot(from: effectiveTargetPath) {
                if !fs.isDirectory(atPath: volRoot) {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .skipped,
                        detail: "External volume \(volRoot) is unmounted; deferred file revert for \(effectiveTargetPath) until reconnected.",
                        revertDisposition: .deferredUnmountedVolume
                    )
                }
                if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty {
                    guard let liveInfo = VolumeInspector.inspectVolume(atPath: volRoot, runner: runner, fs: fs),
                          let liveUUID = liveInfo.volumeUUID else {
                        return ActionOutcome(
                            ruleID: record.ruleID,
                            title: record.summary,
                            status: .failed,
                            detail: "Could not verify volume UUID at \(volRoot) (expected \(expectedUUID)); refusing to modify \(effectiveTargetPath) on unverified disk.",
                            revertDisposition: .failed
                        )
                    }
                    if liveUUID != expectedUUID {
                        return ActionOutcome(
                            ruleID: record.ruleID,
                            title: record.summary,
                            status: .failed,
                            detail: "Volume UUID mismatch at \(volRoot) (expected \(expectedUUID), found \(liveUUID)); refusing to modify \(effectiveTargetPath) on replacement disk.",
                            revertDisposition: .failed
                        )
                    }
                }
            }

            let expectedSHA = record.payload["postApplySHA256"]
            let backupPath = record.payload["backupPath"]
            let expectedBackupSHA = record.payload["backupSHA256"]
            let managedSection = record.payload["managedSection"]
            let nonManagedChanged = record.payload["nonManagedContentChanged"] == "true"
            let restoreMode = parseOctalMode(record.payload["posixPermissions"])

            // R5-18 + R6-07: In `revert --all --dry-run`, if a newer receipt already plans to restore this file,
            // STILL verify independent prerequisites (backup existence & SHA-256!) before reporting stacked `.wouldRevert`!
            if dryRun && (stackedPriorTargets.contains("file:\(path)") || stackedPriorTargets.contains("file:\(effectiveTargetPath)")) {
                if existed {
                    if case .failed(let err) = loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: path, fs: fs) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                    }
                }
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .wouldApply,
                    detail: "Depends on newer receipt's rollback of \(effectiveTargetPath); would validate against restored state during ordered live revert.",
                    revertDisposition: .wouldRevert
                )
            }

            let fp = inspectTargetFingerprint(
                path: effectiveTargetPath,
                expectedPostSHA: expectedSHA,
                expectedBackupSHA: expectedBackupSHA,
                backupPath: backupPath,
                existed: existed,
                fs: fs
            )

            switch fp {
            case .targetIsDirectory:
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: '\(effectiveTargetPath)' is now a directory rather than the file created/edited by devmac; refusing to delete or overwrite.",
                    revertDisposition: .conflict
                )
            case .danglingSymlink:
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: '\(effectiveTargetPath)' is now a dangling symlink; refusing to overwrite or unlink.",
                    revertDisposition: .conflict
                )
            case .unreadable(let msg):
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: msg, revertDisposition: .conflict)
            case .missingExpectedFingerprint(let msg):
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: msg, revertDisposition: .conflict)
            case .matchesBackupAlready:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(path) already matches pre-apply backup.", revertDisposition: .alreadyClean)
            case .targetAbsent where !existed:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(effectiveTargetPath) is already absent.", revertDisposition: .alreadyClean)

            case .modifiedAfterApply:
                // Force-merged or non-managed destructive changes cannot safely strip only a managed block!
                if nonManagedChanged {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .warning,
                        detail: "Conflict: \(path) had non-managed sections altered during apply (e.g., --force-cargo-merge) and was modified again after apply; refusing partial strip to avoid losing prior user tables (inspect backup at \(backupPath ?? "none")).",
                        commands: conflictDiffCommands(backupPath: backupPath, targetPath: effectiveTargetPath, fs: fs),
                        revertDisposition: .conflict
                    )
                }
                guard let secList = managedSection, !secList.isEmpty else {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .warning,
                        detail: "Conflict: \(path) was modified after apply — preserved your changes instead of overwriting/deleting (inspect backup at \(backupPath ?? "none")).",
                        commands: conflictDiffCommands(backupPath: backupPath, targetPath: effectiveTargetPath, fs: fs),
                        revertDisposition: .conflict
                    )
                }

                // Strictly verify backup integrity BEFORE attempting managed-section merge when `existed == true`!
                var verifiedBackupText: String? = nil
                if existed {
                    switch loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: path, fs: fs) {
                    case .failed(let err):
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                    case .verified(let bakData):
                        guard let decoded = String(data: bakData, encoding: .utf8) else {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup at \(backupPath ?? "none") is not valid UTF-8; refusing managed merge on \(path).", revertDisposition: .failed)
                        }
                        verifiedBackupText = decoded
                    }
                }

                guard let currentText = try? fs.readString(atPath: effectiveTargetPath) else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: \(effectiveTargetPath) is modified and not valid UTF-8; preserved your changes.", revertDisposition: .conflict)
                }

                let sections = secList.split(separator: ",").map(String.init)
                let expectedHashes = parseSectionHashes(record.payload["managedSectionHashes"])
                var touchedSections: [String] = []

                for sec in sections {
                    do {
                        try ManagedBlock.validate(section: sec, in: currentText)
                        if let bakText = verifiedBackupText {
                            try ManagedBlock.validate(section: sec, in: bakText)
                        }
                    } catch {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict on \(path): \(error.localizedDescription) — preserved your changes.", revertDisposition: .conflict)
                    }
                    if let currentBody = ManagedBlock.extract(section: sec, from: currentText) {
                        // R5-02: Require a recorded managedSectionHashes fingerprint for every section being stripped/replaced!
                        guard let expectedBodyHash = expectedHashes[sec], !expectedBodyHash.isEmpty else {
                            return ActionOutcome(
                                ruleID: record.ruleID,
                                title: record.summary,
                                status: .warning,
                                detail: "Conflict on \(effectiveTargetPath): receipt lacks managedSectionHashes fingerprint for devmac:\(sec); refusing partial block strip without verifying in-block edits (inspect backup at \(backupPath ?? "none")).",
                                revertDisposition: .conflict
                            )
                        }
                        if RuleHelpers.sha256Hex(of: Data(currentBody.utf8)) != expectedBodyHash {
                            return ActionOutcome(
                                ruleID: record.ruleID,
                                title: record.summary,
                                status: .warning,
                                detail: "Conflict on \(effectiveTargetPath): devmac:\(sec) block itself was manually edited after apply — preserved your changes.",
                                commands: conflictDiffCommands(backupPath: backupPath, targetPath: effectiveTargetPath, fs: fs),
                                revertDisposition: .conflict
                            )
                        }
                        // R5-03: For older Round-3 Cargo receipts lacking explicit `nonManagedContentChanged`, verify the backup
                        // didn't contain external TOML tables that overlapped the managed block (which `--force-cargo-merge` stripped!).
                        if existed && record.payload["nonManagedContentChanged"] == nil && record.ruleID == "rust.cargo-config",
                           let bakText = verifiedBackupText {
                            let bakScan = ManagedBlock.scanExternalTOML(in: bakText, ignoringSection: sec)
                            let managedScan = ManagedBlock.scanExternalTOML(in: currentBody, ignoringSection: "__none__")
                            if !bakScan.conflicts(withGenerated: managedScan).isEmpty {
                                return ActionOutcome(
                                    ruleID: record.ruleID,
                                    title: record.summary,
                                    status: .warning,
                                    detail: "Conflict on \(effectiveTargetPath): pre-apply Cargo backup had overlapping external TOML tables stripped during apply (legacy receipt without nonManagedContentChanged); refusing lossy partial strip (inspect backup at \(backupPath ?? "none")).",
                                    revertDisposition: .conflict
                                )
                            }
                        }
                        touchedSections.append(sec)
                    } else if let bakText = verifiedBackupText, ManagedBlock.extract(section: sec, from: bakText) != nil {
                        // R6-06: A previously existing managed section was manually deleted after apply; refusing incomplete partial strip!
                        return ActionOutcome(
                            ruleID: record.ruleID,
                            title: record.summary,
                            status: .warning,
                            detail: "Conflict on \(effectiveTargetPath): devmac:\(sec) existed in pre-apply backup but was manually removed after apply; refusing incomplete multi-section rollback (inspect backup at \(backupPath ?? "none")).",
                            revertDisposition: .conflict
                        )
                    }
                }

                guard !touchedSections.isEmpty else {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .warning,
                        detail: "Conflict: \(path) was modified after apply and devmac managed block(s) are no longer present — preserved your changes (backup at \(backupPath ?? "none")).",
                        revertDisposition: .conflict
                    )
                }

                do {
                    var cleaned = currentText
                    var restoredPrior: [String] = []
                    var removedNew: [String] = []
                    for sec in touchedSections {
                        if let bakText = verifiedBackupText, let priorBody = ManagedBlock.extract(section: sec, from: bakText) {
                            cleaned = try ManagedBlock.safeUpsert(section: sec, body: priorBody, in: cleaned)
                            restoredPrior.append(sec)
                        } else {
                            cleaned = try ManagedBlock.safeRemove(section: sec, from: cleaned)
                            removedNew.append(sec)
                        }
                    }
                    var parts: [String] = []
                    if !restoredPrior.isEmpty { parts.append("restore prior devmac:\(restoredPrior.joined(separator: ","))") }
                    if !removedNew.isEmpty { parts.append("remove devmac:\(removedNew.joined(separator: ","))") }
                    let desc = parts.joined(separator: "; ")

                    if dryRun {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "File \(path) has external post-apply edits; would \(desc) while preserving your edits.", revertDisposition: .wouldRevert)
                    }
                    try fs.writeString(cleaned, toPath: effectiveTargetPath, posixPermissions: restoreMode)
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Updated \(effectiveTargetPath) (\(desc)) while preserving your post-apply edits.", revertDisposition: .reverted)
                } catch {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription, revertDisposition: .failed)
                }

            case .matchesPostApply, .targetAbsent:
                if existed {
                    switch loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: path, fs: fs) {
                    case .failed(let err):
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                    case .verified(let data):
                        if dryRun {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would restore original bytes to \(path).", revertDisposition: .wouldRevert)
                        }
                        do {
                            try fs.writeData(data, toPath: path, posixPermissions: restoreMode)
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored \(path) from backup.", revertDisposition: .reverted)
                        } catch {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription, revertDisposition: .failed)
                        }
                    }
                } else {
                    if dryRun {
                        let targetDesc = wasDanglingSymlink ? "created symlink target \(effectiveTargetPath) (preserving symlink \(path))" : "created file \(effectiveTargetPath)"
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would remove \(targetDesc).", revertDisposition: .wouldRevert)
                    }
                    do {
                        // Non-recursive unlink(2) refuses directories; for dangling symlinks, removes only the newly created target so user's symlink survives!
                        try fs.removeRegularFile(atPath: effectiveTargetPath)
                        let detail = wasDanglingSymlink
                            ? "Removed created target \(effectiveTargetPath) (preserved original symlink \(path))."
                            : "Removed \(effectiveTargetPath)."
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: detail, revertDisposition: .reverted)
                    } catch {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription, revertDisposition: .failed)
                    }
                }
            }

        case .removeDirectoryIfEmpty:
            guard let path = record.payload["path"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing directory path.", revertDisposition: .failed)
            }
            if let volRoot = record.payload["volume"] ?? volumeRoot(from: path) {
                if !fs.isDirectory(atPath: volRoot) {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .skipped,
                        detail: "External volume \(volRoot) is unmounted; deferred directory cleanup for \(path) until reconnected.",
                        revertDisposition: .deferredUnmountedVolume
                    )
                }
                // R5-08: Verify recorded volume UUID before calling rmdir on any /Volumes/... path!
                if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty {
                    guard let liveInfo = VolumeInspector.inspectVolume(atPath: volRoot, runner: runner, fs: fs),
                          let liveUUID = liveInfo.volumeUUID else {
                        return ActionOutcome(
                            ruleID: record.ruleID,
                            title: record.summary,
                            status: .failed,
                            detail: "Could not verify volume UUID at \(volRoot) (expected \(expectedUUID)); refusing to remove directory \(path) on unverified disk.",
                            revertDisposition: .failed
                        )
                    }
                    if liveUUID != expectedUUID {
                        return ActionOutcome(
                            ruleID: record.ruleID,
                            title: record.summary,
                            status: .failed,
                            detail: "Volume UUID mismatch at \(volRoot) (expected \(expectedUUID), found \(liveUUID)); refusing to remove directory \(path) on replacement disk.",
                            revertDisposition: .failed
                        )
                    }
                }
            }
            if !fs.isDirectory(atPath: path) {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(path) already absent.", revertDisposition: .alreadyClean)
            }
            if dryRun {
                let children = fs.listDirectory(atPath: path)
                if !children.isEmpty {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Would preserve non-empty directory \(path) (\(children.count) item(s) inside).", revertDisposition: .preservedNonEmptyDirectory)
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would atomically rmdir empty directory \(path).", revertDisposition: .wouldRevert)
            }
            do {
                let removed = try fs.removeEmptyDirectory(atPath: path)
                if removed {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Removed empty directory \(path).", revertDisposition: .reverted)
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Preserved non-empty directory \(path).", revertDisposition: .preservedNonEmptyDirectory)
            } catch {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription, revertDisposition: .failed)
            }

        case .defaultsRestore:
            guard let domain = record.payload["domain"],
                  let key = record.payload["key"],
                  let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete defaults revert payload.", revertDisposition: .failed)
            }
            let restoreType = record.payload["priorType"] ?? record.payload["type"] ?? "string"
            let appliedType = record.payload["type"] ?? restoreType
            let appliedValue = record.payload["appliedValue"]
            let useSudo = record.payload["sudo"] == "true"
            if useSudo && !allowSudo {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            if dryRun && stackedPriorTargets.contains("default:\(domain)::\(key)") {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Depends on newer receipt's rollback of defaults \(domain) \(key).", revertDisposition: .wouldRevert)
            }
            // R5-16 + R6-05 + R6-21: Verify current default value AND plist type against prior & appliedValue!
            switch RuleHelpers.inspectDefault(domain: domain, key: key, runner: runner) {
            case .absent:
                if prior == "__ABSENT__" {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(domain) \(key) is already absent.", revertDisposition: .alreadyClean)
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: \(domain) \(key) was removed after apply; refusing to overwrite your change.", revertDisposition: .conflict)
            case .present(let liveVal, let liveType):
                let priorTypeMatches = (record.payload["priorType"] == nil) || (liveType == nil) || (liveType == restoreType)
                if prior != "__ABSENT__", priorTypeMatches, defaultValueMatches(liveVal, expected: prior, type: restoreType) {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(domain) \(key) already matches pre-apply value (\(prior)).", revertDisposition: .alreadyClean)
                }
                if let expectedApplied = appliedValue {
                    let appliedTypeMatches = (record.payload["type"] == nil) || (liveType == nil) || (liveType == appliedType)
                    if !appliedTypeMatches || !defaultValueMatches(liveVal, expected: expectedApplied, type: appliedType) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: \(domain) \(key) was modified after apply (found '\(liveVal)' [\(liveType ?? "unknown")], expected '\(expectedApplied)' [\(appliedType)]); preserved your change.", revertDisposition: .conflict)
                    }
                } else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: legacy receipt lacks appliedValue for \(domain) \(key) (live value '\(liveVal)'); refusing to overwrite without verifying post-apply edits.", revertDisposition: .conflict)
                }
            case .unreadable(let msg):
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: could not inspect current \(domain) \(key) (\(msg)); refusing to overwrite.", revertDisposition: .conflict)
            }
            // DM-08: Refuse silent no-op revert when the key has become MDM-managed since apply.
            if RuleHelpers.isPreferenceManagedByMDM(domain: domain, key: key, runner: runner) {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: \(domain) \(key) is now enforced by an MDM / Managed Preferences profile and cannot be restored locally.",
                    revertDisposition: .conflict
                )
            }
            let prefix = useSudo ? "sudo " : ""
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "\(prefix)defaults delete \(domain) \(key)" : "\(prefix)defaults write \(domain) \(key) -\(restoreType) \(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd], revertDisposition: .wouldRevert)
            }
            let args: [String]
            if prior == "__ABSENT__" {
                args = ["delete", domain, key]
            } else if restoreType == "bool" {
                let boolArg = (prior == "1" || prior.lowercased() == "true") ? "true" : "false"
                args = ["write", domain, key, "-bool", boolArg]
            } else if restoreType == "int" {
                args = ["write", domain, key, "-int", prior]
            } else if restoreType == "float" {
                args = ["write", domain, key, "-float", prior]
            } else {
                args = ["write", domain, key, "-string", prior]
            }
            let res = useSudo
                ? runner.runSudo("/usr/bin/defaults", args)
                : runner.run("/usr/bin/defaults", args)
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored \(domain) \(key)." : (res.stderr.isEmpty ? res.stdout : res.stderr),
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .gitGlobalRestore:
            guard let key = record.payload["key"], let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete git revert payload.", revertDisposition: .failed)
            }
            guard let gitBin = RuleHelpers.resolveUsableGit(runner: runner) else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Usable git binary not found; cannot restore \(key).", revertDisposition: .failed)
            }
            if dryRun && stackedPriorTargets.contains("git:\(key)") {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Depends on newer receipt's rollback of git global \(key).", revertDisposition: .wouldRevert)
            }
            // R5-16: Verify current global git value against prior & appliedValue before restoring!
            let curRes = runner.run(gitBin, ["config", "--global", "--get", key])
            let liveGitVal: String? = curRes.succeeded ? curRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            if curRes.exitCode != 0 && curRes.exitCode != 1 {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: could not inspect current git global \(key) (exit \(curRes.exitCode)); refusing to overwrite.", revertDisposition: .conflict)
            }
            if let live = liveGitVal {
                if prior != "__ABSENT__" && live.lowercased() == prior.lowercased() {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "git global \(key) already matches pre-apply value (\(prior)).", revertDisposition: .alreadyClean)
                }
                if let expectedApplied = record.payload["appliedValue"] {
                    if live.lowercased() != expectedApplied.lowercased() {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: git global \(key) was modified after apply (found '\(live)', expected '\(expectedApplied)'); preserved your change.", revertDisposition: .conflict)
                    }
                } else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: legacy receipt lacks appliedValue for git global \(key) (live value '\(live)'); refusing to overwrite.", revertDisposition: .conflict)
                }
            } else {
                if prior == "__ABSENT__" {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "git global \(key) is already unset.", revertDisposition: .alreadyClean)
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: git global \(key) was unset after apply; refusing to overwrite your change.", revertDisposition: .conflict)
            }
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "git config --global --unset \(key)" : "git config --global \(key) \(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd], revertDisposition: .wouldRevert)
            }
            let res: CommandResult = (prior == "__ABSENT__")
                ? runner.run(gitBin, ["config", "--global", "--unset", key])
                : runner.run(gitBin, ["config", "--global", key, prior])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored git global \(key)." : res.stderr,
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .gitMaintenanceUnregister:
            let repos = (record.payload["repos"] ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }
            let priorAutos = (record.payload["priorMaintenanceAuto"] ?? "").components(separatedBy: .newlines)
            let priorStrategies = (record.payload["priorMaintenanceStrategy"] ?? "").components(separatedBy: .newlines)
            let stopSchedule = record.payload["stopSchedule"] == "true"
            let scheduleRepo = record.payload["scheduleRepo"]
            let hasPriorRegisteredKey = record.payload["priorRegisteredRepos"] != nil
            let priorRegisteredSet = Set((record.payload["priorRegisteredRepos"] ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }.map { canonicalPath($0) })
            var createdSchedulePlists: [(file: String, postSHA: String?)] = []
            for line in (record.payload["createdSchedulePlists"] ?? "").components(separatedBy: .newlines) where !line.isEmpty {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                let sha = parts.count >= 2 && !parts[1].isEmpty ? parts[1] : nil
                createdSchedulePlists.append((parts[0], sha))
            }
            var priorScheduleMeta: [(file: String, loaded: Bool, backupPath: String, backupSHA: String?, postSHA: String?)] = []
            for line in (record.payload["priorSchedulePlists"] ?? "").components(separatedBy: .newlines) where !line.isEmpty {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                if parts.count >= 3 {
                    let bakSHA = parts.count >= 4 && !parts[3].isEmpty ? parts[3] : nil
                    let postSHA = parts.count >= 5 && !parts[4].isEmpty ? parts[4] : nil
                    priorScheduleMeta.append((parts[0], parts[1] == "true", parts[2], bakSHA, postSHA))
                }
            }

            // R7-02: Verify external volumes backing any registered maintenance repo/commonDir BEFORE treating missing dirs as deleted!
            var requiredExtVolumes: [String: String?] = [:]
            for line in (record.payload["externalVolumes"] ?? "").components(separatedBy: .newlines) where !line.isEmpty {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                let uuid = parts.count >= 2 && !parts[1].isEmpty ? parts[1] : nil
                requiredExtVolumes[parts[0]] = uuid
            }
            for candidate in repos + (scheduleRepo.map { [$0] } ?? []) {
                if let vol = volumeRoot(from: candidate), requiredExtVolumes[vol] == nil {
                    requiredExtVolumes[vol] = nil
                }
            }
            for vol in requiredExtVolumes.keys.sorted() {
                if !fs.isDirectory(atPath: vol) {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .skipped,
                        detail: "External volume \(vol) is unmounted; deferred git maintenance revert until reconnected.",
                        revertDisposition: .deferredUnmountedVolume
                    )
                }
                if let expectedUUID = requiredExtVolumes[vol] ?? nil, !expectedUUID.isEmpty {
                    guard let liveInfo = VolumeInspector.inspectVolume(atPath: vol, runner: runner, fs: fs),
                          let liveUUID = liveInfo.volumeUUID else {
                        return ActionOutcome(
                            ruleID: record.ruleID,
                            title: record.summary,
                            status: .failed,
                            detail: "Could not verify volume UUID at \(vol) (expected \(expectedUUID)); refusing to revert git maintenance on unverified disk.",
                            revertDisposition: .failed
                        )
                    }
                    if liveUUID != expectedUUID {
                        return ActionOutcome(
                            ruleID: record.ruleID,
                            title: record.summary,
                            status: .failed,
                            detail: "Volume UUID mismatch at \(vol) (expected \(expectedUUID), found \(liveUUID)); refusing to revert git maintenance on replacement disk.",
                            revertDisposition: .failed
                        )
                    }
                }
            }

            // Parse common-dir keyed snapshots (`commonDir\tpriorAuto\tpriorStrategy[\tappliedAuto\tappliedStrategy]`)
            // and repo->commonDir map (`repo\tcommonDir[\tdev:ino]`)!
            var commonDirSnapshots: [String: (priorAuto: String, priorStrat: String, appliedAuto: String?, appliedStrat: String?)] = [:]
            for line in (record.payload["commonDirSnapshots"] ?? "").components(separatedBy: .newlines) where !line.isEmpty {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                if parts.count >= 3 {
                    let appAuto = parts.count >= 4 && !parts[3].isEmpty ? parts[3] : nil
                    let appStrat = parts.count >= 5 && !parts[4].isEmpty ? parts[4] : nil
                    commonDirSnapshots[parts[0]] = (parts[1], parts[2], appAuto, appStrat)
                }
            }
            var repoCommonDirMap: [String: (commonDir: String, identity: String?)] = [:]
            for line in (record.payload["repoCommonDirs"] ?? "").components(separatedBy: .newlines) where !line.isEmpty {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                if parts.count >= 2 {
                    let ident = parts.count >= 3 && !parts[2].isEmpty ? parts[2] : nil
                    repoCommonDirMap[parts[0]] = (parts[1], ident)
                }
            }

            guard let gitBin = RuleHelpers.resolveUsableGit(runner: runner) else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Usable git binary not found; cannot unregister git maintenance.", revertDisposition: .failed)
            }
            if dryRun {
                let schedMsg = !priorScheduleMeta.isEmpty
                    ? ", and restore prior partial git maintenance schedule."
                    : (stopSchedule ? ", and stop git maintenance schedule." : ".")
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .wouldApply,
                    detail: "Would unregister \(repos.count) repo(s), restore maintenance.auto & maintenance.strategy\(schedMsg)",
                    revertDisposition: .wouldRevert
                )
            }
            var failures: [String] = []
            var conflicts: [String] = []
            var survivingRepo: String? = nil
            var restoredCommonDirs = Set<String>()

            // R6-11: Verify live git worktree root, common-dir path, AND filesystem identity (dev:ino) when recorded;
            // failed/empty rev-parse probes never pass!
            func verifyRepoIdentity(_ repo: String) -> Bool {
                guard fs.fileExists(atPath: "\(repo)/.git") else { return false }
                guard let expected = repoCommonDirMap[repo], !expected.commonDir.isEmpty else {
                    return true
                }
                let topRes = runner.run(gitBin, ["-C", repo, "rev-parse", "--path-format=absolute", "--show-toplevel"])
                let liveTop = topRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                guard topRes.succeeded, !liveTop.isEmpty, canonicalPath(liveTop) == canonicalPath(repo) else {
                    return false
                }

                let cdRes = runner.run(gitBin, ["-C", repo, "rev-parse", "--path-format=absolute", "--git-common-dir"])
                let liveCommon = cdRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                guard cdRes.succeeded, !liveCommon.isEmpty, canonicalPath(liveCommon) == canonicalPath(expected.commonDir) else {
                    return false
                }
                if let expectedIdent = expected.identity, !expectedIdent.isEmpty,
                   let liveIdent = fs.fileIdentity(atPath: liveCommon),
                   liveIdent != expectedIdent {
                    return false
                }
                return true
            }

            // R6-12: Restore a single repo-local maintenance key only if unchanged since apply (or already at prior value).
            func restoreLocalKey(_ key: String, prior: String, applied: String?, in repo: String) {
                if let applied {
                    let curRes = runner.run(gitBin, ["-C", repo, "config", "--local", "--get", key])
                    let liveRaw = curRes.succeeded ? curRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    let live = liveRaw.isEmpty ? "__ABSENT__" : liveRaw
                    let normalizedPrior = prior.isEmpty ? "__ABSENT__" : prior
                    if live == normalizedPrior { return }
                    if live != applied {
                        conflicts.append("\(repo): local \(key) was modified after apply (found '\(live)', expected '\(applied)'); preserved your change")
                        return
                    }
                }
                if prior == "__ABSENT__" || prior.isEmpty {
                    let unset = runner.run(gitBin, ["-C", repo, "config", "--local", "--unset", key])
                    if !unset.succeeded && unset.exitCode != 5 { failures.append("unset \(key) in \(repo)") }
                } else {
                    let restore = runner.run(gitBin, ["-C", repo, "config", "--local", key, prior])
                    if !restore.succeeded { failures.append("restore \(key) in \(repo)") }
                }
            }

            if let sr = scheduleRepo, fs.isDirectory(atPath: sr), verifyRepoIdentity(sr) {
                survivingRepo = sr
            }

            for idx in repos.indices.reversed() {
                let repo = repos[idx]
                if !fs.isDirectory(atPath: repo) {
                    let unsetGlobal = runner.run(gitBin, ["config", "--global", "--fixed-value", "--unset-all", "maintenance.repo", repo])
                    if !unsetGlobal.succeeded && unsetGlobal.exitCode != 5 {
                        failures.append("unset global maintenance.repo for deleted repo \(repo): \(unsetGlobal.stderr)")
                    }
                    continue
                }
                guard verifyRepoIdentity(repo) else {
                    conflicts.append("\(repo) no longer matches its recorded git worktree / common-dir identity; skipped local config restoration to protect replacement repository")
                    continue
                }
                if survivingRepo == nil { survivingRepo = repo }

                let unreg = runner.run(gitBin, ["-C", repo, "maintenance", "unregister", "--force"])
                if !unreg.succeeded {
                    failures.append("unregister \(repo): \(unreg.stderr)")
                }

                if let entry = repoCommonDirMap[repo], let snap = commonDirSnapshots[entry.commonDir] {
                    if restoredCommonDirs.insert(entry.commonDir).inserted {
                        restoreLocalKey("maintenance.auto", prior: snap.priorAuto, applied: snap.appliedAuto, in: repo)
                        restoreLocalKey("maintenance.strategy", prior: snap.priorStrat, applied: snap.appliedStrat, in: repo)
                    }
                } else {
                    let priorAuto = idx < priorAutos.count ? priorAutos[idx] : "__ABSENT__"
                    if priorAuto != "__SKIP__" {
                        restoreLocalKey("maintenance.auto", prior: priorAuto, applied: nil, in: repo)
                    }
                    let priorStrat = idx < priorStrategies.count ? priorStrategies[idx] : "__ABSENT__"
                    if priorStrat != "__SKIP__" {
                        restoreLocalKey("maintenance.strategy", prior: priorStrat, applied: nil, in: repo)
                    }
                }
            }

            // Also restore local config if a schedule-only repair modified `scheduleRepo` without adding to `repos`!
            if repos.isEmpty, let sr = scheduleRepo, fs.isDirectory(atPath: sr) {
                if let verifiedSR = survivingRepo, verifiedSR == sr {
                    if let entry = repoCommonDirMap[sr], let snap = commonDirSnapshots[entry.commonDir],
                       restoredCommonDirs.insert(entry.commonDir).inserted {
                        restoreLocalKey("maintenance.auto", prior: snap.priorAuto, applied: snap.appliedAuto, in: sr)
                        restoreLocalKey("maintenance.strategy", prior: snap.priorStrat, applied: snap.appliedStrat, in: sr)
                    }
                } else if repoCommonDirMap[sr] != nil {
                    conflicts.append("\(sr) no longer matches its recorded git worktree / common-dir identity; skipped schedule-repo local config restoration")
                }
            }

            // R6-10 + Opus P1-1 + R7-03 + Opus P2-1: Restore prior partial schedule with full backup & SHA verification
            // OR stop newly installed schedule (even when preexisting user repos remain registered!).
            let agentDir = fs.expandTilde("~/Library/LaunchAgents")
            let uid = getuid()
            if !priorScheduleMeta.isEmpty {
                for created in createdSchedulePlists {
                    let full = "\(agentDir)/\(created.file)"
                    let label = String(created.file.dropLast(".plist".count))
                    if fs.fileExists(atPath: full), let expectedPost = created.postSHA,
                       let liveData = try? fs.readData(atPath: full),
                       RuleHelpers.sha256Hex(of: liveData) != expectedPost {
                        conflicts.append("schedule plist \(full) was modified after apply; preserved your change")
                        continue
                    }
                    if let err = verifiedBootout(target: "gui/\(uid)/\(label)", useSudo: false, runner: runner) {
                        failures.append(err)
                    } else if fs.fileExists(atPath: full) {
                        do { try fs.removeRegularFile(atPath: full) }
                        catch { failures.append("remove \(full): \(error.localizedDescription)") }
                    }
                }
                for priorItem in priorScheduleMeta {
                    let full = "\(agentDir)/\(priorItem.file)"
                    let label = String(priorItem.file.dropLast(".plist".count))
                    let verifiedBackup: Data
                    switch loadVerifiedBackup(
                        backupPath: priorItem.backupPath.isEmpty ? nil : priorItem.backupPath,
                        expectedBackupSHA256: priorItem.backupSHA,
                        targetPath: full,
                        fs: fs
                    ) {
                    case .failed(let err):
                        failures.append(err)
                        continue
                    case .verified(let data):
                        verifiedBackup = data
                    }
                    let backupSHA = priorItem.backupSHA ?? RuleHelpers.sha256Hex(of: verifiedBackup)
                    var alreadyMatchesBackup = false
                    if fs.fileExists(atPath: full), let liveData = try? fs.readData(atPath: full) {
                        let liveSHA = RuleHelpers.sha256Hex(of: liveData)
                        if liveSHA == backupSHA {
                            alreadyMatchesBackup = true
                        } else if let expectedPost = priorItem.postSHA, liveSHA != expectedPost {
                            conflicts.append("schedule plist \(full) was modified after apply; preserved your change")
                            continue
                        }
                    }
                    if !alreadyMatchesBackup {
                        if let err = verifiedBootout(target: "gui/\(uid)/\(label)", useSudo: false, runner: runner) {
                            failures.append(err)
                            continue
                        }
                        do {
                            try fs.writeData(verifiedBackup, toPath: full)
                        } catch {
                            failures.append("restore \(full): \(error.localizedDescription)")
                            continue
                        }
                    }
                    if priorItem.loaded {
                        let isLoaded = runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]).succeeded
                        if !isLoaded {
                            let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", full])
                            if !boot.succeeded { failures.append("re-bootstrap \(full): \(boot.stderr)") }
                        }
                    }
                }
            } else if stopSchedule {
                let remRes = runner.run(gitBin, ["config", "--global", "--get-all", "maintenance.repo"])
                let remaining = remRes.succeeded
                    ? remRes.stdout.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.map { canonicalPath($0) }
                    : []
                let canStop = remaining.isEmpty || (hasPriorRegisteredKey && Set(remaining).isSubset(of: priorRegisteredSet))
                if canStop {
                    if let repoForStop = survivingRepo {
                        let stopRes = runner.run(gitBin, ["-C", repoForStop, "maintenance", "stop"])
                        if !stopRes.succeeded {
                            failures.append("git -C \(repoForStop) maintenance stop: \(stopRes.stderr)")
                        }
                    } else {
                        for file in fs.listDirectory(atPath: agentDir) where file.hasPrefix("org.git-scm.git.") && file.hasSuffix(".plist") {
                            let label = String(file.dropLast(".plist".count))
                            if let err = verifiedBootout(target: "gui/\(uid)/\(label)", useSudo: false, runner: runner) {
                                failures.append(err)
                            } else {
                                do {
                                    try fs.removeRegularFile(atPath: "\(agentDir)/\(file)")
                                } catch {
                                    failures.append("remove \(agentDir)/\(file): \(error.localizedDescription)")
                                }
                            }
                        }
                    }
                }
            }
            if !failures.isEmpty {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .failed,
                    detail: "Git maintenance revert issues: \((failures + conflicts).joined(separator: "; "))",
                    revertDisposition: .failed
                )
            }
            if !conflicts.isEmpty {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Git maintenance revert conflicts: \(conflicts.joined(separator: "; "))",
                    revertDisposition: .conflict
                )
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: .reverted,
                detail: "Unregistered \(repos.count) repo(s) and restored maintenance.auto & maintenance.strategy.",
                revertDisposition: .reverted
            )

        case .goEnvRestore:
            guard let key = record.payload["key"], let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete go env revert payload.", revertDisposition: .failed)
            }
            let goEnvPath = record.payload["goEnvPath"]
            guard let goBin = runner.which("go") else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "go binary not found on PATH; cannot restore persisted go env \(key).", revertDisposition: .failed)
            }
            let goTargetKey = goEnvPath.map { "go:\(canonicalPath($0))::\(key)" } ?? "go:*::\(key)"
            if dryRun && (stackedPriorTargets.contains(goTargetKey) || stackedPriorTargets.contains("go:*::\(key)")) {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Depends on newer receipt's rollback of go env \(key).", revertDisposition: .wouldRevert)
            }
            // R5-16: Verify current persisted go env against prior & appliedValue so post-apply user edits are preserved!
            let goInspect: PersistedGoEnvMapResult
            if let overridePath = goEnvPath, !overridePath.isEmpty {
                goInspect = RuleHelpers.readGoEnvFile(atPath: overridePath, fs: fs)
            } else {
                goInspect = RuleHelpers.inspectPersistedGoEnv(goBin: goBin, runner: runner, fs: fs)
            }
            switch goInspect {
            case .disabled:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: GOENV=off prevents verifying persisted go env \(key).", revertDisposition: .conflict)
            case .unreadable(let err):
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: could not read persisted go env \(key) (\(err)); refusing to overwrite.", revertDisposition: .conflict)
            case .values(_, let map):
                let liveVal = map[key]
                if let live = liveVal, !live.isEmpty {
                    if prior != "__ABSENT__" && live == prior {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "go env \(key) already matches pre-apply value (\(prior)).", revertDisposition: .alreadyClean)
                    }
                    if let expectedApplied = record.payload["appliedValue"] {
                        if live != expectedApplied {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: go env \(key) was modified after apply (found '\(live)', expected '\(expectedApplied)'); preserved your change.", revertDisposition: .conflict)
                        }
                    } else {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: legacy receipt lacks appliedValue for go env \(key) (live value '\(live)'); refusing to overwrite.", revertDisposition: .conflict)
                    }
                } else {
                    if prior == "__ABSENT__" {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "go env \(key) is already unset.", revertDisposition: .alreadyClean)
                    }
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: go env \(key) was unset after apply; refusing to overwrite your change.", revertDisposition: .conflict)
                }
            }
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "go env -u \(key)" : "go env -w \(key)=\(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd], revertDisposition: .wouldRevert)
            }
            let envOverride = RuleHelpers.goCommandEnvironment(goEnvOverride: goEnvPath)
            let args = prior == "__ABSENT__" ? ["env", "-u", key] : ["env", "-w", "\(key)=\(prior)"]
            let res = runner.run(goBin, arguments: args, environment: envOverride, timeoutSeconds: 15)
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored go env \(key)." : (res.stderr.isEmpty ? res.stdout : res.stderr),
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .mdutilRestore:
            guard let volume = record.payload["volume"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing volume.", revertDisposition: .failed)
            }
            if volume.hasPrefix("/Volumes/"), !fs.isDirectory(atPath: volume) {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "External volume \(volume) is unmounted; deferred Spotlight restoration until reconnected.", revertDisposition: .deferredUnmountedVolume)
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty {
                guard let liveInfo = VolumeInspector.inspectVolume(atPath: volume, runner: runner, fs: fs),
                      let liveUUID = liveInfo.volumeUUID else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Could not verify volume UUID at \(volume) (expected \(expectedUUID)); refusing to run mdutil on unverified disk.", revertDisposition: .failed)
                }
                if liveUUID != expectedUUID {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Volume UUID mismatch at \(volume) (expected \(expectedUUID), found \(liveUUID)); refusing to modify wrong disk.", revertDisposition: .failed)
                }
            }
            let state = record.payload["priorState"] ?? "on"
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo mdutil -i \(state) \(volume)`.", commands: ["sudo mdutil -i \(state) \"\(volume)\""], revertDisposition: .wouldRevert)
            }
            let res = runner.runSudo("/usr/bin/mdutil", ["-i", state, volume])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Set Spotlight indexing to '\(state)' on \(volume)." : res.stderr,
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .tmutilRemoveExclusions:
            let paths = (record.payload["paths"] ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would remove Time Machine exclusions from \(paths.count) path(s).", revertDisposition: .wouldRevert)
            }
            var failed = 0
            for path in paths {
                guard fs.fileExists(atPath: path) else { continue }
                let res = runner.run("/usr/bin/tmutil", ["removeexclusion", path])
                if !res.succeeded { failed += 1 }
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: failed == 0 ? .reverted : .failed,
                detail: failed == 0 ? "Removed Time Machine exclusions from \(paths.count) path(s)." : "Failed on \(failed) of \(paths.count) paths.",
                revertDisposition: failed == 0 ? .reverted : .failed
            )

        case .tmutilRemoveVolumeExclusion:
            guard let volume = record.payload["volume"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing volume.", revertDisposition: .failed)
            }
            if volume.hasPrefix("/Volumes/"), !fs.isDirectory(atPath: volume) {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "External volume \(volume) is unmounted; deferred Time Machine volume exclusion removal until reconnected.", revertDisposition: .deferredUnmountedVolume)
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty {
                guard let liveInfo = VolumeInspector.inspectVolume(atPath: volume, runner: runner, fs: fs),
                      let liveUUID = liveInfo.volumeUUID else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Could not verify volume UUID at \(volume) (expected \(expectedUUID)); refusing to modify Time Machine exclusion on unverified disk.", revertDisposition: .failed)
                }
                if liveUUID != expectedUUID {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Volume UUID mismatch at \(volume) (expected \(expectedUUID), found \(liveUUID)); refusing to modify wrong disk.", revertDisposition: .failed)
                }
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo tmutil removeexclusion -v \(volume)`.", revertDisposition: .wouldRevert)
            }
            let res = runner.runSudo("/usr/bin/tmutil", ["removeexclusion", "-v", volume])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Removed Time Machine volume exclusion on \(volume)." : res.stderr,
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .devToolsSecurityRestore:
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            let prior = record.payload["priorEnabled"] == "true"
            let flag = prior ? "-enable" : "-disable"
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo DevToolsSecurity \(flag)`.", revertDisposition: .wouldRevert)
            }
            let res = runner.runSudo("/usr/sbin/DevToolsSecurity", [flag])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored DevToolsSecurity (\(flag))." : res.stderr,
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .groupMembershipRestore:
            guard let user = record.payload["user"], let group = record.payload["group"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete group membership revert payload.", revertDisposition: .failed)
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would remove \(user) from \(group) group.", revertDisposition: .wouldRevert)
            }
            let res = runner.runSudo("/usr/sbin/dseditgroup", ["-o", "edit", "-d", user, "-t", "user", group])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Removed \(user) from \(group) group." : res.stderr,
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .sudoLocalRestore, .sudoFileRestore:
            let targetPath: String
            let mode: String
            if record.kind == .sudoLocalRestore {
                targetPath = TouchIDSudoRule.sudoLocalPath
                mode = "0444"
            } else {
                guard let p = record.payload["path"] else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing target path.", revertDisposition: .failed)
                }
                targetPath = p
                mode = record.payload["mode"] ?? "0644"
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            let existed = record.payload["existed"] == "true"
            let backupPath = record.payload["backupPath"]
            let expectedBackupSHA = record.payload["backupSHA256"]

            // R7-08: Honor stacked dry-run target keys for privileged files while still verifying independent backups!
            if dryRun && stackedPriorTargets.contains("file:\(targetPath)") {
                if existed {
                    if case .failed(let err) = loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: targetPath, fs: fs) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                    }
                }
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .wouldApply,
                    detail: "Depends on newer receipt's rollback of \(targetPath); would validate against restored state during ordered live revert.",
                    revertDisposition: .wouldRevert
                )
            }

            let fp = inspectTargetFingerprint(
                path: targetPath,
                expectedPostSHA: record.payload["postApplySHA256"],
                expectedBackupSHA: expectedBackupSHA,
                backupPath: backupPath,
                existed: existed,
                fs: fs
            )
            switch fp {
            case .targetIsDirectory:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: \(targetPath) is now a directory; refusing to overwrite/delete.", revertDisposition: .conflict)
            case .danglingSymlink:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: \(targetPath) is now a dangling symlink; refusing to overwrite/delete.", revertDisposition: .conflict)
            case .unreadable(let msg), .missingExpectedFingerprint(let msg):
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: msg, revertDisposition: .conflict)
            case .modifiedAfterApply:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: \(targetPath) was modified after apply — preserved your changes instead of overwriting/deleting (inspect backup at \(backupPath ?? "none")).", commands: conflictDiffCommands(backupPath: backupPath, targetPath: targetPath, fs: fs), revertDisposition: .conflict)
            case .matchesBackupAlready:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(targetPath) already matches pre-apply backup.", revertDisposition: .alreadyClean)
            case .targetAbsent where !existed:
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(targetPath) is already absent.", revertDisposition: .alreadyClean)
            case .matchesPostApply, .targetAbsent:
                break
            }

            if existed {
                switch loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: targetPath, fs: fs) {
                case .failed(let err):
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                case .verified(let data):
                    // Opus P1-1: Never re-introduce an unsafe or missing PAM module path into /etc/pam.d/sudo_local
                    // (e.g., reverting a v0.6.0 remediation receipt that stripped user-writable Homebrew pam_reattach.so).
                    if record.kind == .sudoLocalRestore,
                       let backupText = String(data: data, encoding: .utf8) {
                        let backupHazards = TouchIDSudoRule.scanAbsolutePAMHazards(in: backupText, fs: fs)
                        if !backupHazards.isEmpty {
                            return ActionOutcome(
                                ruleID: record.ruleID,
                                title: record.summary,
                                status: .warning,
                                detail: "Conflict: refusing to restore \(targetPath) from backup because the backup references unsafe or missing PAM module(s) (\(backupHazards.map(\.modulePath).joined(separator: ", "))) — leaving the safer current file intact.",
                                suggestedItems: backupHazards.map(\.detail),
                                revertDisposition: .conflict
                            )
                        }
                    }
                    if dryRun {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would restore prior \(targetPath).", revertDisposition: .wouldRevert)
                    }
                    if let err = sudoInstallData(data, targetPath: targetPath, mode: mode, fs: fs, runner: runner) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                    }
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored \(targetPath) from backup via private staging.", revertDisposition: .reverted)
                }
            } else {
                if dryRun {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would remove \(targetPath).", revertDisposition: .wouldRevert)
                }
                let res = runner.runSudo("/bin/rm", ["-f", targetPath])
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: res.succeeded ? .reverted : .failed,
                    detail: res.succeeded ? "Removed \(targetPath)." : res.stderr,
                    revertDisposition: res.succeeded ? .reverted : .failed
                )
            }

        case .launchDaemonRemove:
            guard let path = record.payload["path"], let label = record.payload["label"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete LaunchDaemon payload.", revertDisposition: .failed)
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            let existed = record.payload["existed"] == "true"
            let priorLoaded = record.payload["priorLoaded"] != "false"
            let fileChanged = record.payload["fileChanged"] != "false"
            let bootstrapPerformed = record.payload["bootstrapPerformed"] != "false"
            let backupPath = record.payload["backupPath"]
            let expectedBackupSHA = record.payload["backupSHA256"]

            // R7-08: Honor stacked dry-run target keys for LaunchDaemons while still verifying independent backups!
            if dryRun && stackedPriorTargets.contains("file:\(path)") {
                if fileChanged && existed {
                    if case .failed(let err) = loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: path, fs: fs) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                    }
                }
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .wouldApply,
                    detail: "Depends on newer receipt's rollback of LaunchDaemon \(path).",
                    revertDisposition: .wouldRevert
                )
            }

            var fileAlreadyRestored = !fileChanged
            var verifiedBackupData: Data? = nil

            if fileChanged {
                let fp = inspectTargetFingerprint(
                    path: path,
                    expectedPostSHA: record.payload["postApplySHA256"],
                    expectedBackupSHA: expectedBackupSHA,
                    backupPath: backupPath,
                    existed: existed,
                    fs: fs
                )
                switch fp {
                case .targetIsDirectory:
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: LaunchDaemon \(path) is now a directory; left service untouched.", revertDisposition: .conflict)
                case .danglingSymlink:
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: LaunchDaemon \(path) is now a dangling symlink; left service untouched.", revertDisposition: .conflict)
                case .unreadable(let msg), .missingExpectedFingerprint(let msg):
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: msg, revertDisposition: .conflict)
                case .modifiedAfterApply:
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: LaunchDaemon \(path) was modified after apply — preserved your changes and left launchd service untouched.", commands: conflictDiffCommands(backupPath: backupPath, targetPath: path, fs: fs), revertDisposition: .conflict)
                case .matchesBackupAlready:
                    fileAlreadyRestored = true
                case .targetAbsent where !existed:
                    fileAlreadyRestored = true
                case .matchesPostApply, .targetAbsent:
                    if existed {
                        switch loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: path, fs: fs) {
                        case .failed(let err):
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                        case .verified(let data):
                            verifiedBackupData = data
                        }
                    }
                }
            }

            if dryRun {
                let action: String
                if !fileChanged && !bootstrapPerformed {
                    action = "restore live sysctl/maxfiles limits (keeping \(label) daemon untouched)"
                } else if !fileChanged {
                    action = "restore launchd state for \(label)"
                } else if existed {
                    action = "restore prior \(path)"
                } else {
                    action = "unload and remove \(path)"
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would \(action).", revertDisposition: .wouldRevert)
            }

            var failures: [String] = []
            // Only bootout when we actually installed/bootstrapped the daemon (never bootout on live-only limit repair!).
            let shouldTouchDaemonService = fileChanged || bootstrapPerformed
            if shouldTouchDaemonService {
                // Skip bootout if file was already restored on an earlier retry and service needs re-bootstrap.
                let needsBootout = !fileAlreadyRestored || !(existed && priorLoaded)
                if needsBootout {
                    if let bootoutErr = verifiedBootout(target: "system/\(label)", useSudo: true, runner: runner) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: bootoutErr, revertDisposition: .failed)
                    }
                }

                if fileChanged && !fileAlreadyRestored {
                    if existed, let data = verifiedBackupData {
                        if let err = sudoInstallData(data, targetPath: path, mode: "0644", fs: fs, runner: runner) {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                        }
                    } else {
                        let rm = runner.runSudo("/bin/rm", ["-f", path])
                        if !rm.succeeded {
                            failures.append("rm \(path): \(rm.stderr)")
                        }
                    }
                }

                if existed && priorLoaded {
                    let isCurrentlyLoaded = runner.run("/bin/launchctl", ["print", "system/\(label)"]).succeeded
                    if !isCurrentlyLoaded {
                        let boot = runner.runSudo("/bin/launchctl", ["bootstrap", "system", path])
                        if !boot.succeeded {
                            failures.append("bootstrap restored daemon: \(boot.stderr)")
                        }
                    }
                }
            }

            var liveConflicts: [String] = []
            if let restoreSysctl = record.payload["restoreSysctl"], !restoreSysctl.isEmpty {
                var appliedMap: [String: String] = [:]
                if let appliedSysctl = record.payload["appliedSysctl"] {
                    for line in appliedSysctl.components(separatedBy: .newlines) where !line.isEmpty {
                        if let eq = line.firstIndex(of: "=") {
                            appliedMap[String(line[..<eq])] = String(line[line.index(after: eq)...])
                        }
                    }
                }
                for line in restoreSysctl.components(separatedBy: .newlines) where !line.isEmpty {
                    if let eq = line.firstIndex(of: "=") {
                        let k = String(line[..<eq])
                        let priorVal = String(line[line.index(after: eq)...])
                        if let appliedVal = appliedMap[k],
                           let liveVal = RuleHelpers.readSysctl(k, runner: runner) {
                            if liveVal == priorVal { continue }
                            if liveVal != appliedVal {
                                liveConflicts.append("sysctl \(k) was modified after apply (live=\(liveVal), expected=\(appliedVal)); preserved")
                                continue
                            }
                        }
                    }
                    let s = runner.runSudo("/usr/sbin/sysctl", ["-w", line])
                    if !s.succeeded {
                        failures.append("sysctl -w \(line): \(s.stderr)")
                    }
                }
            }
            if let restoreMaxfiles = record.payload["restoreMaxfiles"], !restoreMaxfiles.isEmpty {
                let parts = restoreMaxfiles.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if parts.count == 2 {
                    var shouldRestoreLimits = true
                    if let appliedMax = record.payload["appliedMaxfiles"] {
                        let appParts = appliedMax.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                        if appParts.count == 2, let liveLim = MaxFilesLimitRule.currentLimits(runner: runner) {
                            if liveLim.soft == parts[0] && liveLim.hard == parts[1] {
                                shouldRestoreLimits = false
                            } else if liveLim.soft != appParts[0] || liveLim.hard != appParts[1] {
                                liveConflicts.append("launchctl maxfiles was modified after apply (live=\(liveLim.soft)/\(liveLim.hard), expected=\(appParts[0])/\(appParts[1])); preserved")
                                shouldRestoreLimits = false
                            }
                        }
                    }
                    if shouldRestoreLimits {
                        let lim = runner.runSudo("/bin/launchctl", ["limit", "maxfiles", parts[0], parts[1]])
                        if !lim.succeeded {
                            failures.append("launchctl limit maxfiles \(parts[0]) \(parts[1]): \(lim.stderr)")
                        }
                    }
                }
            }
            if !failures.isEmpty {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .failed,
                    detail: "LaunchDaemon revert issues: \(failures.joined(separator: "; "))",
                    revertDisposition: .failed
                )
            }
            if !liveConflicts.isEmpty {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: \(liveConflicts.joined(separator: "; ")).",
                    revertDisposition: .conflict
                )
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: .reverted,
                detail: !shouldTouchDaemonService ? "Restored live limits (left loaded daemon \(label) untouched)." : (existed ? "Restored prior LaunchDaemon \(path)." : "Unloaded and removed \(path)."),
                revertDisposition: .reverted
            )

        case .launchAgentRemove:
            guard let path = record.payload["path"], let label = record.payload["label"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete LaunchAgent payload.", revertDisposition: .failed)
            }
            let pairedRestore = allRecords.first { $0.kind == .restoreFile && $0.payload["path"] == path }
            let expectedSHA = record.payload["postApplySHA256"] ?? pairedRestore?.payload["postApplySHA256"]
            let fileChanged = record.payload["fileChanged"] != "false"
            let bootstrapPerformed = record.payload["bootstrapPerformed"] != "false"
            let manageFile = record.payload["manageFile"] != "false" && pairedRestore == nil
            let existed = record.payload["existed"] == "true" || pairedRestore?.payload["existed"] == "true"
            let wasDanglingSymlink = record.payload["wasDanglingSymlink"] == "true"
            let effectivePlistPath = (wasDanglingSymlink && !existed)
                ? (record.payload["resolvedTargetPath"] ?? path)
                : path
            let restoreMode = parseOctalMode(record.payload["posixPermissions"])
            let priorLoaded = record.payload["priorLoaded"] == "true"
            let backupPath = record.payload["backupPath"] ?? pairedRestore?.payload["backupPath"]
            let expectedBackupSHA = record.payload["backupSHA256"] ?? pairedRestore?.payload["backupSHA256"]

            if dryRun && (stackedPriorTargets.contains("file:\(path)") || stackedPriorTargets.contains("file:\(effectivePlistPath)")) {
                if fileChanged && manageFile && existed {
                    if case .failed(let err) = loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: effectivePlistPath, fs: fs) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                    }
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Depends on newer receipt's rollback of LaunchAgent \(effectivePlistPath).", revertDisposition: .wouldRevert)
            }

            var fileAlreadyRestored = !fileChanged
            var verifiedBackupData: Data? = nil

            if fileChanged {
                let fp = inspectTargetFingerprint(
                    path: effectivePlistPath,
                    expectedPostSHA: expectedSHA,
                    expectedBackupSHA: expectedBackupSHA,
                    backupPath: backupPath,
                    existed: existed,
                    fs: fs
                )
                switch fp {
                case .targetIsDirectory:
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: LaunchAgent plist \(effectivePlistPath) is now a directory; left service untouched.", revertDisposition: .conflict)
                case .danglingSymlink:
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: LaunchAgent plist \(effectivePlistPath) is now a dangling symlink; left service untouched.", revertDisposition: .conflict)
                case .unreadable(let msg), .missingExpectedFingerprint(let msg):
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: msg, revertDisposition: .conflict)
                case .modifiedAfterApply:
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: LaunchAgent plist \(effectivePlistPath) was modified after apply — preserved your changes and left launchd service untouched.", commands: conflictDiffCommands(backupPath: backupPath, targetPath: effectivePlistPath, fs: fs), revertDisposition: .conflict)
                case .matchesBackupAlready:
                    fileAlreadyRestored = true
                case .targetAbsent where !existed:
                    fileAlreadyRestored = true
                case .matchesPostApply, .targetAbsent:
                    if manageFile && existed {
                        switch loadVerifiedBackup(backupPath: backupPath, expectedBackupSHA256: expectedBackupSHA, targetPath: effectivePlistPath, fs: fs) {
                        case .failed(let err):
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err, revertDisposition: .failed)
                        case .verified(let data):
                            verifiedBackupData = data
                        }
                    }
                }
            }

            if dryRun {
                let removeDesc = wasDanglingSymlink ? "unload and remove created target \(effectivePlistPath) (preserving symlink \(path))" : "unload and remove \(effectivePlistPath)"
                let action = !manageFile
                    ? "unload \(label) (plist handled by paired file restore)"
                    : (!fileChanged ? "unload \(label) (keeping pre-existing plist)" : (existed ? "restore prior \(path)" : removeDesc))
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would \(action).", revertDisposition: .wouldRevert)
            }

            let uid = getuid()
            let target = "gui/\(uid)/\(label)"
            if fileChanged || bootstrapPerformed {
                let needsBootout = !fileAlreadyRestored || !(existed && priorLoaded)
                if needsBootout {
                    if let bootoutErr = verifiedBootout(target: target, useSudo: false, runner: runner) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: bootoutErr, revertDisposition: .failed)
                    }
                }
            }

            if !manageFile || !fileChanged {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Unloaded LaunchAgent \(label).", revertDisposition: .reverted)
            }

            do {
                if !fileAlreadyRestored {
                    if existed, let data = verifiedBackupData {
                        try fs.writeData(data, toPath: path, posixPermissions: restoreMode)
                    } else {
                        // R5-17: For dangling LaunchAgent symlinks, unlink only the newly created target so user's symlink survives!
                        try fs.removeRegularFile(atPath: effectivePlistPath)
                    }
                }
                if existed && priorLoaded {
                    let isCurrentlyLoaded = runner.run("/bin/launchctl", ["print", target]).succeeded
                    if !isCurrentlyLoaded {
                        let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", path])
                        if !boot.succeeded {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Restored \(path), but re-bootstrapping prior agent failed: \(boot.stderr)", revertDisposition: .failed)
                        }
                    }
                }
                let detail = existed
                    ? "Restored prior LaunchAgent \(path)."
                    : (wasDanglingSymlink ? "Unloaded and removed created target \(effectivePlistPath) (preserved original symlink \(path))." : "Unloaded and removed \(effectivePlistPath).")
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .reverted,
                    detail: detail,
                    revertDisposition: .reverted
                )
            } catch {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription, revertDisposition: .failed)
            }

        case .pmsetACRestore:
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            let sleepVal = record.payload["sleep"] ?? "1"
            let displayVal = record.payload["displaysleep"] ?? "10"
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo pmset -c sleep \(sleepVal) displaysleep \(displayVal)`.", revertDisposition: .wouldRevert)
            }
            let res = runner.runSudo("/usr/bin/pmset", ["-c", "sleep", sleepVal, "displaysleep", displayVal])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored AC power pmset settings." : res.stderr,
                revertDisposition: res.succeeded ? .reverted : .failed
            )

        case .pmsetRestore:
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).", revertDisposition: .deferredSudo)
            }
            let scope = record.payload["scope"] ?? "-c"
            let pairs = record.payload
                .filter { $0.key != "scope" && !$0.key.hasPrefix("applied_") }
                .sorted { $0.key < $1.key }
            guard !pairs.isEmpty else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "No pmset key/value pairs recorded.", revertDisposition: .alreadyClean)
            }
            var appliedMap: [String: String] = [:]
            for (k, v) in record.payload where k.hasPrefix("applied_") {
                appliedMap[String(k.dropFirst("applied_".count))] = v
            }
            let liveAC: [String: String]? = (scope == "-c" && !appliedMap.isEmpty) ? PMSetParser.parseCustomAC(runner: runner) : nil
            var pairsToRestore: [(key: String, value: String)] = []
            var conflicts: [String] = []
            for (k, priorVal) in pairs {
                if let live = liveAC, let liveVal = live[k] {
                    if liveVal == priorVal {
                        continue
                    }
                    if let appliedVal = appliedMap[k], liveVal != appliedVal {
                        conflicts.append("\(k) (live=\(liveVal), expected=\(appliedVal))")
                        continue
                    }
                }
                pairsToRestore.append((k, priorVal))
            }
            if pairsToRestore.isEmpty {
                if !conflicts.isEmpty {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .warning,
                        detail: "Conflict: pmset \(scope) setting(s) modified after apply: \(conflicts.joined(separator: ", ")); preserved your changes.",
                        revertDisposition: .conflict
                    )
                }
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .alreadyConfigured,
                    detail: "pmset \(scope) settings already match pre-apply values.",
                    revertDisposition: .alreadyClean
                )
            }
            var args = [scope]
            for (k, v) in pairsToRestore {
                args.append(k)
                args.append(v)
            }
            let cmd = "sudo pmset " + args.joined(separator: " ")
            if dryRun {
                if !conflicts.isEmpty {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .warning,
                        detail: "Conflict: pmset \(scope) setting(s) modified after apply (\(conflicts.joined(separator: ", "))); would only restore unchanged keys via `\(cmd)`.",
                        commands: [cmd],
                        revertDisposition: .conflict
                    )
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd], revertDisposition: .wouldRevert)
            }
            let res = runner.runSudo("/usr/bin/pmset", args)
            guard res.succeeded else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: res.stderr, revertDisposition: .failed)
            }
            if !conflicts.isEmpty {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Restored unchanged pmset \(scope) values, but preserved manually edited key(s): \(conflicts.joined(separator: ", ")).",
                    revertDisposition: .conflict
                )
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: .reverted,
                detail: "Restored pmset \(scope) values.",
                revertDisposition: .reverted
            )
        }
    }
}
