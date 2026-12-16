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

    private enum ProbeState: Equatable {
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
        let canonical = RuleHelpers.normalizeMountPath(volPath)
        guard context.fs.isDirectory(atPath: canonical) else {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "External APFS volume '\(canonical)' is currently unmounted; reconnect it to inspect or run `devmac ext pause` while travelling.",
                remediation: "Reconnect '\(canonical)' or run `devmac ext pause` for local fallback while unplugged."
            )
        }
        switch VolumeInspector.validateForRustBuilds(atPath: canonical, runner: context.runner, fs: context.fs) {
        case .rejected(let reason, _):
            return AuditReportItem(
                metadata: metadata,
                status: .error,
                detail: reason,
                remediation: "Format external offload SSD as APFS (not ExFAT) and ensure it is mounted and writable."
            )
        case .valid(let info):
            if let expectedUUID = context.expectedExternalVolumeUUID, !expectedUUID.isEmpty {
                if let liveUUID = info.volumeUUID, !liveUUID.isEmpty {
                    if liveUUID != expectedUUID {
                        return AuditReportItem(
                            metadata: metadata,
                            status: .warning,
                            detail: "Mounted APFS volume '\(info.volumeName)' at \(info.mountPoint) has UUID \(liveUUID), which does not match saved manifest UUID \(expectedUUID).",
                            remediation: "Reconnect the original SSD or pass `--ext-volume \"\(info.mountPoint)\"` explicitly to bind this replacement drive."
                        )
                    }
                } else {
                    return AuditReportItem(
                        metadata: metadata,
                        status: .warning,
                        detail: "Could not read live UUID for '\(info.mountPoint)' (expected saved manifest UUID \(expectedUUID)).",
                        remediation: "Inspect `diskutil info \"\(info.mountPoint)\"` or pass `--ext-volume \"\(info.mountPoint)\"` explicitly."
                    )
                }
            }
            let missingDirs = Self.subdirs.filter { !context.fs.isDirectory(atPath: "\(info.mountPoint)/\($0)") }
            let spotState = probeSpotlight(info.mountPoint, runner: context.runner)
            let tmState = probeTMExclusion(info.mountPoint, runner: context.runner)

            var gaps: [String] = []
            var unknowns: [String] = []
            if !missingDirs.isEmpty { gaps.append("create \(missingDirs.joined(separator: ", "))") }
            switch spotState {
            case .disabled: break
            case .enabled: gaps.append("disable Spotlight (mdutil -i off)")
            case .unknown(let msg): unknowns.append("Spotlight status unknown (\(msg))")
            }
            switch tmState {
            case .disabled: break
            case .enabled: gaps.append("exclude from Time Machine (tmutil addexclusion -v)")
            case .unknown(let msg): unknowns.append("Time Machine exclusion status unknown (\(msg))")
            }

            if gaps.isEmpty && unknowns.isEmpty {
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) is prepared with all .noindex roots, Spotlight off, and Time Machine excluded."
                )
            }
            if gaps.isEmpty && !unknowns.isEmpty {
                return AuditReportItem(
                    metadata: metadata,
                    status: .warning,
                    detail: "APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free): \(unknowns.joined(separator: ", ")).",
                    remediation: "Inspect `mdutil -s \"\(info.mountPoint)\"` and `tmutil isexcluded \"\(info.mountPoint)\"`."
                )
            }
            let combined = (gaps + unknowns).joined(separator: ", ")
            return AuditReportItem(
                metadata: metadata,
                status: .needsAction,
                detail: "APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) needs: \(combined).",
                remediation: "Run `devmac apply --ext-volume \"\(info.mountPoint)\"`."
            )
        }
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard let volPath = context.externalVolumePath else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "External APFS volume not configured.")
        }
        let canonical = RuleHelpers.normalizeMountPath(volPath)
        switch VolumeInspector.validateForRustBuilds(atPath: canonical, runner: context.runner, fs: context.fs) {
        case .rejected(let reason, _):
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
        case .valid(let info):
            let missingDirs = Self.subdirs
                .map { "\(info.mountPoint)/\($0)" }
                .filter { !context.fs.isDirectory(atPath: $0) }
            let spotState = probeSpotlight(info.mountPoint, runner: context.runner)
            let tmState = probeTMExclusion(info.mountPoint, runner: context.runner)
            let needsSpotlightOff = (spotState == .enabled)
            let needsTMExclusion = (tmState == .enabled)
            var unknownErrors: [String] = []
            if case .unknown(let msg) = spotState {
                unknownErrors.append("Cannot read prior Spotlight state via `mdutil -s` (\(msg)); refusing to disable Spotlight without exact rollback state.")
            }
            if case .unknown(let msg) = tmState {
                unknownErrors.append("Cannot read prior Time Machine exclusion state via `tmutil isexcluded` (\(msg)); refusing to mutate without exact rollback state.")
            }

            if missingDirs.isEmpty && !needsSpotlightOff && !needsTMExclusion && unknownErrors.isEmpty {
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
            if context.allowSudo {
                if needsSpotlightOff {
                    cmds.append("sudo mdutil -i off \"\(info.mountPoint)\"")
                }
                if needsTMExclusion {
                    cmds.append("sudo tmutil addexclusion -v \"\(info.mountPoint)\"")
                }
            }

            if dryRun {
                if missingDirs.isEmpty && !context.allowSudo && (needsSpotlightOff || needsTMExclusion || !unknownErrors.isEmpty) {
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .skipped,
                        detail: "All .noindex roots exist; skipped Spotlight/Time Machine changes because --no-sudo was specified."
                    )
                }
                if cmds.isEmpty && !unknownErrors.isEmpty {
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: unknownErrors.joined(separator: " ")
                    )
                }
                let noSudoNote = (!context.allowSudo && (needsSpotlightOff || needsTMExclusion)) ? " (skipping sudo mdutil/tmutil due to --no-sudo)" : ""
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .wouldApply,
                    detail: "Would prepare shared APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free)\(noSudoNote).",
                    commands: cmds
                )
            }

            if missingDirs.isEmpty && !context.allowSudo {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .skipped,
                    detail: "All .noindex roots exist; skipped Spotlight/Time Machine changes because --no-sudo was specified."
                )
            }

            do {
                for dir in missingDirs {
                    try context.fs.createDirectory(atPath: dir)
                    records.append(RuleHelpers.makeDirectoryRevertRecord(
                        ruleID: metadata.id,
                        path: dir,
                        summary: "Remove \(dir) if empty",
                        context: context
                    ))
                }
                if !missingDirs.isEmpty {
                    try context.persistRecords(records)
                }
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }

            var failures: [String] = []
            var skippedSudoNotes: [String] = []

            if context.allowSudo {
                failures.append(contentsOf: unknownErrors)
            } else if !unknownErrors.isEmpty {
                skippedSudoNotes.append("skipped Spotlight/TM checks (--no-sudo)")
            }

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
                        do {
                            try context.persistRecords(records)
                        } catch {
                            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Disabled Spotlight on \(info.mountPoint) but failed persisting receipt checkpoint: \(error.localizedDescription)")
                        }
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
                        do {
                            try context.persistRecords(records)
                        } catch {
                            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Excluded \(info.mountPoint) from Time Machine but failed persisting receipt checkpoint: \(error.localizedDescription)")
                        }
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
    public let stateWarning: String?

    public init(
        configuredVolume: String?,
        volumeMounted: Bool,
        isPaused: Bool,
        bindings: [ExternalBindingStatus],
        stateWarning: String? = nil
    ) {
        self.configuredVolume = configuredVolume
        self.volumeMounted = volumeMounted
        self.isPaused = isPaused
        self.bindings = bindings
        self.stateWarning = stateWarning
    }
}

public enum PausedStateLoadResult: Sendable, Equatable {
    case absent
    case loaded(ExternalPausedState)
    case corrupt(String)
}

public struct ExternalPausedState: Codable, Sendable, Equatable {
    public var volumePath: String?
    public var volumeUUIDs: [String: String]
    public var cargoConfigPath: String?
    public var cargoBuildDir: String?
    public var cargoBuildFallback: String?
    public var cargoTargetDir: String?
    public var cargoTargetFallback: String?
    public var xcodeDerivedData: String?
    public var xcodeDerivedDataFallback: String?
    public var sccacheDir: String?
    public var sccacheDirFallback: String?
    public var sccacheNeedsReload: Bool?
    public var goCache: String?
    public var goCacheFallback: String?
    public var goModCache: String?
    public var goModCacheFallback: String?
    public var goEnvPath: String?
    public var pausedAtISO8601: String

    public init(
        volumePath: String? = nil,
        volumeUUIDs: [String: String] = [:],
        cargoConfigPath: String? = nil,
        cargoBuildDir: String? = nil,
        cargoBuildFallback: String? = nil,
        cargoTargetDir: String? = nil,
        cargoTargetFallback: String? = nil,
        xcodeDerivedData: String? = nil,
        xcodeDerivedDataFallback: String? = nil,
        sccacheDir: String? = nil,
        sccacheDirFallback: String? = nil,
        sccacheNeedsReload: Bool? = nil,
        goCache: String? = nil,
        goCacheFallback: String? = nil,
        goModCache: String? = nil,
        goModCacheFallback: String? = nil,
        goEnvPath: String? = nil,
        pausedAtISO8601: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.volumePath = volumePath
        self.volumeUUIDs = volumeUUIDs
        self.cargoConfigPath = cargoConfigPath
        self.cargoBuildDir = cargoBuildDir
        self.cargoBuildFallback = cargoBuildFallback
        self.cargoTargetDir = cargoTargetDir
        self.cargoTargetFallback = cargoTargetFallback
        self.xcodeDerivedData = xcodeDerivedData
        self.xcodeDerivedDataFallback = xcodeDerivedDataFallback
        self.sccacheDir = sccacheDir
        self.sccacheDirFallback = sccacheDirFallback
        self.sccacheNeedsReload = sccacheNeedsReload
        self.goCache = goCache
        self.goCacheFallback = goCacheFallback
        self.goModCache = goModCache
        self.goModCacheFallback = goModCacheFallback
        self.goEnvPath = goEnvPath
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

    public static func legacyRustPausedPath(fs: FileSystemProviding) -> String {
        fs.expandTilde("~/.config/devmac/rust-paused-build-dir.txt")
    }

    private static func volumeRoot(from path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let comps = path.split(separator: "/")
        guard comps.count >= 2 else { return nil }
        return "/Volumes/\(comps[1])"
    }

    /// Strict paused-state loader distinguishing absent vs valid (including legacy v0.3 migration) vs corrupt/unreadable JSON.
    public static func loadPausedStateResult(fs: FileSystemProviding) -> PausedStateLoadResult {
        let path = pausedStatePath(fs: fs)
        if fs.fileExists(atPath: path) || fs.isSymlink(atPath: path) {
            do {
                let data = try fs.readData(atPath: path)
                let decoded = try JSONDecoder().decode(ExternalPausedState.self, from: data)
                return .loaded(decoded)
            } catch {
                return .corrupt("\(path): \(error.localizedDescription)")
            }
        }
        // Migrate legacy v0.3 `~/.config/devmac/rust-paused-build-dir.txt` if present.
        let legacyPath = legacyRustPausedPath(fs: fs)
        if fs.fileExists(atPath: legacyPath) {
            do {
                let raw = try fs.readString(atPath: legacyPath).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return .absent }
                let localFallback = "\(fs.expandTilde("~/DevBuild.noindex"))/cargo/{workspace-path-hash}"
                let migrated = ExternalPausedState(
                    volumePath: volumeRoot(from: raw),
                    cargoBuildDir: raw,
                    cargoBuildFallback: localFallback
                )
                return .loaded(migrated)
            } catch {
                return .corrupt("\(legacyPath): \(error.localizedDescription)")
            }
        }
        return .absent
    }

    public static func loadPausedState(fs: FileSystemProviding) -> ExternalPausedState? {
        if case .loaded(let state) = loadPausedStateResult(fs: fs) {
            return state
        }
        return nil
    }

    private static func savePausedState(_ state: ExternalPausedState, fs: FileSystemProviding) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try fs.writeData(data, toPath: pausedStatePath(fs: fs))
    }

    private static func clearPausedStateFiles(fs: FileSystemProviding) throws {
        let path = pausedStatePath(fs: fs)
        if fs.fileExists(atPath: path) || fs.isSymlink(atPath: path) {
            try fs.removeRegularFile(atPath: path)
        }
        let legacyPath = legacyRustPausedPath(fs: fs)
        if fs.fileExists(atPath: legacyPath) || fs.isSymlink(atPath: legacyPath) {
            try fs.removeRegularFile(atPath: legacyPath)
        }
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

    private enum ManifestLoadOutcome {
        case absent
        case loaded(HostManifest)
        case failed(String)
    }

    private static func loadEffectiveManifest(manifestPath: String?, useSavedManifest: Bool, fs: FileSystemProviding) -> ManifestLoadOutcome {
        let store = HostManifestStore(fs: fs)
        if let explicit = manifestPath {
            let expanded = fs.expandTilde(explicit)
            guard fs.fileExists(atPath: expanded) else {
                return .failed("Specified manifest at '\(expanded)' does not exist.")
            }
            do {
                return .loaded(try store.load(fromPath: expanded))
            } catch {
                return .failed("Failed loading manifest at '\(expanded)': \(error.localizedDescription)")
            }
        }
        guard useSavedManifest else { return .absent }
        let defaultPath = store.defaultPath
        guard fs.fileExists(atPath: defaultPath) else { return .absent }
        do {
            return .loaded(try store.load(fromPath: defaultPath))
        } catch {
            return .failed("Saved host manifest at '\(defaultPath)' is corrupt or unreadable: \(error.localizedDescription)")
        }
    }

    /// Runs `launchctl bootout gui/<uid>/<label>` and confirms the service is genuinely absent (exit 113 / 3 / "Could not find service").
    private static func verifiedUserBootout(label: String, uid: uid_t, runner: CommandRunner) -> String? {
        let target = "gui/\(uid)/\(label)"
        let res = runner.run("/bin/launchctl", ["bootout", target])
        if res.succeeded { return nil }
        let check = runner.run("/bin/launchctl", ["print", target])
        if check.succeeded {
            let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "launchctl bootout \(target) failed and service is still loaded\(detail.isEmpty ? "" : ": \(detail)")"
        }
        let combined = (check.stderr + " " + check.stdout).lowercased()
        let confirmedAbsent = check.exitCode == 113
            || check.exitCode == 3
            || combined.contains("could not find service")
            || combined.contains("no such process")
        if confirmedAbsent { return nil }
        let detail = check.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return "launchctl bootout \(target) failed and `launchctl print` could not confirm absence (exit \(check.exitCode)\(detail.isEmpty ? "" : ": \(detail)"))"
    }

    public static func status(
        fs: FileSystemProviding,
        runner: CommandRunner,
        configuredExternalVolume: String? = nil,
        manifestPath: String? = nil,
        useSavedManifest: Bool = true
    ) -> ExternalOffloadStatus {
        var warnings: [String] = []
        let manifest: HostManifest?
        switch loadEffectiveManifest(manifestPath: manifestPath, useSavedManifest: useSavedManifest, fs: fs) {
        case .absent:
            manifest = nil
        case .loaded(let m):
            manifest = m
        case .failed(let err):
            manifest = nil
            warnings.append(err)
        }
        let paused: ExternalPausedState?
        switch loadPausedStateResult(fs: fs) {
        case .absent:
            paused = nil
        case .loaded(let st):
            paused = st
        case .corrupt(let err):
            paused = nil
            warnings.append("Paused offload state file is corrupt or unreadable (\(err)).")
        }
        var bindings: [ExternalBindingStatus] = []
        var detectedVolume = configuredExternalVolume ?? manifest?.externalVolumePath ?? paused?.volumePath

        // R6-23: Verify volume mount + UUID identity ONCE per volume so summary `volumeMounted` and every binding state agree!
        var verifiedMountCache: [String: Bool] = [:]
        var warnedVolumes = Set<String>()
        func isVolumeMountedAndVerified(_ vol: String) -> Bool {
            let normVol = RuleHelpers.normalizeMountPath(vol)
            if let cached = verifiedMountCache[normVol] { return cached }
            guard fs.isDirectory(atPath: vol) else {
                verifiedMountCache[normVol] = false
                return false
            }
            let expectedUUID: String? = {
                if let pUUID = paused?.volumeUUIDs[vol] ?? paused?.volumeUUIDs[normVol], !pUUID.isEmpty {
                    return pUUID
                }
                if let m = manifest,
                   let savedVol = m.externalVolumePath,
                   RuleHelpers.normalizeMountPath(savedVol) == normVol,
                   let savedUUID = m.externalVolumeUUID,
                   !savedUUID.isEmpty {
                    return savedUUID
                }
                return nil
            }()
            if let expectedUUID {
                if let liveInfo = VolumeInspector.inspectVolume(atPath: vol, runner: runner, fs: fs),
                   let liveUUID = liveInfo.volumeUUID, !liveUUID.isEmpty {
                    if liveUUID != expectedUUID {
                        if warnedVolumes.insert(normVol).inserted {
                            warnings.append("Mounted disk at \(vol) has UUID \(liveUUID), which does not match expected UUID \(expectedUUID).")
                        }
                        verifiedMountCache[normVol] = false
                        return false
                    }
                } else {
                    if warnedVolumes.insert(normVol).inserted {
                        warnings.append("Could not verify live volume UUID at \(vol) (expected \(expectedUUID)).")
                    }
                    verifiedMountCache[normVol] = false
                    return false
                }
            }
            verifiedMountCache[normVol] = true
            return true
        }

        // 1. Cargo build-dir / target-dir (honoring CARGO_HOME and legacy extensionless `config`)
        let cargoPath = RuleHelpers.resolveCargoConfigPath(fs: fs)
        if let toml = try? fs.readString(atPath: cargoPath) {
            if let buildDir = ManagedBlock.extractCargoBuildString(key: "build-dir", from: toml) {
                if let vol = volumeRoot(from: buildDir) {
                    detectedVolume = detectedVolume ?? vol
                    bindings.append(ExternalBindingStatus(
                        name: "Cargo build-dir",
                        activePath: buildDir,
                        state: isVolumeMountedAndVerified(vol) ? .externalMounted : .externalUnmounted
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
            if let targetDir = ManagedBlock.extractCargoBuildString(key: "target-dir", from: toml) {
                if let vol = volumeRoot(from: targetDir) {
                    detectedVolume = detectedVolume ?? vol
                    bindings.append(ExternalBindingStatus(
                        name: "Cargo target-dir",
                        activePath: targetDir,
                        state: isVolumeMountedAndVerified(vol) ? .externalMounted : .externalUnmounted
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
                    state: isVolumeMountedAndVerified(vol) ? .externalMounted : .externalUnmounted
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
                    state: isVolumeMountedAndVerified(vol) ? .externalMounted : .externalUnmounted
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

        // 4. Go persisted `GOENV` (read recorded paused goEnvPath when present; report missing/divergent values explicitly! — R6-25)
        if runner.which("go") != nil || paused?.goEnvPath != nil {
            let inspectResult: PersistedGoEnvMapResult
            if let savedGoEnv = paused?.goEnvPath, !savedGoEnv.isEmpty {
                inspectResult = RuleHelpers.readGoEnvFile(atPath: savedGoEnv, fs: fs)
            } else if let goBin = runner.which("go") {
                inspectResult = RuleHelpers.inspectPersistedGoEnv(goBin: goBin, runner: runner, fs: fs)
            } else {
                inspectResult = .values(goEnvPath: "", map: [:])
            }
            let persistedMap: [String: String]
            if case .values(_, let map) = inspectResult {
                persistedMap = map
            } else {
                persistedMap = [:]
            }
            for (label, key, savedVal) in [
                ("Go GOCACHE", "GOCACHE", paused?.goCache),
                ("Go GOMODCACHE", "GOMODCACHE", paused?.goModCache),
            ] {
                let current = persistedMap[key] ?? ""
                if let vol = volumeRoot(from: current) {
                    detectedVolume = detectedVolume ?? vol
                    bindings.append(ExternalBindingStatus(
                        name: label,
                        activePath: current,
                        state: isVolumeMountedAndVerified(vol) ? .externalMounted : .externalUnmounted
                    ))
                } else if let saved = savedVal {
                    detectedVolume = detectedVolume ?? volumeRoot(from: saved)
                    bindings.append(ExternalBindingStatus(
                        name: label,
                        activePath: current.isEmpty ? "(unset / removed while paused)" : current,
                        pausedExternalPath: saved,
                        state: .pausedLocal
                    ))
                }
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

        let mounted = detectedVolume.map { isVolumeMountedAndVerified($0) } ?? false
        let stateWarning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        return ExternalOffloadStatus(
            configuredVolume: detectedVolume,
            volumeMounted: mounted,
            isPaused: paused != nil && !(paused!.isEmpty),
            bindings: bindings,
            stateWarning: stateWarning
        )
    }

    /// Validates and records the volume UUID for `vol`, rejecting silent rebinding when a different disk
    /// occupies the mount point declared in the saved manifest!
    private static func recordVolumeUUID(
        _ vol: String,
        into state: inout ExternalPausedState,
        manifest: HostManifest?,
        runner: CommandRunner,
        fs: FileSystemProviding
    ) -> String? {
        if state.volumePath == nil { state.volumePath = vol }
        let normalizedVol = RuleHelpers.normalizeMountPath(vol)
        let manifestExpectedUUID: String? = {
            guard let m = manifest,
                  let savedVol = m.externalVolumePath,
                  RuleHelpers.normalizeMountPath(savedVol) == normalizedVol,
                  let savedUUID = m.externalVolumeUUID,
                  !savedUUID.isEmpty else {
                return nil
            }
            return savedUUID
        }()

        if let liveUUID = VolumeInspector.inspectVolume(atPath: vol, runner: runner, fs: fs)?.volumeUUID, !liveUUID.isEmpty {
            if let expected = manifestExpectedUUID, liveUUID != expected {
                return "Mounted disk at \(vol) has UUID \(liveUUID), which does not match saved manifest UUID \(expected); refusing to record mismatched volume identity."
            }
            if state.volumeUUIDs[vol] == nil {
                state.volumeUUIDs[vol] = liveUUID
            }
            return nil
        }

        // If the external drive was already unplugged BEFORE `devmac ext pause`, inherit the saved manifest UUID.
        if state.volumeUUIDs[vol] == nil, let expected = manifestExpectedUUID {
            state.volumeUUIDs[vol] = expected
        }
        return nil
    }

    /// Incrementally pauses persistent `/Volumes/...` bindings to local `~/DevBuild.noindex` fallback,
    /// checkpointing recovery state so partial failures retain exact rollback paths.
    public static func pause(
        fs: FileSystemProviding,
        runner: CommandRunner,
        dryRun: Bool,
        manifestPath: String? = nil,
        useSavedManifest: Bool = true
    ) throws -> ExternalTransitionResult {
        let initialState: ExternalPausedState
        switch loadPausedStateResult(fs: fs) {
        case .absent:
            initialState = ExternalPausedState()
        case .loaded(let existing):
            initialState = existing
        case .corrupt(let err):
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "pause",
                succeeded: false,
                changedBindings: [],
                failedBindings: ["Paused state file is corrupt or unreadable: \(err)"],
                notes: ["Inspect or repair \(pausedStatePath(fs: fs)) before pausing again."],
                message: "Refusing to pause while existing recovery state is corrupt."
            )
        }
        let manifest: HostManifest?
        switch loadEffectiveManifest(manifestPath: manifestPath, useSavedManifest: useSavedManifest, fs: fs) {
        case .absent:
            manifest = nil
        case .loaded(let m):
            manifest = m
        case .failed(let err):
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "pause",
                succeeded: false,
                changedBindings: [],
                failedBindings: [err],
                notes: ["Pass `--no-manifest` to ignore the saved manifest or fix the manifest path before pausing."],
                message: "Refusing to pause: could not load manifest for volume UUID verification."
            )
        }
        var plannedState = initialState
        var persistedState = initialState
        var changes: [String] = []
        var failures: [String] = []
        var notes = ["Env-based caches (uv/pip/npm/Playwright/models) auto-fallback to ~/DevBuild.noindex automatically when unplugged."]
        let activeBuildProcs = RuleHelpers.runningProcesses(matchingNames: ["cargo", "rustc", "xcodebuild", "Xcode", "go"], runner: runner)
        if !activeBuildProcs.isEmpty {
            notes.append("Warning: active build/IDE process(es) detected (\(activeBuildProcs.joined(separator: ", "))) — stop or finish active builds (and quit Xcode if pausing DerivedData) before unplugging.")
        }
        let localRoot = fs.expandTilde("~/DevBuild.noindex")

        // Strictly probe every persistent binding (absent vs present vs unreadable) so unreadable config never returns false success!
        let cargoPath = RuleHelpers.resolveCargoConfigPath(fs: fs)
        let cargoToml: String?
        switch RuleHelpers.inspectExistingUTF8(atPath: cargoPath, fs: fs) {
        case .absent: cargoToml = nil
        case .content(let text): cargoToml = text
        case .unreadable(let err):
            cargoToml = nil
            failures.append("Cargo config inspect failed: \(err)")
        }
        var activeCargoBuild: String? = nil
        var activeCargoTarget: String? = nil
        if let toml = cargoToml {
            switch ManagedBlock.probeCargoBuildString(key: "build-dir", from: toml) {
            case .absent: break
            case .value(let v):
                if volumeRoot(from: v) != nil { activeCargoBuild = v }
            case .unsupportedSyntax(let msg):
                failures.append(msg)
            }
            switch ManagedBlock.probeCargoBuildString(key: "target-dir", from: toml) {
            case .absent: break
            case .value(let v):
                if volumeRoot(from: v) != nil { activeCargoTarget = v }
            case .unsupportedSyntax(let msg):
                failures.append(msg)
            }
        }

        let activeXcode: String?
        switch RuleHelpers.inspectDefault(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner) {
        case .absent: activeXcode = nil
        case .present(let val, _): activeXcode = volumeRoot(from: val) != nil ? val : nil
        case .unreadable(let err):
            activeXcode = nil
            failures.append("Xcode DerivedData inspect failed: \(err)")
        }

        let plistPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
        let plistText: String?
        let activeSccache: String?
        switch RuleHelpers.inspectExistingUTF8(atPath: plistPath, fs: fs) {
        case .absent:
            plistText = nil
            activeSccache = nil
        case .unreadable(let err):
            plistText = nil
            activeSccache = nil
            failures.append("sccache LaunchAgent plist inspect failed: \(err)")
        case .content(let text):
            plistText = text
            if let data = text.data(using: .utf8),
               let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                let env = obj["EnvironmentVariables"] as? [String: Any]
                let dir = env?["SCCACHE_DIR"] as? String
                activeSccache = dir.flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
            } else {
                activeSccache = nil
                failures.append("sccache LaunchAgent plist at \(plistPath) is malformed or unreadable.")
            }
        }

        let goBin = runner.which("go")
        var goEnvPath: String? = nil
        var activeGoCache: String? = nil
        var activeGoMod: String? = nil
        if let goBin {
            switch RuleHelpers.inspectPersistedGoEnv(goBin: goBin, runner: runner, fs: fs) {
            case .values(let path, let map):
                goEnvPath = path
                activeGoCache = map["GOCACHE"].flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
                activeGoMod = map["GOMODCACHE"].flatMap { volumeRoot(from: $0) != nil ? $0 : nil }
            case .disabled:
                notes.append("Go persistent GOENV is disabled (`GOENV=off`); skipped Go bindings.")
            case .unreadable(let err):
                failures.append("Go GOENV inspect failed: \(err)")
            }
        }

        let cargoBuildFallback = "\(localRoot)/cargo/{workspace-path-hash}"
        let cargoTargetFallback = "\(localRoot)/cargo/shared-target"
        let xcodeFallback = "\(localRoot)/DerivedData"
        let sccacheFallback = "\(localRoot)/cache/sccache"
        let goCacheFallback = "\(localRoot)/cache/go/build"
        let goModFallback = "\(localRoot)/cache/go/mod"

        // Guard against overwriting unresolved recovery state from a different CARGO_HOME / GOENV or prior pause!
        var conflictErrors: [String] = []
        if activeCargoBuild != nil || activeCargoTarget != nil {
            if let prevCargoPath = initialState.cargoConfigPath,
               prevCargoPath != cargoPath,
               (initialState.cargoBuildDir != nil || initialState.cargoTargetDir != nil) {
                conflictErrors.append("Existing paused Cargo binding for '\(prevCargoPath)' has not been resumed yet; run `devmac ext resume` first before pausing '\(cargoPath)'.")
            } else {
                if activeCargoBuild != nil, let prevBuild = initialState.cargoBuildDir {
                    conflictErrors.append("Cargo build-dir already has an unresolved paused binding ('\(prevBuild)'); run `devmac ext resume` first.")
                }
                if activeCargoTarget != nil, let prevTarget = initialState.cargoTargetDir {
                    conflictErrors.append("Cargo target-dir already has an unresolved paused binding ('\(prevTarget)'); run `devmac ext resume` first.")
                }
            }
        }
        if activeGoCache != nil || activeGoMod != nil {
            if let prevGoEnv = initialState.goEnvPath,
               let curGoEnv = goEnvPath,
               prevGoEnv != curGoEnv,
               (initialState.goCache != nil || initialState.goModCache != nil) {
                conflictErrors.append("Existing paused Go binding for '\(prevGoEnv)' has not been resumed yet; run `devmac ext resume` first before pausing '\(curGoEnv)'.")
            } else {
                if activeGoCache != nil, let prevGo = initialState.goCache {
                    conflictErrors.append("Go GOCACHE already has an unresolved paused binding ('\(prevGo)'); run `devmac ext resume` first.")
                }
                if activeGoMod != nil, let prevMod = initialState.goModCache {
                    conflictErrors.append("Go GOMODCACHE already has an unresolved paused binding ('\(prevMod)'); run `devmac ext resume` first.")
                }
            }
        }
        if activeXcode != nil, let prevXcode = initialState.xcodeDerivedData {
            conflictErrors.append("Xcode DerivedData already has an unresolved paused binding ('\(prevXcode)'); run `devmac ext resume` first.")
        }
        if activeSccache != nil, let prevSccache = initialState.sccacheDir {
            conflictErrors.append("sccache LaunchAgent already has an unresolved paused binding ('\(prevSccache)'); run `devmac ext resume` first.")
        }
        if !conflictErrors.isEmpty {
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "pause",
                succeeded: false,
                changedBindings: [],
                failedBindings: conflictErrors,
                notes: notes,
                message: "Refusing to pause: would overwrite unresolved paused recovery bindings."
            )
        }

        // Pre-populate planned state, verify manifest volume UUIDs, and save BEFORE mutating anything!
        var uuidErrors: [String] = []
        if let v = activeCargoBuild, let vol = volumeRoot(from: v) {
            plannedState.cargoConfigPath = cargoPath
            plannedState.cargoBuildDir = v
            plannedState.cargoBuildFallback = cargoBuildFallback
            if let err = recordVolumeUUID(vol, into: &plannedState, manifest: manifest, runner: runner, fs: fs) { uuidErrors.append(err) }
        }
        if let v = activeCargoTarget, let vol = volumeRoot(from: v) {
            plannedState.cargoConfigPath = cargoPath
            plannedState.cargoTargetDir = v
            plannedState.cargoTargetFallback = cargoTargetFallback
            if let err = recordVolumeUUID(vol, into: &plannedState, manifest: manifest, runner: runner, fs: fs) { uuidErrors.append(err) }
        }
        if let v = activeXcode, let vol = volumeRoot(from: v) {
            plannedState.xcodeDerivedData = v
            plannedState.xcodeDerivedDataFallback = xcodeFallback
            if let err = recordVolumeUUID(vol, into: &plannedState, manifest: manifest, runner: runner, fs: fs) { uuidErrors.append(err) }
        }
        if let v = activeSccache, let vol = volumeRoot(from: v) {
            plannedState.sccacheDir = v
            plannedState.sccacheDirFallback = sccacheFallback
            // DM-06: Mark sccache reload pending BEFORE mutating the plist so an interruption between
            // plist write and launchctl bootstrap is always detected and retried on the next pause!
            plannedState.sccacheNeedsReload = true
            if let err = recordVolumeUUID(vol, into: &plannedState, manifest: manifest, runner: runner, fs: fs) { uuidErrors.append(err) }
        }
        if let v = activeGoCache, let vol = volumeRoot(from: v) {
            plannedState.goCache = v
            plannedState.goCacheFallback = goCacheFallback
            plannedState.goEnvPath = goEnvPath
            if let err = recordVolumeUUID(vol, into: &plannedState, manifest: manifest, runner: runner, fs: fs) { uuidErrors.append(err) }
        }
        if let v = activeGoMod, let vol = volumeRoot(from: v) {
            plannedState.goModCache = v
            plannedState.goModCacheFallback = goModFallback
            plannedState.goEnvPath = goEnvPath
            if let err = recordVolumeUUID(vol, into: &plannedState, manifest: manifest, runner: runner, fs: fs) { uuidErrors.append(err) }
        }

        if !uuidErrors.isEmpty {
            let uniqueErrors = Array(Set(uuidErrors)).sorted()
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "pause",
                succeeded: false,
                changedBindings: [],
                failedBindings: uniqueErrors,
                notes: notes,
                message: "Refusing to pause: mounted volume UUID does not match saved host manifest."
            )
        }

        // R6-14 / Opus P2-1: Check if a prior `ext pause` wrote the local sccache plist fallback but failed to reload launchd!
        let currentSccacheDir = plistText.flatMap { extractPlistEnvValue(key: "SCCACHE_DIR", from: $0) }
        let needsPendingSccachePauseReload = activeSccache == nil
            && initialState.sccacheNeedsReload == true
            && initialState.sccacheDir != nil
            && currentSccacheDir != nil
            && currentSccacheDir == initialState.sccacheDirFallback

        if activeCargoBuild == nil && activeCargoTarget == nil && activeXcode == nil && activeSccache == nil && activeGoCache == nil && activeGoMod == nil && !needsPendingSccachePauseReload {
            if initialState.sccacheNeedsReload == true {
                failures.append("A previous sccache LaunchAgent pause reload did not complete (`sccacheNeedsReload=true`), and the current plist does not match the expected fallback; inspect \(plistPath).")
            }
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "pause",
                succeeded: failures.isEmpty,
                changedBindings: [],
                failedBindings: failures,
                notes: notes,
                message: failures.isEmpty
                    ? "No active persistent /Volumes/... bindings found to pause."
                    : "Pause check encountered \(failures.count) error(s)."
            )
        }

        // Helper: R6-16 — transfer already-verified UUID from plannedState into persistedState instead of re-probing diskutil!
        func commitPlannedUUID(for path: String) {
            guard let vol = volumeRoot(from: path) else { return }
            if persistedState.volumePath == nil { persistedState.volumePath = vol }
            if let verified = plannedState.volumeUUIDs[vol], !verified.isEmpty {
                persistedState.volumeUUIDs[vol] = verified
            }
        }

        if !dryRun {
            try savePausedState(plannedState, fs: fs)
        }

        // 1. Cargo build-dir & target-dir (commit recovery state ONLY after fs.writeString succeeds)
        if var toml = cargoToml, (activeCargoBuild != nil || activeCargoTarget != nil) {
            var stagedChanges: [String] = []
            var stagedBuild: String? = nil
            var stagedTarget: String? = nil
            var tomlMutated = false
            if let active = activeCargoBuild {
                let rep = ManagedBlock.replaceCargoBuildString(key: "build-dir", newValue: cargoBuildFallback, in: toml)
                switch rep.status {
                case .replaced:
                    toml = rep.updated
                    tomlMutated = true
                    stagedBuild = active
                    stagedChanges.append("Cargo build-dir: \(active) -> \(cargoBuildFallback)")
                case .alreadyMatches:
                    stagedBuild = active
                    stagedChanges.append("Cargo build-dir: \(active) -> \(cargoBuildFallback)")
                case .notFound:
                    failures.append("Cargo build-dir: failed replacing [build] build-dir in \(cargoPath)")
                }
            }
            if let active = activeCargoTarget {
                let rep = ManagedBlock.replaceCargoBuildString(key: "target-dir", newValue: cargoTargetFallback, in: toml)
                switch rep.status {
                case .replaced:
                    toml = rep.updated
                    tomlMutated = true
                    stagedTarget = active
                    stagedChanges.append("Cargo target-dir: \(active) -> \(cargoTargetFallback)")
                case .alreadyMatches:
                    stagedTarget = active
                    stagedChanges.append("Cargo target-dir: \(active) -> \(cargoTargetFallback)")
                case .notFound:
                    failures.append("Cargo target-dir: failed replacing [build] target-dir in \(cargoPath)")
                }
            }
            if dryRun {
                changes.append(contentsOf: stagedChanges)
            } else if tomlMutated {
                do {
                    try fs.createDirectory(atPath: "\(localRoot)/cargo")
                    try fs.writeString(toml, toPath: cargoPath)
                    changes.append(contentsOf: stagedChanges)
                    if let active = stagedBuild {
                        persistedState.cargoConfigPath = cargoPath
                        persistedState.cargoBuildDir = active
                        persistedState.cargoBuildFallback = cargoBuildFallback
                        commitPlannedUUID(for: active)
                    }
                    if let active = stagedTarget {
                        persistedState.cargoConfigPath = cargoPath
                        persistedState.cargoTargetDir = active
                        persistedState.cargoTargetFallback = cargoTargetFallback
                        commitPlannedUUID(for: active)
                    }
                } catch {
                    failures.append("Cargo config write failed: \(error.localizedDescription)")
                }
            }
        }

        // 2. Xcode DerivedData
        if let active = activeXcode {
            if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner) {
                failures.append("Xcode DerivedData (IDECustomDerivedDataLocation) is enforced by an MDM profile and cannot be paused locally.")
            } else if dryRun {
                changes.append("Xcode DerivedData: \(active) -> \(xcodeFallback)")
            } else {
                do {
                    try fs.createDirectory(atPath: xcodeFallback)
                    let res = runner.run("/usr/bin/defaults", ["write", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation", "-string", xcodeFallback])
                    if res.succeeded {
                        changes.append("Xcode DerivedData: \(active) -> \(xcodeFallback)")
                        persistedState.xcodeDerivedData = active
                        persistedState.xcodeDerivedDataFallback = xcodeFallback
                        commitPlannedUUID(for: active)
                    } else {
                        failures.append("Xcode DerivedData defaults write failed: \(res.stderr)")
                    }
                } catch {
                    failures.append("Xcode DerivedData fallback mkdir failed: \(error.localizedDescription)")
                }
            }
        }

        // 3. sccache LaunchAgent (also retries pending pause reload from an earlier failed bootout/bootstrap! — R6-14 / Opus P2-1)
        if let active = activeSccache, let plist = plistText {
            if dryRun {
                changes.append("sccache LaunchAgent: \(active) -> \(sccacheFallback)")
            } else {
                do {
                    try fs.createDirectory(atPath: sccacheFallback)
                    guard let data = plist.data(using: .utf8),
                          var obj = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          var env = obj["EnvironmentVariables"] as? [String: Any] else {
                        failures.append("sccache LaunchAgent: unreadable plist at \(plistPath)")
                        throw NSError(domain: "DevMacCore", code: 2)
                    }
                    env["SCCACHE_DIR"] = sccacheFallback
                    obj["EnvironmentVariables"] = env
                    let rendered = try RuleHelpers.encodeXMLPlist(obj)
                    try fs.writeString(rendered, toPath: plistPath)
                    persistedState.sccacheDir = active
                    persistedState.sccacheDirFallback = sccacheFallback
                    commitPlannedUUID(for: active)
                    if let sccacheBin = runner.which("sccache") {
                        _ = runner.run(sccacheBin, ["--stop-server"])
                    }
                    let uid = getuid()
                    if let bootoutErr = verifiedUserBootout(label: RustCacheEnvAndDaemonRule.sccacheAgentLabel, uid: uid, runner: runner) {
                        persistedState.sccacheNeedsReload = true
                        failures.append("sccache LaunchAgent reload failed: \(bootoutErr)")
                    } else {
                        let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                        if !boot.succeeded {
                            persistedState.sccacheNeedsReload = true
                            failures.append("sccache LaunchAgent reload failed: \(boot.stderr)")
                        } else {
                            persistedState.sccacheNeedsReload = nil
                            changes.append("sccache LaunchAgent: \(active) -> \(sccacheFallback)")
                        }
                    }
                } catch {
                    if failures.last?.hasPrefix("sccache") != true {
                        failures.append("sccache LaunchAgent pause failed: \(error.localizedDescription)")
                    }
                }
            }
        } else if needsPendingSccachePauseReload {
            if dryRun {
                changes.append("sccache LaunchAgent: retry reload for paused fallback \(initialState.sccacheDirFallback ?? sccacheFallback)")
            } else {
                if let sccacheBin = runner.which("sccache") {
                    _ = runner.run(sccacheBin, ["--stop-server"])
                }
                let uid = getuid()
                if let bootoutErr = verifiedUserBootout(label: RustCacheEnvAndDaemonRule.sccacheAgentLabel, uid: uid, runner: runner) {
                    persistedState.sccacheNeedsReload = true
                    failures.append("sccache LaunchAgent reload retry failed: \(bootoutErr)")
                } else {
                    let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                    if !boot.succeeded {
                        persistedState.sccacheNeedsReload = true
                        failures.append("sccache LaunchAgent reload retry failed: \(boot.stderr)")
                    } else {
                        persistedState.sccacheNeedsReload = nil
                        changes.append("sccache LaunchAgent: completed pending pause reload (\(initialState.sccacheDirFallback ?? sccacheFallback))")
                    }
                }
            }
        }

        // 4. Go GOCACHE / GOMODCACHE
        if let goBin {
            let goEnv = RuleHelpers.goCommandEnvironment(goEnvOverride: goEnvPath)
            if let active = activeGoCache {
                if dryRun {
                    changes.append("Go GOCACHE: \(active) -> \(goCacheFallback)")
                } else {
                    do {
                        try fs.createDirectory(atPath: goCacheFallback)
                        let res = runner.run(goBin, arguments: ["env", "-w", "GOCACHE=\(goCacheFallback)"], environment: goEnv, timeoutSeconds: 15)
                        if res.succeeded {
                            changes.append("Go GOCACHE: \(active) -> \(goCacheFallback)")
                            persistedState.goCache = active
                            persistedState.goCacheFallback = goCacheFallback
                            persistedState.goEnvPath = goEnvPath
                            commitPlannedUUID(for: active)
                        } else {
                            failures.append("Go GOCACHE pause failed: \(res.stderr)")
                        }
                    } catch {
                        failures.append("Go GOCACHE fallback mkdir failed: \(error.localizedDescription)")
                    }
                }
            }
            if let active = activeGoMod {
                if dryRun {
                    changes.append("Go GOMODCACHE: \(active) -> \(goModFallback)")
                } else {
                    do {
                        try fs.createDirectory(atPath: goModFallback)
                        let res = runner.run(goBin, arguments: ["env", "-w", "GOMODCACHE=\(goModFallback)"], environment: goEnv, timeoutSeconds: 15)
                        if res.succeeded {
                            changes.append("Go GOMODCACHE: \(active) -> \(goModFallback)")
                            persistedState.goModCache = active
                            persistedState.goModCacheFallback = goModFallback
                            persistedState.goEnvPath = goEnvPath
                            commitPlannedUUID(for: active)
                        } else {
                            failures.append("Go GOMODCACHE pause failed: \(res.stderr)")
                        }
                    } catch {
                        failures.append("Go GOMODCACHE fallback mkdir failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        // Persist final accurate state of what was actually paused
        if !dryRun {
            if !persistedState.isEmpty {
                try savePausedState(persistedState, fs: fs)
                let legacyPath = legacyRustPausedPath(fs: fs)
                if fs.fileExists(atPath: legacyPath) {
                    try? fs.removeRegularFile(atPath: legacyPath)
                }
            } else {
                try clearPausedStateFiles(fs: fs)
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
            notes: notes,
            message: ok
                ? "\(verb) \(changes.count) persistent external binding(s) to local ~/DevBuild.noindex fallback. Run `devmac ext resume` when reconnected."
                : "Pause completed with \(failures.count) failure(s); recovery state updated at \(pausedStatePath(fs: fs))."
        )
    }

    private static func verifyTargetVolumeMounted(
        for path: String,
        state: ExternalPausedState,
        fs: FileSystemProviding,
        runner: CommandRunner,
        notes: inout [String]
    ) -> String? {
        guard let vol = volumeRoot(from: path) else { return nil }
        // Allow resuming onto an already-bound APFS SSD even when free headroom dropped below 10 GiB (so users aren't trapped paused),
        // while emitting a clear low-headroom warning note (R6-26).
        switch VolumeInspector.validateForRustBuilds(atPath: vol, runner: runner, fs: fs, minimumFreeGiB: 0) {
        case .rejected(let reason, _):
            return reason
        case .valid(let liveInfo):
            if let expectedUUID = state.volumeUUIDs[vol], !expectedUUID.isEmpty {
                guard let liveUUID = liveInfo.volumeUUID, !liveUUID.isEmpty else {
                    return "Cannot verify volume UUID at \(vol) (expected \(expectedUUID)); refusing to resume onto unverified volume."
                }
                guard liveUUID == expectedUUID else {
                    return "Volume UUID mismatch at \(vol) (expected \(expectedUUID), found \(liveUUID))."
                }
            }
            if liveInfo.freeGiB < VolumeInspector.minimumFreeGiB {
                let warn = "Warning: \(vol) currently has only \(liveInfo.freeGiB) GiB free (< \(VolumeInspector.minimumFreeGiB) GiB recommended headroom); consider running `devmac gc --apply`."
                if !notes.contains(warn) { notes.append(warn) }
            }
            return nil
        }
    }

    /// Incrementally restores paused bindings per-volume, checking for user modifications made while paused
    /// and checkpointing `ext-paused-state.json` after each successful binding.
    public static func resume(fs: FileSystemProviding, runner: CommandRunner, dryRun: Bool) throws -> ExternalTransitionResult {
        let state: ExternalPausedState
        switch loadPausedStateResult(fs: fs) {
        case .corrupt(let err):
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "resume",
                succeeded: false,
                changedBindings: [],
                failedBindings: ["Paused state file is corrupt or unreadable: \(err)"],
                notes: ["Inspect or repair \(pausedStatePath(fs: fs)) before resuming."],
                message: "Refusing to resume while recovery state file is corrupt."
            )
        case .absent:
            return ExternalTransitionResult(
                dryRun: dryRun,
                action: "resume",
                succeeded: true,
                changedBindings: [],
                failedBindings: [],
                notes: [],
                message: "No paused external offload state found."
            )
        case .loaded(let loaded):
            guard !loaded.isEmpty else {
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
            state = loaded
        }

        var remaining = state
        var changes: [String] = []
        var failures: [String] = []
        var notes: [String] = []
        let activeBuildProcs = RuleHelpers.runningProcesses(matchingNames: ["cargo", "rustc", "xcodebuild", "Xcode", "go"], runner: runner)
        if !activeBuildProcs.isEmpty {
            notes.append("Warning: active build/IDE process(es) detected (\(activeBuildProcs.joined(separator: ", "))) — quit Xcode or finish active builds so resumed paths take effect cleanly.")
        }

        @discardableResult
        func checkpoint() -> Bool {
            guard !dryRun else { return true }
            do {
                if remaining.isEmpty {
                    try clearPausedStateFiles(fs: fs)
                } else {
                    try savePausedState(remaining, fs: fs)
                }
                return true
            } catch {
                failures.append("Failed persisting paused-state checkpoint at \(pausedStatePath(fs: fs)): \(error.localizedDescription)")
                return false
            }
        }

        // 1. Cargo build-dir & target-dir (always restore the EXACT Cargo config file paused, immune to later CARGO_HOME changes!)
        let cargoPath = state.cargoConfigPath ?? RuleHelpers.resolveCargoConfigPath(fs: fs)
        if let savedCargo = state.cargoBuildDir {
            if let err = verifyTargetVolumeMounted(for: savedCargo, state: state, fs: fs, runner: runner, notes: &notes) {
                failures.append("Cargo build-dir: \(err)")
            } else if let toml = try? fs.readString(atPath: cargoPath) {
                let current = ManagedBlock.extractCargoBuildString(key: "build-dir", from: toml)
                if current == savedCargo {
                    changes.append("Cargo build-dir already set to \(savedCargo)")
                    remaining.cargoBuildDir = nil
                    remaining.cargoBuildFallback = nil
                    checkpoint()
                } else if let expected = state.cargoBuildFallback, current != expected {
                    let foundDesc = current.map { "'\($0)'" } ?? "absent/removed"
                    failures.append("Cargo build-dir was modified while paused (found \(foundDesc), expected paused fallback '\(expected)'); refusing to overwrite.")
                } else {
                    let rep = ManagedBlock.replaceCargoBuildString(key: "build-dir", newValue: savedCargo, in: toml)
                    switch rep.status {
                    case .replaced:
                        do {
                            if !dryRun { try fs.writeString(rep.updated, toPath: cargoPath) }
                            changes.append("Cargo build-dir -> \(savedCargo)")
                            remaining.cargoBuildDir = nil
                            remaining.cargoBuildFallback = nil
                            checkpoint()
                        } catch {
                            failures.append("Cargo build-dir write failed: \(error.localizedDescription)")
                        }
                    case .alreadyMatches:
                        changes.append("Cargo build-dir already set to \(savedCargo)")
                        remaining.cargoBuildDir = nil
                        remaining.cargoBuildFallback = nil
                        checkpoint()
                    case .notFound:
                        failures.append("Cargo build-dir: could not find [build] build-dir entry in \(cargoPath)")
                    }
                }
            } else {
                failures.append("Cargo build-dir: \(cargoPath) is missing or unreadable")
            }
        }

        if let savedTarget = state.cargoTargetDir {
            if let err = verifyTargetVolumeMounted(for: savedTarget, state: state, fs: fs, runner: runner, notes: &notes) {
                failures.append("Cargo target-dir: \(err)")
            } else if let toml = try? fs.readString(atPath: cargoPath) {
                let current = ManagedBlock.extractCargoBuildString(key: "target-dir", from: toml)
                if current == savedTarget {
                    changes.append("Cargo target-dir already set to \(savedTarget)")
                    remaining.cargoTargetDir = nil
                    remaining.cargoTargetFallback = nil
                    checkpoint()
                } else if let expected = state.cargoTargetFallback, current != expected {
                    let foundDesc = current.map { "'\($0)'" } ?? "absent/removed"
                    failures.append("Cargo target-dir was modified while paused (found \(foundDesc), expected paused fallback '\(expected)'); refusing to overwrite.")
                } else {
                    let rep = ManagedBlock.replaceCargoBuildString(key: "target-dir", newValue: savedTarget, in: toml)
                    switch rep.status {
                    case .replaced:
                        do {
                            if !dryRun { try fs.writeString(rep.updated, toPath: cargoPath) }
                            changes.append("Cargo target-dir -> \(savedTarget)")
                            remaining.cargoTargetDir = nil
                            remaining.cargoTargetFallback = nil
                            checkpoint()
                        } catch {
                            failures.append("Cargo target-dir write failed: \(error.localizedDescription)")
                        }
                    case .alreadyMatches:
                        changes.append("Cargo target-dir already set to \(savedTarget)")
                        remaining.cargoTargetDir = nil
                        remaining.cargoTargetFallback = nil
                        checkpoint()
                    case .notFound:
                        failures.append("Cargo target-dir: could not find [build] target-dir entry in \(cargoPath)")
                    }
                }
            } else {
                failures.append("Cargo target-dir: \(cargoPath) is missing or unreadable")
            }
        }

        // 2. Xcode DerivedData (distinguish absent/deleted from expected paused fallback!)
        if let savedXcode = state.xcodeDerivedData {
            if let err = verifyTargetVolumeMounted(for: savedXcode, state: state, fs: fs, runner: runner, notes: &notes) {
                failures.append("Xcode DerivedData: \(err)")
            } else {
                switch RuleHelpers.inspectDefault(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner) {
                case .unreadable(let err):
                    failures.append("Xcode DerivedData could not be read (\(err)); refusing to overwrite.")
                case .absent:
                    if let expected = state.xcodeDerivedDataFallback {
                        failures.append("Xcode DerivedData was deleted or reverted while paused (expected paused fallback '\(expected)'); refusing to overwrite.")
                    } else if dryRun {
                        if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner) {
                            failures.append("Xcode DerivedData (IDECustomDerivedDataLocation) is enforced by an MDM profile and cannot be resumed locally.")
                        } else {
                            changes.append("Xcode DerivedData -> \(savedXcode)")
                            remaining.xcodeDerivedData = nil
                            remaining.xcodeDerivedDataFallback = nil
                        }
                    } else if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner) {
                        failures.append("Xcode DerivedData (IDECustomDerivedDataLocation) is enforced by an MDM profile and cannot be resumed locally.")
                    } else {
                        do {
                            try fs.createDirectory(atPath: savedXcode)
                            let res = runner.run("/usr/bin/defaults", ["write", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation", "-string", savedXcode])
                            if res.succeeded {
                                changes.append("Xcode DerivedData -> \(savedXcode)")
                                remaining.xcodeDerivedData = nil
                                remaining.xcodeDerivedDataFallback = nil
                                checkpoint()
                            } else {
                                failures.append("Xcode DerivedData: defaults write failed (\(res.stderr))")
                            }
                        } catch {
                            failures.append("Xcode DerivedData resume failed: \(error.localizedDescription)")
                        }
                    }
                case .present(let current, _):
                    if current == savedXcode {
                        changes.append("Xcode DerivedData already set to \(savedXcode)")
                        remaining.xcodeDerivedData = nil
                        remaining.xcodeDerivedDataFallback = nil
                        checkpoint()
                    } else if let expected = state.xcodeDerivedDataFallback, current != expected {
                        failures.append("Xcode DerivedData was modified while paused (found '\(current)', expected '\(expected)'); refusing to overwrite manual edit.")
                    } else if dryRun {
                        if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner) {
                            failures.append("Xcode DerivedData (IDECustomDerivedDataLocation) is enforced by an MDM profile and cannot be resumed locally.")
                        } else {
                            changes.append("Xcode DerivedData -> \(savedXcode)")
                            remaining.xcodeDerivedData = nil
                            remaining.xcodeDerivedDataFallback = nil
                        }
                    } else if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.dt.Xcode", key: "IDECustomDerivedDataLocation", runner: runner) {
                        failures.append("Xcode DerivedData (IDECustomDerivedDataLocation) is enforced by an MDM profile and cannot be resumed locally.")
                    } else {
                        do {
                            try fs.createDirectory(atPath: savedXcode)
                            let res = runner.run("/usr/bin/defaults", ["write", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation", "-string", savedXcode])
                            if res.succeeded {
                                changes.append("Xcode DerivedData -> \(savedXcode)")
                                remaining.xcodeDerivedData = nil
                                remaining.xcodeDerivedDataFallback = nil
                                checkpoint()
                            } else {
                                failures.append("Xcode DerivedData: defaults write failed (\(res.stderr))")
                            }
                        } catch {
                            failures.append("Xcode DerivedData resume failed: \(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        // 3. sccache LaunchAgent (verify agent is actually loaded in launchd even when plist already has savedSccache!)
        if let savedSccache = state.sccacheDir {
            if let err = verifyTargetVolumeMounted(for: savedSccache, state: state, fs: fs, runner: runner, notes: &notes) {
                failures.append("sccache LaunchAgent: \(err)")
            } else {
                let plistPath = fs.expandTilde(RustCacheEnvAndDaemonRule.sccacheAgentRelPath)
                if let plist = try? fs.readString(atPath: plistPath),
                   let data = plist.data(using: .utf8),
                   var obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   var env = obj["EnvironmentVariables"] as? [String: Any] {
                    let current = env["SCCACHE_DIR"] as? String
                    let uid = getuid()
                    let isLoaded = runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(RustCacheEnvAndDaemonRule.sccacheAgentLabel)"]).succeeded
                    let needsReload = state.sccacheNeedsReload == true

                    if current == savedSccache && isLoaded && !needsReload {
                        changes.append("sccache LaunchAgent already set to \(savedSccache) and loaded")
                        remaining.sccacheDir = nil
                        remaining.sccacheDirFallback = nil
                        remaining.sccacheNeedsReload = nil
                        checkpoint()
                    } else if current == savedSccache && (!isLoaded || needsReload) {
                        if dryRun {
                            changes.append("sccache LaunchAgent -> reload \(savedSccache)")
                            remaining.sccacheDir = nil
                            remaining.sccacheDirFallback = nil
                            remaining.sccacheNeedsReload = nil
                        } else {
                            do {
                                try fs.createDirectory(atPath: savedSccache)
                                if let sccacheBin = runner.which("sccache") {
                                    _ = runner.run(sccacheBin, ["--stop-server"])
                                }
                                remaining.sccacheNeedsReload = true
                                if checkpoint() {
                                    if let bootoutErr = verifiedUserBootout(label: RustCacheEnvAndDaemonRule.sccacheAgentLabel, uid: uid, runner: runner) {
                                        failures.append("sccache LaunchAgent reload failed: \(bootoutErr)")
                                    } else {
                                        let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                                        if boot.succeeded {
                                            changes.append("sccache LaunchAgent reloaded for \(savedSccache)")
                                            remaining.sccacheDir = nil
                                            remaining.sccacheDirFallback = nil
                                            remaining.sccacheNeedsReload = nil
                                            checkpoint()
                                        } else {
                                            failures.append("sccache LaunchAgent bootstrap failed: \(boot.stderr)")
                                        }
                                    }
                                }
                            } catch {
                                failures.append("sccache LaunchAgent resume failed: \(error.localizedDescription)")
                            }
                        }
                    } else if let expected = state.sccacheDirFallback, current != expected {
                        let foundDesc = current.map { "'\($0)'" } ?? "absent"
                        failures.append("sccache LaunchAgent SCCACHE_DIR was modified while paused (found \(foundDesc), expected '\(expected)'); refusing to overwrite manual edit.")
                    } else if dryRun {
                        changes.append("sccache LaunchAgent -> \(savedSccache)")
                        remaining.sccacheDir = nil
                        remaining.sccacheDirFallback = nil
                        remaining.sccacheNeedsReload = nil
                    } else {
                        do {
                            try fs.createDirectory(atPath: savedSccache)
                            env["SCCACHE_DIR"] = savedSccache
                            obj["EnvironmentVariables"] = env
                            let rendered = try RuleHelpers.encodeXMLPlist(obj)
                            // R6-15: Persist reload marker BEFORE rewriting plist and abort if checkpoint fails!
                            remaining.sccacheNeedsReload = true
                            if checkpoint() {
                                try fs.writeString(rendered, toPath: plistPath)
                                if let sccacheBin = runner.which("sccache") {
                                    _ = runner.run(sccacheBin, ["--stop-server"])
                                }
                                if let bootoutErr = verifiedUserBootout(label: RustCacheEnvAndDaemonRule.sccacheAgentLabel, uid: uid, runner: runner) {
                                    failures.append("sccache LaunchAgent reload failed: \(bootoutErr)")
                                } else {
                                    let boot = runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                                    if boot.succeeded {
                                        changes.append("sccache LaunchAgent -> \(savedSccache)")
                                        remaining.sccacheDir = nil
                                        remaining.sccacheDirFallback = nil
                                        remaining.sccacheNeedsReload = nil
                                        checkpoint()
                                    } else {
                                        failures.append("sccache LaunchAgent bootstrap failed: \(boot.stderr)")
                                    }
                                }
                            }
                        } catch {
                            failures.append("sccache LaunchAgent resume failed: \(error.localizedDescription)")
                        }
                    }
                } else {
                    failures.append("sccache LaunchAgent plist missing or unreadable at \(plistPath)")
                }
            }
        }

        // 4. Go GOCACHE / GOMODCACHE (never fall back to a different GOENV file when state.goEnvPath is set!)
        if state.goCache != nil || state.goModCache != nil {
            if let goBin = runner.which("go") {
                let goEnv = RuleHelpers.goCommandEnvironment(goEnvOverride: state.goEnvPath)
                let inspectResult: PersistedGoEnvMapResult
                if let overridePath = state.goEnvPath, !overridePath.isEmpty {
                    inspectResult = RuleHelpers.readGoEnvFile(atPath: overridePath, fs: fs)
                } else {
                    inspectResult = RuleHelpers.inspectPersistedGoEnv(goBin: goBin, runner: runner, fs: fs)
                }

                switch inspectResult {
                case .disabled:
                    failures.append("Go persistent GOENV is disabled (`GOENV=off`); cannot resume Go caches.")
                case .unreadable(let err):
                    failures.append("Go GOENV unreadable (\(err)); refusing to overwrite Go caches.")
                case .values(_, let persistedMap):
                    if let savedGoCache = state.goCache {
                        if let err = verifyTargetVolumeMounted(for: savedGoCache, state: state, fs: fs, runner: runner, notes: &notes) {
                            failures.append("Go GOCACHE: \(err)")
                        } else if persistedMap["GOCACHE"] == savedGoCache {
                            changes.append("Go GOCACHE already set to \(savedGoCache)")
                            remaining.goCache = nil
                            remaining.goCacheFallback = nil
                            checkpoint()
                        } else if let expected = state.goCacheFallback, persistedMap["GOCACHE"] != expected {
                            let foundDesc = persistedMap["GOCACHE"].map { "'\($0)'" } ?? "absent/unset"
                            failures.append("Go GOCACHE was modified or unset while paused (found \(foundDesc), expected '\(expected)'); refusing to overwrite.")
                        } else if dryRun {
                            changes.append("Go GOCACHE -> \(savedGoCache)")
                            remaining.goCache = nil
                            remaining.goCacheFallback = nil
                        } else {
                            do {
                                try fs.createDirectory(atPath: savedGoCache)
                                let res = runner.run(goBin, arguments: ["env", "-w", "GOCACHE=\(savedGoCache)"], environment: goEnv, timeoutSeconds: 15)
                                if res.succeeded {
                                    changes.append("Go GOCACHE -> \(savedGoCache)")
                                    remaining.goCache = nil
                                    remaining.goCacheFallback = nil
                                    checkpoint()
                                } else {
                                    failures.append("Go GOCACHE restore failed: \(res.stderr)")
                                }
                            } catch {
                                failures.append("Go GOCACHE resume failed: \(error.localizedDescription)")
                            }
                        }
                    }
                    if let savedGoMod = state.goModCache {
                        if let err = verifyTargetVolumeMounted(for: savedGoMod, state: state, fs: fs, runner: runner, notes: &notes) {
                            failures.append("Go GOMODCACHE: \(err)")
                        } else if persistedMap["GOMODCACHE"] == savedGoMod {
                            changes.append("Go GOMODCACHE already set to \(savedGoMod)")
                            remaining.goModCache = nil
                            remaining.goModCacheFallback = nil
                            checkpoint()
                        } else if let expected = state.goModCacheFallback, persistedMap["GOMODCACHE"] != expected {
                            let foundDesc = persistedMap["GOMODCACHE"].map { "'\($0)'" } ?? "absent/unset"
                            failures.append("Go GOMODCACHE was modified or unset while paused (found \(foundDesc), expected '\(expected)'); refusing to overwrite.")
                        } else if dryRun {
                            changes.append("Go GOMODCACHE -> \(savedGoMod)")
                            remaining.goModCache = nil
                            remaining.goModCacheFallback = nil
                        } else {
                            do {
                                try fs.createDirectory(atPath: savedGoMod)
                                let res = runner.run(goBin, arguments: ["env", "-w", "GOMODCACHE=\(savedGoMod)"], environment: goEnv, timeoutSeconds: 15)
                                if res.succeeded {
                                    changes.append("Go GOMODCACHE -> \(savedGoMod)")
                                    remaining.goModCache = nil
                                    remaining.goModCacheFallback = nil
                                    checkpoint()
                                } else {
                                    failures.append("Go GOMODCACHE restore failed: \(res.stderr)")
                                }
                            } catch {
                                failures.append("Go GOMODCACHE resume failed: \(error.localizedDescription)")
                            }
                        }
                    }
                }
            } else {
                failures.append("Go binary not found on PATH; retained Go bindings in paused state.")
            }
        }

        // Finalize ext-paused-state.json
        if !dryRun {
            if remaining.isEmpty {
                try clearPausedStateFiles(fs: fs)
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
