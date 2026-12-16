import Foundation

public struct AgentConcurrencyEnvRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "agent.concurrency-env",
        category: .agentBudget,
        title: "Cap cross-toolchain thread parallelism for concurrent coding agents",
        summary: "Sets hardware-sized GOMAXPROCS, OMP_NUM_THREADS, OPENBLAS_NUM_THREADS, MAKEFLAGS, CMAKE_BUILD_PARALLEL_LEVEL, and UV_CONCURRENT_BUILDS so 3-6 parallel agents never thrash CPU or swap.",
        module: .agentBudget,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private func renderBody(context: SettingContext) -> (body: String, plan: AgentConcurrencyPlan) {
        let plan = context.hardware.agentConcurrencyPlan(agentic: context.profile.includes(.agentic))
        let body = """
        export GOMAXPROCS="\(plan.gomaxprocs)"
        export OMP_NUM_THREADS="\(plan.ompThreads)"
        export OPENBLAS_NUM_THREADS="\(plan.openblasThreads)"
        export MAKEFLAGS="-j\(plan.makeJobs)"
        export CMAKE_BUILD_PARALLEL_LEVEL="\(plan.cmakeParallel)"
        export UV_CONCURRENT_BUILDS="\(plan.uvConcurrentBuilds)"
        """
        return (body, plan)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (expectedBody, plan) = renderBody(context: context)
        let configured = RuleHelpers.shellEnvSectionMatches(section: "agent-budget", expectedBody: expectedBody, preFormatted: false, context: context)
        if configured {
            switch RuleHelpers.inspectZshNonInteractiveEnv(context: context) {
            case .earlyReturnInZshrc(let line):
                return AuditReportItem(
                    metadata: metadata,
                    status: .warning,
                    detail: "Cross-toolchain thread caps are in \(context.shellEnvFile) (hooked via ~/.zshrc), but ~/.zshrc exits early for non-interactive shells on line \(line) and ~/.zshenv does not source devmac. Non-interactive `zsh -c` never reads ~/.zshrc at all, and this early return also blocks scripts that explicitly source ~/.zshrc.",
                    remediation: "Add `[ -f \"$HOME/.config/devmac/env.zsh\" ] && . \"$HOME/.config/devmac/env.zsh\"` to ~/.zshenv if your coding agents spawn non-interactive zsh."
                )
            case .zshrcOnly:
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "Cross-toolchain agent concurrency budget active (GOMAXPROCS=\(plan.gomaxprocs), MAKEFLAGS=-j\(plan.makeJobs), OMP=\(plan.ompThreads), UV_CONCURRENT_BUILDS=\(plan.uvConcurrentBuilds)). Note: hooked via ~/.zshrc; if agents spawn non-interactive `zsh -c`, source ~/.config/devmac/env.zsh from ~/.zshenv."
                )
            case .coveredByZshenv, .notApplicable:
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "Cross-toolchain agent concurrency budget active (GOMAXPROCS=\(plan.gomaxprocs), MAKEFLAGS=-j\(plan.makeJobs), OMP=\(plan.ompThreads), UV_CONCURRENT_BUILDS=\(plan.uvConcurrentBuilds))."
                )
            }
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Cross-toolchain thread caps need configuration (planned for \(context.hardware.performanceCores)P cores / \(context.hardware.memoryGiB) GiB RAM: GOMAXPROCS=\(plan.gomaxprocs), MAKEFLAGS=-j\(plan.makeJobs), OMP=\(plan.ompThreads)).",
            remediation: "Run `devmac apply --agent-budget`."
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
        let (body, plan) = renderBody(context: context)
        let cmd = "Write agent-budget thread caps to \(context.shellEnvFile) (GOMAXPROCS=\(plan.gomaxprocs), MAKEFLAGS=-j\(plan.makeJobs))"
        do {
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "agent-budget",
                body: body,
                context: context,
                dryRun: dryRun,
                records: &records
            )
            var zshNote = ""
            if !dryRun {
                if case .earlyReturnInZshrc(let line) = RuleHelpers.inspectZshNonInteractiveEnv(context: context) {
                    zshNote = " Note: ~/.zshrc has an interactive-only early return on line \(line) and ~/.zshenv does not source devmac; add `[ -f \"$HOME/.config/devmac/env.zsh\" ] && . \"$HOME/.config/devmac/env.zsh\"` to ~/.zshenv if agents spawn non-interactive `zsh -c`."
                }
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: dryRun ? .wouldApply : .applied,
                detail: dryRun
                    ? "Would configure cross-toolchain thread caps (GOMAXPROCS=\(plan.gomaxprocs), MAKEFLAGS=-j\(plan.makeJobs), OMP=\(plan.ompThreads))."
                    : "Configured cross-toolchain multi-agent concurrency caps in \(context.shellEnvFile).\(zshNote)",
                commands: [cmd]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct AgentWorktreesRootRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "agent.worktrees-root",
        category: .agentBudget,
        title: "Create Spotlight/TM-excluded agent worktrees root (Worktrees.noindex)",
        summary: "Creates ~/Worktrees.noindex (or <ext>/devmac-worktrees.noindex), excludes it from Time Machine, and exports mount-aware DEVMAC_WORKTREES_DIR so ephemeral agent worktrees never trigger Spotlight or snapshots.",
        module: .agentBudget,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private func renderBody(context: SettingContext) -> (body: String, activeRoot: String, localDir: String) {
        let extRoot = context.externalVolumePath.map { "\($0)/devmac-worktrees.noindex" }
        let localDir = context.fs.expandTilde("~/Worktrees.noindex")
        let activeRoot = extRoot ?? localDir
        let body = RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_WT_ROOT",
            externalRoot: extRoot,
            localFallbackRoot: localDir,
            exports: [("DEVMAC_WORKTREES_DIR", nil)],
            for: context.detectedShell
        )
        return (body, activeRoot, localDir)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (expectedBody, activeRoot, localDir) = renderBody(context: context)
        let dirExists = context.fs.isDirectory(atPath: activeRoot) && context.fs.isDirectory(atPath: localDir)
        let envOK = RuleHelpers.shellEnvSectionMatches(section: "agent-worktrees", expectedBody: expectedBody, preFormatted: true, context: context)
        let tmProbe: TMExclusionProbe = context.fs.isDirectory(atPath: localDir)
            ? RuleHelpers.probeTimeMachineExclusion(localDir, runner: context.runner)
            : .excluded
        if dirExists && envOK && tmProbe == .excluded {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Agent worktrees root ready at \(activeRoot) (DEVMAC_WORKTREES_DIR active).")
        }
        if case .unknown(let err) = tmProbe, dirExists && envOK {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Agent worktrees root ready at \(activeRoot), but Time Machine exclusion status of \(localDir) could not be probed (\(err)).",
                remediation: "Inspect `tmutil isexcluded \"\(localDir)\"`."
            )
        }
        let tmDesc: String
        switch tmProbe {
        case .excluded: tmDesc = "excluded"
        case .included: tmDesc = "included"
        case .unknown: tmDesc = "unknown"
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Agent worktrees root at \(activeRoot) is not fully configured (exists=\(dirExists ? "yes" : "no"), env=\(envOK ? "ok" : "needs-update"), tm=\(tmDesc)).",
            remediation: "Run `devmac apply --agent-budget`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if let ext = context.externalVolumePath {
            if case .rejected(let reason, _) = VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
            }
        }
        let (body, activeRoot, localDir) = renderBody(context: context)
        let cmds = [
            "mkdir -p \"\(activeRoot)\" \"\(localDir)\"",
            "tmutil addexclusion \"\(localDir)\"",
            "Export mount-aware DEVMAC_WORKTREES_DIR in \(context.shellEnvFile)",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would create Spotlight/TM-excluded worktrees root at \(activeRoot) and export DEVMAC_WORKTREES_DIR.",
                commands: cmds
            )
        }
        do {
            for dir in Set([activeRoot, localDir]).sorted() {
                if !context.fs.isDirectory(atPath: dir) {
                    try context.fs.createDirectory(atPath: dir)
                    records.append(RuleHelpers.makeDirectoryRevertRecord(
                        ruleID: metadata.id,
                        path: dir,
                        summary: "Remove \(dir) if empty",
                        context: context
                    ))
                }
            }
            if !RuleHelpers.shellEnvSectionMatches(section: "agent-worktrees", expectedBody: body, preFormatted: true, context: context) {
                _ = try RuleHelpers.upsertShellEnvSection(
                    ruleID: metadata.id,
                    section: "agent-worktrees",
                    body: body,
                    preFormatted: true,
                    context: context,
                    dryRun: false,
                    records: &records
                )
            }
            switch RuleHelpers.probeTimeMachineExclusion(localDir, runner: context.runner) {
            case .excluded:
                break
            case .unknown(let err):
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Created worktrees root, but could not verify prior Time Machine status of \(localDir) (\(err)); refusing to mutate without exact rollback state."
                )
            case .included:
                let tmRes = context.runner.run("/usr/bin/tmutil", ["addexclusion", localDir])
                guard tmRes.succeeded else {
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Created worktrees root, but `tmutil addexclusion \(localDir)` failed: \(tmRes.stderr.isEmpty ? tmRes.stdout : tmRes.stderr)"
                    )
                }
                records.append(RevertRecord(
                    ruleID: metadata.id,
                    kind: .tmutilRemoveExclusions,
                    summary: "Remove Time Machine exclusion on \(localDir)",
                    payload: ["paths": localDir]
                ))
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Created Spotlight/TM-excluded agent worktrees root at \(activeRoot).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct AgentProcessAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "agent.process-audit",
        category: .agentBudget,
        title: "Audit maxproc headroom & orphaned headless browser processes",
        summary: "Checks kern.maxprocperuid / launchctl maxproc limits and flags unusually high counts of headless Chromium/WebKit/Playwright processes consuming RAM.",
        module: .agentBudget,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        var notes: [String] = []
        if let maxProcStr = RuleHelpers.readSysctl("kern.maxprocperuid", runner: context.runner),
           let maxProc = Int(maxProcStr), maxProc < 2500 {
            notes.append("kern.maxprocperuid is \(maxProc) (tight for parallel agents + browser suites)")
        }
        let ps = context.runner.run("/bin/ps", ["-axo", "comm="])
        if ps.succeeded {
            let lines = ps.stdout.components(separatedBy: .newlines)
            let headlessBrowsers = lines.filter {
                $0.contains("chrome-headless-shell")
                    || $0.contains("chromium")
                    || $0.contains("ms-playwright")
                    || $0.contains("playwright")
            }.count
            if headlessBrowsers >= 12 {
                notes.append("Detected \(headlessBrowsers) headless browser/Playwright processes currently running — check for leaked test workers")
            }
        }
        if notes.isEmpty {
            let maxProc = RuleHelpers.readSysctl("kern.maxprocperuid", runner: context.runner) ?? "unknown"
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Process headroom looks healthy (kern.maxprocperuid=\(maxProc), no headless browser pile-up detected)."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Found \(notes.count) process/browser hygiene item(s).",
            remediation: "Terminate orphaned headless browser workers or reduce parallel Playwright worker count.",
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
