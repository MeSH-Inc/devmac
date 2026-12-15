import Foundation
import Darwin

// MARK: - Weekly Disposable Cache-GC LaunchAgent (`--storage-gc`)

public struct StorageGCAgentRule: SettingRule {
    public static let agentLabel = "dev.devmac.storage-gc"
    public static let agentRelPath = "~/Library/LaunchAgents/dev.devmac.storage-gc.plist"
    public static let scriptRelPath = "~/.config/devmac/bin/devmac-gc.sh"
    public static let logRelPath = "~/.config/devmac/logs/gc.log"

    public let metadata = SettingMetadata(
        id: "storage.gc-agent",
        category: .storageGC,
        title: "Install weekly disposable cache-only pruning LaunchAgent (`devmac gc`)",
        summary: "Schedules Sunday 03:30 strictly disposable cache pruning (uv cache prune, pnpm store prune) logging to ~/.config/devmac/logs/gc.log. Never removes installed brew formulas, simulators, or source files.",
        module: .storageGC,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public static let maxLogBytes: Int = 1_048_576 // 1 MiB single-backup rotation cap

    public static func renderGCScript(logPath: String) -> String {
        let logLit = RuleHelpers.shellSingleQuoted(logPath)
        return """
        #!/usr/bin/env bash
        # Managed by devmac — strictly disposable cache-only weekly pruner
        # (Never deletes brew formulas, simulator devices, or source trees)
        set -u
        export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
        # Load managed devmac env so offloaded UV_CACHE_DIR (external APFS or ~/DevBuild.noindex) is respected.
        if [ -f "$HOME/.config/devmac/env.zsh" ]; then
          . "$HOME/.config/devmac/env.zsh" 2>/dev/null || true
        elif [ -f "$HOME/.config/devmac/env.sh" ]; then
          . "$HOME/.config/devmac/env.sh" 2>/dev/null || true
        elif [ -f "$HOME/.config/fish/conf.d/devmac.fish" ] && command -v fish >/dev/null 2>&1; then
          _devmac_uv="$(fish -c 'source "$HOME/.config/fish/conf.d/devmac.fish" 2>/dev/null; printf "%s" "$UV_CACHE_DIR"' 2>/dev/null || true)"
          [ -n "$_devmac_uv" ] && export UV_CACHE_DIR="$_devmac_uv"
          unset _devmac_uv
        fi
        LOG_FILE=\(logLit)
        mkdir -p "$(dirname "$LOG_FILE")"
        # Rotate log at 1 MiB (single backup) so gc.log never grows unbounded.
        if [ -f "$LOG_FILE" ]; then
          LOG_SIZE="$(wc -c < "$LOG_FILE" 2>/dev/null | tr -d '[:space:]')"
          if [ -n "$LOG_SIZE" ] && [ "$LOG_SIZE" -ge \(maxLogBytes) ] 2>/dev/null; then
            mv -f "$LOG_FILE" "${LOG_FILE}.1"
          fi
        fi
        RC=0
        {
          echo "=== devmac storage-gc run $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="
          if command -v uv >/dev/null 2>&1; then
            if /usr/bin/pgrep -x uv >/dev/null 2>&1; then
              echo "Skipped uv cache prune: active uv process detected"
            else
              uv cache prune || RC=1
            fi
          fi
          if command -v pnpm >/dev/null 2>&1; then
            if /usr/bin/pgrep -x pnpm >/dev/null 2>&1; then
              echo "Skipped pnpm store prune: active pnpm process detected"
            else
              pnpm store prune || RC=1
            fi
          fi
          echo "=== done (rc=$RC) ==="
        } >> "$LOG_FILE" 2>&1
        exit "$RC"
        """
    }

    public static func renderLaunchAgentPlist(scriptPath: String, logPath: String) throws -> String {
        try RuleHelpers.encodeXMLPlist([
            "Label": agentLabel,
            "ProgramArguments": ["/bin/bash", scriptPath],
            "StartCalendarInterval": [
                "Weekday": 0,
                "Hour": 3,
                "Minute": 30,
            ],
            "LowPriorityIO": true,
            "ProcessType": "Background",
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ])
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let plistPath = context.fs.expandTilde(Self.agentRelPath)
        let scriptPath = context.fs.expandTilde(Self.scriptRelPath)
        let logPath = context.fs.expandTilde(Self.logRelPath)
        let logDir = URL(fileURLWithPath: logPath).deletingLastPathComponent().path
        let expectedScript = Self.renderGCScript(logPath: logPath) + "\n"
        let expectedPlist = try? Self.renderLaunchAgentPlist(scriptPath: scriptPath, logPath: logPath)
        let scriptMatches = (try? context.fs.readString(atPath: scriptPath)) == expectedScript
        let plistMatches = expectedPlist != nil && (try? context.fs.readString(atPath: plistPath)) == expectedPlist
        let loaded = context.runner.run("/bin/launchctl", ["print", "gui/\(getuid())/\(Self.agentLabel)"]).succeeded
        if scriptMatches && plistMatches && context.fs.isDirectory(atPath: logDir) && loaded {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Weekly disposable cache-GC LaunchAgent installed and loaded at \(plistPath) (logs: \(logPath))."
            )
        }
        let reason: String
        if scriptMatches && plistMatches && !loaded {
            reason = "Weekly disposable cache-GC LaunchAgent plist exists, but `\(Self.agentLabel)` is not loaded in launchd."
        } else {
            reason = "Weekly disposable cache-GC LaunchAgent is not installed or needs update."
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: reason,
            remediation: "Run `devmac apply --storage-gc` (or run on demand via `devmac gc --dry-run`)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let plistPath = context.fs.expandTilde(Self.agentRelPath)
        let scriptPath = context.fs.expandTilde(Self.scriptRelPath)
        let logPath = context.fs.expandTilde(Self.logRelPath)
        let logDir = URL(fileURLWithPath: logPath).deletingLastPathComponent().path
        let expectedScript = Self.renderGCScript(logPath: logPath) + "\n"
        let cmds = [
            "mkdir -p \"\(logDir)\"",
            "Write disposable cache-pruner script at \(scriptPath) (0755)",
            "Install and bootstrap weekly LaunchAgent at \(plistPath) (Sunday 03:30, LowPriorityIO=true)",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would install weekly disposable cache-only pruning LaunchAgent logging to \(logPath).",
                commands: cmds
            )
        }
        do {
            if !context.fs.isDirectory(atPath: logDir) {
                try context.fs.createDirectory(atPath: logDir)
                records.append(RevertRecord(
                    ruleID: metadata.id,
                    kind: .removeDirectoryIfEmpty,
                    summary: "Remove \(logDir) if empty",
                    payload: ["path": logDir]
                ))
            }

            if (try? context.fs.readString(atPath: scriptPath)) != expectedScript {
                try RuleHelpers.writeManagedFile(
                    ruleID: metadata.id,
                    path: scriptPath,
                    content: expectedScript,
                    posixPermissions: 0o755,
                    extraPayload: ["dependsOnRuleAgent": "true"],
                    summary: "Restore or remove \(scriptPath)",
                    context: context,
                    records: &records
                )
            }

            let uid = getuid()
            let plistXML = try Self.renderLaunchAgentPlist(scriptPath: scriptPath, logPath: logPath)
            let plistChanged = (try? context.fs.readString(atPath: plistPath)) != plistXML
            let priorLoaded = context.runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(Self.agentLabel)"]).succeeded
            let needsBootstrap = plistChanged || !priorLoaded

            if plistChanged || needsBootstrap {
                let wasSymlink = context.fs.isSymlink(atPath: plistPath)
                let existed = context.fs.fileExists(atPath: plistPath)
                let resolvedTarget = wasSymlink ? context.fs.resolveSymlinkTarget(atPath: plistPath) : plistPath
                let priorMode = existed ? context.fs.posixPermissions(atPath: resolvedTarget) : nil
                var agentPayload: [String: String] = [
                    "path": plistPath,
                    "label": Self.agentLabel,
                    "existed": existed ? "true" : "false",
                    "priorLoaded": priorLoaded ? "true" : "false",
                    "fileChanged": plistChanged ? "true" : "false",
                    "bootstrapPerformed": needsBootstrap ? "true" : "false",
                    "manageFile": "true",
                ]
                if wasSymlink && !existed {
                    agentPayload["wasDanglingSymlink"] = "true"
                    agentPayload["resolvedTargetPath"] = resolvedTarget
                }
                if let priorMode {
                    agentPayload["posixPermissions"] = String(format: "%04o", priorMode)
                }
                if plistChanged {
                    let intendedSHA = RuleHelpers.sha256Hex(of: Data(plistXML.utf8))
                    agentPayload["postApplySHA256"] = intendedSHA
                    if existed {
                        try RuleHelpers.ensureBackupDirectory(context: context)
                        let backupPath = "\(context.backupDirectory)/\(Self.agentLabel).plist.bak"
                        let priorData = try context.fs.readData(atPath: plistPath)
                        try context.fs.writeData(priorData, toPath: backupPath)
                        agentPayload["backupPath"] = backupPath
                        agentPayload["backupSHA256"] = RuleHelpers.sha256Hex(of: priorData)
                    }
                    let agentRecIdx = records.count
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .launchAgentRemove,
                        summary: "Unload and restore or remove \(plistPath)",
                        payload: agentPayload
                    ))
                    do {
                        try context.persistRecords(records)
                    } catch {
                        records.remove(at: agentRecIdx)
                        throw error
                    }
                    do {
                        try context.fs.writeString(plistXML, toPath: plistPath, posixPermissions: priorMode)
                    } catch {
                        records.remove(at: agentRecIdx)
                        try? context.persistRecords(records)
                        throw error
                    }
                    let postData = (try? context.fs.readData(atPath: plistPath)) ?? Data(plistXML.utf8)
                    let postSHA = RuleHelpers.sha256Hex(of: postData)
                    if postSHA != intendedSHA {
                        records[agentRecIdx].payload["postApplySHA256"] = postSHA
                        try context.persistRecords(records)
                    }
                } else {
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .launchAgentRemove,
                        summary: "Unload LaunchAgent \(Self.agentLabel)",
                        payload: agentPayload
                    ))
                    try context.persistRecords(records)
                }

                _ = context.runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(Self.agentLabel)"])
                let boot = context.runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                guard boot.succeeded else {
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Configured \(plistPath) (recorded in receipt), but launchctl bootstrap failed: \(boot.stderr.isEmpty ? boot.stdout : boot.stderr)"
                    )
                }
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Installed weekly disposable cache-GC LaunchAgent at \(plistPath).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

// MARK: - Read-Only Disk Audit Engine (`devmac disk-audit`)

public struct DiskCategoryUsage: Codable, Sendable, Equatable {
    public let label: String
    public let path: String
    public let sizeKiB: Int64
    public let cleanupHint: String
    public let isPartial: Bool

    public var sizeGiB: Double {
        Double(sizeKiB) / (1024.0 * 1024.0)
    }

    public init(label: String, path: String, sizeKiB: Int64, cleanupHint: String, isPartial: Bool = false) {
        self.label = label
        self.path = path
        self.sizeKiB = sizeKiB
        self.cleanupHint = cleanupHint
        self.isPartial = isPartial
    }
}

public struct DiskAuditReport: Codable, Sendable, Equatable {
    public let bootVolumeFreeGiB: Int
    public let bootVolumeTotalGiB: Int
    public let bootVolumeFreePercent: Double
    public let lowHeadroomWarning: Bool
    /// `nil` when `tmutil listlocalsnapshots /` failed so callers distinguish unknown from 0 snapshots.
    public let localSnapshotCount: Int?
    public let localSnapshots: [String]
    public let snapshotProbeFailed: Bool
    public let categories: [DiskCategoryUsage]
    /// Sum of non-overlapping root directories (avoids double-counting nested subdirs like ~/.cache/huggingface inside ~/.cache).
    public let totalScannedKiB: Int64

    public var totalScannedGiB: Double {
        Double(totalScannedKiB) / (1024.0 * 1024.0)
    }
}

public enum DiskAuditEngine {
    private static let scanTargets: [(label: String, rawPath: String, hint: String)] = [
        ("Xcode DerivedData", "~/Library/Developer/Xcode/DerivedData", "Relocate via `devmac apply --xcode` or remove stale project subfolders"),
        ("CoreSimulator", "~/Library/Developer/CoreSimulator", "Prune unavailable devices via `devmac gc --apply --include-extended`"),
        ("iOS DeviceSupport", "~/Library/Developer/Xcode/iOS DeviceSupport", "Remove obsolete iOS version folders"),
        ("DevBuild.noindex (local)", "~/DevBuild.noindex", "Clean stale project builds or offload via `--ext-volume /Volumes/<APFS>`"),
        ("Cargo registry & cache", "~/.cargo", "Cargo 1.88+ auto-GC cleans stale crates; run `cargo sweep` inside a Cargo workspace if needed"),
        ("Rustup toolchains", "~/.rustup", "Remove old toolchains via `rustup toolchain list` / `rustup toolchain uninstall`"),
        ("uv Python cache", "~/Library/Caches/uv", "Prune via `uv cache prune`"),
        ("XDG cache (~/.cache)", "~/.cache", "Prune via `devmac gc --apply`"),
        ("Homebrew cache", "~/Library/Caches/Homebrew", "Prune via `devmac gc --apply --include-extended`"),
        ("Playwright browsers", "~/Library/Caches/ms-playwright", "Share across agents via `devmac apply --caches`"),
        ("npm cache", "~/.npm", "Prune via `npm cache clean --force`"),
        ("pnpm store", "~/.pnpm-store", "Prune via `pnpm store prune`"),
        ("Go module cache", "~/go/pkg", "Prune via `go clean -modcache`"),
        ("Gradle cache", "~/.gradle", "Prune stale wrapper/build caches"),
        ("Android AVDs", "~/.android/avd", "Delete unused emulator AVDs or offload via `--jvm-mobile --ext-volume`"),
        ("Docker Desktop VMs", "~/Library/Containers/com.docker.docker/Data/vms", "Run `docker system prune` and exclude from Time Machine (`--containers`)"),
        ("OrbStack data", "~/Library/Group Containers/HUAQ24HBR6.dev.orbstack", "Prune unused containers/images via `docker system prune`"),
        ("Podman machine", "~/.local/share/containers/podman/machine", "Prune via `podman system prune`"),
        ("Ollama models", "~/.ollama/models", "Offload to external APFS via `devmac apply --local-ai --ext-volume`"),
        ("Hugging Face cache", "~/.cache/huggingface", "Offload hub weights via `devmac apply --local-ai --ext-volume` (counted inside ~/.cache total)"),
    ]

    public static func measureDirectoryKiBWithStatus(atPath path: String, runner: CommandRunner) -> (kib: Int64, isPartial: Bool)? {
        // Large build/cache trees routinely take >15s for `du -Hsk`; never enforce the default 15s cap here.
        // `-H` follows top-level symlinked cache roots without traversing nested symlinks.
        // Even when `du` exits 1 due to partial `Permission denied` on TCC-protected subfolders, stdout still prints the scanned total.
        let res = runner.run("/usr/bin/du", arguments: ["-Hsk", path], environment: nil, timeoutSeconds: nil)
        for line in res.stdout.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace }).first,
               let kib = Int64(firstToken) {
                return (kib, !res.succeeded)
            }
        }
        return nil
    }

    public static func measureDirectoryKiB(atPath path: String, runner: CommandRunner) -> Int64? {
        measureDirectoryKiBWithStatus(atPath: path, runner: runner)?.kib
    }

    public static func run(fs: FileSystemProviding, runner: CommandRunner) -> DiskAuditReport {
        let bootVol = VolumeInspector.inspectVolume(atPath: "/", runner: runner, fs: fs)
        let freeGiB = bootVol?.freeGiB ?? 0
        let totalGiB = bootVol?.totalGiB ?? 0
        let freePct = bootVol?.freePercent ?? 0
        let lowHeadroom = totalGiB > 0 && freePct < 15.0

        let snapRes = runner.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"])
        let snapshotProbeFailed = !snapRes.succeeded
        let snapshots = snapRes.succeeded
            ? snapRes.stdout.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.hasPrefix("com.apple.TimeMachine.") }
            : []

        var categories: [DiskCategoryUsage] = []
        var canonicalByPath: [String: String] = [:]
        var seenCanonical = Set<String>()
        for target in scanTargets {
            let expanded = fs.expandTilde(target.rawPath)
            guard fs.isDirectory(atPath: expanded) else { continue }
            let canonical = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
            guard seenCanonical.insert(canonical).inserted else { continue }
            if let measured = measureDirectoryKiBWithStatus(atPath: expanded, runner: runner), measured.kib > 0 {
                canonicalByPath[expanded] = canonical
                categories.append(DiskCategoryUsage(
                    label: target.label,
                    path: expanded,
                    sizeKiB: measured.kib,
                    cleanupHint: target.hint,
                    isPartial: measured.isPartial
                ))
            }
        }

        categories.sort { $0.sizeKiB > $1.sizeKiB }

        // Sum only non-overlapping canonical roots so nested or symlinked directories (e.g., ~/.cache/huggingface inside ~/.cache) are never double-counted.
        let allCanonical = categories.map { canonicalByPath[$0.path] ?? $0.path }
        let totalKiB = categories.reduce(Int64(0)) { acc, item in
            let itemCanonical = canonicalByPath[item.path] ?? item.path
            let hasScannedAncestor = allCanonical.contains { other in
                other != itemCanonical && itemCanonical.hasPrefix(other.hasSuffix("/") ? other : other + "/")
            }
            return hasScannedAncestor ? acc : acc + item.sizeKiB
        }

        return DiskAuditReport(
            bootVolumeFreeGiB: freeGiB,
            bootVolumeTotalGiB: totalGiB,
            bootVolumeFreePercent: freePct,
            lowHeadroomWarning: lowHeadroom,
            localSnapshotCount: snapshotProbeFailed ? nil : snapshots.count,
            localSnapshots: snapshots,
            snapshotProbeFailed: snapshotProbeFailed,
            categories: categories,
            totalScannedKiB: totalKiB
        )
    }
}

// MARK: - On-Demand Disposable Cache Pruner (`devmac gc [--dry-run|--apply] [--include-extended]`)

public struct GCTaskResult: Codable, Sendable, Equatable {
    public let name: String
    public let command: String
    public let status: String // "would-run", "ran", "failed", "skipped"
    public let detail: String
}

public struct GCRunSummary: Codable, Sendable, Equatable {
    public let dryRun: Bool
    public let includeExtended: Bool
    public let logPath: String
    public let tasks: [GCTaskResult]
}

public enum StorageGCManager {
    /// Runs strictly disposable cache pruners by default (`uv`, `pnpm`).
    /// Pass `includeExtended: true` (`--include-extended`) to also run `brew cleanup --prune=14` and `xcrun simctl delete unavailable`.
    public static func run(fs: FileSystemProviding, runner: CommandRunner, dryRun: Bool, includeExtended: Bool = false) -> GCRunSummary {
        let logPath = fs.expandTilde(StorageGCAgentRule.logRelPath)
        var tasks: [GCTaskResult] = []

        let activeProcs = Set(RuleHelpers.runningProcesses(matchingNames: ["uv", "pnpm", "brew"], runner: runner))

        func handle(name: String, binary: String, args: [String], conflictProcess: String? = nil, extraCheck: Bool = true) {
            guard extraCheck, let binPath = runner.which(binary) else { return }
            let cmdStr = ([binary] + args).joined(separator: " ")
            let busy = conflictProcess.map { activeProcs.contains($0) } ?? false
            if dryRun {
                let busyNote = busy ? " Note: active `\(conflictProcess!)` process detected — live run will skip until idle." : ""
                tasks.append(GCTaskResult(name: name, command: cmdStr, status: "would-run", detail: "Ready (pass `--apply` to run).\(busyNote)"))
                return
            }
            if busy {
                tasks.append(GCTaskResult(
                    name: name,
                    command: cmdStr,
                    status: "skipped",
                    detail: "Skipped while active `\(conflictProcess!)` process is running; re-run when idle."
                ))
                return
            }
            // Cache pruning can legitimately take minutes on large stores; never kill at the 15s default timeout.
            let res = runner.run(binPath, arguments: args, environment: nil, timeoutSeconds: nil)
            let out = (res.stdout + "\n" + res.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = out.components(separatedBy: .newlines).suffix(2).joined(separator: " | ")
            tasks.append(GCTaskResult(
                name: name,
                command: cmdStr,
                status: res.succeeded ? "ran" : "failed",
                detail: snippet.isEmpty ? (res.succeeded ? "Completed cleanly." : "Exited \(res.exitCode).") : snippet
            ))
        }

        // Strictly disposable cache pruners (safe for unattended/default GC)
        handle(name: "uv Python cache", binary: "uv", args: ["cache", "prune"], conflictProcess: "uv")
        handle(name: "pnpm store unreferenced packages", binary: "pnpm", args: ["store", "prune"], conflictProcess: "pnpm")

        // Extended operations (removes outdated Homebrew formula versions / unavailable simulator device state) — explicit opt-in only!
        if includeExtended {
            handle(name: "Homebrew cleanup (outdated formulas & >14d downloads)", binary: "brew", args: ["cleanup", "--prune=14"], conflictProcess: "brew")
            handle(name: "Unavailable Xcode simulator devices", binary: "xcrun", args: ["simctl", "delete", "unavailable"], extraCheck: fs.isDirectory(atPath: "/Applications/Xcode.app"))
        }

        if !dryRun && !tasks.isEmpty {
            let iso = ISO8601DateFormatter().string(from: Date())
            var entry = "=== devmac gc (\(iso)) ===\n"
            for t in tasks {
                entry += "[\(t.status)] \(t.name): \(t.command) -> \(t.detail)\n"
            }
            let existingData = (try? fs.readData(atPath: logPath)) ?? Data()
            if existingData.count >= StorageGCAgentRule.maxLogBytes {
                try? fs.writeData(existingData, toPath: "\(logPath).1")
                try? fs.writeString(entry, toPath: logPath)
            } else {
                let existing = String(data: existingData, encoding: .utf8) ?? ""
                try? fs.writeString(existing + entry, toPath: logPath)
            }
        }

        return GCRunSummary(dryRun: dryRun, includeExtended: includeExtended, logPath: logPath, tasks: tasks)
    }
}
