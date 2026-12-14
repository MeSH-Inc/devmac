import Foundation
import Darwin

public struct AuditSummary: Codable, Sendable {
    public let profile: Profile
    public let enabledModules: [OptInModule]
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
    public let enabledModules: [OptInModule]
    public let receiptPath: String?
    public let outcomes: [ActionOutcome]
}

public struct RevertSummary: Codable, Sendable {
    public let dryRun: Bool
    public let receiptID: String
    public let outcomes: [ActionOutcome]
}

public enum YoloMacEngine {
    public static func makeReceiptID(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let short = String(UUID().uuidString.prefix(8)).lowercased()
        return "\(formatter.string(from: date))-\(short)"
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
                    detail: "Acknowledged manual GUI check via `yolomac ack` (\(item.detail)).",
                    remediation: nil,
                    guidedURLs: item.guidedURLs,
                    suggestedItems: []
                )
            }
            return item
        }
        return AuditSummary(
            profile: context.profile,
            enabledModules: context.enabledModules.sorted(),
            hardware: context.hardware,
            items: items
        )
    }

    public static func apply(
        context baseContext: SettingContext,
        dryRun: Bool,
        onlyIDs: Set<String> = [],
        skipIDs: Set<String> = []
    ) throws -> ApplySummary {
        let store = ReceiptStore(fs: baseContext.fs)
        let receiptID = makeReceiptID()
        let backupDir = store.backupDirectory(forReceiptID: receiptID)

        if !dryRun {
            try baseContext.fs.createDirectory(atPath: backupDir)
        }

        let context = SettingContext(
            fs: baseContext.fs,
            runner: baseContext.runner,
            hardware: baseContext.hardware,
            profile: baseContext.profile,
            rustOptions: baseContext.rustOptions,
            openGuidedPanes: baseContext.openGuidedPanes,
            allowSudo: baseContext.allowSudo,
            noShellRC: baseContext.noShellRC,
            enabledModules: baseContext.enabledModules,
            backupDirectory: backupDir
        )

        let rules = RuleRegistry.selectRules(
            profile: context.profile,
            enabledModules: context.enabledModules,
            onlyIDs: onlyIDs,
            skipIDs: skipIDs
        )

        let needsSudo = rules.contains {
            $0.metadata.automation == .autoSudo || $0.metadata.id == "security.dev-tools"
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
                    enabledModules: context.enabledModules.sorted(),
                    receiptPath: nil,
                    outcomes: [failedOutcome]
                )
            }
        }

        var outcomes: [ActionOutcome] = []
        var records: [RevertRecord] = []

        for rule in rules {
            let outcome = rule.apply(context: context, dryRun: dryRun, records: &records)
            outcomes.append(outcome)
        }

        var receiptPath: String? = nil
        if !dryRun && !records.isEmpty {
            let iso = ISO8601DateFormatter().string(from: Date())
            let receipt = StateReceipt(
                id: receiptID,
                createdAtISO8601: iso,
                profile: context.profile,
                macOSVersion: context.hardware.macOSVersion,
                backupDirectory: backupDir,
                records: records
            )
            receiptPath = try store.save(receipt)
        }

        return ApplySummary(
            dryRun: dryRun,
            profile: context.profile,
            enabledModules: context.enabledModules.sorted(),
            receiptPath: receiptPath,
            outcomes: outcomes
        )
    }

    public static func revert(
        receipt: StateReceipt,
        receiptPath: String? = nil,
        fs: FileSystemProviding,
        runner: CommandRunner,
        allowSudo: Bool,
        dryRun: Bool
    ) -> RevertSummary {
        let sudoRevertKinds: Set<RevertActionKind> = [
            .mdutilRestore, .tmutilRemoveVolumeExclusion, .devToolsSecurityRestore,
            .sudoLocalRestore, .launchDaemonRemove, .pmsetACRestore,
        ]
        let needsSudo = receipt.records.contains { sudoRevertKinds.contains($0.kind) }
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

        var outcomes: [ActionOutcome] = []

        // Revert in reverse order of application so dependencies unwind cleanly.
        for record in receipt.records.reversed() {
            let outcome = revertSingle(record: record, fs: fs, runner: runner, allowSudo: allowSudo, dryRun: dryRun)
            outcomes.append(outcome)
        }

        let anyFailed = outcomes.contains(where: { $0.status == .failed })
        let anySkippedSudo = outcomes.contains(where: { $0.status == .skipped && $0.detail.contains("--no-sudo") })
        if !dryRun && !anyFailed && !anySkippedSudo, let path = receiptPath {
            try? ReceiptStore(fs: fs).markReverted(receiptPath: path)
        }

        return RevertSummary(dryRun: dryRun, receiptID: receipt.id, outcomes: outcomes)
    }

    private static func revertSingle(
        record: RevertRecord,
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
            if dryRun {
                let action = existed ? "restore original bytes to \(path)" : "remove created file \(path)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would \(action).")
            }
            do {
                if existed {
                    guard let backupPath = record.payload["backupPath"], fs.fileExists(atPath: backupPath) else {
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup file missing for \(path).")
                    }
                    let data = try fs.readData(atPath: backupPath)
                    try fs.writeData(data, toPath: path)
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored \(path) from backup.")
                } else {
                    try fs.removeItem(atPath: path)
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Removed \(path).")
                }
            } catch {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription)
            }

        case .removeDirectoryIfEmpty:
            guard let path = record.payload["path"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing directory path.")
            }
            if !fs.isDirectory(atPath: path) {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .alreadyConfigured, detail: "\(path) already absent.")
            }
            let children = fs.listDirectory(atPath: path)
            if !children.isEmpty {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Preserved non-empty directory \(path) (\(children.count) item(s) inside).")
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would remove empty directory \(path).")
            }
            do {
                try fs.removeItem(atPath: path)
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Removed empty directory \(path).")
            } catch {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: error.localizedDescription)
            }

        case .defaultsRestore:
            guard let domain = record.payload["domain"],
                  let key = record.payload["key"],
                  let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete defaults revert payload.")
            }
            let type = record.payload["type"] ?? "string"
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "defaults delete \(domain) \(key)" : "defaults write \(domain) \(key) -\(type) \(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd])
            }
            let res: CommandResult
            if prior == "__ABSENT__" {
                res = runner.run("/usr/bin/defaults", ["delete", domain, key])
            } else if type == "bool" {
                let boolArg = (prior == "1" || prior.lowercased() == "true") ? "true" : "false"
                res = runner.run("/usr/bin/defaults", ["write", domain, key, "-bool", boolArg])
            } else {
                res = runner.run("/usr/bin/defaults", ["write", domain, key, "-string", prior])
            }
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
            let res: CommandResult
            if prior == "__ABSENT__" {
                res = runner.run("/usr/bin/git", ["config", "--global", "--unset", key])
            } else {
                res = runner.run("/usr/bin/git", ["config", "--global", key, prior])
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: res.succeeded ? .reverted : .failed,
                detail: res.succeeded ? "Restored git global \(key)." : res.stderr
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

        case .sudoLocalRestore:
            let existed = record.payload["existed"] == "true"
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: existed ? "Would restore prior /etc/pam.d/sudo_local." : "Would remove /etc/pam.d/sudo_local.")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            if existed, let backup = record.payload["backupPath"], fs.fileExists(atPath: backup) {
                let res = runner.runSudo("/usr/bin/install", ["-m", "0444", "-o", "root", "-g", "wheel", backup, TouchIDSudoRule.sudoLocalPath])
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: res.succeeded ? .reverted : .failed, detail: res.succeeded ? "Restored /etc/pam.d/sudo_local." : res.stderr)
            } else {
                let res = runner.runSudo("/bin/rm", ["-f", TouchIDSudoRule.sudoLocalPath])
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: res.succeeded ? .reverted : .failed, detail: res.succeeded ? "Removed /etc/pam.d/sudo_local." : res.stderr)
            }

        case .launchDaemonRemove:
            guard let path = record.payload["path"], let label = record.payload["label"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete LaunchDaemon payload.")
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would unload and remove \(path).")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            _ = runner.runSudo("/bin/launchctl", ["bootout", "system/\(label)"])
            let rm = runner.runSudo("/bin/rm", ["-f", path])
            return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: rm.succeeded ? .reverted : .failed, detail: rm.succeeded ? "Unloaded and removed \(path)." : rm.stderr)

        case .launchAgentRemove:
            guard let path = record.payload["path"], let label = record.payload["label"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete LaunchAgent payload.")
            }
            if dryRun {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would unload and remove \(path).")
            }
            let uid = getuid()
            _ = runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            do {
                try fs.removeItem(atPath: path)
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Unloaded and removed \(path).")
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
        }
    }
}
