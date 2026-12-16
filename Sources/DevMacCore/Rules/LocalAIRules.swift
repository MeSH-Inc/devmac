import Foundation

public struct LocalAIGPUWiredLimitRule: SettingRule {
    public static let launchDaemonLabel = "dev.devmac.sysctl.iogpu"
    public static let launchDaemonPath = "/Library/LaunchDaemons/dev.devmac.sysctl.iogpu.plist"

    public let metadata = SettingMetadata(
        id: "local-ai.gpu-wired-limit",
        category: .localAI,
        title: "Raise Apple Silicon GPU wired memory ceiling (iogpu.wired_limit_mb)",
        summary: "Allows local LLMs/MLX/Ollama on >=24 GiB Apple Silicon Macs to use min(75% RAM, RAM - 8 GiB) (override with `--gpu-wired-gb`, capped at RAM - 6 GiB). Wired GPU memory cannot be paged or compressed; pushing an oversized model near the cap can freeze WindowServer or panic macOS.",
        module: .localAI,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public static func plistContent(limitMiB: Int) throws -> String {
        try RuleHelpers.encodeXMLPlist([
            "Label": launchDaemonLabel,
            "ProgramArguments": ["/usr/sbin/sysctl", "-w", "iogpu.wired_limit_mb=\(limitMiB)"],
            "RunAtLoad": true,
            "ServiceIPC": false,
        ])
    }

    private static func daemonPlistMatches(atPath path: String, expectedMiB: Int, fs: FileSystemProviding) -> Bool {
        guard let data = try? fs.readData(atPath: path),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let args = dict["ProgramArguments"] as? [String] else {
            return false
        }
        return args.contains("iogpu.wired_limit_mb=\(expectedMiB)")
    }

    private enum Inspection {
        case notApplicable(String)
        case unsafeLiveLimit(curMiB: Int, maxSafeMiB: Int, targetMiB: Int, memBudget: HostMemoryBudgetReport)
        case configured(curMiB: Int)
        case configuredWithBudgetWarning(curMiB: Int, memBudget: HostMemoryBudgetReport)
        case blockedByMemoryBudget(curMiB: Int?, daemonMatches: Bool, targetMiB: Int, memBudget: HostMemoryBudgetReport)
        case needsAction(curMiB: Int?, daemonMatches: Bool, targetMiB: Int, memBudget: HostMemoryBudgetReport)
    }

    private func inspect(context: SettingContext) -> Inspection {
        guard context.hardware.isAppleSilicon else {
            return .notApplicable("iogpu.wired_limit_mb applies only to Apple Silicon unified memory.")
        }
        guard let targetMiB = context.hardware.recommendedGPUWiredLimitMiB(overrideGiB: context.gpuWiredLimitGiB) else {
            return .notApplicable("Host has \(context.hardware.memoryGiB) GiB RAM — skipping default GPU wired-limit bump so macOS WindowServer retains safe headroom (pass `--gpu-wired-gb` explicitly on >=16 GiB hosts if needed).")
        }
        let maxSafeMiB = context.hardware.maxSafeGPUWiredLimitGiB * 1024
        let cur = RuleHelpers.readSysctl("iogpu.wired_limit_mb", runner: context.runner).flatMap(Int.init)
        let daemonMatches = Self.daemonPlistMatches(atPath: Self.launchDaemonPath, expectedMiB: targetMiB, fs: context.fs)

        let gradleSelected = context.selectedRuleIDs?.contains("jvm.gradle-tuning")
            ?? context.enabledModules.contains(.jvmMobile)
        let plannedGradleMiB = gradleSelected
            ? context.hardware.gradleHeapMiB(agentic: context.profile.includes(.agentic))
            : nil
        let memBudget = HostMemoryBudget.inspect(
            hardware: context.hardware,
            fs: context.fs,
            runner: context.runner,
            plannedGPUWiredLimitMiB: targetMiB,
            plannedGradleHeapMiB: plannedGradleMiB
        )

        if let cur, cur > maxSafeMiB, maxSafeMiB > 0 {
            return .unsafeLiveLimit(curMiB: cur, maxSafeMiB: maxSafeMiB, targetMiB: targetMiB, memBudget: memBudget)
        }
        if let cur, cur == targetMiB, daemonMatches {
            if memBudget.isOvercommitted {
                return .configuredWithBudgetWarning(curMiB: cur, memBudget: memBudget)
            }
            return .configured(curMiB: cur)
        }
        // Refuse automatic raise when combined GPU + container VM + Gradle RAM would overcommit the host;
        // still allow explicit `--gpu-wired-gb` overrides (with warning) or lowering an already-higher live cap.
        let isRaising = cur == nil || cur == 0 || cur! < targetMiB
        if memBudget.isOvercommitted && context.gpuWiredLimitGiB == nil && isRaising {
            return .blockedByMemoryBudget(curMiB: cur, daemonMatches: daemonMatches, targetMiB: targetMiB, memBudget: memBudget)
        }
        return .needsAction(curMiB: cur, daemonMatches: daemonMatches, targetMiB: targetMiB, memBudget: memBudget)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        switch inspect(context: context) {
        case .notApplicable(let detail):
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: detail)
        case .unsafeLiveLimit(let cur, let maxSafeMiB, let targetMiB, _):
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Live iogpu.wired_limit_mb (\(cur) MiB) exceeds safe ceiling (\(maxSafeMiB) MiB for \(context.hardware.memoryGiB) GiB RAM).",
                remediation: "Run `devmac apply --local-ai` to reset to \(targetMiB) MiB."
            )
        case .configured(let cur):
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "iogpu.wired_limit_mb is \(cur) MiB (\(cur / 1024) GiB) with matching boot-persistent LaunchDaemon."
            )
        case .configuredWithBudgetWarning(let cur, let memBudget):
            let budgetWarn = memBudget.warningSummary ?? "host memory reservations are overcommitted."
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "iogpu.wired_limit_mb is \(cur) MiB (\(cur / 1024) GiB), but cross-module RAM budget is tight: \(budgetWarn)",
                remediation: "Lower `--gpu-wired-gb` or reduce container VM RAM / Gradle `-Xmx` so macOS WindowServer keeps >= \(memBudget.recommendedMinHeadroomMiB / 1024) GiB headroom."
            )
        case .blockedByMemoryBudget(_, _, let targetMiB, let memBudget):
            let budgetWarn = memBudget.warningSummary ?? "host memory reservations are overcommitted."
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Holding automatic iogpu.wired_limit_mb raise to \(targetMiB) MiB (\(targetMiB / 1024) GiB) due to cross-module RAM budget: \(budgetWarn)",
                remediation: "Reduce container VM RAM / Gradle `-Xmx`, or pass `--gpu-wired-gb <N>` explicitly to override."
            )
        case .needsAction(let cur, let daemonMatches, let targetMiB, let memBudget):
            let curDesc = cur.map { $0 == 0 ? "0 (macOS default ~66%)" : "\($0) MiB" } ?? "unknown"
            let budgetNote = memBudget.warningSummary.map { " Warning: \($0)" } ?? ""
            return AuditReportItem(
                metadata: metadata,
                status: .needsAction,
                detail: "iogpu.wired_limit_mb is \(curDesc) (daemon matches: \(daemonMatches ? "yes" : "no")); target is \(targetMiB) MiB (\(targetMiB / 1024) GiB of \(context.hardware.memoryGiB) GiB RAM, keeping \(context.hardware.memoryGiB - targetMiB / 1024) GiB OS headroom).\(budgetNote)",
                remediation: "Install \(Self.launchDaemonPath) and run `sudo sysctl -w iogpu.wired_limit_mb=\(targetMiB)`."
            )
        }
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let targetMiB: Int
        let memBudget: HostMemoryBudgetReport
        switch inspect(context: context) {
        case .notApplicable(let detail):
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: detail)
        case .configured(let cur):
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .alreadyConfigured,
                detail: "iogpu.wired_limit_mb is \(cur) MiB (\(cur / 1024) GiB) with matching boot-persistent LaunchDaemon."
            )
        case .configuredWithBudgetWarning(let cur, let budget):
            let warn = budget.warningSummary ?? "host memory reservations are overcommitted."
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .warning,
                detail: "iogpu.wired_limit_mb is \(cur) MiB (\(cur / 1024) GiB), but cross-module RAM budget is tight: \(warn)"
            )
        case .blockedByMemoryBudget(_, _, let plannedTarget, let budget):
            let warn = budget.warningSummary ?? "host memory reservations are overcommitted."
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .warning,
                detail: "Refusing to automatically raise iogpu.wired_limit_mb to \(plannedTarget) MiB (\(plannedTarget / 1024) GiB) because the cross-module RAM budget is overcommitted: \(warn) Reduce container VM RAM / Gradle `-Xmx`, or pass `--gpu-wired-gb <N>` explicitly to override."
            )
        case .unsafeLiveLimit(_, _, let plannedTarget, let budget),
             .needsAction(_, _, let plannedTarget, let budget):
            targetMiB = plannedTarget
            memBudget = budget
        }
        let budgetWarnSuffix = memBudget.warningSummary.map { " Cross-module RAM warning: \($0)" } ?? ""

        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        guard let prior = RuleHelpers.readSysctl("iogpu.wired_limit_mb", runner: context.runner),
              Int(prior) != nil else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not read exact current `iogpu.wired_limit_mb` via sysctl; refusing to mutate without exact rollback value."
            )
        }
        let cmds = [
            "sudo install -m 0644 \(Self.launchDaemonPath)",
            "sudo launchctl bootstrap system \(Self.launchDaemonPath)",
            "sudo sysctl -w iogpu.wired_limit_mb=\(targetMiB)",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would set iogpu.wired_limit_mb=\(targetMiB) MiB (\(targetMiB / 1024) GiB) with boot-persistent LaunchDaemon (OS retains \(context.hardware.memoryGiB - targetMiB / 1024) GiB headroom; note: wired GPU memory cannot be paged — oversized models near the cap can freeze WindowServer or panic macOS).\(budgetWarnSuffix)",
                commands: cmds
            )
        }

        do {
            let existed = context.fs.fileExists(atPath: Self.launchDaemonPath)
            let priorLoaded = context.runner.run("/bin/launchctl", ["print", "system/\(Self.launchDaemonLabel)"]).succeeded
            var revertPayload: [String: String] = [
                "path": Self.launchDaemonPath,
                "label": Self.launchDaemonLabel,
                "existed": existed ? "true" : "false",
                "priorLoaded": priorLoaded ? "true" : "false",
                "restoreSysctl": "iogpu.wired_limit_mb=\(prior)",
            ]
            if existed {
                try RuleHelpers.ensureBackupDirectory(context: context)
                let backupPath = "\(context.backupDirectory)/Library__LaunchDaemons__\(Self.launchDaemonLabel).plist.bak"
                let data = try context.fs.readData(atPath: Self.launchDaemonPath)
                try context.fs.writeData(data, toPath: backupPath)
                revertPayload["backupPath"] = backupPath
                revertPayload["backupSHA256"] = RuleHelpers.sha256Hex(of: data)
            }

            let plistXML = try Self.plistContent(limitMiB: targetMiB)
            let intendedSHA = RuleHelpers.sha256Hex(of: Data(plistXML.utf8))
            revertPayload["postApplySHA256"] = intendedSHA
            revertPayload["appliedSysctl"] = "iogpu.wired_limit_mb=\(targetMiB)"

            // DM-02: Persist recovery record BEFORE running `sudo install` so an interruption cannot leave a root LaunchDaemon untracked.
            let recIdx = records.count
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .launchDaemonRemove,
                summary: existed ? "Restore prior \(Self.launchDaemonPath) and iogpu.wired_limit_mb=\(prior)" : "Unload \(Self.launchDaemonPath) and restore iogpu.wired_limit_mb=\(prior)",
                payload: revertPayload
            ))
            do {
                try context.persistRecords(records)
            } catch {
                records.remove(at: recIdx)
                throw error
            }

            let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "iogpu-sysctl", content: plistXML, context: context)
            defer { try? context.fs.removeItem(atPath: tempPath) }

            let install = context.runner.runSudo("/usr/bin/install", ["-m", "0644", "-o", "root", "-g", "wheel", tempPath, Self.launchDaemonPath])
            guard install.succeeded else {
                records.remove(at: recIdx)
                try? context.persistRecords(records)
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: install.stderr.isEmpty ? install.stdout : install.stderr)
            }
            if let installedData = try? context.fs.readData(atPath: Self.launchDaemonPath),
               RuleHelpers.sha256Hex(of: installedData) != intendedSHA {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Post-install SHA-256 verification failed on \(Self.launchDaemonPath): installed file does not match staged content."
                )
            }

            _ = context.runner.runSudo("/bin/launchctl", ["bootout", "system/\(Self.launchDaemonLabel)"])
            let boot = context.runner.runSudo("/bin/launchctl", ["bootstrap", "system", Self.launchDaemonPath])
            guard boot.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "launchctl bootstrap failed: \(boot.stderr.isEmpty ? boot.stdout : boot.stderr)")
            }
            let live = context.runner.runSudo("/usr/sbin/sysctl", ["-w", "iogpu.wired_limit_mb=\(targetMiB)"])
            guard live.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "sysctl failed: \(live.stderr.isEmpty ? live.stdout : live.stderr)")
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Raised Apple Silicon GPU wired memory limit to \(targetMiB) MiB (\(targetMiB / 1024) GiB).\(budgetWarnSuffix)",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct LocalAIModelOffloadRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "local-ai.model-offload",
        category: .localAI,
        title: "Offload Ollama & Hugging Face hub model weights to .noindex / ext APFS + TM exclusion",
        summary: "Routes OLLAMA_MODELS and HF_HUB_CACHE (keeping Hugging Face auth tokens local in ~/.cache/huggingface) to mount-aware .noindex storage with Time Machine exclusion.",
        module: .localAI,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private func renderBody(context: SettingContext) -> (body: String, activeRoot: String, localModels: String) {
        let extModels = context.externalVolumePath.map { "\($0)/devmac-models.noindex" }
        let localModels = "\(context.localBuildRoot)/models"
        let activeRoot = extModels ?? localModels
        let body = RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_MODELS_ROOT",
            externalRoot: extModels,
            localFallbackRoot: localModels,
            exports: [
                ("OLLAMA_MODELS", "ollama"),
                ("HF_HUB_CACHE", "huggingface-hub"),
            ],
            for: context.detectedShell
        )
        return (body, activeRoot, localModels)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (expectedBody, activeRoot, localModels) = renderBody(context: context)
        let configured = RuleHelpers.shellEnvSectionMatches(section: "local-ai-models", expectedBody: expectedBody, preFormatted: true, context: context)
        let tmProbe: TMExclusionProbe = context.fs.isDirectory(atPath: localModels)
            ? RuleHelpers.probeTimeMachineExclusion(localModels, runner: context.runner)
            : .excluded
        if case .unknown(let err) = tmProbe, configured {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Model offload env is active, but Time Machine status of \(localModels) could not be probed (\(err)).",
                remediation: "Inspect `tmutil isexcluded \"\(localModels)\"`."
            )
        }
        if configured && tmProbe == .excluded {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Mount-aware OLLAMA_MODELS & HF_HUB_CACHE routed to \(activeRoot) (HF auth token remains local)."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Local AI model weight paths (OLLAMA_MODELS, HF_HUB_CACHE) need configuration for \(activeRoot).",
            remediation: "Run `devmac apply --local-ai` (optionally with `--ext-volume /Volumes/<APFS>`)."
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
        let (body, activeRoot, localModels) = renderBody(context: context)
        let targetDirs = ["\(activeRoot)/ollama", "\(activeRoot)/huggingface-hub", localModels]
        let cmds = [
            "mkdir -p \"\(activeRoot)/ollama\" \"\(activeRoot)/huggingface-hub\" \"\(localModels)\"",
            "Write mount-aware OLLAMA_MODELS & HF_HUB_CACHE to \(context.shellEnvFile) (\(activeRoot))",
            "tmutil addexclusion \"\(localModels)\"",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would route OLLAMA_MODELS and HF_HUB_CACHE to \(activeRoot) with automatic local fallback (preserving local HF auth token).",
                commands: cmds
            )
        }
        do {
            for dir in targetDirs {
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
            if !RuleHelpers.shellEnvSectionMatches(section: "local-ai-models", expectedBody: body, preFormatted: true, context: context) {
                _ = try RuleHelpers.upsertShellEnvSection(
                    ruleID: metadata.id,
                    section: "local-ai-models",
                    body: body,
                    preFormatted: true,
                    context: context,
                    dryRun: false,
                    records: &records
                )
            }
            switch RuleHelpers.probeTimeMachineExclusion(localModels, runner: context.runner) {
            case .excluded:
                break
            case .unknown(let err):
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Configured model offload env, but could not verify prior Time Machine exclusion state of \(localModels) (\(err)); refusing to mutate without exact rollback state."
                )
            case .included:
                let res = context.runner.run("/usr/bin/tmutil", ["addexclusion", localModels])
                guard res.succeeded else {
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Configured model offload env, but `tmutil addexclusion \(localModels)` failed: \(res.stderr.isEmpty ? res.stdout : res.stderr)"
                    )
                }
                records.append(RevertRecord(
                    ruleID: metadata.id,
                    kind: .tmutilRemoveExclusions,
                    summary: "Remove Time Machine exclusion on \(localModels)",
                    payload: ["paths": localModels]
                ))
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured mount-aware OLLAMA_MODELS and HF_HUB_CACHE at \(activeRoot).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct LocalAIOllamaTuningRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "local-ai.ollama-tuning",
        category: .localAI,
        title: "Enable Ollama Flash Attention, q8_0 KV cache & disable App Nap on local LLM apps",
        summary: "Sets OLLAMA_FLASH_ATTENTION=1 and OLLAMA_KV_CACHE_TYPE=q8_0 to halve KV-cache memory for long coding contexts, and disables App Nap on Ollama / LM Studio.",
        module: .localAI,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private static let aiApps: [(name: String, bundleID: String, path: String)] = [
        ("Ollama", "com.electron.ollama", "/Applications/Ollama.app"),
        ("LM Studio", "ai.elementlabs.lmstudio", "/Applications/LM Studio.app"),
    ]

    public func audit(context: SettingContext) -> AuditReportItem {
        let envOK = RuleHelpers.isEnvConfigured(varName: "OLLAMA_FLASH_ATTENTION", expectedSubstring: "1", section: "local-ai-tuning", context: context)
            && RuleHelpers.isEnvConfigured(varName: "OLLAMA_KV_CACHE_TYPE", expectedSubstring: "q8_0", section: "local-ai-tuning", context: context)
        var pendingApps: [String] = []
        var mdmApps: [String] = []
        for app in Self.aiApps where context.fs.isDirectory(atPath: app.path) {
            let resolvedID = AppDetector.readBundleIdentifier(appPath: app.path, fs: context.fs) ?? app.bundleID
            let cur = RuleHelpers.readDefault(domain: resolvedID, key: "NSAppSleepDisabled", runner: context.runner)
            if cur != "1" && cur?.lowercased() != "true" {
                if RuleHelpers.isPreferenceManagedByMDM(domain: resolvedID, key: "NSAppSleepDisabled", runner: context.runner) {
                    mdmApps.append("\(app.name) (\(resolvedID))")
                } else {
                    pendingApps.append("\(app.name) (\(resolvedID))")
                }
            }
        }
        if envOK && pendingApps.isEmpty && mdmApps.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Ollama flash-attention + q8_0 KV cache configured and App Nap disabled on detected LLM apps.")
        }
        if envOK && pendingApps.isEmpty && !mdmApps.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Ollama tuning env is active, but NSAppSleepDisabled is enforced by MDM for \(mdmApps.joined(separator: ", ")).",
                suggestedItems: mdmApps
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Ollama tuning pending (env=\(envOK ? "ok" : "missing"), App Nap apps pending=\(pendingApps.count)).",
            remediation: "Run `devmac apply --local-ai`.",
            suggestedItems: pendingApps
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail, suggestedItems: auditItem.suggestedItems)
        }
        let body = """
        export OLLAMA_FLASH_ATTENTION=1
        export OLLAMA_KV_CACHE_TYPE=q8_0
        """
        var cmds = ["export OLLAMA_FLASH_ATTENTION=1 OLLAMA_KV_CACHE_TYPE=q8_0"]
        var appsToUpdate: [(name: String, bundleID: String)] = []
        for app in Self.aiApps where context.fs.isDirectory(atPath: app.path) {
            let resolvedID = AppDetector.readBundleIdentifier(appPath: app.path, fs: context.fs) ?? app.bundleID
            let cur = RuleHelpers.readDefault(domain: resolvedID, key: "NSAppSleepDisabled", runner: context.runner)
            if cur != "1" && cur?.lowercased() != "true",
               !RuleHelpers.isPreferenceManagedByMDM(domain: resolvedID, key: "NSAppSleepDisabled", runner: context.runner) {
                appsToUpdate.append((app.name, resolvedID))
                cmds.append("defaults write \(resolvedID) NSAppSleepDisabled -bool true")
            }
        }
        let runningAIApps = RuleHelpers.runningProcesses(matchingNames: appsToUpdate.map(\.name) + ["ollama"], runner: context.runner)
        let runningNote = runningAIApps.isEmpty
            ? ""
            : " Running local AI process(es) detected (\(runningAIApps.joined(separator: ", "))) — restart them so env & App Nap changes take effect."
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would enable Ollama flash-attention/q8_0 KV cache and disable App Nap on \(appsToUpdate.count) local AI app(s).\(runningNote)",
                commands: cmds
            )
        }
        do {
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "local-ai-tuning",
                body: body,
                context: context,
                dryRun: false,
                records: &records
            )
            for app in appsToUpdate {
                let res = RuleHelpers.writeDefaultBool(
                    ruleID: metadata.id,
                    domain: app.bundleID,
                    key: "NSAppSleepDisabled",
                    value: true,
                    context: context,
                    dryRun: false,
                    records: &records
                )
                if !res.succeeded {
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "\(app.bundleID): \(res.stderr)")
                }
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured Ollama flash-attention + q8_0 KV cache" + (appsToUpdate.isEmpty ? "." : " and disabled App Nap on \(appsToUpdate.count) app(s).") + runningNote,
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}
