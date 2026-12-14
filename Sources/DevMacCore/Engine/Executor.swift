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
}

public struct RevertSummary: Codable, Sendable {
    public let dryRun: Bool
    public let receiptID: String
    public let outcomes: [ActionOutcome]

    public var failedCount: Int {
        outcomes.filter { $0.status == .failed }.count
    }

    public var conflictCount: Int {
        outcomes.filter { $0.status == .warning }.count
    }

    public var deferredSudoCount: Int {
        outcomes.filter { $0.status == .skipped && $0.detail.contains("--no-sudo") }.count
    }

    public var deferredUnmountedCount: Int {
        outcomes.filter { $0.status == .skipped && $0.detail.contains("unmounted") }.count
    }

    public var preservedDirectoryCount: Int {
        outcomes.filter {
            $0.status == .skipped && ($0.detail.contains("Preserved non-empty") || $0.detail.contains("Would preserve non-empty"))
        }.count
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
}

private final class LockedReceiptPath: @unchecked Sendable {
    private let lock = NSLock()
    private var path: String? = nil

    func set(_ newPath: String) {
        lock.lock()
        path = newPath
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return path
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
        let items = rules.map { rule -> AuditReportItem in
            let item = rule.audit(context: context)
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
        let persistClosure: (@Sendable ([RevertRecord]) throws -> Void)?
        if dryRun {
            persistClosure = nil
        } else {
            let profileVal = baseContext.profile
            let roleVal = baseContext.role
            let modulesVal = baseContext.enabledModules.sorted()
            let macOSVer = baseContext.hardware.macOSVersion
            persistClosure = { currentRecords in
                guard !currentRecords.isEmpty else { return }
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
                let saved = try store.save(receipt)
                receiptPathBox.set(saved)
            }
        }

        let context = SettingContext(
            fs: baseContext.fs,
            runner: baseContext.runner,
            hardware: baseContext.hardware,
            profile: baseContext.profile,
            role: baseContext.role,
            preset: baseContext.preset,
            externalVolumePath: baseContext.externalVolumePath,
            gpuWiredLimitGiB: baseContext.gpuWiredLimitGiB,
            rustOptions: baseContext.rustOptions,
            openGuidedPanes: baseContext.openGuidedPanes,
            allowSudo: baseContext.allowSudo,
            noShellRC: baseContext.noShellRC,
            enabledModules: baseContext.enabledModules,
            backupDirectory: backupDir,
            checkpointRecords: persistClosure
        )

        let rules = RuleRegistry.selectRules(
            profile: context.profile,
            enabledModules: context.enabledModules,
            onlyIDs: onlyIDs,
            skipIDs: skipIDs
        )

        var externalVolumeRejection: String? = nil
        if let ext = context.externalVolumePath,
           rules.contains(where: { Self.externalVolumeDependentRuleIDs.contains($0.metadata.id) }) {
            if case .rejected(let reason, _) = VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
                externalVolumeRejection = reason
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
            if let rejection = externalVolumeRejection,
               Self.externalVolumeDependentRuleIDs.contains(rule.metadata.id) {
                outcomes.append(ActionOutcome(
                    ruleID: rule.metadata.id,
                    title: rule.metadata.title,
                    status: .failed,
                    detail: "Blocked by external APFS volume validation: \(rejection)"
                ))
                continue
            }
            let prevRecords = records
            let outcome = rule.apply(context: context, dryRun: dryRun, records: &records)
            outcomes.append(outcome)

            // Incrementally persist the receipt after every mutating rule (and mid-rule via `context.persistRecords`).
            if !dryRun && records != prevRecords {
                try context.persistRecords(records)
            }
        }
        let receiptPath = receiptPathBox.get()

        var manifestPath: String? = nil
        let anyFailed = outcomes.contains(where: { $0.status == .failed })
        if !dryRun && saveManifest && onlyIDs.isEmpty && !anyFailed {
            let extUUID: String? = context.externalVolumePath.flatMap {
                VolumeInspector.inspectVolume(atPath: $0, runner: context.runner, fs: context.fs)?.volumeUUID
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

        return ApplySummary(
            dryRun: dryRun,
            profile: context.profile,
            role: context.role,
            preset: context.preset,
            enabledModules: context.enabledModules.sorted(),
            externalVolumePath: context.externalVolumePath,
            receiptPath: receiptPath,
            manifestPath: manifestPath,
            outcomes: outcomes
        )
    }

    public static func revert(
        receipt originalReceipt: StateReceipt,
        receiptPath: String? = nil,
        fs: FileSystemProviding,
        runner: CommandRunner,
        allowSudo: Bool,
        dryRun: Bool
    ) -> RevertSummary {
        var receipt = originalReceipt
        var completed = Set(receipt.completedRecordIndices)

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
                            detail: "Interactive sudo authentication failed or was cancelled. Re-run with `--no-sudo` to revert user-level items only."
                        ),
                    ]
                )
            }
        }

        let store = ReceiptStore(fs: fs)
        var outcomes: [ActionOutcome] = []

        // Revert in reverse order, skipping indices already checkpointed in a prior partial revert.
        for idx in receipt.records.indices.reversed() {
            if completed.contains(idx) {
                continue
            }
            let record = receipt.records[idx]
            let outcome = revertSingle(
                record: record,
                allRecords: receipt.records,
                fs: fs,
                runner: runner,
                allowSudo: allowSudo,
                dryRun: dryRun
            )
            outcomes.append(outcome)

            let isPreservedNonEmptyDir = outcome.status == .skipped && outcome.detail.contains("Preserved non-empty")
            if !dryRun && (outcome.status == .reverted || outcome.status == .alreadyConfigured || isPreservedNonEmptyDir) {
                completed.insert(idx)
                receipt.completedRecordIndices = completed.sorted()
                if let path = receiptPath {
                    do {
                        try store.saveCheckpoint(receipt, toPath: path)
                    } catch {
                        outcomes.append(ActionOutcome(
                            ruleID: "receipt.checkpoint",
                            title: "Persist revert checkpoint (\(receipt.id))",
                            status: .failed,
                            detail: "Stopped rollback because saving checkpoint to \(path) failed: \(error.localizedDescription)"
                        ))
                        break
                    }
                }
            }
        }

        let interimSummary = RevertSummary(dryRun: dryRun, receiptID: receipt.id, outcomes: outcomes)
        if !dryRun && interimSummary.isComplete, let path = receiptPath {
            do {
                try store.markReverted(receiptPath: path, completedIndices: completed.sorted())
            } catch {
                outcomes.append(ActionOutcome(
                    ruleID: "receipt.mark-reverted",
                    title: "Update receipt state (\(receipt.id))",
                    status: .failed,
                    detail: "All records reverted, but failed to update receipt file \(path): \(error.localizedDescription)"
                ))
            }
        }

        return RevertSummary(dryRun: dryRun, receiptID: receipt.id, outcomes: outcomes)
    }

    private static func sudoInstallFromBackup(
        backupPath: String,
        expectedBackupSHA256: String? = nil,
        targetPath: String,
        mode: String,
        fs: FileSystemProviding,
        runner: CommandRunner
    ) -> String? {
        guard fs.fileExists(atPath: backupPath) else {
            return "Backup file missing at \(backupPath); refusing to modify or delete existing \(targetPath)."
        }
        do {
            let data = try fs.readData(atPath: backupPath)
            if let expected = expectedBackupSHA256, !expected.isEmpty {
                let actual = RuleHelpers.sha256Hex(of: data)
                guard actual == expected else {
                    return "Backup integrity mismatch at \(backupPath) (expected SHA-256 \(expected.prefix(12))..., got \(actual.prefix(12))...); refusing privileged install to \(targetPath)."
                }
            }
            let staged = try RuleHelpers.writePrivateTempData(prefix: "revert", data: data, fs: fs)
            defer { try? fs.removeRegularFile(atPath: staged) }
            let res = runner.runSudo("/usr/bin/install", ["-m", mode, "-o", "root", "-g", "wheel", staged, targetPath])
            if res.succeeded {
                return nil
            }
            return res.stderr.isEmpty ? res.stdout : res.stderr
        } catch {
            return error.localizedDescription
        }
    }

    /// Checks whether a file was modified after apply compared to its recorded `postApplySHA256`.
    private static func isTargetModifiedAfterApply(path: String, expectedSHA: String?, fs: FileSystemProviding) -> Bool {
        guard let expectedSHA, !expectedSHA.isEmpty, fs.fileExists(atPath: path) else { return false }
        if fs.isDirectory(atPath: path) { return true }
        guard let currentData = try? fs.readData(atPath: path) else { return true }
        return RuleHelpers.sha256Hex(of: currentData) != expectedSHA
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

    private static func volumeRoot(from path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let comps = path.split(separator: "/")
        guard comps.count >= 2 else { return nil }
        return "/Volumes/\(comps[1])"
    }

    private static func revertSingle(
        record: RevertRecord,
        allRecords: [RevertRecord],
        fs: FileSystemProviding,
        runner: CommandRunner,
        allowSudo: Bool,
        dryRun: Bool
    ) -> ActionOutcome {
        switch record.kind {
        case .restoreFile:
            guard let path = record.payload["path"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing path in receipt.")
            }
            let existed = record.payload["existed"] == "true"
            let expectedSHA = record.payload["postApplySHA256"]
            let managedSection = record.payload["managedSection"]

            // Check for post-apply user edits before blindly overwriting or deleting!
            var postApplyModified = false
            if let expectedSHA, !expectedSHA.isEmpty, fs.fileExists(atPath: path) {
                if fs.isDirectory(atPath: path) {
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .warning,
                        detail: "Conflict: '\(path)' is now a directory rather than the file created/edited by devmac; refusing to delete or overwrite."
                    )
                }
                if let currentData = try? fs.readData(atPath: path) {
                    postApplyModified = (RuleHelpers.sha256Hex(of: currentData) != expectedSHA)
                } else {
                    postApplyModified = true
                }
            }

            if dryRun {
                if postApplyModified {
                    if let sec = managedSection {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "File \(path) was modified after apply; would strip only devmac:\(sec) managed block while preserving your edits.")
                    }
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .warning, detail: "Conflict: \(path) was edited after apply; would skip overwrite to preserve your changes.")
                }
                let action = existed ? "restore original bytes to \(path)" : "remove created file \(path)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would \(action).")
            }

            do {
                if postApplyModified {
                    // Use the saved pre-apply backup as a merge base for managed-block files:
                    // - If the user manually edited INSIDE a managed block or corrupted markers -> conflict warning.
                    // - If the pre-apply backup already had that section -> restore the prior section body (preserving earlier receipts!).
                    // - If the section was newly introduced -> remove only that section while preserving user edits outside it.
                    if let secList = managedSection,
                       let currentText = try? fs.readString(atPath: path) {
                        let sections = secList.split(separator: ",").map(String.init)
                        let expectedHashes = parseSectionHashes(record.payload["managedSectionHashes"])
                        let backupText: String? = existed ? record.payload["backupPath"].flatMap { try? fs.readString(atPath: $0) } : nil

                        var canMergeCleanly = true
                        var touchedSections: [String] = []
                        var conflictReason: String? = nil
                        for sec in sections {
                            do {
                                try ManagedBlock.validate(section: sec, in: currentText)
                            } catch {
                                canMergeCleanly = false
                                conflictReason = error.localizedDescription
                                break
                            }
                            if let currentBody = ManagedBlock.extract(section: sec, from: currentText) {
                                if let expectedBodyHash = expectedHashes[sec],
                                   RuleHelpers.sha256Hex(of: Data(currentBody.utf8)) != expectedBodyHash {
                                    canMergeCleanly = false
                                    conflictReason = "devmac:\(sec) block itself was manually edited after apply"
                                    break
                                }
                                touchedSections.append(sec)
                            }
                        }

                        if canMergeCleanly && !touchedSections.isEmpty {
                            var cleaned = currentText
                            var restoredPrior: [String] = []
                            var removedNew: [String] = []
                            for sec in touchedSections {
                                if let backupText, let priorBody = ManagedBlock.extract(section: sec, from: backupText) {
                                    cleaned = try ManagedBlock.safeUpsert(section: sec, body: priorBody, in: cleaned)
                                    restoredPrior.append(sec)
                                } else {
                                    cleaned = try ManagedBlock.safeRemove(section: sec, from: cleaned)
                                    removedNew.append(sec)
                                }
                            }
                            try fs.writeString(cleaned, toPath: path)
                            var parts: [String] = []
                            if !restoredPrior.isEmpty { parts.append("restored prior devmac:\(restoredPrior.joined(separator: ","))") }
                            if !removedNew.isEmpty { parts.append("removed devmac:\(removedNew.joined(separator: ","))") }
                            return ActionOutcome(
                                ruleID: record.ruleID,
                                title: record.summary,
                                status: .reverted,
                                detail: "Updated \(path) (\(parts.joined(separator: "; "))) while preserving your post-apply edits."
                            )
                        }
                        if let conflictReason {
                            return ActionOutcome(
                                ruleID: record.ruleID,
                                title: record.summary,
                                status: .warning,
                                detail: "Conflict on \(path): \(conflictReason) — preserved your changes instead of overwriting."
                            )
                        }
                    }
                    return ActionOutcome(
                        ruleID: record.ruleID,
                        title: record.summary,
                        status: .warning,
                        detail: "Conflict: \(path) was modified after apply — preserved your changes instead of overwriting/deleting (inspect backup at \(record.payload["backupPath"] ?? "none"))."
                    )
                }

                if existed {
                    guard let backupPath = record.payload["backupPath"], fs.fileExists(atPath: backupPath) else {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup file missing for \(path); refused to alter target.")
                    }
                    let data = try fs.readData(atPath: backupPath)
                    if let expectedBackupSHA = record.payload["backupSHA256"], !expectedBackupSHA.isEmpty {
                        guard RuleHelpers.sha256Hex(of: data) == expectedBackupSHA else {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup integrity mismatch at \(backupPath); refused to overwrite \(path).")
                        }
                    }
                    try fs.writeData(data, toPath: path)
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored \(path) from backup.")
                } else {
                    // Non-recursive unlink(2) refuses to delete if target became a directory!
                    try fs.removeRegularFile(atPath: path)
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Removed \(path).")
                }
            } catch {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription)
            }

        case .removeDirectoryIfEmpty:
            guard let path = record.payload["path"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing directory path.")
            }
            if let volRoot = volumeRoot(from: path), !fs.isDirectory(atPath: volRoot) {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .skipped,
                    detail: "External volume \(volRoot) is unmounted; deferred directory cleanup for \(path) until reconnected."
                )
            }
            if !fs.isDirectory(atPath: path) {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(path) already absent.")
            }
            if dryRun {
                let children = fs.listDirectory(atPath: path)
                if !children.isEmpty {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Would preserve non-empty directory \(path) (\(children.count) item(s) inside).")
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would atomically rmdir empty directory \(path).")
            }
            do {
                // Atomic rmdir(2) — returns false on ENOTEMPTY without ever deleting contents!
                let removed = try fs.removeEmptyDirectory(atPath: path)
                if removed {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Removed empty directory \(path).")
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Preserved non-empty directory \(path).")
            } catch {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription)
            }

        case .defaultsRestore:
            guard let domain = record.payload["domain"],
                  let key = record.payload["key"],
                  let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete defaults revert payload.")
            }
            let restoreType = record.payload["priorType"] ?? record.payload["type"] ?? "string"
            let useSudo = record.payload["sudo"] == "true"
            let prefix = useSudo ? "sudo " : ""
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "\(prefix)defaults delete \(domain) \(key)" : "\(prefix)defaults write \(domain) \(key) -\(restoreType) \(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd])
            }
            if useSudo && !allowSudo {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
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
                detail: res.succeeded ? "Restored \(domain) \(key)." : (res.stderr.isEmpty ? res.stdout : res.stderr)
            )

        case .gitGlobalRestore:
            guard let key = record.payload["key"], let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete git revert payload.")
            }
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "git config --global --unset \(key)" : "git config --global \(key) \(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd])
            }
            guard let gitBin = RuleHelpers.resolveUsableGit(runner: runner) else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Usable git binary not found; cannot restore \(key).")
            }
            let res: CommandResult
            if prior == "__ABSENT__" {
                res = runner.run(gitBin, ["config", "--global", "--unset", key])
            } else {
                res = runner.run(gitBin, ["config", "--global", key, prior])
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored git global \(key)." : res.stderr
            )

        case .gitMaintenanceUnregister:
            let repos = (record.payload["repos"] ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }
            let priorAutos = (record.payload["priorMaintenanceAuto"] ?? "").components(separatedBy: .newlines)
            let priorStrategies = (record.payload["priorMaintenanceStrategy"] ?? "").components(separatedBy: .newlines)
            let stopSchedule = record.payload["stopSchedule"] == "true"
            let scheduleRepo = record.payload["scheduleRepo"]
            if dryRun {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .wouldApply,
                    detail: "Would unregister \(repos.count) repo(s), restore maintenance.auto & maintenance.strategy" + (stopSchedule ? ", and stop git maintenance schedule if unused." : ".")
                )
            }
            guard let gitBin = RuleHelpers.resolveUsableGit(runner: runner) else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Usable git binary not found; cannot unregister git maintenance.")
            }
            var failures: [String] = []
            var survivingRepo: String? = scheduleRepo.flatMap { fs.isDirectory(atPath: $0) ? $0 : nil }

            // Revert in reverse order so shared worktree common-dirs restore the earliest snapshot last.
            for idx in repos.indices.reversed() {
                let repo = repos[idx]
                if !fs.isDirectory(atPath: repo) {
                    // Repo was deleted or moved since apply: remove from global maintenance.repo directly without failing forever!
                    let unsetGlobal = runner.run(gitBin, ["config", "--global", "--fixed-value", "--unset-all", "maintenance.repo", repo])
                    if !unsetGlobal.succeeded && unsetGlobal.exitCode != 5 {
                        failures.append("unset global maintenance.repo for deleted repo \(repo): \(unsetGlobal.stderr)")
                    }
                    continue
                }
                if survivingRepo == nil { survivingRepo = repo }

                let unreg = runner.run(gitBin, ["-C", repo, "maintenance", "unregister", "--force"])
                if !unreg.succeeded {
                    failures.append("unregister \(repo): \(unreg.stderr)")
                }
                let priorAuto = idx < priorAutos.count ? priorAutos[idx] : "__ABSENT__"
                if priorAuto != "__SKIP__" {
                    if priorAuto == "__ABSENT__" || priorAuto.isEmpty {
                        let unset = runner.run(gitBin, ["-C", repo, "config", "--local", "--unset", "maintenance.auto"])
                        if !unset.succeeded && unset.exitCode != 5 { failures.append("unset maintenance.auto in \(repo)") }
                    } else {
                        let restore = runner.run(gitBin, ["-C", repo, "config", "--local", "maintenance.auto", priorAuto])
                        if !restore.succeeded { failures.append("restore maintenance.auto in \(repo)") }
                    }
                }
                let priorStrat = idx < priorStrategies.count ? priorStrategies[idx] : "__ABSENT__"
                if priorStrat != "__SKIP__" {
                    if priorStrat == "__ABSENT__" || priorStrat.isEmpty {
                        let unset = runner.run(gitBin, ["-C", repo, "config", "--local", "--unset", "maintenance.strategy"])
                        if !unset.succeeded && unset.exitCode != 5 { failures.append("unset maintenance.strategy in \(repo)") }
                    } else {
                        let restore = runner.run(gitBin, ["-C", repo, "config", "--local", "maintenance.strategy", priorStrat])
                        if !restore.succeeded { failures.append("restore maintenance.strategy in \(repo)") }
                    }
                }
            }
            if stopSchedule {
                // Only stop schedule if no unrelated user-registered maintenance repos remain!
                let remRes = runner.run(gitBin, ["config", "--global", "--get-all", "maintenance.repo"])
                let remaining = remRes.succeeded
                    ? remRes.stdout.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    : []
                if remaining.isEmpty {
                    if let repoForStop = survivingRepo {
                        // `git maintenance stop` requires a Git repo context (RUN_SETUP); always pass `-C <repo>`!
                        let stopRes = runner.run(gitBin, ["-C", repoForStop, "maintenance", "stop"])
                        if !stopRes.succeeded {
                            failures.append("git -C \(repoForStop) maintenance stop: \(stopRes.stderr)")
                        }
                    } else {
                        // All registered repos were deleted: cleanly bootout & remove Git's launchd plists directly.
                        let agentDir = fs.expandTilde("~/Library/LaunchAgents")
                        let uid = getuid()
                        for file in fs.listDirectory(atPath: agentDir) where file.hasPrefix("org.git-scm.git.") && file.hasSuffix(".plist") {
                            let label = String(file.dropLast(".plist".count))
                            _ = runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
                            try? fs.removeRegularFile(atPath: "\(agentDir)/\(file)")
                        }
                    }
                }
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: failures.isEmpty ? .reverted : .failed,
                detail: failures.isEmpty
                    ? "Unregistered \(repos.count) repo(s) and restored maintenance.auto & maintenance.strategy."
                    : "Git maintenance revert issues: \(failures.joined(separator: "; "))"
            )

        case .goEnvRestore:
            guard let key = record.payload["key"], let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete go env revert payload.")
            }
            let goEnvPath = record.payload["goEnvPath"]
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "go env -u \(key)" : "go env -w \(key)=\(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd])
            }
            guard let goBin = runner.which("go") else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "go binary not found on PATH; cannot restore persisted go env \(key).")
            }
            let envOverride = RuleHelpers.goCommandEnvironment(goEnvOverride: goEnvPath)
            let args = prior == "__ABSENT__" ? ["env", "-u", key] : ["env", "-w", "\(key)=\(prior)"]
            let res = runner.run(goBin, arguments: args, environment: envOverride, timeoutSeconds: 15)
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored go env \(key)." : (res.stderr.isEmpty ? res.stdout : res.stderr)
            )

        case .mdutilRestore:
            guard let volume = record.payload["volume"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing volume.")
            }
            let state = record.payload["priorState"] ?? "on"
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo mdutil -i \(state) \(volume)`.", commands: ["sudo mdutil -i \(state) \"\(volume)\""])
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty {
                guard let liveInfo = VolumeInspector.inspectVolume(atPath: volume, runner: runner, fs: fs),
                      let liveUUID = liveInfo.volumeUUID else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Could not verify volume UUID at \(volume) (expected \(expectedUUID)); refusing to run mdutil on unverified disk.")
                }
                if liveUUID != expectedUUID {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Volume UUID mismatch at \(volume) (expected \(expectedUUID), found \(liveUUID)); refusing to modify wrong disk.")
                }
            }
            let res = runner.runSudo("/usr/bin/mdutil", ["-i", state, volume])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Set Spotlight indexing to '\(state)' on \(volume)." : res.stderr
            )

        case .tmutilRemoveExclusions:
            let paths = (record.payload["paths"] ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would remove Time Machine exclusions from \(paths.count) path(s).")
            }
            var failed = 0
            for path in paths {
                // Skip paths that no longer exist on disk so deleted cache folders never wedge revert!
                guard fs.fileExists(atPath: path) else { continue }
                let res = runner.run("/usr/bin/tmutil", ["removeexclusion", path])
                if !res.succeeded { failed += 1 }
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: failed == 0 ? .reverted : .failed,
                detail: failed == 0 ? "Removed Time Machine exclusions from \(paths.count) path(s)." : "Failed on \(failed) of \(paths.count) paths."
            )

        case .tmutilRemoveVolumeExclusion:
            guard let volume = record.payload["volume"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing volume.")
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo tmutil removeexclusion -v \(volume)`.")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty {
                guard let liveInfo = VolumeInspector.inspectVolume(atPath: volume, runner: runner, fs: fs),
                      let liveUUID = liveInfo.volumeUUID else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Could not verify volume UUID at \(volume) (expected \(expectedUUID)); refusing to modify Time Machine exclusion on unverified disk.")
                }
                if liveUUID != expectedUUID {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Volume UUID mismatch at \(volume) (expected \(expectedUUID), found \(liveUUID)); refusing to modify wrong disk.")
                }
            }
            let res = runner.runSudo("/usr/bin/tmutil", ["removeexclusion", "-v", volume])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Removed Time Machine volume exclusion on \(volume)." : res.stderr
            )

        case .devToolsSecurityRestore:
            let prior = record.payload["priorEnabled"] == "true"
            let flag = prior ? "-enable" : "-disable"
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo DevToolsSecurity \(flag)`.")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            let res = runner.runSudo("/usr/sbin/DevToolsSecurity", [flag])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored DevToolsSecurity (\(flag))." : res.stderr
            )

        case .groupMembershipRestore:
            guard let user = record.payload["user"], let group = record.payload["group"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete group membership revert payload.")
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would remove \(user) from \(group) group.")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            let res = runner.runSudo("/usr/sbin/dseditgroup", ["-o", "edit", "-d", user, "-t", "user", group])
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Removed \(user) from \(group) group." : res.stderr
            )

        case .sudoLocalRestore:
            let targetPath = TouchIDSudoRule.sudoLocalPath
            let existed = record.payload["existed"] == "true"
            let modified = isTargetModifiedAfterApply(path: targetPath, expectedSHA: record.payload["postApplySHA256"], fs: fs)
            if modified {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: \(targetPath) was modified after apply — preserved your changes instead of overwriting/deleting (inspect backup at \(record.payload["backupPath"] ?? "none"))."
                )
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: existed ? "Would restore prior \(targetPath)." : "Would remove \(targetPath).")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            if existed {
                guard let backup = record.payload["backupPath"] else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup path missing for pre-existing \(targetPath); refused to delete target.")
                }
                if let err = sudoInstallFromBackup(
                    backupPath: backup,
                    expectedBackupSHA256: record.payload["backupSHA256"],
                    targetPath: targetPath,
                    mode: "0444",
                    fs: fs,
                    runner: runner
                ) {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err)
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored \(targetPath) from backup via private staging.")
            } else {
                let res = runner.runSudo("/bin/rm", ["-f", targetPath])
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: res.succeeded ? .reverted : .failed, detail: res.succeeded ? "Removed \(targetPath)." : res.stderr)
            }

        case .sudoFileRestore:
            guard let targetPath = record.payload["path"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing target path.")
            }
            let existed = record.payload["existed"] == "true"
            let mode = record.payload["mode"] ?? "0644"
            if isTargetModifiedAfterApply(path: targetPath, expectedSHA: record.payload["postApplySHA256"], fs: fs) {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: \(targetPath) was modified after apply — preserved your changes instead of overwriting/deleting (inspect backup at \(record.payload["backupPath"] ?? "none"))."
                )
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: existed ? "Would restore prior \(targetPath)." : "Would remove \(targetPath).")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            if existed {
                guard let backup = record.payload["backupPath"] else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup path missing for pre-existing \(targetPath); refused to delete target.")
                }
                if let err = sudoInstallFromBackup(
                    backupPath: backup,
                    expectedBackupSHA256: record.payload["backupSHA256"],
                    targetPath: targetPath,
                    mode: mode,
                    fs: fs,
                    runner: runner
                ) {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err)
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored \(targetPath) from backup via private staging.")
            } else {
                let res = runner.runSudo("/bin/rm", ["-f", targetPath])
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: res.succeeded ? .reverted : .failed, detail: res.succeeded ? "Removed \(targetPath)." : res.stderr)
            }

        case .launchDaemonRemove:
            guard let path = record.payload["path"], let label = record.payload["label"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete LaunchDaemon payload.")
            }
            let existed = record.payload["existed"] == "true"
            let priorLoaded = record.payload["priorLoaded"] != "false"
            let fileChanged = record.payload["fileChanged"] != "false"
            if fileChanged && isTargetModifiedAfterApply(path: path, expectedSHA: record.payload["postApplySHA256"], fs: fs) {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: LaunchDaemon \(path) was modified after apply — preserved your changes and left launchd service untouched."
                )
            }
            if dryRun {
                let action = !fileChanged ? "restore launchd state for \(label)" : (existed ? "restore prior \(path)" : "unload and remove \(path)")
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would \(action).")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            // Validate backup exists AND passes integrity check BEFORE booting out an active daemon!
            if fileChanged && existed {
                guard let backup = record.payload["backupPath"], fs.fileExists(atPath: backup) else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup missing for pre-existing LaunchDaemon \(path); refused to unload or delete.")
                }
                if let expectedBackupSHA = record.payload["backupSHA256"], !expectedBackupSHA.isEmpty {
                    guard let backupData = try? fs.readData(atPath: backup),
                          RuleHelpers.sha256Hex(of: backupData) == expectedBackupSHA else {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup integrity mismatch at \(backup); refused to unload or overwrite \(path).")
                    }
                }
            }
            _ = runner.runSudo("/bin/launchctl", ["bootout", "system/\(label)"])
            var failures: [String] = []
            if fileChanged {
                if existed, let backup = record.payload["backupPath"] {
                    if let err = sudoInstallFromBackup(
                        backupPath: backup,
                        expectedBackupSHA256: record.payload["backupSHA256"],
                        targetPath: path,
                        mode: "0644",
                        fs: fs,
                        runner: runner
                    ) {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err)
                    }
                    if priorLoaded {
                        let boot = runner.runSudo("/bin/launchctl", ["bootstrap", "system", path])
                        if !boot.succeeded {
                            failures.append("bootstrap restored daemon: \(boot.stderr)")
                        }
                    }
                } else {
                    let rm = runner.runSudo("/bin/rm", ["-f", path])
                    if !rm.succeeded {
                        failures.append("rm \(path): \(rm.stderr)")
                    }
                }
            }
            if let restoreSysctl = record.payload["restoreSysctl"], !restoreSysctl.isEmpty {
                for line in restoreSysctl.components(separatedBy: .newlines) where !line.isEmpty {
                    let s = runner.runSudo("/usr/sbin/sysctl", ["-w", line])
                    if !s.succeeded {
                        failures.append("sysctl -w \(line): \(s.stderr)")
                    }
                }
            }
            if let restoreMaxfiles = record.payload["restoreMaxfiles"], !restoreMaxfiles.isEmpty {
                let parts = restoreMaxfiles.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if parts.count == 2 {
                    let lim = runner.runSudo("/bin/launchctl", ["limit", "maxfiles", parts[0], parts[1]])
                    if !lim.succeeded {
                        failures.append("launchctl limit maxfiles \(parts[0]) \(parts[1]): \(lim.stderr)")
                    }
                }
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: failures.isEmpty ? .reverted : .failed,
                detail: failures.isEmpty
                    ? (existed ? "Restored prior LaunchDaemon \(path)." : "Unloaded and removed \(path).")
                    : "LaunchDaemon revert issues: \(failures.joined(separator: "; "))"
            )

        case .launchAgentRemove:
            guard let path = record.payload["path"], let label = record.payload["label"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete LaunchAgent payload.")
            }
            // Check both self-contained postApplySHA256 AND any paired legacy .restoreFile SHA-256 BEFORE bootout or file removal!
            let pairedRestore = allRecords.first { $0.kind == .restoreFile && $0.payload["path"] == path }
            let expectedSHA = record.payload["postApplySHA256"] ?? pairedRestore?.payload["postApplySHA256"]
            let fileChanged = record.payload["fileChanged"] != "false"
            let manageFile = record.payload["manageFile"] != "false" && pairedRestore == nil
            let existed = record.payload["existed"] == "true"
            let priorLoaded = record.payload["priorLoaded"] == "true"

            if fileChanged && isTargetModifiedAfterApply(path: path, expectedSHA: expectedSHA, fs: fs) {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .warning,
                    detail: "Conflict: LaunchAgent plist \(path) was modified after apply — preserved your changes and left launchd service untouched."
                )
            }
            if dryRun {
                let action = !manageFile ? "unload \(label) (plist handled by paired file restore)" : (!fileChanged ? "unload \(label) (keeping pre-existing plist)" : (existed ? "restore prior \(path)" : "unload and remove \(path)"))
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would \(action).")
            }

            if manageFile && fileChanged && existed {
                guard let backup = record.payload["backupPath"], fs.fileExists(atPath: backup) else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup missing for pre-existing LaunchAgent \(path); refused to unload or delete.")
                }
                if let expectedBackupSHA = record.payload["backupSHA256"], !expectedBackupSHA.isEmpty {
                    guard let backupData = try? fs.readData(atPath: backup),
                          RuleHelpers.sha256Hex(of: backupData) == expectedBackupSHA else {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup integrity mismatch at \(backup); refused to unload or restore \(path).")
                    }
                }
            }

            let uid = getuid()
            _ = runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])

            if !manageFile || !fileChanged {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Unloaded LaunchAgent \(label).")
            }

            do {
                if existed, let backup = record.payload["backupPath"] {
                    let data = try fs.readData(atPath: backup)
                    if let expectedBackupSHA = record.payload["backupSHA256"], !expectedBackupSHA.isEmpty {
                        guard RuleHelpers.sha256Hex(of: data) == expectedBackupSHA else {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup integrity mismatch at \(backup); refused to restore \(path).")
                        }
                    }
                    try fs.writeData(data, toPath: path)
                    if priorLoaded {
                        let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", path])
                        if !boot.succeeded {
                            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Restored \(path), but re-bootstrapping prior agent failed: \(boot.stderr)")
                        }
                    }
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored prior LaunchAgent \(path).")
                } else {
                    try fs.removeRegularFile(atPath: path)
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Unloaded and removed \(path).")
                }
            } catch {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription)
            }

        case .pmsetACRestore:
            let sleepVal = record.payload["sleep"] ?? "1"
            let displayVal = record.payload["displaysleep"] ?? "10"
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `sudo pmset -c sleep \(sleepVal) displaysleep \(displayVal)`.")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            let res = runner.runSudo("/usr/bin/pmset", ["-c", "sleep", sleepVal, "displaysleep", displayVal])
            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: res.succeeded ? .reverted : .failed, detail: res.succeeded ? "Restored AC power pmset settings." : res.stderr)

        case .pmsetRestore:
            let scope = record.payload["scope"] ?? "-c"
            let pairs = record.payload
                .filter { $0.key != "scope" }
                .sorted { $0.key < $1.key }
            guard !pairs.isEmpty else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "No pmset key/value pairs recorded.")
            }
            var args = [scope]
            for (k, v) in pairs {
                args.append(k)
                args.append(v)
            }
            let cmd = "sudo pmset " + args.joined(separator: " ")
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd])
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            let res = runner.runSudo("/usr/bin/pmset", args)
            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: res.succeeded ? .reverted : .failed, detail: res.succeeded ? "Restored pmset \(scope) values." : res.stderr)
        }
    }
}
