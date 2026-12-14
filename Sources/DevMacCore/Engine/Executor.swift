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

    /// Rules that depend on `context.externalVolumePath` when an external APFS SSD is specified.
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

        if !dryRun {
            try baseContext.fs.createDirectory(atPath: backupDir)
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
            backupDirectory: backupDir
        )

        let rules = RuleRegistry.selectRules(
            profile: context.profile,
            enabledModules: context.enabledModules,
            onlyIDs: onlyIDs,
            skipIDs: skipIDs
        )

        // Pre-validate external APFS volume ONCE before executing any dependent rule so an invalid,
        // internal, or non-APFS drive receives ZERO mutations (even under `--only`).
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
                role: context.role,
                enabledModules: context.enabledModules.sorted(),
                macOSVersion: context.hardware.macOSVersion,
                backupDirectory: backupDir,
                records: records
            )
            receiptPath = try store.save(receipt)
        }

        var manifestPath: String? = nil
        let anyFailed = outcomes.contains(where: { $0.status == .failed })
        if !dryRun && saveManifest && onlyIDs.isEmpty && !anyFailed {
            let manifest = HostManifest(
                profile: context.profile,
                role: context.role,
                preset: context.preset,
                enabledModules: context.enabledModules.sorted(),
                externalVolumePath: context.externalVolumePath,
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
        receipt: StateReceipt,
        receiptPath: String? = nil,
        fs: FileSystemProviding,
        runner: CommandRunner,
        allowSudo: Bool,
        dryRun: Bool
    ) -> RevertSummary {
        let sudoRevertKinds: Set<RevertActionKind> = [
            .mdutilRestore, .tmutilRemoveVolumeExclusion, .devToolsSecurityRestore,
            .sudoLocalRestore, .sudoFileRestore, .launchDaemonRemove, .pmsetACRestore, .pmsetRestore,
        ]
        let needsSudo = receipt.records.contains {
            sudoRevertKinds.contains($0.kind)
                || ($0.kind == .defaultsRestore && $0.payload["sudo"] == "true")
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

        var outcomes: [ActionOutcome] = []

        // Revert in reverse order of application so dependencies unwind cleanly.
        for record in receipt.records.reversed() {
            let outcome = revertSingle(record: record, fs: fs, runner: runner, allowSudo: allowSudo, dryRun: dryRun)
            outcomes.append(outcome)
        }

        let anyFailed = outcomes.contains(where: { $0.status == .failed })
        let anySkippedSudo = outcomes.contains(where: { $0.status == .skipped && $0.detail.contains("--no-sudo") })
        if !dryRun && !anyFailed && !anySkippedSudo, let path = receiptPath {
            do {
                try ReceiptStore(fs: fs).markReverted(receiptPath: path)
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

    /// Restages a backup file inside the user-private `0700` directory before invoking `sudo install`.
    /// Returns nil on success, or an error description on failure.
    private static func sudoInstallFromBackup(
        backupPath: String,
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
            let staged = try RuleHelpers.writePrivateTempData(prefix: "revert", data: data, fs: fs)
            defer { try? fs.removeItem(atPath: staged) }
            let res = runner.runSudo("/usr/bin/install", ["-m", mode, "-o", "root", "-g", "wheel", staged, targetPath])
            if res.succeeded {
                return nil
            }
            return res.stderr.isEmpty ? res.stdout : res.stderr
        } catch {
            return error.localizedDescription
        }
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
                        return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup file missing for \(path); refused to alter target.")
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
            let useSudo = record.payload["sudo"] == "true"
            let prefix = useSudo ? "sudo " : ""
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "\(prefix)defaults delete \(domain) \(key)" : "\(prefix)defaults write \(domain) \(key) -\(type) \(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd])
            }
            if useSudo && !allowSudo {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            let args: [String]
            if prior == "__ABSENT__" {
                args = ["delete", domain, key]
            } else if type == "bool" {
                let boolArg = (prior == "1" || prior.lowercased() == "true") ? "true" : "false"
                args = ["write", domain, key, "-bool", boolArg]
            } else if type == "int" {
                args = ["write", domain, key, "-int", prior]
            } else if type == "float" {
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
            let priorAutosRaw = (record.payload["priorMaintenanceAuto"] ?? "").components(separatedBy: .newlines)
            let stopSchedule = record.payload["stopSchedule"] == "true"
            if dryRun {
                return ActionOutcome(
                    ruleID: record.ruleID,
                    title: record.summary,
                    status: .wouldApply,
                    detail: "Would unregister \(repos.count) repo(s) from git maintenance, restore repo-local maintenance.auto" + (stopSchedule ? ", and run `git maintenance stop`." : ".")
                )
            }
            guard let gitBin = RuleHelpers.resolveUsableGit(runner: runner) else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Usable git binary not found; cannot unregister git maintenance.")
            }
            var failures: [String] = []
            for (idx, repo) in repos.enumerated() {
                let unreg = runner.run(gitBin, ["-C", repo, "maintenance", "unregister", "--force"])
                if !unreg.succeeded {
                    failures.append("unregister \(repo): \(unreg.stderr)")
                }
                // Restore repo-local `maintenance.auto` that `git maintenance register` mutates to `false`.
                let priorAuto = idx < priorAutosRaw.count ? priorAutosRaw[idx] : "__ABSENT__"
                if priorAuto == "__ABSENT__" || priorAuto.isEmpty {
                    let unset = runner.run(gitBin, ["-C", repo, "config", "--local", "--unset", "maintenance.auto"])
                    // Exit 5 means key already absent — acceptable
                    if !unset.succeeded && unset.exitCode != 5 {
                        failures.append("unset maintenance.auto in \(repo)")
                    }
                } else {
                    let restore = runner.run(gitBin, ["-C", repo, "config", "--local", "maintenance.auto", priorAuto])
                    if !restore.succeeded {
                        failures.append("restore maintenance.auto in \(repo)")
                    }
                }
            }
            if stopSchedule {
                let stopRes = runner.run(gitBin, ["maintenance", "stop"])
                if !stopRes.succeeded {
                    failures.append("git maintenance stop: \(stopRes.stderr)")
                }
            }
            return ActionOutcome(
                ruleID: record.ruleID,
                title: record.summary,
                status: failures.isEmpty ? .reverted : .failed,
                detail: failures.isEmpty
                    ? "Unregistered \(repos.count) repo(s) and restored repo-local maintenance.auto."
                    : "Git maintenance revert issues: \(failures.joined(separator: "; "))"
            )

        case .goEnvRestore:
            guard let key = record.payload["key"], let prior = record.payload["prior"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Incomplete go env revert payload.")
            }
            if dryRun {
                let cmd = prior == "__ABSENT__" ? "go env -u \(key)" : "go env -w \(key)=\(prior)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would run `\(cmd)`.", commands: [cmd])
            }
            guard let goBin = runner.which("go") else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "go binary not found on PATH; cannot restore persisted go env \(key).")
            }
            let res: CommandResult
            if prior == "__ABSENT__" {
                res = runner.run(goBin, ["env", "-u", key])
            } else {
                res = runner.run(goBin, ["env", "-w", "\(key)=\(prior)"])
            }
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
            if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty,
               let liveInfo = VolumeInspector.inspectVolume(atPath: volume, runner: runner, fs: fs),
               let liveUUID = liveInfo.volumeUUID, liveUUID != expectedUUID {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Volume UUID mismatch at \(volume) (expected \(expectedUUID), found \(liveUUID)); refusing to modify wrong disk.")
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
            if let expectedUUID = record.payload["volumeUUID"], !expectedUUID.isEmpty,
               let liveInfo = VolumeInspector.inspectVolume(atPath: volume, runner: runner, fs: fs),
               let liveUUID = liveInfo.volumeUUID, liveUUID != expectedUUID {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Volume UUID mismatch at \(volume) (expected \(expectedUUID), found \(liveUUID)); refusing to modify wrong disk.")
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
            if existed {
                guard let backup = record.payload["backupPath"] else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup path missing for pre-existing /etc/pam.d/sudo_local; refused to delete target.")
                }
                if let err = sudoInstallFromBackup(backupPath: backup, targetPath: TouchIDSudoRule.sudoLocalPath, mode: "0444", fs: fs, runner: runner) {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err)
                }
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .reverted, detail: "Restored /etc/pam.d/sudo_local from backup via private staging.")
            } else {
                let res = runner.runSudo("/bin/rm", ["-f", TouchIDSudoRule.sudoLocalPath])
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: res.succeeded ? .reverted : .failed, detail: res.succeeded ? "Removed /etc/pam.d/sudo_local." : res.stderr)
            }

        case .sudoFileRestore:
            guard let targetPath = record.payload["path"] else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Missing target path.")
            }
            let existed = record.payload["existed"] == "true"
            let mode = record.payload["mode"] ?? "0644"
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
                if let err = sudoInstallFromBackup(backupPath: backup, targetPath: targetPath, mode: mode, fs: fs, runner: runner) {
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
            if dryRun {
                let action = existed ? "restore prior \(path)" : "unload and remove \(path)"
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .wouldApply, detail: "Would \(action).")
            }
            guard allowSudo else {
                return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .skipped, detail: "Skipped (--no-sudo).")
            }
            _ = runner.runSudo("/bin/launchctl", ["bootout", "system/\(label)"])
            var failures: [String] = []
            if existed {
                guard let backup = record.payload["backupPath"] else {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: "Backup path missing for pre-existing LaunchDaemon \(path); refused to delete.")
                }
                if let err = sudoInstallFromBackup(backupPath: backup, targetPath: path, mode: "0644", fs: fs, runner: runner) {
                    return ActionOutcome(ruleID: record.ruleID, title: record.summary, status: .failed, detail: err)
                }
                let boot = runner.runSudo("/bin/launchctl", ["bootstrap", "system", path])
                if !boot.succeeded {
                    failures.append("bootstrap restored daemon: \(boot.stderr)")
                }
            } else {
                let rm = runner.runSudo("/bin/rm", ["-f", path])
                if !rm.succeeded {
                    failures.append("rm \(path): \(rm.stderr)")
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
