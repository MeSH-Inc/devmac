import Foundation

public struct GitWorkflowProRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "git.workflow-pro",
        category: .gitPro,
        title: "Enable modern Git workflow defaults (histogram diff, zdiff3 conflicts, rerere, prune)",
        summary: "Configures diff.algorithm=histogram, merge.conflictStyle=zdiff3 (higher-signal conflict context for humans & agents), rerere.enabled=true, fetch.prune=true, and branch.sort=-committerdate.",
        module: .gitPro,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private let specs: [(key: String, value: String)] = [
        ("diff.algorithm", "histogram"),
        ("merge.conflictStyle", "zdiff3"),
        ("rerere.enabled", "true"),
        ("fetch.prune", "true"),
        ("branch.sort", "-committerdate"),
    ]

    private func readGitGlobal(_ key: String, gitBin: String, runner: CommandRunner) -> String? {
        let res = runner.run(gitBin, ["config", "--global", "--get", key])
        guard res.succeeded else { return nil }
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let gitBin = RuleHelpers.resolveUsableGit(runner: context.runner) else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "git / Xcode CLT not installed yet.")
        }
        let missing = specs.filter { readGitGlobal($0.key, gitBin: gitBin, runner: context.runner)?.lowercased() != $0.value.lowercased() }
        if missing.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "All 5 modern Git workflow defaults (histogram, zdiff3, rerere, fetch.prune, branch.sort) are configured.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Missing Git workflow defaults: \(missing.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")).",
            remediation: "Run `devmac apply --git-pro`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard let gitBin = RuleHelpers.resolveUsableGit(runner: context.runner) else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "git / Xcode CLT not installed yet.")
        }
        var pending: [(key: String, value: String, prior: String?)] = []
        for s in specs {
            let prior = readGitGlobal(s.key, gitBin: gitBin, runner: context.runner)
            if prior?.lowercased() != s.value.lowercased() {
                pending.append((s.key, s.value, prior))
            }
        }
        if pending.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let cmds = pending.map { "git config --global \($0.key) \($0.value)" }
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would configure \(pending.count) Git workflow default(s).", commands: cmds)
        }
        for item in pending {
            let res = context.runner.run(gitBin, ["config", "--global", item.key, item.value])
            guard res.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
            }
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .gitGlobalRestore,
                summary: "Restore git config --global \(item.key)",
                payload: ["key": item.key, "prior": item.prior ?? "__ABSENT__", "appliedValue": item.value]
            ))
            do {
                try context.persistRecords(records)
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Set git \(item.key) but failed persisting receipt checkpoint: \(error.localizedDescription)")
            }
        }
        return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .applied, detail: "Configured \(pending.count) Git workflow default(s).", commands: cmds)
    }
}

public struct GitMaintenanceRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "git.maintenance",
        category: .gitPro,
        title: "Register detected workspace repos with background `git maintenance`",
        summary: "Pre-computes commit-graphs, prefetches remotes, and repacks objects via launchd for repos in standard workspace roots (previewed in --dry-run; restores repo-local maintenance.auto on revert).",
        module: .gitPro,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private static func canonicalRepoPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func discoverWorkspaceGitRepos(fs: FileSystemProviding, maxRepos: Int = 60) -> [String] {
        let roots = AppDetector.detectWorkspaceRoots(fs: fs)
        var repos: [String] = []
        var seen = Set<String>()
        for root in roots {
            for child in fs.listDirectory(atPath: root).sorted() where !child.hasPrefix(".") {
                let candidate = "\(root)/\(child)"
                guard fs.isDirectory(atPath: candidate) else { continue }
                if fs.fileExists(atPath: "\(candidate)/.git") {
                    let canonical = canonicalRepoPath(candidate)
                    if seen.insert(canonical).inserted {
                        repos.append(canonical)
                    }
                } else {
                    for grand in fs.listDirectory(atPath: candidate).sorted() where !grand.hasPrefix(".") {
                        let nested = "\(candidate)/\(grand)"
                        if fs.isDirectory(atPath: nested), fs.fileExists(atPath: "\(nested)/.git") {
                            let canonical = canonicalRepoPath(nested)
                            if seen.insert(canonical).inserted {
                                repos.append(canonical)
                            }
                        }
                        if repos.count >= maxRepos { return repos }
                    }
                }
                if repos.count >= maxRepos { return repos }
            }
        }
        return repos
    }

    private func registeredRepos(gitBin: String, runner: CommandRunner) -> Set<String> {
        let res = runner.run(gitBin, ["config", "--global", "--get-all", "maintenance.repo"])
        guard res.succeeded else { return [] }
        return Set(res.stdout.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { Self.canonicalRepoPath($0) })
    }

    private static let requiredSchedulePlists = [
        "org.git-scm.git.hourly.plist",
        "org.git-scm.git.daily.plist",
        "org.git-scm.git.weekly.plist",
    ]

    /// True if ANY git maintenance launchd plist exists (used to detect partial artifacts created by a failed `start`).
    private func hasAnyMaintenanceSchedulePlist(fs: FileSystemProviding) -> Bool {
        let agentDir = fs.expandTilde("~/Library/LaunchAgents")
        return fs.listDirectory(atPath: agentDir).contains(where: { $0.hasPrefix("org.git-scm.git.") && $0.hasSuffix(".plist") })
    }

    /// True only when all 3 macOS git-maintenance launchd plists (hourly, daily, weekly) exist!
    private func hasCompleteMaintenanceSchedule(fs: FileSystemProviding) -> Bool {
        let agentDir = fs.expandTilde("~/Library/LaunchAgents")
        let files = Set(fs.listDirectory(atPath: agentDir))
        return Self.requiredSchedulePlists.allSatisfy { files.contains($0) }
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let gitBin = RuleHelpers.resolveUsableGit(runner: context.runner) else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "git / Xcode CLT not installed yet.")
        }
        let detected = Self.discoverWorkspaceGitRepos(fs: context.fs)
        if detected.isEmpty {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "No git repositories detected in standard workspace roots.")
        }
        let registered = registeredRepos(gitBin: gitBin, runner: context.runner)
        let pending = detected.filter { !registered.contains($0) }
        let scheduleComplete = hasCompleteMaintenanceSchedule(fs: context.fs)
        if pending.isEmpty && scheduleComplete {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "All \(detected.count) detected workspace repo(s) are registered and background `git maintenance` launchd tasks (hourly/daily/weekly) are installed.")
        }
        if pending.isEmpty && !scheduleComplete {
            return AuditReportItem(
                metadata: metadata,
                status: .needsAction,
                detail: "All \(detected.count) workspace repo(s) are registered, but the `git maintenance` launchd schedule is missing or incomplete (expected hourly/daily/weekly plists).",
                remediation: "Run `devmac apply --git-pro` to repair the background schedule."
            )
        }
        let schedNote = scheduleComplete ? "" : " (launchd schedule also needs installation/repair)"
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "\(pending.count) of \(detected.count) workspace repo(s) not yet registered for background `git maintenance`\(schedNote).",
            remediation: "Run `devmac apply --git-pro`.",
            suggestedItems: pending
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard let gitBin = RuleHelpers.resolveUsableGit(runner: context.runner) else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "git / Xcode CLT not installed yet.")
        }
        let detected = Self.discoverWorkspaceGitRepos(fs: context.fs)
        if detected.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "No git repositories detected in standard workspace roots.")
        }
        let registered = registeredRepos(gitBin: gitBin, runner: context.runner)
        let pending = detected.filter { !registered.contains($0) }
        let hadAnySchedule = hasAnyMaintenanceSchedulePlist(fs: context.fs)
        let hadCompleteSchedule = hasCompleteMaintenanceSchedule(fs: context.fs)
        if pending.isEmpty && hadCompleteSchedule {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "All \(detected.count) workspace repo(s) already registered with complete launchd schedule.")
        }
        var cmds: [String] = []
        if pending.isEmpty && !hadCompleteSchedule, let first = detected.first {
            cmds.append("git -C \"\(first)\" maintenance start")
        } else {
            for (idx, repo) in pending.prefix(5).enumerated() {
                if !hadCompleteSchedule && idx == 0 {
                    cmds.append("git -C \"\(repo)\" maintenance start")
                } else {
                    cmds.append("git -C \"\(repo)\" maintenance register")
                }
            }
        }
        if dryRun {
            let desc = pending.isEmpty
                ? "Would repair incomplete background `git maintenance` launchd schedule."
                : "Would register \(pending.count) detected workspace repo(s) with background `git maintenance` (note: background prefetch fetches remotes)."
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: desc,
                commands: cmds,
                suggestedItems: pending
            )
        }

        var added: [String] = []
        var priorAutos: [String] = []
        var priorStrategies: [String] = []
        var commonDirSnapshots: [String: (priorAuto: String, priorStrat: String, appliedAuto: String, appliedStrat: String)] = [:]
        var repoCommonDirs: [(repo: String, commonDir: String, identity: String)] = []
        var failures: [String] = []
        var startedNewSchedule = false
        var scheduleRepo: String? = nil
        var scheduleReady = hadCompleteSchedule
        var seenCommonDirs = Set<String>()
        var recordIndex: Int? = nil

        let priorRegisteredList = registered.sorted()
        let agentDir = context.fs.expandTilde("~/Library/LaunchAgents")
        let uid = getuid()
        // R6-10 + R7-03 + Opus P2-1: Snapshot & reliably back up prior schedule plists BEFORE mutating;
        // fail closed if any backup read/write fails instead of proceeding without rollback data!
        var priorScheduleMeta: [(file: String, loaded: Bool, backupPath: String, backupSHA: String)] = []
        var priorScheduleSet = Set<String>()
        if !hadCompleteSchedule {
            for file in Self.requiredSchedulePlists {
                let full = "\(agentDir)/\(file)"
                if context.fs.fileExists(atPath: full) {
                    priorScheduleSet.insert(file)
                    let label = String(file.dropLast(".plist".count))
                    let loaded = context.runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]).succeeded
                    do {
                        let data = try context.fs.readData(atPath: full)
                        try RuleHelpers.ensureBackupDirectory(context: context)
                        let dest = "\(context.backupDirectory)/\(file).bak"
                        try context.fs.writeData(data, toPath: dest)
                        let sha = RuleHelpers.sha256Hex(of: data)
                        priorScheduleMeta.append((file, loaded, dest, sha))
                    } catch {
                        return ActionOutcome(
                            ruleID: metadata.id,
                            title: metadata.title,
                            status: .failed,
                            detail: "Could not back up existing schedule plist \(full) before repair: \(error.localizedDescription)"
                        )
                    }
                }
            }
        }
        var createdSchedulePlists: [String] = []
        var externalVolumes: [String: String] = [:]

        func recordExternalVolume(for path: String) {
            let resolved = RuleHelpers.resolveDestinationPath(atPath: path, fs: context.fs)
            if let vol = RuleHelpers.externalVolumeRoot(from: resolved), externalVolumes[vol] == nil {
                let uuid = VolumeInspector.inspectVolume(atPath: vol, runner: context.runner, fs: context.fs)?.volumeUUID ?? ""
                externalVolumes[vol] = uuid
            }
        }

        func refreshCreatedSchedulePlists() {
            createdSchedulePlists = Self.requiredSchedulePlists.filter { file in
                !priorScheduleSet.contains(file) && context.fs.fileExists(atPath: "\(agentDir)/\(file)")
            }
        }

        func readRepoLocalMaintenance(_ repo: String) -> (auto: String, strat: String) {
            let aRes = context.runner.run(gitBin, ["-C", repo, "config", "--local", "--get", "maintenance.auto"])
            let a = aRes.succeeded ? aRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let sRes = context.runner.run(gitBin, ["-C", repo, "config", "--local", "--get", "maintenance.strategy"])
            let s = sRes.succeeded ? sRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return (a.isEmpty ? "__ABSENT__" : a, s.isEmpty ? "__ABSENT__" : s)
        }

        func resolveCommonDir(_ repo: String) -> (key: String, identity: String) {
            let commonDirRes = context.runner.run(gitBin, ["-C", repo, "rev-parse", "--path-format=absolute", "--git-common-dir"])
            let key: String
            if commonDirRes.succeeded {
                let raw = commonDirRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                key = raw.isEmpty ? repo : Self.canonicalRepoPath(raw)
            } else {
                key = repo
            }
            recordExternalVolume(for: repo)
            recordExternalVolume(for: key)
            let ident = context.fs.fileIdentity(atPath: key) ?? ""
            return (key, ident)
        }

        func updateMaintenanceRecord() throws {
            refreshCreatedSchedulePlists()
            let snapLines = commonDirSnapshots.keys.sorted().map { k in
                let s = commonDirSnapshots[k]!
                return "\(k)\t\(s.priorAuto)\t\(s.priorStrat)\t\(s.appliedAuto)\t\(s.appliedStrat)"
            }
            let mapLines = repoCommonDirs.map { "\($0.repo)\t\($0.commonDir)\t\($0.identity)" }
            let priorSchedLines = priorScheduleMeta.map { item -> String in
                let postSHA = (try? context.fs.readData(atPath: "\(agentDir)/\(item.file)")).map { RuleHelpers.sha256Hex(of: $0) } ?? ""
                return "\(item.file)\t\(item.loaded ? "true" : "false")\t\(item.backupPath)\t\(item.backupSHA)\t\(postSHA)"
            }
            let createdSchedLines = createdSchedulePlists.map { file -> String in
                let postSHA = (try? context.fs.readData(atPath: "\(agentDir)/\(file)")).map { RuleHelpers.sha256Hex(of: $0) } ?? ""
                return postSHA.isEmpty ? file : "\(file)\t\(postSHA)"
            }
            var payload: [String: String] = [
                "repos": added.joined(separator: "\n"),
                "priorRegisteredRepos": priorRegisteredList.joined(separator: "\n"),
                "priorMaintenanceAuto": priorAutos.joined(separator: "\n"),
                "priorMaintenanceStrategy": priorStrategies.joined(separator: "\n"),
                "commonDirSnapshots": snapLines.joined(separator: "\n"),
                "repoCommonDirs": mapLines.joined(separator: "\n"),
                "stopSchedule": startedNewSchedule ? "true" : "false",
            ]
            if !priorSchedLines.isEmpty {
                payload["priorSchedulePlists"] = priorSchedLines.joined(separator: "\n")
            }
            if !createdSchedLines.isEmpty {
                payload["createdSchedulePlists"] = createdSchedLines.joined(separator: "\n")
            }
            if !externalVolumes.isEmpty {
                payload["externalVolumes"] = externalVolumes.keys.sorted().map { "\($0)\t\(externalVolumes[$0] ?? "")" }.joined(separator: "\n")
            }
            if let scheduleRepo {
                payload["scheduleRepo"] = scheduleRepo
            }
            let rec = RevertRecord(
                ruleID: metadata.id,
                kind: .gitMaintenanceUnregister,
                summary: "Unregister \(added.count) repo(s) from git maintenance and restore schedule & maintenance.auto/strategy",
                payload: payload
            )
            if let idx = recordIndex {
                records[idx] = rec
            } else {
                recordIndex = records.count
                records.append(rec)
            }
            try context.persistRecords(records)
        }

        do {
            // If all repos are already registered but the launchd schedule is missing/incomplete, repair schedule directly
            // AND record exact prior schedule + affected repairRepo local config for full reversibility (Opus P1-1 / R6-10)!
            if pending.isEmpty && !hadCompleteSchedule, let repairRepo = detected.first {
                let (cdKey, cdIdent) = resolveCommonDir(repairRepo)
                let priorLocal = readRepoLocalMaintenance(repairRepo)
                let startRes = context.runner.run(gitBin, ["-C", repairRepo, "maintenance", "start"])
                let postAny = hasAnyMaintenanceSchedulePlist(fs: context.fs)
                refreshCreatedSchedulePlists()
                let postLocal = readRepoLocalMaintenance(repairRepo)
                let localChanged = postLocal.auto != priorLocal.auto || postLocal.strat != priorLocal.strat
                if startRes.succeeded {
                    if !hadAnySchedule {
                        startedNewSchedule = true
                    }
                    scheduleRepo = repairRepo
                    if localChanged {
                        commonDirSnapshots[cdKey] = (priorLocal.auto, priorLocal.strat, postLocal.auto, postLocal.strat)
                        repoCommonDirs.append((repairRepo, cdKey, cdIdent))
                    }
                    if startedNewSchedule || !createdSchedulePlists.isEmpty || !priorScheduleMeta.isEmpty || !commonDirSnapshots.isEmpty {
                        try updateMaintenanceRecord()
                    }
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .applied,
                        detail: "Repaired background `git maintenance` launchd schedule.",
                        commands: cmds
                    )
                } else {
                    if (!hadAnySchedule && postAny) || !createdSchedulePlists.isEmpty || localChanged {
                        startedNewSchedule = !hadAnySchedule && postAny
                        scheduleRepo = repairRepo
                        if localChanged {
                            commonDirSnapshots[cdKey] = (priorLocal.auto, priorLocal.strat, postLocal.auto, postLocal.strat)
                            repoCommonDirs.append((repairRepo, cdKey, cdIdent))
                        }
                        try updateMaintenanceRecord()
                    }
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Failed repairing `git maintenance` schedule: \(startRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))",
                        commands: cmds
                    )
                }
            }

            for repo in pending {
                let (commonDirKey, commonDirIdentity) = resolveCommonDir(repo)
                let isFirstForCommonDir = !seenCommonDirs.contains(commonDirKey)

                let priorAuto: String
                let priorStrat: String
                if isFirstForCommonDir {
                    let priorLocal = readRepoLocalMaintenance(repo)
                    priorAuto = priorLocal.auto
                    priorStrat = priorLocal.strat
                } else {
                    priorAuto = "__SKIP__"
                    priorStrat = "__SKIP__"
                }

                let useStart = !scheduleReady
                let args = useStart
                    ? ["-C", repo, "maintenance", "start"]
                    : ["-C", repo, "maintenance", "register"]
                let res = context.runner.run(gitBin, args)
                if res.succeeded {
                    let postLocal = readRepoLocalMaintenance(repo)
                    seenCommonDirs.insert(commonDirKey)
                    if isFirstForCommonDir {
                        commonDirSnapshots[commonDirKey] = (priorAuto, priorStrat, postLocal.auto, postLocal.strat)
                    }
                    repoCommonDirs.append((repo, commonDirKey, commonDirIdentity))
                    added.append(repo)
                    priorAutos.append(priorAuto)
                    priorStrategies.append(priorStrat)
                    if useStart {
                        startedNewSchedule = !hadAnySchedule
                        scheduleReady = true
                        scheduleRepo = repo
                    }
                    try updateMaintenanceRecord()
                } else {
                    // Re-inspect whether `git maintenance start` partially installed the scheduler or registered the repo before failing!
                    let postRegistered = registeredRepos(gitBin: gitBin, runner: context.runner).contains(repo)
                    let postScheduleInstalled = useStart && !hadAnySchedule && hasAnyMaintenanceSchedulePlist(fs: context.fs)
                    let postScheduleComplete = useStart && hasCompleteMaintenanceSchedule(fs: context.fs)
                    refreshCreatedSchedulePlists()
                    if postRegistered || postScheduleInstalled || postScheduleComplete || !createdSchedulePlists.isEmpty {
                        if postRegistered {
                            let postLocal = readRepoLocalMaintenance(repo)
                            seenCommonDirs.insert(commonDirKey)
                            if isFirstForCommonDir {
                                commonDirSnapshots[commonDirKey] = (priorAuto, priorStrat, postLocal.auto, postLocal.strat)
                            }
                            repoCommonDirs.append((repo, commonDirKey, commonDirIdentity))
                            added.append(repo)
                            priorAutos.append(priorAuto)
                            priorStrategies.append(priorStrat)
                        }
                        if postScheduleInstalled || postScheduleComplete || !createdSchedulePlists.isEmpty {
                            startedNewSchedule = !hadAnySchedule
                            scheduleReady = postScheduleComplete
                            scheduleRepo = scheduleRepo ?? repo
                        }
                        try updateMaintenanceRecord()
                    } else if isFirstForCommonDir {
                        // Cleanly reconcile any partial local config mutation when neither schedule nor global registration stuck.
                        let autoRestore: CommandResult = (priorAuto == "__ABSENT__")
                            ? context.runner.run(gitBin, ["-C", repo, "config", "--local", "--unset", "maintenance.auto"])
                            : context.runner.run(gitBin, ["-C", repo, "config", "--local", "maintenance.auto", priorAuto])
                        if !autoRestore.succeeded && autoRestore.exitCode != 5 {
                            failures.append("\(repo): failed reconciling maintenance.auto after error")
                        }
                        let stratRestore: CommandResult = (priorStrat == "__ABSENT__")
                            ? context.runner.run(gitBin, ["-C", repo, "config", "--local", "--unset", "maintenance.strategy"])
                            : context.runner.run(gitBin, ["-C", repo, "config", "--local", "maintenance.strategy", priorStrat])
                        if !stratRestore.succeeded && stratRestore.exitCode != 5 {
                            failures.append("\(repo): failed reconciling maintenance.strategy after error")
                        }
                    }
                    failures.append("\(repo): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                }
            }
        } catch {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Stopped git maintenance registration after receipt checkpoint error: \(error.localizedDescription)",
                commands: cmds,
                suggestedItems: added
            )
        }
        if !failures.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Registered \(added.count) repo(s), failed on \(failures.count): \(failures.prefix(3).joined(separator: "; "))",
                commands: cmds,
                suggestedItems: added
            )
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "Registered \(added.count) workspace repo(s) for background `git maintenance`.",
            commands: cmds,
            suggestedItems: added
        )
    }
}

public struct GitAuthAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "git.auth-audit",
        category: .gitPro,
        title: "Audit Git Keychain credential helper, SSH commit signing & diff tools",
        summary: "Checks credential.helper (osxkeychain), SSH commit signing posture, and availability of `gh` / `delta`.",
        module: .gitPro,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let gitBin = RuleHelpers.resolveUsableGit(runner: context.runner) else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "git / Xcode CLT not installed yet.")
        }
        var ok: [String] = []
        var notes: [String] = []

        let helper = context.runner.run(gitBin, ["config", "--global", "--get", "credential.helper"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if helper.contains("osxkeychain") || helper.contains("gh ") {
            ok.append("credential.helper=\(helper)")
        } else {
            notes.append("Git credential.helper is '\(helper.isEmpty ? "unset" : helper)' — consider `git config --global credential.helper osxkeychain`")
        }

        let gpgFormat = context.runner.run(gitBin, ["config", "--global", "--get", "gpg.format"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if gpgFormat == "ssh" {
            ok.append("SSH commit signing enabled")
        }

        if context.runner.which("delta") != nil {
            ok.append("delta installed")
        } else {
            notes.append("`delta` (syntax-highlighted diffs) not installed: `brew install git-delta`")
        }
        if context.runner.which("gh") != nil {
            ok.append("gh CLI installed")
        }

        if notes.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: ok.joined(separator: " | "))
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: (ok.isEmpty ? "" : ok.joined(separator: " | ") + " | ") + "\(notes.count) optional Git suggestion(s).",
            remediation: "Review Git credential helper & tooling suggestions.",
            suggestedItems: notes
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
