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
        title: "Audit background `git maintenance` registration on workspace repos",
        summary: "Read-only audit of detected workspace repositories and launchd maintenance schedules; opt in selectively per repo (`git -C <repo> maintenance start`) since background prefetch contacts remotes hourly.",
        module: .gitPro,
        automation: .auditOnly,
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

    /// True only when all 3 macOS git-maintenance launchd plists (hourly, daily, weekly) exist.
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
                status: .warning,
                detail: "All \(detected.count) workspace repo(s) are registered, but the `git maintenance` launchd schedule is missing or incomplete (expected hourly/daily/weekly plists).",
                remediation: "Run `git -C <repo> maintenance start` to reinstall the launchd schedule (note: includes hourly remote `prefetch`, which can trigger VPN/YubiKey/SSH prompts)."
            )
        }
        let schedNote = scheduleComplete ? "" : " (launchd schedule not active)"
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "\(pending.count) of \(detected.count) workspace repo(s) are not registered for background `git maintenance`\(schedNote) — audit-only so devmac does not enable hourly background remote fetches automatically.",
            remediation: "Opt in selectively with `git -C <repo> maintenance start` (warning: enables hourly remote `prefetch`, which contacts remotes and may trigger VPN/YubiKey/SSH agent prompts; disable prefetch via `git config --global maintenance.prefetch.enabled false` if undesired).",
            suggestedItems: pending
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let item = audit(context: context)
        let status: ActionStatus
        switch item.status {
        case .notApplicable: status = .skipped
        case .configured: status = .alreadyConfigured
        default: status = .warning
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: status,
            detail: item.detail,
            suggestedItems: item.suggestedItems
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
