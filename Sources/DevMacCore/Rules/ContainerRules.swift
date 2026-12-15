import Foundation

public struct ContainerVMTMExclusionsRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "containers.vm-tm-exclusions",
        category: .containers,
        title: "Exclude container VM disk images from Time Machine snapshots",
        summary: "Prevents 20-100 GB Docker Desktop, OrbStack, Podman, and Colima sparse VM disks from pinning massive hourly APFS local snapshot deltas (tradeoff: ephemeral container volumes aren't backed up by TM).",
        module: .containers,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public static func detectContainerVMDirs(fs: FileSystemProviding) -> [String] {
        let candidates = [
            "~/Library/Containers/com.docker.docker/Data/vms",
            "~/Library/Group Containers/HUAQ24HBR6.dev.orbstack",
            "~/.local/share/containers/podman/machine",
            "~/.colima",
        ]
        return candidates.map { fs.expandTilde($0) }.filter { fs.isDirectory(atPath: $0) }
    }

    private func probeDirs(context: SettingContext) -> (dirs: [String], included: [String], unknown: [(path: String, reason: String)]) {
        let dirs = Self.detectContainerVMDirs(fs: context.fs)
        var included: [String] = []
        var unknown: [(String, String)] = []
        for d in dirs {
            switch RuleHelpers.probeTimeMachineExclusion(d, runner: context.runner) {
            case .excluded: break
            case .included: included.append(d)
            case .unknown(let err): unknown.append((d, err))
            }
        }
        return (dirs, included, unknown)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (dirs, missing, unknown) = probeDirs(context: context)
        if dirs.isEmpty {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "No Docker, OrbStack, Podman, or Colima VM disk directories detected.")
        }
        if missing.isEmpty && unknown.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "All \(dirs.count) detected container VM disk directory(s) excluded from Time Machine.")
        }
        if missing.isEmpty && !unknown.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Could not verify Time Machine status for \(unknown.count) container VM directory(s).",
                remediation: "Inspect `tmutil isexcluded` on the affected directories.",
                suggestedItems: unknown.map(\.path)
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "\(missing.count) of \(dirs.count) container VM disk directory(s) are still included in Time Machine local snapshots.",
            remediation: "Run `devmac apply --containers` to exclude container VM disks via `tmutil addexclusion`.",
            suggestedItems: missing
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let (dirs, missing, unknown) = probeDirs(context: context)
        if dirs.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "No container VM directories detected.")
        }
        if missing.isEmpty && unknown.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "All detected container VM directories already excluded from Time Machine.")
        }
        if missing.isEmpty && !unknown.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not verify prior Time Machine state for \(unknown.count) container VM directory(s); refusing to mutate without exact rollback state."
            )
        }
        let cmds = missing.map { "tmutil addexclusion \"\($0)\"" }
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would exclude \(missing.count) container VM disk directory(s) from Time Machine.",
                commands: cmds,
                suggestedItems: missing
            )
        }
        var excluded: [String] = []
        var errors: [String] = unknown.map { "\($0.path): prior TM state unknown (\($0.reason))" }
        for path in missing {
            let res = context.runner.run("/usr/bin/tmutil", ["addexclusion", path])
            if res.succeeded {
                excluded.append(path)
            } else {
                errors.append("\(path): \(res.stderr.isEmpty ? res.stdout : res.stderr)")
            }
        }
        if !excluded.isEmpty {
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .tmutilRemoveExclusions,
                summary: "Remove Time Machine exclusions from container VM disks",
                payload: ["paths": excluded.joined(separator: "\n")]
            ))
        }
        if !errors.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Excluded \(excluded.count) container VM dir(s), failed on \(errors.count): \(errors.joined(separator: "; "))",
                commands: cmds,
                suggestedItems: excluded
            )
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "Excluded \(excluded.count) container VM disk directory(s) from Time Machine.",
            commands: cmds,
            suggestedItems: excluded
        )
    }
}

public struct ContainerRuntimeAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "containers.runtime-audit",
        category: .containers,
        title: "Audit container runtime posture (VirtioFS, VM RAM budget & DOCKER_HOST conflicts)",
        summary: "Inspects Docker Desktop, OrbStack, Podman, Colima, and Apple `container` CLI for legacy FUSE mounts, over-allocated static VM RAM, and conflicting DOCKER_HOST sockets.",
        module: .containers,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        var detected: [String] = []
        var warnings: [String] = []

        let hasDockerApp = context.fs.isDirectory(atPath: "/Applications/Docker.app")
        let hasOrbStack = context.fs.isDirectory(atPath: "/Applications/OrbStack.app") || context.runner.which("orb") != nil
        let hasPodman = context.runner.which("podman") != nil
        let hasColima = context.runner.which("colima") != nil
        let hasAppleContainer = context.runner.which("container") != nil

        if hasDockerApp { detected.append("Docker Desktop") }
        if hasOrbStack { detected.append("OrbStack") }
        if hasPodman { detected.append("Podman") }
        if hasColima { detected.append("Colima") }
        if hasAppleContainer { detected.append("Apple container") }

        if detected.isEmpty {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "No container runtime detected.")
        }

        // Inspect Docker Desktop settings-store.json or settings.json for VirtioFS & VM RAM cap.
        let dockerSettingsCandidates = [
            context.fs.expandTilde("~/Library/Group Containers/group.com.docker/settings-store.json"),
            context.fs.expandTilde("~/Library/Group Containers/group.com.docker/settings.json"),
        ]
        for settingsPath in dockerSettingsCandidates {
            if let data = try? context.fs.readData(atPath: settingsPath),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let useVirtio = obj["UseVirtualizationFrameworkVirtioFS"] as? Bool, !useVirtio {
                    warnings.append("Docker Desktop is not using VirtioFS (legacy gRPC FUSE/osxfs severely slows bind-mounted builds)")
                } else if let useVirtioLower = obj["useVirtualizationFrameworkVirtioFS"] as? Bool, !useVirtioLower {
                    warnings.append("Docker Desktop is not using VirtioFS")
                }
                if let memMiB = (obj["MemoryMiB"] as? Int) ?? (obj["memoryMiB"] as? Int) {
                    let hostMiB = context.hardware.memoryGiB * 1024
                    if memMiB > hostMiB / 2 {
                        warnings.append("Docker Desktop static VM memory (\(memMiB / 1024) GiB) exceeds 50% of unified RAM (\(context.hardware.memoryGiB) GiB) — may starve parallel agents")
                    }
                }
                break
            }
        }

        // Check DOCKER_HOST mismatch between Podman and OrbStack/Docker
        if let dockerHost = context.fs.environmentVariable("DOCKER_HOST"), !dockerHost.isEmpty {
            if dockerHost.contains("podman") && hasOrbStack {
                warnings.append("DOCKER_HOST points to Podman (\(dockerHost)) while OrbStack is installed — `docker` CLI may target the wrong daemon unless `env -u DOCKER_HOST` is used")
            }
        } else if hasPodman && (hasOrbStack || hasDockerApp) {
            warnings.append("Both Podman and \(hasOrbStack ? "OrbStack" : "Docker Desktop") are installed — verify which daemon `DOCKER_HOST` targets")
        }

        // Cross-module host RAM budget check (Docker/Colima/Podman VM RAM + GPU wired cap + Gradle heap)
        let plannedGPU = context.enabledModules.contains(.localAI)
            ? context.hardware.recommendedGPUWiredLimitMiB(overrideGiB: context.gpuWiredLimitGiB)
            : nil
        let plannedGradle = context.enabledModules.contains(.jvmMobile)
            ? context.hardware.gradleHeapMiB(agentic: context.profile.includes(.agentic))
            : nil
        let memBudget = HostMemoryBudget.inspect(
            hardware: context.hardware,
            fs: context.fs,
            runner: context.runner,
            plannedGPUWiredLimitMiB: plannedGPU,
            plannedGradleHeapMiB: plannedGradle
        )
        if let budgetWarn = memBudget.warningSummary {
            warnings.append(budgetWarn)
        }

        if warnings.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Detected container runtime(s): \(detected.joined(separator: ", ")). No VirtioFS, VM RAM, or socket conflicts found."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Detected \(detected.joined(separator: ", ")) with \(warnings.count) posture warning(s).",
            remediation: "Enable Apple Virtualization + VirtioFS, keep static VM RAM <=50% of host RAM, and disambiguate DOCKER_HOST.",
            suggestedItems: warnings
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

public struct ContainerBuildKitEnvRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "containers.buildkit-env",
        category: .containers,
        title: "Enable BuildKit & Compose Bake defaults (DOCKER_BUILDKIT=1, COMPOSE_BAKE=1)",
        summary: "Enables parallel layer caching and BuildKit execution in container builds via managed shell env.",
        module: .containers,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let bk = RuleHelpers.isEnvConfigured(varName: "DOCKER_BUILDKIT", expectedSubstring: "1", section: "containers", context: context)
        let bake = RuleHelpers.isEnvConfigured(varName: "COMPOSE_BAKE", expectedSubstring: "1", section: "containers", context: context)
        if bk && bake {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "DOCKER_BUILDKIT=1 and COMPOSE_BAKE=1 are active.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "DOCKER_BUILDKIT / COMPOSE_BAKE env vars are not configured.",
            remediation: "Run `devmac apply --containers`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let body = """
        export DOCKER_BUILDKIT=1
        export COMPOSE_BAKE=1
        """
        do {
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "containers",
                body: body,
                context: context,
                dryRun: dryRun,
                records: &records
            )
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: dryRun ? .wouldApply : .applied,
                detail: dryRun ? "Would configure DOCKER_BUILDKIT=1 and COMPOSE_BAKE=1." : "Configured DOCKER_BUILDKIT=1 and COMPOSE_BAKE=1.",
                commands: ["export DOCKER_BUILDKIT=1 COMPOSE_BAKE=1"]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}
