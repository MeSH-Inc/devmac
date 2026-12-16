import Foundation
import CryptoKit

public enum DetectedShell: String, Sendable, Equatable {
    case zsh
    case bash
    case fish

    public static func from(loginShellPath: String) -> DetectedShell {
        let lower = URL(fileURLWithPath: loginShellPath).lastPathComponent.lowercased()
        if lower == "fish" { return .fish }
        if lower == "bash" { return .bash }
        return .zsh
    }
}

public enum DefaultsReadResult: Sendable, Equatable {
    case present(value: String, plistType: String?)
    case absent
    case unreadable(String)
}

public enum ExistingUTF8ReadResult: Sendable, Equatable {
    case absent
    case content(String)
    case unreadable(String)
}

public enum PersistedGoEnvResult: Sendable, Equatable {
    case present(value: String, goEnvPath: String)
    case absent(goEnvPath: String)
    case disabled
    case unreadable(String)
}

public enum PersistedGoEnvMapResult: Sendable, Equatable {
    case values(goEnvPath: String, map: [String: String])
    case disabled
    case unreadable(String)
}

public enum ZshNonInteractiveStatus: Sendable, Equatable {
    case notApplicable
    case coveredByZshenv
    case earlyReturnInZshrc(lineNumber: Int)
    case zshrcOnly
}

public enum TMExclusionProbe: Sendable, Equatable {
    case excluded
    case included
    case unknown(String)
}

public struct SettingContext: Sendable {
    public let fs: FileSystemProviding
    public let runner: CommandRunner
    public let hardware: HardwareProfile
    public let profile: Profile
    public let role: HostRole
    public let preset: Preset?
    public let externalVolumePath: String?
    /// Expected external volume UUID from saved manifest (blocks silent rebinding if another drive shares the mount point).
    public let expectedExternalVolumeUUID: String?
    public let gpuWiredLimitGiB: Int?
    public let rustOptions: RustOptions
    public let openGuidedPanes: Bool
    public let allowSudo: Bool
    public let noShellRC: Bool
    public let enabledModules: Set<OptInModule>
    public let selectedRuleIDs: Set<String>?
    public let backupDirectory: String
    public let checkpointRecords: (@Sendable ([RevertRecord]) throws -> Void)?

    public init(
        fs: FileSystemProviding,
        runner: CommandRunner,
        hardware: HardwareProfile,
        profile: Profile,
        role: HostRole = .laptop,
        preset: Preset? = nil,
        externalVolumePath: String? = nil,
        expectedExternalVolumeUUID: String? = nil,
        gpuWiredLimitGiB: Int? = nil,
        rustOptions: RustOptions = RustOptions(),
        openGuidedPanes: Bool = false,
        allowSudo: Bool = true,
        noShellRC: Bool = false,
        enabledModules: Set<OptInModule> = [],
        selectedRuleIDs: Set<String>? = nil,
        backupDirectory: String = "",
        checkpointRecords: (@Sendable ([RevertRecord]) throws -> Void)? = nil
    ) {
        self.fs = fs
        self.runner = runner
        self.hardware = hardware
        self.profile = profile
        self.role = role
        self.preset = preset

        let rawExt = externalVolumePath ?? rustOptions.externalVolumePath
        let resolvedExt = rawExt.map { RuleHelpers.normalizeMountPath($0) }
        self.externalVolumePath = resolvedExt
        self.expectedExternalVolumeUUID = expectedExternalVolumeUUID
        self.gpuWiredLimitGiB = gpuWiredLimitGiB

        var mergedRust = rustOptions
        if enabledModules.contains(.rust) {
            mergedRust.enabled = true
        }
        if mergedRust.externalVolumePath == nil, let resolvedExt {
            mergedRust.externalVolumePath = resolvedExt
        } else if let rExt = mergedRust.externalVolumePath {
            mergedRust.externalVolumePath = RuleHelpers.normalizeMountPath(rExt)
        }
        self.rustOptions = mergedRust

        self.openGuidedPanes = openGuidedPanes
        self.allowSudo = allowSudo
        self.noShellRC = noShellRC

        var modules = enabledModules.subtracting(HostRole.allRoleModules).union(role.impliedModules)
        if role == .laptop {
            modules.formUnion(enabledModules.intersection(HostRole.allRoleModules))
        }
        if resolvedExt != nil {
            modules.insert(.extVolume)
        }
        if mergedRust.enabled {
            modules.insert(.rust)
        }
        self.enabledModules = modules
        self.selectedRuleIDs = selectedRuleIDs
        self.backupDirectory = backupDirectory
        self.checkpointRecords = checkpointRecords
    }

    /// Persists in-progress receipt records mid-rule when wired by `DevMacEngine.apply`.
    public func persistRecords(_ records: [RevertRecord]) throws {
        try checkpointRecords?(records)
    }

    public var detectedShell: DetectedShell {
        DetectedShell.from(loginShellPath: fs.loginShellPath)
    }

    public var devmacConfigDir: String {
        fs.expandTilde("~/.config/devmac")
    }

    public var privateTempDir: String {
        "\(devmacConfigDir)/tmp"
    }

    public var shellEnvFile: String {
        switch detectedShell {
        case .zsh: return "\(devmacConfigDir)/env.zsh"
        case .bash: return "\(devmacConfigDir)/env.sh"
        case .fish: return fs.expandTilde("~/.config/fish/conf.d/devmac.fish")
        }
    }

    public var shellRCFile: String? {
        switch detectedShell {
        case .zsh:
            return "\(RuleHelpers.resolveZshConfigDirectory(fs: fs))/.zshrc"
        case .bash:
            // Respect Bash login-shell precedence so creating ~/.bash_profile never shadows an existing ~/.bash_login or ~/.profile!
            for candidate in ["~/.bash_profile", "~/.bash_login", "~/.profile"] {
                let expanded = fs.expandTilde(candidate)
                if fs.fileExists(atPath: expanded) || fs.isSymlink(atPath: expanded) {
                    return expanded
                }
            }
            return fs.expandTilde("~/.bash_profile")
        case .fish:
            return nil
        }
    }

    public var zshrcFile: String {
        "\(RuleHelpers.resolveZshConfigDirectory(fs: fs))/.zshrc"
    }

    public var cargoConfigFile: String {
        RuleHelpers.resolveCargoConfigPath(fs: fs)
    }

    public var localBuildRoot: String {
        fs.expandTilde("~/DevBuild.noindex")
    }

    public var preferredCacheRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-cache.noindex"
        }
        return "\(localBuildRoot)/cache"
    }

    public var preferredBuildRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-build.noindex"
        }
        return localBuildRoot
    }

    public var preferredModelsRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-models.noindex"
        }
        return "\(localBuildRoot)/models"
    }

    public var preferredWorktreesRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-worktrees.noindex"
        }
        return fs.expandTilde("~/Worktrees.noindex")
    }
}

public protocol SettingRule: Sendable {
    var metadata: SettingMetadata { get }
    func audit(context: SettingContext) -> AuditReportItem
    func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome
}

// MARK: - Shared Helpers for Rules

public enum RuleHelpers {
    public static func normalizeMountPath(_ raw: String) -> String {
        guard raw.count > 1 else { return raw }
        var s = raw
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Escapes a literal string for safe inclusion inside POSIX double quotes (`"..."`).
    public static func shellDoubleQuoted(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            switch ch {
            case "\\", "\"", "$", "`":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return "\"\(out)\""
    }

    /// Escapes a literal string for safe inclusion inside POSIX single quotes (`'...'`).
    public static func shellSingleQuoted(_ raw: String) -> String {
        let escaped = raw.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Escapes a literal string for safe inclusion inside Fish single quotes (`'...'`).
    public static func fishSingleQuoted(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            if ch == "\\" || ch == "'" {
                out.append("\\")
            }
            out.append(ch)
        }
        return "'\(out)'"
    }

    /// Escapes a string as a valid TOML 1.0 basic string literal (`"..."`), escaping ALL control chars (`0x00..0x1F`, `0x7F`).
    public static func tomlBasicString(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x5C: out.append("\\\\")
            case 0x22: out.append("\\\"")
            case 0x08: out.append("\\b")
            case 0x09: out.append("\\t")
            case 0x0A: out.append("\\n")
            case 0x0C: out.append("\\f")
            case 0x0D: out.append("\\r")
            case 0x00...0x1F, 0x7F:
                out.append(String(format: "\\u%04X", scalar.value))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return "\"\(out)\""
    }

    /// Serializes a property list dictionary cleanly via `PropertyListSerialization`.
    public static func encodeXMLPlist(_ dictionary: [String: Any]) throws -> String {
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
        guard let str = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "DevMacCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed encoding XML plist as UTF-8."])
        }
        return str
    }

    /// Reads an existing UTF-8 file, distinguishing missing (`nil`) from unreadable/non-UTF-8 (throws!).
    public static func readExistingUTF8OrNil(atPath path: String, fs: FileSystemProviding) throws -> String? {
        guard fs.fileExists(atPath: path) else { return nil }
        return try fs.readString(atPath: path)
    }

    /// Non-throwing structured reader that distinguishes absent vs UTF-8 content vs unreadable/non-UTF-8 file.
    public static func inspectExistingUTF8(atPath path: String, fs: FileSystemProviding) -> ExistingUTF8ReadResult {
        guard fs.fileExists(atPath: path) else { return .absent }
        do {
            return .content(try fs.readString(atPath: path))
        } catch {
            return .unreadable("Existing file \(path) could not be decoded as UTF-8: \(error.localizedDescription)")
        }
    }

    /// Creates a temporary file inside a user-private `0700` directory (`~/.config/devmac/tmp`).
    public static func writePrivateTempFile(
        prefix: String,
        content: String,
        context: SettingContext
    ) throws -> String {
        try context.fs.createDirectory(atPath: context.privateTempDir, posixPermissions: 0o700)
        let path = "\(context.privateTempDir)/\(prefix)-\(UUID().uuidString)"
        try context.fs.writeString(content, toPath: path, posixPermissions: 0o600)
        return path
    }

    /// Stages arbitrary bytes inside the user-private `0700` directory (`~/.config/devmac/tmp`).
    public static func writePrivateTempData(
        prefix: String,
        data: Data,
        fs: FileSystemProviding
    ) throws -> String {
        let tmpDir = fs.expandTilde("~/.config/devmac/tmp")
        try fs.createDirectory(atPath: tmpDir, posixPermissions: 0o700)
        let path = "\(tmpDir)/\(prefix)-\(UUID().uuidString)"
        try fs.writeData(data, toPath: path, posixPermissions: 0o600)
        return path
    }

    /// Resolves the effective Cargo configuration path honoring `CARGO_HOME` and Cargo's legacy
    /// extensionless `config` precedence (`<CARGO_HOME>/config` wins over `config.toml` when present).
    public static func resolveCargoConfigPath(fs: FileSystemProviding) -> String {
        let cargoHome: String
        if let envHome = fs.environmentVariable("CARGO_HOME"), !envHome.isEmpty {
            cargoHome = normalizeMountPath(fs.expandTilde(envHome))
        } else {
            cargoHome = fs.expandTilde("~/.cargo")
        }
        let legacyConfig = "\(cargoHome)/config"
        if fs.fileExists(atPath: legacyConfig) || fs.isSymlink(atPath: legacyConfig) {
            return legacyConfig
        }
        return "\(cargoHome)/config.toml"
    }

    /// Environment for `go env` commands that pins `GOTOOLCHAIN=local` so read-only `status`/`audit`
    /// never trigger automatic Go toolchain downloads.
    public static func goCommandEnvironment(goEnvOverride: String? = nil) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["GOTOOLCHAIN"] = "local"
        if let goEnvOverride, !goEnvOverride.isEmpty {
            env["GOENV"] = goEnvOverride
        }
        return env
    }

    /// Tri-state probe for `tmutil isexcluded <path>` (never treats errors or `[UNKNOWN]` as `[Included]`).
    public static func probeTimeMachineExclusion(_ path: String, runner: CommandRunner) -> TMExclusionProbe {
        let res = runner.run("/usr/bin/tmutil", ["isexcluded", path])
        guard res.succeeded else {
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .unknown(err.isEmpty ? "tmutil isexcluded exited \(res.exitCode)" : err)
        }
        if res.stdout.contains("[Excluded]") { return .excluded }
        if res.stdout.contains("[Included]") { return .included }
        let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return .unknown(out.isEmpty ? "unrecognized tmutil output" : out)
    }

    public static func ensureBackupDirectory(context: SettingContext) throws {
        guard !context.backupDirectory.isEmpty else { return }
        if !context.fs.isDirectory(atPath: context.backupDirectory) {
            try context.fs.createDirectory(atPath: context.backupDirectory)
        }
    }

    private static func parseSectionHashes(_ raw: String?) -> [String: String] {
        guard let raw, !raw.isEmpty else { return [:] }
        var map: [String: String] = [:]
        for line in raw.components(separatedBy: .newlines) where !line.isEmpty {
            if let eq = line.firstIndex(of: "=") {
                let k = String(line[..<eq])
                let v = String(line[line.index(after: eq)...])
                map[k] = v
            }
        }
        return map
    }

    private static func encodeSectionHashes(_ map: [String: String]) -> String {
        map.keys.sorted().map { "\($0)=\(map[$0]!)" }.joined(separator: "\n")
    }

    /// Resolves symlinks along existing parent directories AND the leaf itself (R7-01),
    /// so files created inside symlinked directories (e.g. `~/.cargo -> /Volumes/SSD/cargo`)
    /// accurately reveal their backing `/Volumes/<Name>` mount root!
    public static func resolveDestinationPath(atPath path: String, fs: FileSystemProviding) -> String {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let components = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var current = ""
        for comp in components {
            current = current.isEmpty ? "/\(comp)" : "\(current)/\(comp)"
            if fs.isSymlink(atPath: current) {
                current = fs.resolveSymlinkTarget(atPath: current)
            }
        }
        return current.isEmpty ? normalized : current
    }

    /// Writes a user file atomically with pre-write backup, dangling-symlink tracking, mode preservation,
    /// non-managed content change tracking, post-write SHA-256 fingerprint, AND mandatory receipt checkpointing.
    /// Commits the revert record ONLY AFTER `writeString` succeeds so failed writes never leave
    /// incomplete unfinalized records in the receipt.
    public static func writeManagedFile(
        ruleID: String,
        path: String,
        content: String,
        posixPermissions: Int? = nil,
        managedSection: String? = nil,
        nonManagedContentChanged: Bool = false,
        extraPayload: [String: String] = [:],
        summary: String,
        context: SettingContext,
        records: inout [RevertRecord]
    ) throws {
        let existingRecordIdx = records.firstIndex(where: { $0.kind == .restoreFile && $0.payload["path"] == path })
        let wasSymlink = context.fs.isSymlink(atPath: path)
        let existedBefore = context.fs.fileExists(atPath: path)
        let resolvedTargetPath = Self.resolveDestinationPath(atPath: path, fs: context.fs)
        let priorPerms = existedBefore ? context.fs.posixPermissions(atPath: resolvedTargetPath) : nil
        var stagedBackupPath: String? = nil
        var stagedBackupSHA: String? = nil
        var priorText: String? = nil

        if existingRecordIdx == nil && existedBefore {
            try ensureBackupDirectory(context: context)
            let safeName = path
                .replacingOccurrences(of: "/", with: "__")
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            let backupPath = "\(context.backupDirectory)/\(safeName).bak"
            let priorData = try context.fs.readData(atPath: path)
            try context.fs.writeData(priorData, toPath: backupPath)
            stagedBackupPath = backupPath
            stagedBackupSHA = sha256Hex(of: priorData)
            priorText = String(data: priorData, encoding: .utf8)
        } else if let idx = existingRecordIdx {
            // DM-01: Verify the file on disk still matches the previous coalesced write's fingerprint!
            // If an external editor or dotfile syncer modified the file between two rules in the same
            // apply run, abort instead of silently adopting the user's edit into an `existed=false` or stale-backup receipt.
            if let expectedPrevSHA = records[idx].payload["postApplySHA256"] {
                guard let currentData = try? context.fs.readData(atPath: path) else {
                    throw NSError(
                        domain: "DevMacCore",
                        code: 41,
                        userInfo: [NSLocalizedDescriptionKey: "Concurrent removal or unreadable state detected on \(path) between rules in this apply run; aborting write to protect state."]
                    )
                }
                let currentSHA = sha256Hex(of: currentData)
                if currentSHA != expectedPrevSHA {
                    throw NSError(
                        domain: "DevMacCore",
                        code: 42,
                        userInfo: [NSLocalizedDescriptionKey: "Concurrent modification detected on \(path) between rules in this apply run; aborting write so intervening user edits are preserved."]
                    )
                }
                priorText = String(data: currentData, encoding: .utf8)
            } else if existedBefore {
                priorText = try? context.fs.readString(atPath: path)
            }
        } else if existedBefore {
            priorText = try? context.fs.readString(atPath: path)
        }

        // Automatically detect if non-managed content outside the managed section changed (e.g., `--force-cargo-merge`!).
        var detectedNonManagedChange = nonManagedContentChanged
        if !detectedNonManagedChange, let managedSection, let priorText {
            let priorOutside = ManagedBlock.remove(section: managedSection, from: priorText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let newOutside = ManagedBlock.remove(section: managedSection, from: content)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if priorOutside != newOutside {
                detectedNonManagedChange = true
            }
        }

        let intendedData = Data(content.utf8)
        let intendedPostSHA = sha256Hex(of: intendedData)

        // R6-09: ALWAYS resolve external volume identity from the resolved destination path for EVERY symlink
        // (both valid and dangling symlinks pointing into /Volumes/<Name>/...).
        let externalVolumeInfo: (volume: String, uuid: String?)? = {
            guard let vol = Self.externalVolumeRoot(from: resolvedTargetPath) else { return nil }
            let uuid = VolumeInspector.inspectVolume(atPath: vol, runner: context.runner, fs: context.fs)?.volumeUUID
            return (vol, uuid)
        }()

        // R6-02: Pre-compute intended postApplySHA256 & managedSectionHashes BEFORE writing to disk!
        // If the process crashes after writing the target file but before the final checkpoint, the pre-write
        // checkpoint already carries the exact intended fingerprint so revert recovers cleanly without conflicts.
        let previousRecordSnapshot: RevertRecord? = existingRecordIdx.map { records[$0] }
        let targetIdx: Int
        if let idx = existingRecordIdx {
            targetIdx = idx
            records[idx].payload["postApplySHA256"] = intendedPostSHA
            if detectedNonManagedChange {
                records[idx].payload["nonManagedContentChanged"] = "true"
            } else if records[idx].payload["nonManagedContentChanged"] == nil {
                records[idx].payload["nonManagedContentChanged"] = "false"
            }
            if let ext = externalVolumeInfo {
                records[idx].payload["volume"] = ext.volume
                if let u = ext.uuid, !u.isEmpty { records[idx].payload["volumeUUID"] = u }
            }
            if let managedSection {
                var sections = (records[idx].payload["managedSection"] ?? "")
                    .split(separator: ",")
                    .map(String.init)
                if !sections.contains(managedSection) {
                    sections.append(managedSection)
                    records[idx].payload["managedSection"] = sections.joined(separator: ",")
                }
                if let body = ManagedBlock.extract(section: managedSection, from: content) {
                    var hashes = parseSectionHashes(records[idx].payload["managedSectionHashes"])
                    hashes[managedSection] = sha256Hex(of: Data(body.utf8))
                    records[idx].payload["managedSectionHashes"] = encodeSectionHashes(hashes)
                }
            }
            for (k, v) in extraPayload {
                records[idx].payload[k] = v
            }
            do {
                try context.persistRecords(records)
            } catch {
                if let prev = previousRecordSnapshot { records[idx] = prev }
                throw error
            }
        } else {
            var pendingPayload: [String: String] = [
                "path": path,
                "existed": existedBefore ? "true" : "false",
                "postApplySHA256": intendedPostSHA,
                "nonManagedContentChanged": detectedNonManagedChange ? "true" : "false",
            ]
            if wasSymlink && !existedBefore {
                pendingPayload["wasDanglingSymlink"] = "true"
                pendingPayload["resolvedTargetPath"] = resolvedTargetPath
            }
            if let mode = priorPerms ?? posixPermissions {
                pendingPayload["posixPermissions"] = String(format: "%04o", mode)
            }
            if let stagedBackupPath { pendingPayload["backupPath"] = stagedBackupPath }
            if let stagedBackupSHA { pendingPayload["backupSHA256"] = stagedBackupSHA }
            if let ext = externalVolumeInfo {
                pendingPayload["volume"] = ext.volume
                if let u = ext.uuid, !u.isEmpty { pendingPayload["volumeUUID"] = u }
            }
            if let managedSection {
                pendingPayload["managedSection"] = managedSection
                if let body = ManagedBlock.extract(section: managedSection, from: content) {
                    pendingPayload["managedSectionHashes"] = encodeSectionHashes([managedSection: sha256Hex(of: Data(body.utf8))])
                }
            }
            for (k, v) in extraPayload {
                pendingPayload[k] = v
            }
            targetIdx = records.count
            records.append(RevertRecord(
                ruleID: ruleID,
                kind: .restoreFile,
                summary: summary,
                payload: pendingPayload
            ))
            do {
                try context.persistRecords(records)
            } catch {
                records.remove(at: targetIdx)
                throw error
            }
        }

        // Perform the actual target file write now that backup + intended-fingerprint receipt are durable!
        do {
            try context.fs.writeString(content, toPath: path, posixPermissions: posixPermissions)
        } catch {
            if let prev = previousRecordSnapshot {
                records[targetIdx] = prev
            } else {
                records.remove(at: targetIdx)
            }
            try? context.persistRecords(records)
            throw error
        }

        // DM-01: Never silently adopt unexpected post-write readback bytes as the expected post-apply fingerprint.
        // Keeping `intendedPostSHA` in the receipt ensures `devmac revert` flags a conflict rather than discarding concurrent edits.
        if let postData = try? context.fs.readData(atPath: path) {
            let postSHA = sha256Hex(of: postData)
            if postSHA != intendedPostSHA {
                throw NSError(
                    domain: "DevMacCore",
                    code: 43,
                    userInfo: [NSLocalizedDescriptionKey: "Post-write verification failed on \(path): on-disk content changed concurrently right after write; preserving intended receipt fingerprint so revert will not clobber external edits."]
                )
            }
        }
    }

    /// Extracts `/Volumes/<Name>` when `path` resides on an external mount point.
    public static func externalVolumeRoot(from path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let comps = path.split(separator: "/", omittingEmptySubsequences: true)
        guard comps.count >= 2, comps[0] == "Volumes" else { return nil }
        return "/Volumes/\(comps[1])"
    }

    /// Builds a `.removeDirectoryIfEmpty` record that automatically attaches external volume UUID when path lives on `/Volumes/...`.
    public static func makeDirectoryRevertRecord(
        ruleID: String,
        path: String,
        summary: String,
        context: SettingContext
    ) -> RevertRecord {
        var payload: [String: String] = ["path": path]
        if let vol = externalVolumeRoot(from: path) {
            payload["volume"] = vol
            if let uuid = VolumeInspector.inspectVolume(atPath: vol, runner: context.runner, fs: context.fs)?.volumeUUID, !uuid.isEmpty {
                payload["volumeUUID"] = uuid
            }
        }
        return RevertRecord(
            ruleID: ruleID,
            kind: .removeDirectoryIfEmpty,
            summary: summary,
            payload: payload
        )
    }

    /// Converts simple POSIX `export KEY="VALUE"` lines into fish `set -gx KEY "VALUE"` when shell == .fish.
    public static func renderShellBody(posixLines: String, for shell: DetectedShell) -> String {
        guard shell == .fish else { return posixLines }
        return posixLines.components(separatedBy: .newlines).map { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export "), let eqIdx = line.firstIndex(of: "=") {
                let key = String(line[line.index(line.startIndex, offsetBy: 7)..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                return "set -gx \(key) \(val)"
            }
            if line.hasPrefix("ulimit -n ") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 3 {
                    return "ulimit -n \(parts[2]) 2>/dev/null; or true"
                }
            }
            return raw
        }.joined(separator: "\n")
    }

    /// Renders a mount-aware shell block using literal quoting and outer-scope Fish variables.
    public static func renderMountAwareEnv(
        rootVarName: String,
        externalRoot: String?,
        localFallbackRoot: String,
        exports: [(key: String, subpath: String?)],
        extraStaticExports: [(key: String, value: String)] = [],
        for shell: DetectedShell
    ) -> String {
        var lines: [String] = []
        switch shell {
        case .zsh, .bash:
            let localLit = shellSingleQuoted(localFallbackRoot)
            if let ext = externalRoot {
                let extLit = shellSingleQuoted(ext)
                lines.append("if [ -d \(extLit) ]; then")
                lines.append("  \(rootVarName)=\(extLit)")
                lines.append("else")
                lines.append("  \(rootVarName)=\(localLit)")
                lines.append("fi")
            } else {
                lines.append("\(rootVarName)=\(localLit)")
            }
            for item in exports {
                if let sub = item.subpath, !sub.isEmpty {
                    let subEsc = shellDoubleQuoted(sub).dropFirst().dropLast()
                    lines.append("export \(item.key)=\"${\(rootVarName)}/\(subEsc)\"")
                } else {
                    lines.append("export \(item.key)=\"${\(rootVarName)}\"")
                }
            }
            for item in extraStaticExports {
                lines.append("export \(item.key)=\(shellSingleQuoted(item.value))")
            }
        case .fish:
            let localLit = fishSingleQuoted(localFallbackRoot)
            lines.append("set -l \(rootVarName) \(localLit)")
            if let ext = externalRoot {
                let extLit = fishSingleQuoted(ext)
                lines.append("if test -d \(extLit)")
                lines.append("  set \(rootVarName) \(extLit)")
                lines.append("end")
            }
            for item in exports {
                if let sub = item.subpath, !sub.isEmpty {
                    lines.append("set -gx \(item.key) (string join '/' -- $\(rootVarName) \(fishSingleQuoted(sub)))")
                } else {
                    lines.append("set -gx \(item.key) $\(rootVarName)")
                }
            }
            for item in extraStaticExports {
                lines.append("set -gx \(item.key) \(fishSingleQuoted(item.value))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Checks whether a named managed shell section matches the exact expected rendered body (prevents stale drift!).
    public static func shellEnvSectionMatches(
        section: String,
        expectedBody: String,
        preFormatted: Bool = false,
        context: SettingContext
    ) -> Bool {
        guard let env = try? context.fs.readString(atPath: context.shellEnvFile),
              let existingBody = ManagedBlock.extract(section: section, from: env) else {
            return false
        }
        let desired = (preFormatted ? expectedBody : renderShellBody(posixLines: expectedBody, for: context.detectedShell))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard existingBody.trimmingCharacters(in: .whitespacesAndNewlines) == desired else {
            return false
        }
        if context.noShellRC || context.shellRCFile == nil {
            return true
        }
        if let rcFile = context.shellRCFile,
           let rc = try? context.fs.readString(atPath: rcFile) {
            return ManagedBlock.contains(section: "shell", in: rc)
        }
        return false
    }

    /// Updates a named section in `~/.config/devmac/env.{zsh,sh}` (or fish conf.d)
    /// and hooks `~/.zshrc` / `~/.bash_profile` unless `context.noShellRC` is set.
    public static func upsertShellEnvSection(
        ruleID: String,
        section: String,
        body: String,
        preFormatted: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) throws -> Bool {
        let shell = context.detectedShell
        let formattedBody = preFormatted ? body : renderShellBody(posixLines: body, for: shell)
        let envFile = context.shellEnvFile

        let existingEnv = try readExistingUTF8OrNil(atPath: envFile, fs: context.fs) ?? """
        # Managed by devmac — safe to inspect, reverted via `devmac revert`
        """
        let updatedEnv = try ManagedBlock.safeUpsert(section: section, body: formattedBody, in: existingEnv)
        let envChanged = updatedEnv != existingEnv || !context.fs.fileExists(atPath: envFile)

        var rcChanged = false
        var updatedRC = ""
        if !context.noShellRC, let rcFile = context.shellRCFile {
            let existingRC = try readExistingUTF8OrNil(atPath: rcFile, fs: context.fs) ?? ""
            let envRel = shell == .bash ? "$HOME/.config/devmac/env.sh" : "$HOME/.config/devmac/env.zsh"
            let hookBody = """
            # Load devmac developer environment settings
            [ -f "\(envRel)" ] && . "\(envRel)"
            """
            updatedRC = try ManagedBlock.safeUpsert(section: "shell", body: hookBody, in: existingRC)
            rcChanged = updatedRC != existingRC || !context.fs.fileExists(atPath: rcFile)
        }

        guard envChanged || rcChanged else {
            return false
        }

        if dryRun {
            return true
        }

        if envChanged {
            try writeManagedFile(
                ruleID: ruleID,
                path: envFile,
                content: updatedEnv,
                managedSection: section,
                summary: "Restore \(envFile)",
                context: context,
                records: &records
            )
        }
        if rcChanged, let rcFile = context.shellRCFile {
            try writeManagedFile(
                ruleID: ruleID,
                path: rcFile,
                content: updatedRC,
                managedSection: "shell",
                summary: "Restore \(rcFile)",
                context: context,
                records: &records
            )
        }
        return true
    }

    public static func shellEnvContains(section: String, expectedSubstring: String, context: SettingContext) -> Bool {
        guard let env = try? context.fs.readString(atPath: context.shellEnvFile),
              let sectionBody = ManagedBlock.extract(section: section, from: env) else {
            return false
        }
        guard sectionBody.contains(expectedSubstring) else {
            return false
        }
        if context.noShellRC || context.shellRCFile == nil {
            return true
        }
        if let rcFile = context.shellRCFile,
           let rc = try? context.fs.readString(atPath: rcFile) {
            return ManagedBlock.contains(section: "shell", in: rc)
        }
        return false
    }

    /// Parses shell assignment lines (`export VAR=VAL` or fish `set -gx VAR VAL`),
    /// stripping inline `#` comments outside quotes BEFORE unquoting (R6-28).
    public static func shellTextDefinesEnv(varName: String, expectedValue: String, in text: String) -> Bool {
        func stripShellComment(_ raw: String) -> String {
            var out = ""
            var inDouble = false
            var inSingle = false
            var escaped = false
            var prevWasWhitespace = true
            for ch in raw {
                if inDouble {
                    out.append(ch)
                    if escaped { escaped = false }
                    else if ch == "\\" { escaped = true }
                    else if ch == "\"" { inDouble = false }
                    prevWasWhitespace = false
                    continue
                }
                if inSingle {
                    out.append(ch)
                    if ch == "'" { inSingle = false }
                    prevWasWhitespace = false
                    continue
                }
                // Opus R7 Nit-1: In POSIX/fish shells, `#` starts a comment only at the start of a word!
                if ch == "#" && prevWasWhitespace { break }
                if ch == "\"" { inDouble = true }
                else if ch == "'" { inSingle = true }
                prevWasWhitespace = ch.isWhitespace
                out.append(ch)
            }
            return out
        }

        func unquote(_ raw: String) -> String {
            var s = stripShellComment(raw).trimmingCharacters(in: .whitespaces)
            if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
                s = String(s.dropFirst().dropLast())
            }
            return s
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = stripShellComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // Fish: `set -gx VAR VAL` / `set -x VAR VAL`
            if line.hasPrefix("set ") {
                let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                var idx = 1
                var hasExportFlag = false
                while idx < tokens.count && tokens[idx].hasPrefix("-") {
                    if tokens[idx] == "--export" || (tokens[idx].hasPrefix("-") && !tokens[idx].hasPrefix("--") && tokens[idx].contains("x")) {
                        hasExportFlag = true
                    }
                    idx += 1
                }
                if hasExportFlag, idx + 1 < tokens.count, tokens[idx] == varName {
                    let val = unquote(tokens[(idx + 1)...].joined(separator: " "))
                    if val == expectedValue { return true }
                }
                continue
            }

            // POSIX: require exported assignment (`export VAR=VAL`), never bare unexported `VAR=VAL`!
            guard line.hasPrefix("export ") else { continue }
            let candidate = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            if let eq = candidate.firstIndex(of: "=") {
                let lhs = String(candidate[..<eq]).trimmingCharacters(in: .whitespaces)
                if lhs == varName {
                    let rhs = unquote(String(candidate[candidate.index(after: eq)...]))
                    if rhs == expectedValue { return true }
                }
            }
        }
        return false
    }

    public static func isEnvConfigured(
        varName: String,
        expectedSubstring: String,
        section: String,
        context: SettingContext
    ) -> Bool {
        if let live = context.fs.environmentVariable(varName), live == expectedSubstring {
            return true
        }
        if let env = try? context.fs.readString(atPath: context.shellEnvFile),
           let sectionBody = ManagedBlock.extract(section: section, from: env),
           shellTextDefinesEnv(varName: varName, expectedValue: expectedSubstring, in: sectionBody) {
            if context.noShellRC || context.shellRCFile == nil {
                return true
            }
            if let rcFile = context.shellRCFile,
               let rc = try? context.fs.readString(atPath: rcFile),
               ManagedBlock.contains(section: "shell", in: rc) {
                return true
            }
        }
        // Inspect only the active login shell's modular conf.d directory (never treat another shell's config as active).
        switch context.detectedShell {
        case .zsh:
            let zshConfD = context.fs.expandTilde("~/.config/zsh/conf.d")
            for file in context.fs.listDirectory(atPath: zshConfD) where file.hasSuffix(".zsh") {
                if let text = try? context.fs.readString(atPath: "\(zshConfD)/\(file)"),
                   shellTextDefinesEnv(varName: varName, expectedValue: expectedSubstring, in: text) {
                    return true
                }
            }
        case .fish:
            let fishConfD = context.fs.expandTilde("~/.config/fish/conf.d")
            for file in context.fs.listDirectory(atPath: fishConfD) where file.hasSuffix(".fish") {
                if let text = try? context.fs.readString(atPath: "\(fishConfD)/\(file)"),
                   shellTextDefinesEnv(varName: varName, expectedValue: expectedSubstring, in: text) {
                    return true
                }
            }
        case .bash:
            break
        }
        return false
    }

    /// Reads a specific Go `GOENV` file strictly (never falls back to another GOENV path).
    public static func readGoEnvFile(atPath goEnvPath: String, fs: FileSystemProviding) -> PersistedGoEnvMapResult {
        guard fs.fileExists(atPath: goEnvPath) else {
            return .values(goEnvPath: goEnvPath, map: [:])
        }
        guard let content = try? fs.readString(atPath: goEnvPath) else {
            return .unreadable("Could not read GOENV file at \(goEnvPath)")
        }
        var map: [String: String] = [:]
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if (v.hasPrefix("'") && v.hasSuffix("'")) || (v.hasPrefix("\"") && v.hasSuffix("\"")), v.count >= 2 {
                v = String(v.dropFirst().dropLast())
            }
            map[k] = v
        }
        return .values(goEnvPath: goEnvPath, map: map)
    }

    /// Reads ONLY persisted per-user Go configuration from `go env GOENV` (never shell-inherited env values,
    /// and with `GOTOOLCHAIN=local` so read-only probes never trigger automatic Go toolchain downloads).
    public static func inspectPersistedGoEnv(goBin: String, runner: CommandRunner, fs: FileSystemProviding) -> PersistedGoEnvMapResult {
        if let envGoEnv = fs.environmentVariable("GOENV"), envGoEnv.lowercased() == "off" {
            return .disabled
        }
        let goEnvPathRes = runner.run(goBin, arguments: ["env", "GOENV"], environment: goCommandEnvironment(), timeoutSeconds: 15)
        guard goEnvPathRes.succeeded else {
            return .unreadable("Could not resolve GOENV path via `go env GOENV`")
        }
        let goEnvPath = goEnvPathRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if goEnvPath.isEmpty || goEnvPath.lowercased() == "off" {
            return .disabled
        }
        return readGoEnvFile(atPath: goEnvPath, fs: fs)
    }

    /// Reads a single key from persisted `go env GOENV` configuration.
    public static func inspectPersistedGoEnv(key: String, goBin: String, runner: CommandRunner, fs: FileSystemProviding) -> PersistedGoEnvResult {
        switch inspectPersistedGoEnv(goBin: goBin, runner: runner, fs: fs) {
        case .disabled:
            return .disabled
        case .unreadable(let err):
            return .unreadable(err)
        case .values(let goEnvPath, let map):
            if let val = map[key] {
                return .present(value: val, goEnvPath: goEnvPath)
            }
            return .absent(goEnvPath: goEnvPath)
        }
    }

    /// Resolves a usable `git` binary, respecting Xcode CLT so Apple's `/usr/bin/git` stub is never invoked without CLT.
    public static func resolveUsableGit(runner: CommandRunner) -> String? {
        guard let gitPath = runner.which("git") else { return nil }
        if gitPath == "/usr/bin/git" {
            return XcodeCLTRule.isInstalled(runner: runner) ? gitPath : nil
        }
        return gitPath
    }

    public static func readSysctl(_ key: String, runner: CommandRunner) -> String? {
        let res = runner.run("/usr/sbin/sysctl", ["-n", key])
        guard res.succeeded else { return nil }
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func inspectDefault(domain: String, key: String, runner: CommandRunner) -> DefaultsReadResult {
        let res = runner.run("/usr/bin/defaults", ["read", domain, key])
        if res.succeeded {
            let val = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let typeRes = runner.run("/usr/bin/defaults", ["read-type", domain, key])
            guard typeRes.succeeded else {
                let err = typeRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .unreadable("Could not determine plist type for \(domain) \(key): \(err.isEmpty ? "exit \(typeRes.exitCode)" : err)")
            }
            let typeOut = typeRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typeOut.isEmpty else {
                return .unreadable("`defaults read-type \(domain) \(key)` returned empty type output")
            }
            let lower = typeOut.lowercased()
            let detectedType: String
            if lower.contains("boolean") { detectedType = "bool" }
            else if lower.contains("integer") { detectedType = "int" }
            else if lower.contains("float") || lower.contains("real") { detectedType = "float" }
            else if lower.contains("string") { detectedType = "string" }
            else {
                return .unreadable("Unsupported plist type '\(typeOut)' for \(domain) \(key)")
            }
            return .present(value: val, plistType: detectedType)
        }
        let err = res.stderr.lowercased()
        if err.contains("does not exist") || err.contains("not found") || err.contains("missing") {
            return .absent
        }
        let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .unreadable(detail.isEmpty ? "`defaults read \(domain) \(key)` failed with exit \(res.exitCode) and no error details" : detail)
    }

    public static func readDefault(domain: String, key: String, runner: CommandRunner) -> String? {
        if case .present(let val, _) = inspectDefault(domain: domain, key: key, runner: runner) {
            return val
        }
        return nil
    }

    private static func writeDefaultTyped(
        ruleID: String,
        domain: String,
        key: String,
        type: String,
        serializedValue: String,
        useSudo: Bool,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        if dryRun {
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        if isPreferenceManagedByMDM(domain: domain, key: key, runner: context.runner) {
            return CommandResult(
                exitCode: 1,
                stdout: "",
                stderr: "Preference \(domain) \(key) is enforced by a macOS MDM / Managed Preferences profile and cannot be overridden locally."
            )
        }
        let priorState = inspectDefault(domain: domain, key: key, runner: context.runner)
        if case .unreadable(let msg) = priorState {
            return CommandResult(exitCode: 1, stdout: "", stderr: "Refusing to overwrite unreadable default \(domain) \(key): \(msg)")
        }
        let priorString: String
        var priorType: String? = nil
        switch priorState {
        case .present(let v, let t):
            priorString = v
            priorType = t
        case .absent:
            priorString = "__ABSENT__"
        case .unreadable:
            priorString = "__ABSENT__"
        }

        var payload: [String: String] = [
            "domain": domain,
            "key": key,
            "type": type,
            "prior": priorString,
            "appliedValue": serializedValue,
        ]
        if let priorType { payload["priorType"] = priorType }
        if useSudo { payload["sudo"] = "true" }

        // DM-02: Persist the recovery record BEFORE mutating defaults so an interruption or checkpoint
        // failure can never leave a changed preference without a durable rollback record.
        let recIdx = records.count
        records.append(RevertRecord(
            ruleID: ruleID,
            kind: .defaultsRestore,
            summary: "Restore defaults \(domain) \(key)",
            payload: payload
        ))
        do {
            try context.persistRecords(records)
        } catch {
            records.remove(at: recIdx)
            return CommandResult(exitCode: 1, stdout: "", stderr: "Failed persisting receipt checkpoint before writing default \(domain) \(key): \(error.localizedDescription)")
        }

        let args = ["write", domain, key, "-\(type)", serializedValue]
        let res = useSudo
            ? context.runner.runSudo("/usr/bin/defaults", args)
            : context.runner.run("/usr/bin/defaults", args)
        if !res.succeeded {
            records.remove(at: recIdx)
            try? context.persistRecords(records)
        }
        return res
    }

    public static func writeDefaultBool(
        ruleID: String,
        domain: String,
        key: String,
        value: Bool,
        useSudo: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "bool",
            serializedValue: value ? "true" : "false",
            useSudo: useSudo,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func writeDefaultInt(
        ruleID: String,
        domain: String,
        key: String,
        value: Int,
        useSudo: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "int",
            serializedValue: "\(value)",
            useSudo: useSudo,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func writeDefaultFloat(
        ruleID: String,
        domain: String,
        key: String,
        value: Double,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "float",
            serializedValue: String(format: "%g", value),
            useSudo: false,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func writeDefaultString(
        ruleID: String,
        domain: String,
        key: String,
        value: String,
        useSudo: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "string",
            serializedValue: value,
            useSudo: useSudo,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func openSystemSettingsURL(_ url: String, context: SettingContext, dryRun: Bool) {
        guard context.openGuidedPanes && !dryRun else { return }
        _ = context.runner.run("/usr/bin/open", [url])
    }

    /// Returns true when a macOS MDM / Managed Preferences profile forces `key` in `domain`.
    public static func isPreferenceManagedByMDM(domain: String, key: String, runner: CommandRunner) -> Bool {
        runner.isPreferenceForced(domain: domain, key: key)
    }

    /// Returns human-readable `domain.key` entries that are enforced by a macOS MDM / Managed Preferences profile.
    public static func mdmManagedKeys(_ pairs: [(domain: String, key: String)], runner: CommandRunner) -> [String] {
        pairs.compactMap {
            isPreferenceManagedByMDM(domain: $0.domain, key: $0.key, runner: runner) ? "\($0.domain).\($0.key)" : nil
        }
    }

    /// Returns deduplicated matching process basenames from `/bin/ps -axo comm=` (preserving requested order).
    /// Safe with mock runners whose default stdout is empty (returns `[]`).
    public static func runningProcesses(matchingNames names: [String], runner: CommandRunner) -> [String] {
        guard !names.isEmpty else { return [] }
        let res = runner.run("/bin/ps", ["-axo", "comm="])
        guard res.succeeded, !res.stdout.isEmpty else { return [] }
        var active = Set<String>()
        for raw in res.stdout.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let base = URL(fileURLWithPath: trimmed).lastPathComponent
            active.insert(base)
        }
        var matched: [String] = []
        var seen = Set<String>()
        for name in names {
            if active.contains(name) && seen.insert(name).inserted {
                matched.append(name)
            }
        }
        return matched
    }

    /// Detects active CLI tools across both direct binaries (`ps -axo comm=`) and interpreter-hosted
    /// invocations (`ps -axo args=`, e.g. Homebrew's `brew.rb` under Ruby/Bash and Node-hosted `pnpm`).
    /// Safe with mock runners returning empty stdout.
    public static func activeCLITools(matching tools: [String], runner: CommandRunner) -> Set<String> {
        var found = Set(runningProcesses(matchingNames: tools, runner: runner))
        let argsRes = runner.run("/bin/ps", ["-axo", "args="])
        guard argsRes.succeeded, !argsRes.stdout.isEmpty else { return found }
        let wanted = Set(tools)
        for raw in argsRes.stdout.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            // Ignore devmac itself and grep/pgrep probes.
            if line.contains("devmac-gc") || line.hasPrefix("grep ") || line.hasPrefix("pgrep ") {
                continue
            }
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !tokens.isEmpty else { continue }
            let cmdBase = URL(fileURLWithPath: tokens[0]).lastPathComponent
            if ["grep", "egrep", "fgrep", "rg", "pgrep", "devmac"].contains(cmdBase) {
                continue
            }
            if wanted.contains(cmdBase) {
                found.insert(cmdBase)
            }
            if wanted.contains("brew") {
                if line.contains("Library/Homebrew/brew.rb")
                    || tokens.contains(where: { $0 == "brew" || $0.hasSuffix("/brew") }) {
                    found.insert("brew")
                }
            }
            if wanted.contains("pnpm") {
                let hasPnpmToken = tokens.contains { tok in
                    let base = URL(fileURLWithPath: tok).lastPathComponent
                    return base == "pnpm" || base == "pnpm.cjs" || base == "pnpm.mjs"
                }
                if hasPnpmToken {
                    found.insert("pnpm")
                }
            }
            if wanted.contains("uv") {
                if cmdBase == "uv" {
                    found.insert("uv")
                }
            }
        }
        return found
    }

    /// Strips an unquoted `# ...` shell comment suffix from a single shell line.
    private static func stripShellInlineComment(_ line: String) -> String {
        var out = ""
        var quote: Character? = nil
        var escaped = false
        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if quote == nil && ch == "\\" {
                escaped = true
                out.append(ch)
                continue
            }
            if let q = quote {
                if ch == q { quote = nil }
                out.append(ch)
            } else if ch == "\"" || ch == "'" {
                quote = ch
                out.append(ch)
            } else if ch == "#" {
                break
            } else {
                out.append(ch)
            }
        }
        return out
    }

    /// Resolves the active zsh config directory (`ZDOTDIR` from environment or simple assignment in `~/.zshenv`),
    /// falling back to `fs.homeDirectory`.
    public static func resolveZshConfigDirectory(fs: FileSystemProviding) -> String {
        func expandZdotdirValue(_ raw: String) -> String? {
            var val = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")), val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            guard !val.isEmpty else { return nil }
            let home = normalizeMountPath(fs.homeDirectory)
            if val == "~" {
                val = home
            } else if val.hasPrefix("~/") {
                val = home + String(val.dropFirst())
            } else if val.hasPrefix("$HOME/") || val == "$HOME" {
                val = home + String(val.dropFirst("$HOME".count))
            } else if val.hasPrefix("${HOME}/") || val == "${HOME}" {
                val = home + String(val.dropFirst("${HOME}".count))
            } else if val.contains("$") || val.contains("`") {
                return nil
            }
            return normalizeMountPath(val)
        }

        if let envZdot = fs.environmentVariable("ZDOTDIR"), let resolved = expandZdotdirValue(envZdot) {
            return resolved
        }
        let zshenvPath = fs.expandTilde("~/.zshenv")
        if let zshenv = try? fs.readString(atPath: zshenvPath) {
            var lastAssigned: String? = nil
            for raw in zshenv.components(separatedBy: .newlines) {
                let code = stripShellInlineComment(raw).trimmingCharacters(in: .whitespaces)
                guard !code.isEmpty else { continue }
                let rhs: String?
                if code.hasPrefix("export ZDOTDIR=") {
                    rhs = String(code.dropFirst("export ZDOTDIR=".count))
                } else if code.hasPrefix("ZDOTDIR=") {
                    rhs = String(code.dropFirst("ZDOTDIR=".count))
                } else {
                    rhs = nil
                }
                if let rhs, let resolved = expandZdotdirValue(rhs) {
                    lastAssigned = resolved
                }
            }
            if let lastAssigned { return lastAssigned }
        }
        return normalizeMountPath(fs.homeDirectory)
    }

    /// True only when a shell line actually executes `source` or `.` targeting `devmac/env.zsh`
    /// (ignoring comments and passive checks like `test -f "$HOME/.config/devmac/env.zsh"`).
    private static func lineSourcesDevmacEnvZsh(_ rawLine: String) -> Bool {
        let code = stripShellInlineComment(rawLine).trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty, code.contains("devmac/env.zsh") else { return false }
        // Split chained commands on `;`, `&&`, `||` so `[ -f ".../env.zsh" ] && . ".../env.zsh"` evaluates the `.` clause.
        let clauses = code
            .replacingOccurrences(of: "&&", with: ";")
            .replacingOccurrences(of: "||", with: ";")
            .components(separatedBy: ";")
        for clause in clauses {
            let tokens = clause.trimmingCharacters(in: .whitespaces)
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            guard tokens.count >= 2 else { continue }
            var idx = 0
            if tokens[idx] == "builtin" && tokens.count >= 3 {
                idx = 1
            }
            let cmd = tokens[idx]
            if (cmd == "." || cmd == "source") && tokens[(idx + 1)...].contains(where: { $0.contains("devmac/env.zsh") }) {
                return true
            }
        }
        return false
    }

    /// Inspects whether `zsh` non-interactive subshells (e.g. `zsh -c ...` spawned by coding agents)
    /// will inherit `~/.config/devmac/env.zsh`, and detects early interactive-only return guards in `.zshrc`
    /// that precede the `# >>> devmac:shell >>>` hook block.
    public static func inspectZshNonInteractiveEnv(context: SettingContext) -> ZshNonInteractiveStatus {
        guard context.detectedShell == .zsh,
              context.fs.fileExists(atPath: context.shellEnvFile) else {
            return .notApplicable
        }
        let zdotdir = resolveZshConfigDirectory(fs: context.fs)
        var zshenvCandidates = [context.fs.expandTilde("~/.zshenv")]
        let zdotEnv = "\(zdotdir)/.zshenv"
        if !zshenvCandidates.contains(zdotEnv) {
            zshenvCandidates.append(zdotEnv)
        }
        for zshenvPath in zshenvCandidates {
            if let zshenv = try? context.fs.readString(atPath: zshenvPath) {
                for raw in zshenv.components(separatedBy: .newlines) {
                    if lineSourcesDevmacEnvZsh(raw) {
                        return .coveredByZshenv
                    }
                }
            }
        }
        guard !context.noShellRC,
              let rcFile = context.shellRCFile,
              let rcText = try? context.fs.readString(atPath: rcFile),
              ManagedBlock.contains(section: "shell", in: rcText) else {
            return .notApplicable
        }
        let marker = ManagedBlock.startMarker(section: "shell")
        for (idx, raw) in rcText.components(separatedBy: .newlines).enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed == marker {
                break
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let compact = String(trimmed.filter { !$0.isWhitespace })
            let isInteractiveGuard = (compact.contains("$-!=*i*") && compact.contains("return"))
                || (compact.contains("!-ointeractive") && compact.contains("return"))
                || (compact.contains("-ointeractive]||return") || compact.contains("-ointeractive]]||return"))
                || (compact.contains("$-==*i*") && compact.contains("||return"))
                || (trimmed.contains("case $-") && compact.contains("return"))
                || (compact.contains("-z\"$PS1\"") && compact.contains("return"))
                || (compact.contains("-z\"${PS1") && compact.contains("return"))
            if isInteractiveGuard {
                return .earlyReturnInZshrc(lineNumber: idx + 1)
            }
        }
        return .zshrcOnly
    }
}
