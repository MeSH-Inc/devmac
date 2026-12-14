import Foundation
import Darwin

/// Shared external APFS SSD preparation rule (`ext.volume-prep`) used by all offload packs
/// (`--rust`, `--xcode`, `--caches`, `--local-ai`, `--jvm-mobile`, `--agent-budget`).
public struct ExternalVolumePrepRule: SettingRule {
    public static let subdirs = [
        "devmac-build.noindex",
        "devmac-cache.noindex",
        "devmac-models.noindex",
        "devmac-worktrees.noindex",
    ]

    public let metadata = SettingMetadata(
        id: "ext.volume-prep",
        category: .externalOffload,
        title: "Prepare shared external APFS SSD (.noindex layout, Spotlight off, TM excluded)",
        summary: "Validates writable external APFS (>=10 GiB free, rejects ExFAT/FAT32/NTFS & internal disks), creates .noindex roots for builds/caches/models/worktrees, disables Spotlight, and excludes the volume from Time Machine.",
        module: .extVolume,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    private enum ProbeState {
        case enabled
        case disabled
        case unknown(String)
    }

    private func probeSpotlight(_ mountPoint: String, runner: CommandRunner) -> ProbeState {
        let res = runner.run("/usr/bin/mdutil", ["-s", mountPoint])
        guard res.succeeded else { return .unknown(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let lower = res.stdout.lowercased()
        if lower.contains("indexing disabled") { return .disabled }
        if lower.contains("indexing enabled") { return .enabled }
        return .unknown(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func probeTMExclusion(_ mountPoint: String, runner: CommandRunner) -> ProbeState {
        let res = runner.run("/usr/bin/tmutil", ["isexcluded", mountPoint])
        guard res.succeeded else { return .unknown(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if res.stdout.contains("[Excluded]") { return .disabled }
        if res.stdout.contains("[Included]") { return .enabled }
        return .unknown(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let volPath = context.externalVolumePath else {
            return AuditReportItem(
                metadata: metadata,
                status: .notApplicable,
                detail: "No external APFS volume configured (pass --ext-volume /Volumes/<name>)."
            )
        }
        switch VolumeInspector.validateForRustBuilds(atPath: volPath, runner: context.runner, fs: context.fs) {
        case .rejected(let reason, _):
            return AuditReportItem(
                metadata: metadata,
                status: .error,
                detail: reason,
                remediation: "Format external offload SSD as APFS (not ExFAT) and ensure it is mounted and writable."
            )
        case .valid(let info):
            let missingDirs = Self.subdirs.filter { !context.fs.isDirectory(atPath: "\(info.mountPoint)/\($0)") }
            let spotState = probeSpotlight(info.mountPoint, runner: context.runner)
            let tmState = probeTMExclusion(info.mountPoint, runner: context.runner)

            var gaps: [String] = []
            if !missingDirs.isEmpty { gaps.append("create \(missingDirs.joined(separator: ", "))") }
            switch spotState {
            case .disabled: break
            case .enabled: gaps.append("disable Spotlight (mdutil -i off)")
            case .unknown(let msg): gaps.append("Spotlight status unknown (\(msg))")
            }
            switch tmState {
            case .disabled: break
            case .enabled: gaps.append("exclude from Time Machine (tmutil addexclusion -v)")
            case .unknown(let msg): gaps.append("Time Machine exclusion status unknown (\(msg))")
            }

            if gaps.isEmpty {
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) is prepared with all .noindex roots, Spotlight off, and Time Machine excluded."
                )
            }
            return AuditReportItem(
                metadata: metadata,
                status: .needsAction,
                detail: "APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) needs: \(gaps.joined(separator: ", ")).",
                remediation: "Run `devmac apply --ext-volume \"\(info.mountPoint)\"`."
            )
        }
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard let volPath = context.externalVolumePath else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "External APFS volume not configured.")
        }
        switch VolumeInspector.validateForRustBuilds(atPath: volPath, runner: context.runner, fs: context.fs) {
        case .rejected(let reason, _):
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
        case .valid(let info):
            let missingDirs = Self.subdirs
                .map { "\(info.mountPoint)/\($0)" }
                .filter { !context.fs.isDirectory(atPath: $0) }
            let spotState = probeSpotlight(info.mountPoint, runner: context.runner)
            let tmState = probeTMExclusion(info.mountPoint, runner: context.runner)
            let needsSpotlightOff: Bool
            switch spotState {
            case .disabled: needsSpotlightOff = false
            case .enabled, .unknown: needsSpotlightOff = true
            }
            let needsTMExclusion: Bool
            switch tmState {
            case .disabled: needsTMExclusion = false
            case .enabled, .unknown: needsTMExclusion = true
            }

            if missingDirs.isEmpty && !needsSpotlightOff && !needsTMExclusion {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .alreadyConfigured,
                    detail: "External APFS volume '\(info.volumeName)' is already prepared."
                )
            }

            var cmds: [String] = []
            if !missingDirs.isEmpty {
                let quoted = missingDirs.map { "\"\($0)\"" }.joined(separator: " ")
                cmds.append("mkdir -p \(quoted)")
            }
            if needsSpotlightOff {
                cmds.append("sudo mdutil -i off \"\(info.mountPoint)\"")
            }
            if needsTMExclusion {
                cmds.append("sudo tmutil addexclusion -v \"\(info.mountPoint)\"")
            }

            if dryRun {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .wouldApply,
                    detail: "Would prepare shared APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) with .noindex roots, Spotlight off, and TM exclusion.",
                    commands: cmds
                )
            }

            do {
                for dir in missingDirs {
                    try context.fs.createDirectory(atPath: dir)
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .removeDirectoryIfEmpty,
                        summary: "Remove \(dir) if empty",
                        payload: ["path": dir]
                    ))
                }
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }

            var failures: [String] = []
            var skippedSudoNotes: [String] = []

            if needsSpotlightOff {
                if context.allowSudo {
                    let res = context.runner.runSudo("/usr/bin/mdutil", ["-i", "off", info.mountPoint])
                    if res.succeeded {
                        var payload: [String: String] = ["volume": info.mountPoint, "priorState": "on"]
                        if let uuid = info.volumeUUID { payload["volumeUUID"] = uuid }
                        records.append(RevertRecord(
                            ruleID: metadata.id,
                            kind: .mdutilRestore,
                            summary: "Re-enable Spotlight on \(info.mountPoint)",
                            payload: payload
                        ))
                    } else {
                        failures.append("mdutil failed: \(res.stderr.isEmpty ? res.stdout : res.stderr)")
                    }
                } else {
                    skippedSudoNotes.append("skipped mdutil (--no-sudo)")
                }
            }

            if needsTMExclusion {
                if context.allowSudo {
                    let res = context.runner.runSudo("/usr/bin/tmutil", ["addexclusion", "-v", info.mountPoint])
                    if res.succeeded {
                        var payload: [String: String] = ["volume": info.mountPoint]
                        if let uuid = info.volumeUUID { payload["volumeUUID"] = uuid }
                        records.append(RevertRecord(
                            ruleID: metadata.id,
                            kind: .tmutilRemoveVolumeExclusion,
                            summary: "Remove Time Machine volume exclusion on \(info.mountPoint)",
                            payload: payload
                        ))
                    } else {
                        failures.append("tmutil -v failed (requires root + Full Disk Access on macOS): \(res.stderr.isEmpty ? res.stdout : res.stderr)")
                    }
                } else {
                    skippedSudoNotes.append("skipped tmutil -v (--no-sudo)")
                }
            }

            if !failures.isEmpty {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Partial failure preparing '\(info.volumeName)': \(failures.joined(separator: "; "))",
                    commands: cmds
                )
            }

            let suffix = skippedSudoNotes.isEmpty ? "" : " (notes: \(skippedSudoNotes.joined(separator: "; ")))"
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Prepared shared APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) for offload packs\(suffix).",
                commands: cmds
            )
        }
    }
}

// MARK: - Unified External APFS Offload Lifecycle (`devmac ext status|pause|resume`)

public enum ExternalBindingState: String, Codable, Sendable {
    case externalMounted = "external (mounted)"
    case externalUnmounted = "external (UNMOUNTED)"
    case pausedLocal = "paused (local fallback)"
    case autoFallbackEnv = "mount-aware env (auto-fallback)"
    case localOnly = "local"
}

public struct ExternalBindingStatus: Codable, Sendable, Equatable {
    public let name: String
    public let activePath: String
    public let pausedExternalPath: String?
    public let state: ExternalBindingState

    public init(name: String, activePath: String, pausedExternalPath: String? = nil, state: ExternalBindingState) {
        self.name = name
        self.activePath = activePath
        self.pausedExternalPath = pausedExternalPath
        self.state = state
    }
}

public struct ExternalOffloadStatus: Codable, Sendable, Equatable {
    public let configuredVolume: String?
    public let volumeMounted: Bool
    public let isPaused: Bool
    public let bindings: [ExternalBindingStatus]
}

public struct ExternalPausedState: Codable, Sendable, Equatable {
    public var volumePath: String?
    public var volumeUUIDs: [String: String]
    public var cargoBuildDir: String?
    public var cargoTargetDir: String?
    public var xcodeDerivedData: String?
    public var sccacheDir: String?
    public var goCache: String?
    public var goModCache: String?
    public var pausedAtISO8601: String

    public init(
        volumePath: String? = nil,
        volumeUUIDs: [String: String] = [:],
        cargoBuildDir: String? = nil,
        cargoTargetDir: String? = nil,
        xcodeDerivedData: String? = nil,
        sccacheDir: String? = nil,
        goCache: String? = nil,
        goModCache: String? = nil,
        pausedAtISO8601: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.volumePath = volumePath
        self.volumeUUIDs = volumeUUIDs
        self.cargoBuildDir = cargoBuildDir
        self.cargoTargetDir = cargoTargetDir
        self.xcodeDerivedData = xcodeDerivedData
        self.sccacheDir = sccacheDir
        self.goCache = goCache
        self.goModCache = goModCache
        self.pausedAtISO8601 = pausedAtISO8601
    }

    public var isEmpty: Bool {
        cargoBuildDir == nil && cargoTargetDir == nil && xcodeDerivedData == nil && sccacheDir == nil && goCache == nil && goModCache == nil
    }
}

public struct ExternalTransitionResult: Codable, Sendable, Equatable {
    public let dryRun: Bool
    public let action: String
    public let succeeded: Bool
    public let changedBindings: [String]
    public let failedBindings: [String]
    public let notes: [String]
    public let message: String
}

public enum ExternalOffloadManager {
    public static func pausedStatePath(fs: FileSystemProviding) -> String {
        fs.expandTilde("~/.config/devmac/ext-paused-state.json")
    }

    private static func volumeRoot(from path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let comps = path.split(separator: "/")
        guard comps.count >= 2 else { return nil }
        return "/Volumes/\(comps[1])"
    }

    public static func loadPausedState(fs: FileSystemProviding) -> ExternalPausedState? {
        let path = pausedStatePath(fs: fs)
        guard let data = try? fs.readData(atPath: path) else { return nil }
        return try? JSONDecoder().decode(ExternalPausedState.self, from: data)
    }

    private static func savePausedState(_ state: ExternalPausedState, fs: FileSystemProviding) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try fs.writeData(data, toPath: pausedStatePath(fs: fs))
    }

    private static func extractPlistEnvValue(key: String, from plistText: String) -> String? {
        guard let data = plistText.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let env = plist["EnvironmentVariables"] as? [String: Any],
              let val = env[key] as? String else {
            return nil
        }
        return val
    }

    /// Replaces a Cargo TOML string assignment (`key = "..."` or `key="..."`) safely regardless of whitespace.
    private static func replaceCargoStringSetting(key: String, newValue: String, in toml: String) -> (updated: String, changed: Bool) {
        let pattern = #"(?m)^(\s*\#(key)\s*=\s*)"([^"\\]*(?:\\.[^"\\]*)*)""#.replacingOccurrences(of: #"\#(key)"#, with: NSRegularExpression.escapedPattern(for: key))
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: toml, range: NSRange(toml.startIndex..., in: toml)),
              let fullRange = Range(match.range, in: toml),
              let prefixRange = Range(match.range(at: 1), in: toml) else {
            return (toml, false)
        }
        let replacement = String(toml[prefixRange]) + RuleHelpers.tomlBasicString(newValue)
        var updated = toml
        updated.replaceSubrange(fullRange, with: replacement)
        return (updated, updated != toml)
    }

    private static func extractCargoStringSetting(key: String, from toml: String) -> String? {
        for rawLine in toml.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(key) else { continue }
            let afterKey = trimmed.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            guard afterKey.hasPrefix("=") else { continue }
            if let firstQuote = afterKey.firstIndex(of: "\""),
               let lastQuote = afterKey.lastIndex(of: "\""),
               firstQuote < lastQuote {
                return String(afterKey[afterKey.index(after: firstQuote)..<lastQuote])
            }
        }
        return nil
    }

    public static func status(fs: FileSystemProviding, runner: CommandRunner) -> ExternalOffloadStatus {
        let manifest = try? HostManifestStore(fs: fs).load()
        let paused = loadPausedState(fs: fs)
        var bindings: [ExternalBindingStatus] = []
        var detectedVolume = manifest?.externalVolumePath ?? paused?.volumePath

        // 1. Cargo build-dir / target-dir
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        if let toml = try? fs.readString(atPath: cargoPath) {
            if let buildDir = extractCargoStringSetting(key: "build-dir", from: toml) {
                if let vol = volumeRoot(from: buildDir) {
                    detectedVolume = detectedVolume ?? vol
                    bindings.append(ExternalBindingStatus(
                        name: "Cargo build-dir",
                        activePath: buildDir,
                        state: fs.isDirectory(atPath: vol) ? .externalMounted : .externalUnmounted
                    ))
                } else if let saved = paused?.cargoBuildDir {
                    detectedVolume = detectedVolume ?? volumeRoot(from: saved)
                    bindings.append(ExternalBindingStatus(
                        name: "Cargo build-dir",
                        activePath: buildDir,
                        pausedExternalPath: saved,
                        state: .pausedLocal
                    ))
                } else {
                    bindings.append(ExternalBindingStatus(name: "Cargo build-dir", activePath: buildDir, state: .localOnly))
                }
            }
            if let targetDir = extractCargoStringSetting(key: "target-dir", from: toml) {
                if let vol = volumeRoot(from: targetDir) {
                    detectedVolume = detectedVolume ?? vol
                    bindings.append(ExternalBindingStatus(
                        name: "Cargo target-dir",
                        activePath: targetDir,
                        state: fs.isDirectory(atPath: vol) ? .externalMounted : .externalUnmounted
                    ))
                } else if let saved = paused?.cargoTargetDir {
                    detectedVolume = detectedVolume ?? volumeRoot(from: saved)
                    bindings.append(ExternalBindingStatus(
                        name: "Cargo target-dir",
                        activePath: targetDir,
                        pausedExternalPath: saved,
                        state: .pausedLocal
                    ))
                }
            }
        }

        // 2. Xcode DerivedData
        if let derived = RuleHelpers.readDefault(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner),
           !derived.isEmpty {
            if let vol = volumeRoot(from: derived) {
                detectedVolume = detectedVolume ?? vol
                bindings.append(ExternalBindingStatus(
                    name: "Xcode DerivedData",
                    activePath: derived,
                    state: fs.isDirectory(atPath: vol) ? .externalMounted : .externalUnmounted
                ))
            } else if let saved = paused?.xcodeDerivedData {
                detectedVolume = detectedVolume ?? volumeRoot(from: saved)
                bindings.append(ExternalBindingStatus(
                    name: "Xcode DerivedData",
                    activePath: derived,
                    pausedExternalPath: saved,
                    state: .pausedLocal
                ))
            } else {
                bindings.append(ExternalBindingStatus(name: "Xcode DerivedData", activePath: derived, state: .localOnly))
            }
        }

        // 3. sccache LaunchAgent
        let sccachePlistPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        if let plist = try? fs.readString(atPath: sccachePlistPath),
           let dir = extractPlistEnvValue(key: "SCCACHE_DIR", from: plist) {
            if let vol = volumeRoot(from: dir) {
                detectedVolume = detectedVolume ?? vol
                bindings.append(ExternalBindingStatus(
                    name: "sccache LaunchAgent",
                    activePath: dir,
                    state: fs.isDirectory(atPath: vol) ? .externalMounted : .externalUnmounted
                ))
            } else if let saved = paused?.sccacheDir {
                detectedVolume = detectedVolume ?? volumeRoot(from: saved)
                bindings.append(ExternalBindingStatus(
                    name: "sccache LaunchAgent",
                    activePath: dir,
                    pausedExternalPath: saved,
                    state: .pausedLocal
                ))
            } else {
                bindings.append(ExternalBindingStatus(name: "sccache LaunchAgent", activePath: dir, state: .localOnly))
            }
        }

        // 4. Go persisted `GOENV`
        if let goBin = runner.which("go") {
            let persistedGoCache = RuleHelpers.readPersistedGoEnv(key: "GOCACHE", goBin: goBin, runner: runner, fs: fs)
                ?? runner.run(goBin, ["env", "GOCACHE"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if let vol = volumeRoot(from: persistedGoCache) {
                detectedVolume = detectedVolume ?? vol
                bindings.append(ExternalBindingStatus(
                    name: "Go GOCACHE",
                    activePath: persistedGoCache,
                    state: fs.isDirectory(atPath: vol) ? .externalMounted : .externalUnmounted
                ))
            } else if let saved = paused?.goCache {
                detectedVolume = detectedVolume ?? volumeRoot(from: saved)
                bindings.append(ExternalBindingStatus(
                    name: "Go GOCACHE",
                    activePath: persistedGoCache.isEmpty ? fs.expandTilde("~/DevBuild.noindex/cache/go/build") : persistedGoCache,
                    pausedExternalPath: saved,
                    state: .pausedLocal
                ))
            }
        }

        // 5. Shell env mount-aware caches (auto-fallback on unplug)
        let shell = DetectedShell.from(loginShellPath: fs.loginShellPath)
        let envFile: String
        switch shell {
        case .zsh: envFile = fs.expandTilde("~/.config/devmac/env.zsh")
        case .bash: envFile = fs.expandTilde("~/.config/devmac/env.sh")
        case .fish: envFile = fs.expandTilde("~/.config/fish/conf.d/devmac.fish")
        }
        if let envText = try? fs.readString(atPath: envFile), envText.contains("/Volumes/") {
            bindings.append(ExternalBindingStatus(
                name: "Shell env caches (uv/pip/npm/Playwright/models)",
                activePath: envFile,
                state: .autoFallbackEnv
            ))
        }

        let mounted = detectedVolume.map { fs.isDirectory(atPath: $0) } ?? false
        return ExternalOffloadStatus(
            configuredVolume: detectedVolume,
            volumeMounted: mounted,
            isPaused: paused != nil && !(paused!.isEmpty),
            bindings: bindings
        )
    }

    private static func recordVolumeUUID(_ vol: String, into state: inout ExternalPausedState, runner: CommandRunner, fs: FileSystemProviding) {
        if state.volumePath == nil { state.volumePath = vol }
        if state.volumeUUIDs[vol] == nil,
           let uuid = VolumeInspector.inspectVolume(atPath: vol, runner: runner, fs: fs)?.volumeUUID {
            state.volumeUUIDs[vol] = uuid
        }
    }

    /// Transactionally pauses persistent `/Volumes/...` bindings to local `~/DevBuild.noindex` fallback.
    /// Writes recovery state BEFORE mutating each binding so partial failures never lose recovery metadata.
    public static func pause(fs: FileSystemProviding, runner: CommandRunner, dryRun: Bool) throws -> ExternalTransitionResult {
        var plannedState = loadPausedState(fs: fs) ?? ExternalPausedState()
        var persistedState = loadPausedState(fs: fs) ?? ExternalPausedState()
        var changes: [String] = []
        var failures: [String] = []
        let localRoot = fs.expandTilde("~/DevBuild.noindex")

        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        let cargoToml = try? fs.readString(atPath: cargoPath)
        let activeCargoBuild = cargoToml.flatMap { extractCargoStringSetting(key: "build-dir", from: $0) }.flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
        let activeCargoTarget = cargoToml.flatMap { extractCargoStringSetting(key: "target-dir", from: $0) }.flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
        let activeXcode = RuleHelpers.readDefault(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner).flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
        let plistPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        let plistText = try? fs.readString(atPath: plistPath)
        let activeSccache = plistText.flatMap { extractPlistEnvValue(key: "SCCACHE_DIR", from: $0) }.flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
        let goBin = runner.which("go")
        let activeGoCache = goBin.flatMap { bin in
            (RuleHelpers.readPersistedGoEnv(key: "GOCACHE", goBin: bin, runner: runner, fs: fs)
                ?? runner.run(bin, ["env", "GOCACHE"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }.flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
        let activeGoMod = goBin.flatMap { bin in
            (RuleHelpers.readPersistedGoEnv(key: "GOMODCACHE", goBin: bin, runner: runner, fs: fs)
                ?? runner.run(bin, ["env", "GOMODCACHE"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }.flatMap { volumeRoot(from: $0) != nil ? $0 : nil }

        // Pre-populate planned state and save BEFORE mutating anything!
        if let v = activeCargoBuild, let vol = volumeRoot(from: v) { plannedState.cargoBuildDir = v; recordVolumeUUID(vol, into: &plannedState, runner: runner, fs: fs) }
        if let v = activeCargoTarget, let vol = volumeRoot(from: v) { plannedState.cargoTargetDir = v; recordVolumeUUID(vol, into: &plannedState, runner: runner, fs: fs) }
        if let v = activeXcode, let vol = volumeRoot(from: v) { plannedState.xcodeDerivedData = v; recordVolumeUUID(vol, into: &plannedState, runner: runner, fs: fs) }
        if let v = activeSccache, let vol = volumeRoot(from: v) { plannedState.sccacheDir = v; recordVolumeUUID(vol, into: &plannedState, runner: runner, fs: fs) }
        if let v = activeGoCache, let vol = volumeRoot(from: v) { plannedState.goCache = v; recordVolumeUUID(vol, into: &plannedState, runner: runner, fs: fs) }
        if let v = activeGoMod, let vol = volumeRoot(from: v) { plannedState.goModCache = v; recordVolumeUUID(vol, into: &plannedState, runner: runner, fs: fs) }

        if activeCargoBuild == nil && activeCargoTarget == nil && activeXcode == nil && activeSccache == nil && activeGoCache == nil && activeGoMod == nil {
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "pause",
                succeeded: true,
                changedBindings: [],
                failedBindings: [],
                notes: ["Env-based caches (uv/pip/npm/Playwright/models) auto-fallback to ~/DevBuild.noindex automatically when unplugged."],
                message: "No active persistent /Volumes/... bindings found to pause."
            )
        }

        // Write recovery state BEFORE executing live mutations!
        if !dryRun {
            try savePausedState(plannedState, fs: fs)
        }

        // 1. Cargo build-dir & target-dir
        if var toml = cargoToml, (activeCargoBuild != nil || activeCargoTarget != nil) {
            var tomlMutated = false
            if let active = activeCargoBuild {
                let fallback = "\(localRoot)/cargo/{workspace-path-hash}"
                let rep = replaceCargoStringSetting(key: "build-dir", newValue: fallback, in: toml)
                if rep.changed {
                    toml = rep.updated
                    tomlMutated = true
                    changes.append("Cargo build-dir: \(active) -> \(fallback)")
                    persistedState.cargoBuildDir = active
                    if let vol = volumeRoot(from: active) { recordVolumeUUID(vol, into: &persistedState, runner: runner, fs: fs) }
                } else {
                    failures.append("Cargo build-dir: failed replacing build-dir in \(cargoPath)")
                }
            }
            if let active = activeCargoTarget {
                let fallback = "\(localRoot)/cargo/shared-target"
                let rep = replaceCargoStringSetting(key: "target-dir", newValue: fallback, in: toml)
                if rep.changed {
                    toml = rep.updated
                    tomlMutated = true
                    changes.append("Cargo target-dir: \(active) -> \(fallback)")
                    persistedState.cargoTargetDir = active
                    if let vol = volumeRoot(from: active) { recordVolumeUUID(vol, into: &persistedState, runner: runner, fs: fs) }
                } else {
                    failures.append("Cargo target-dir: failed replacing target-dir in \(cargoPath)")
                }
            }
            if !dryRun && tomlMutated {
                do {
                    try fs.createDirectory(atPath: "\(localRoot)/cargo")
                    try fs.writeString(toml, toPath: cargoPath)
                } catch {
                    failures.append("Cargo config write failed: \(error.localizedDescription)")
                }
            }
        }

        // 2. Xcode DerivedData
        if let active = activeXcode {
            let fallback = "\(localRoot)/DerivedData"
            if dryRun {
                changes.append("Xcode DerivedData: \(active) -> \(fallback)")
            } else {
                do {
                    try fs.createDirectory(atPath: fallback)
                    let res = runner.run("/usr/bin/defaults", ["write", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation", "-string", fallback])
                    if res.succeeded {
                        changes.append("Xcode DerivedData: \(active) -> \(fallback)")
                        persistedState.xcodeDerivedData = active
                        if let vol = volumeRoot(from: active) { recordVolumeUUID(vol, into: &persistedState, runner: runner, fs: fs) }
                    } else {
                        failures.append("Xcode DerivedData defaults write failed: \(res.stderr)")
                    }
                } catch {
                    failures.append("Xcode DerivedData fallback mkdir failed: \(error.localizedDescription)")
                }
            }
        }

        // 3. sccache LaunchAgent
        if let active = activeSccache, let plist = plistText {
            let fallback = "\(localRoot)/cache/sccache"
            if dryRun {
                changes.append("sccache LaunchAgent: \(active) -> \(fallback)")
            } else {
                do {
                    try fs.createDirectory(atPath: fallback)
                    guard let data = plist.data(using: .utf8),
                          var obj = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          var env = obj["EnvironmentVariables"] as? [String: Any] else {
                        failures.append("sccache LaunchAgent: unreadable plist at \(plistPath)")
                        throw NSError(domain: "DevMacCore", code: 2)
                    }
                    env["SCCACHE_DIR"] = fallback
                    obj["EnvironmentVariables"] = env
                    let rendered = try RuleHelpers.encodeXMLPlist(obj)
                    try fs.writeString(rendered, toPath: plistPath)
                    if let sccacheBin = runner.which("sccache") {
                        _ = runner.run(sccacheBin, ["--stop-server"])
                    }
                    let uid = getuid()
                    _ = runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(RustCacheEnvAndDaemonRule.sccacheAgentLabel)"])
                    let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                    if !boot.succeeded {
                        failures.append("sccache LaunchAgent reload failed: \(boot.stderr)")
                    }
                    changes.append("sccache LaunchAgent: \(active) -> \(fallback)")
                    persistedState.sccacheDir = active
                    if let vol = volumeRoot(from: active) { recordVolumeUUID(vol, into: &persistedState, runner: runner, fs: fs) }
                } catch {
                    if failures.last?.hasPrefix("sccache") != true {
                        failures.append("sccache LaunchAgent pause failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        // 4. Go GOCACHE / GOMODCACHE
        if let goBin {
            if let active = activeGoCache {
                let fallback = "\(localRoot)/cache/go/build"
                if dryRun {
                    changes.append("Go GOCACHE: \(active) -> \(fallback)")
                } else {
                    try? fs.createDirectory(atPath: fallback)
                    let res = runner.run(goBin, ["env", "-w", "GOCACHE=\(fallback)"])
                    if res.succeeded {
                        changes.append("Go GOCACHE: \(active) -> \(fallback)")
                        persistedState.goCache = active
                        if let vol = volumeRoot(from: active) { recordVolumeUUID(vol, into: &persistedState, runner: runner, fs: fs) }
                    } else {
                        failures.append("Go GOCACHE pause failed: \(res.stderr)")
                    }
                }
            }
            if let active = activeGoMod {
                let fallback = "\(localRoot)/cache/go/mod"
                if dryRun {
                    changes.append("Go GOMODCACHE: \(active) -> \(fallback)")
                } else {
                    try? fs.createDirectory(atPath: fallback)
                    let res = runner.run(goBin, ["env", "-w", "GOMODCACHE=\(fallback)"])
                    if res.succeeded {
                        changes.append("Go GOMODCACHE: \(active) -> \(fallback)")
                        persistedState.goModCache = active
                        if let vol = volumeRoot(from: active) { recordVolumeUUID(vol, into: &persistedState, runner: runner, fs: fs) }
                    } else {
                        failures.append("Go GOMODCACHE pause failed: \(res.stderr)")
                    }
                }
            }
        }

        // Persist final accurate state of what was actually paused
        if !dryRun {
            if !persistedState.isEmpty {
                try savePausedState(persistedState, fs: fs)
            } else {
                try? fs.removeItem(atPath: pausedStatePath(fs: fs))
            }
        }

        let ok = failures.isEmpty
        let verb = dryRun ? "Would pause" : "Paused"
        return ExternalTransitionResult(
            dryRun: dryRun,
            action: "pause",
            succeeded: ok,
            changedBindings: changes,
            failedBindings: failures,
            notes: ["Env-based caches auto-fallback to ~/DevBuild.noindex automatically on unplug."],
            message: ok
                ? "\(verb) \(changes.count) persistent external binding(s) to local ~/DevBuild.noindex fallback. Run `devmac ext resume` when reconnected."
                : "Pause completed with \(failures.count) failure(s); recovery state preserved at \(pausedStatePath(fs: fs))."
        )
    }

    private static func verifyTargetVolumeMounted(for path: String, state: ExternalPausedState, fs: FileSystemProviding, runner: CommandRunner) -> String? {
        guard let vol = volumeRoot(from: path) else { return nil }
        guard fs.isDirectory(atPath: vol) else {
            return "External volume \(vol) is not mounted."
        }
        if let expectedUUID = state.volumeUUIDs[vol], !expectedUUID.isEmpty,
           let liveInfo = VolumeInspector.inspectVolume(atPath: vol, runner: runner, fs: fs),
           let liveUUID = liveInfo.volumeUUID, liveUUID != expectedUUID {
            return "Volume UUID mismatch at \(vol) (expected \(expectedUUID), found \(liveUUID))."
        }
        return nil
    }

    /// Restores paused bindings per-volume and retains any unresolved bindings in `ext-paused-state.json`.
    public static func resume(fs: FileSystemProviding, runner: CommandRunner, dryRun: Bool) throws -> ExternalTransitionResult {
        guard let state = loadPausedState(fs: fs), !state.isEmpty else {
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "resume",
                succeeded: true,
                changedBindings: [],
                failedBindings: [],
                notes: [],
                message: "No paused external offload state found."
            )
        }

        var remaining = state
        var changes: [String] = []
        var failures: [String] = []
        var notes: [String] = []

        // 1. Cargo build-dir & target-dir
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        if let savedCargo = state.cargoBuildDir {
            if let err = verifyTargetVolumeMounted(for: savedCargo, state: state, fs: fs, runner: runner) {
                failures.append("Cargo build-dir: \(err)")
            } else if let toml = try? fs.readString(atPath: cargoPath) {
                let rep = replaceCargoStringSetting(key: "build-dir", newValue: savedCargo, in: toml)
                if rep.changed {
                    if !dryRun {
                        try fs.writeString(rep.updated, toPath: cargoPath)
                    }
                    changes.append("Cargo build-dir -> \(savedCargo)")
                    remaining.cargoBuildDir = nil
                } else {
                    failures.append("Cargo build-dir: could not find build-dir entry in \(cargoPath)")
                }
            } else {
                failures.append("Cargo build-dir: \(cargoPath) is missing or unreadable")
            }
        }

        if let savedTarget = state.cargoTargetDir {
            if let err = verifyTargetVolumeMounted(for: savedTarget, state: state, fs: fs, runner: runner) {
                failures.append("Cargo target-dir: \(err)")
            } else if let toml = try? fs.readString(atPath: cargoPath) {
                let rep = replaceCargoStringSetting(key: "target-dir", newValue: savedTarget, in: toml)
                if rep.changed {
                    if !dryRun {
                        try fs.writeString(rep.updated, toPath: cargoPath)
                    }
                    changes.append("Cargo target-dir -> \(savedTarget)")
                    remaining.cargoTargetDir = nil
                } else {
                    failures.append("Cargo target-dir: could not find target-dir entry in \(cargoPath)")
                }
            } else {
                failures.append("Cargo target-dir: \(cargoPath) is missing or unreadable")
            }
        }

        // 2. Xcode DerivedData
        if let savedXcode = state.xcodeDerivedData {
            if let err = verifyTargetVolumeMounted(for: savedXcode, state: state, fs: fs, runner: runner) {
                failures.append("Xcode DerivedData: \(err)")
            } else if dryRun {
                changes.append("Xcode DerivedData -> \(savedXcode)")
                remaining.xcodeDerivedData = nil
            } else {
                try fs.createDirectory(atPath: savedXcode)
                let res = runner.run("/usr/bin/defaults", ["write", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation", "-string", savedXcode])
                if res.succeeded {
                    changes.append("Xcode DerivedData -> \(savedXcode)")
                    remaining.xcodeDerivedData = nil
                } else {
                    failures.append("Xcode DerivedData: defaults write failed (\(res.stderr))")
                }
            }
        }

        // 3. sccache LaunchAgent
        if let savedSccache = state.sccacheDir {
            if let err = verifyTargetVolumeMounted(for: savedSccache, state: state, fs: fs, runner: runner) {
                failures.append("sccache LaunchAgent: \(err)")
            } else {
                let plistPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
                if let plist = try? fs.readString(atPath: plistPath),
                   let data = plist.data(using: .utf8),
                   var obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   var env = obj["EnvironmentVariables"] as? [String: Any] {
                    if dryRun {
                        changes.append("sccache LaunchAgent -> \(savedSccache)")
                        remaining.sccacheDir = nil
                    } else {
                        try fs.createDirectory(atPath: savedSccache)
                        env["SCCACHE_DIR"] = savedSccache
                        obj["EnvironmentVariables"] = env
                        let rendered = try RuleHelpers.encodeXMLPlist(obj)
                        try fs.writeString(rendered, toPath: plistPath)
                        if let sccacheBin = runner.which("sccache") {
                            _ = runner.run(sccacheBin, ["--stop-server"])
                        }
                        let uid = getuid()
                        _ = runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(RustCacheEnvAndDaemonRule.sccacheAgentLabel)"])
                        let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                        if boot.succeeded {
                            changes.append("sccache LaunchAgent -> \(savedSccache)")
                            remaining.sccacheDir = nil
                        } else {
                            failures.append("sccache LaunchAgent bootstrap failed: \(boot.stderr)")
                        }
                    }
                } else {
                    failures.append("sccache LaunchAgent plist missing or unreadable at \(plistPath)")
                }
            }
        }

        // 4. Go GOCACHE / GOMODCACHE
        if state.goCache != nil || state.goModCache != nil {
            if let goBin = runner.which("go") {
                if let savedGoCache = state.goCache {
                    if let err = verifyTargetVolumeMounted(for: savedGoCache, state: state, fs: fs, runner: runner) {
                        failures.append("Go GOCACHE: \(err)")
                    } else if dryRun {
                        changes.append("Go GOCACHE -> \(savedGoCache)")
                        remaining.goCache = nil
                    } else {
                        try fs.createDirectory(atPath: savedGoCache)
                        let res = runner.run(goBin, ["env", "-w", "GOCACHE=\(savedGoCache)"])
                        if res.succeeded {
                            changes.append("Go GOCACHE -> \(savedGoCache)")
                            remaining.goCache = nil
                        } else {
                            failures.append("Go GOCACHE restore failed: \(res.stderr)")
                        }
                    }
                }
                if let savedGoMod = state.goModCache {
                    if let err = verifyTargetVolumeMounted(for: savedGoMod, state: state, fs: fs, runner: runner) {
                        failures.append("Go GOMODCACHE: \(err)")
                    } else if dryRun {
                        changes.append("Go GOMODCACHE -> \(savedGoMod)")
                        remaining.goModCache = nil
                    } else {
                        try fs.createDirectory(atPath: savedGoMod)
                        let res = runner.run(goBin, ["env", "-w", "GOMODCACHE=\(savedGoMod)"])
                        if res.succeeded {
                            changes.append("Go GOMODCACHE -> \(savedGoMod)")
                            remaining.goModCache = nil
                        } else {
                            failures.append("Go GOMODCACHE restore failed: \(res.stderr)")
                        }
                    }
                }
            } else {
                failures.append("Go binary not found on PATH; retained Go bindings in paused state.")
            }
        }

        // Retain unresolved entries in ext-paused-state.json; only remove file when completely empty!
        if !dryRun {
            if remaining.isEmpty {
                try? fs.removeItem(atPath: pausedStatePath(fs: fs))
            } else {
                try savePausedState(remaining, fs: fs)
                notes.append("Unresolved bindings preserved in \(pausedStatePath(fs: fs)); fix issues and re-run `devmac ext resume`.")
            }
        }

        let ok = failures.isEmpty
        let verb = dryRun ? "Would resume" : "Resumed"
        return ExternalTransitionResult(
            dryRun: dryRun,
            action: "resume",
            succeeded: ok,
            changedBindings: changes,
            failedBindings: failures,
            notes: notes,
            message: ok
                ? "\(verb) \(changes.count) external APFS binding(s)."
                : "Resume incomplete: \(changes.count) resumed, \(failures.count) failed (recovery state retained)."
        )
    }
}
