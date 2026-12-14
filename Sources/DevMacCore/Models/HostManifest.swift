import Foundation

/// Declarative host posture persisted at `~/.config/devmac/profile.json` (or loaded via `--config <path>`).
/// Separates durable desired posture from one-time dangerous authorizations (`.disableBootSpotlight` and
/// `forceCargoConfigMerge` are never persisted or replayed from a manifest).
public struct HostManifest: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public var profile: Profile
    public var role: HostRole
    public var preset: Preset?
    public var enabledModules: [OptInModule]
    public var externalVolumePath: String?
    public var externalVolumeUUID: String?
    public var gpuWiredLimitGiB: Int?
    public var rustOptions: RustOptions
    public var skipIDs: [String]
    public var noShellRC: Bool
    public var updatedAtISO8601: String

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case profile
        case role
        case preset
        case enabledModules
        case externalVolumePath
        case externalVolumeUUID
        case gpuWiredLimitGiB
        case rustOptions
        case skipIDs
        case noShellRC
        case updatedAtISO8601
    }

    public init(
        profile: Profile = .standard,
        role: HostRole = .laptop,
        preset: Preset? = nil,
        enabledModules: [OptInModule] = [],
        externalVolumePath: String? = nil,
        externalVolumeUUID: String? = nil,
        gpuWiredLimitGiB: Int? = nil,
        rustOptions: RustOptions = RustOptions(),
        skipIDs: [String] = [],
        noShellRC: Bool = false,
        updatedAtISO8601: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.profile = profile
        self.role = role
        self.preset = preset

        // Never persist one-time destructive authorization flags in durable manifests.
        var sanitizedRust = rustOptions
        sanitizedRust.forceCargoConfigMerge = false
        sanitizedRust.externalVolumePath = externalVolumePath

        var moduleSet = Set(enabledModules)
            .subtracting(HostRole.allRoleModules)
            .subtracting([.disableBootSpotlight])
            .union(role.impliedModules)
        if externalVolumePath != nil {
            moduleSet.insert(.extVolume)
        }
        if sanitizedRust.enabled {
            moduleSet.insert(.rust)
        }
        self.enabledModules = moduleSet.sorted()
        self.externalVolumePath = externalVolumePath
        self.externalVolumeUUID = externalVolumePath != nil ? externalVolumeUUID : nil
        self.gpuWiredLimitGiB = gpuWiredLimitGiB
        self.rustOptions = sanitizedRust
        self.skipIDs = Array(Set(skipIDs)).sorted()
        self.noShellRC = noShellRC
        self.updatedAtISO8601 = updatedAtISO8601
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: c,
                debugDescription: "Unsupported host manifest schemaVersion \(version) (expected \(Self.currentSchemaVersion))."
            )
        }
        let profile = try c.decode(Profile.self, forKey: .profile)
        let role = try c.decode(HostRole.self, forKey: .role)
        let preset = try c.decodeIfPresent(Preset.self, forKey: .preset)
        let rawModules = try c.decodeIfPresent([OptInModule].self, forKey: .enabledModules) ?? []
        let extPath = try c.decodeIfPresent(String.self, forKey: .externalVolumePath)
        let extUUID = try c.decodeIfPresent(String.self, forKey: .externalVolumeUUID)
        let gpuGiB = try c.decodeIfPresent(Int.self, forKey: .gpuWiredLimitGiB)
        if let gpuGiB, (gpuGiB < 8 || gpuGiB > 512) {
            throw DecodingError.dataCorruptedError(
                forKey: .gpuWiredLimitGiB,
                in: c,
                debugDescription: "gpuWiredLimitGiB \(gpuGiB) out of supported range 8...512."
            )
        }
        var rustOpts = try c.decodeIfPresent(RustOptions.self, forKey: .rustOptions) ?? RustOptions()
        rustOpts.forceCargoConfigMerge = false
        if let cacheGiB = rustOpts.cacheSizeGiB, (cacheGiB < 1 || cacheGiB > 2048) {
            throw DecodingError.dataCorruptedError(
                forKey: .rustOptions,
                in: c,
                debugDescription: "rustOptions.cacheSizeGiB \(cacheGiB) out of supported range 1...2048."
            )
        }
        let rawSkipIDs = try c.decodeIfPresent([String].self, forKey: .skipIDs) ?? []
        let knownIDs = RuleRegistry.allRuleIDs()
        // Ignore unknown rule IDs gracefully for forward compatibility across future devmac versions.
        let skipIDs = rawSkipIDs.filter { knownIDs.contains($0) }
        let noShellRC = try c.decodeIfPresent(Bool.self, forKey: .noShellRC) ?? false
        let updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAtISO8601) ?? ""

        self.init(
            profile: profile,
            role: role,
            preset: preset,
            enabledModules: rawModules,
            externalVolumePath: extPath,
            externalVolumeUUID: extUUID,
            gpuWiredLimitGiB: gpuGiB,
            rustOptions: rustOpts,
            skipIDs: skipIDs,
            noShellRC: noShellRC,
            updatedAtISO8601: updatedAt
        )
    }
}

public enum HostManifestError: Error, LocalizedError {
    case notFound(String)
    case corrupt(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let path):
            return "Host manifest not found at \(path)."
        case .corrupt(let detail):
            return "Could not decode host manifest JSON: \(detail)"
        }
    }
}

public struct HostManifestStore: Sendable {
    public let fs: FileSystemProviding

    public init(fs: FileSystemProviding) {
        self.fs = fs
    }

    public var defaultPath: String {
        fs.expandTilde("~/.config/devmac/profile.json")
    }

    public func exists(atPath path: String? = nil) -> Bool {
        fs.fileExists(atPath: path ?? defaultPath)
    }

    public func load(fromPath path: String? = nil) throws -> HostManifest {
        let target = path ?? defaultPath
        guard fs.fileExists(atPath: target) else {
            throw HostManifestError.notFound(target)
        }
        let data = try fs.readData(atPath: target)
        do {
            return try JSONDecoder().decode(HostManifest.self, from: data)
        } catch {
            throw HostManifestError.corrupt(error.localizedDescription)
        }
    }

    @discardableResult
    public func save(_ manifest: HostManifest, toPath path: String? = nil) throws -> String {
        let target = path ?? defaultPath
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        try fs.writeData(data, toPath: target)
        return target
    }
}
