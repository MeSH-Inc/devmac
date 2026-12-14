import Foundation

public enum RevertActionKind: String, Codable, Sendable {
    case restoreFile = "restore-file"
    case removeDirectoryIfEmpty = "remove-dir-if-empty"
    case defaultsRestore = "defaults-restore"
    case gitGlobalRestore = "git-global-restore"
    case gitMaintenanceUnregister = "git-maintenance-unregister"
    case goEnvRestore = "go-env-restore"
    case mdutilRestore = "mdutil-restore"
    case tmutilRemoveExclusions = "tmutil-remove-exclusions"
    case tmutilRemoveVolumeExclusion = "tmutil-remove-volume-exclusion"
    case devToolsSecurityRestore = "devtools-security-restore"
    case groupMembershipRestore = "group-membership-restore"
    case sudoLocalRestore = "sudo-local-restore"
    case sudoFileRestore = "sudo-file-restore"
    case launchDaemonRemove = "launch-daemon-remove"
    case launchAgentRemove = "launch-agent-remove"
    case pmsetACRestore = "pmset-ac-restore"
    case pmsetRestore = "pmset-restore"
}

public struct RevertRecord: Codable, Sendable, Equatable {
    public let ruleID: String
    public let kind: RevertActionKind
    public let summary: String
    public var payload: [String: String]

    public init(
        ruleID: String,
        kind: RevertActionKind,
        summary: String,
        payload: [String: String]
    ) {
        self.ruleID = ruleID
        self.kind = kind
        self.summary = summary
        self.payload = payload
    }
}

public struct StateReceipt: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let id: String
    public let createdAtISO8601: String
    public let profile: Profile
    public let role: HostRole
    public let enabledModules: [OptInModule]
    public let macOSVersion: String
    public let backupDirectory: String
    public var records: [RevertRecord]
    /// Zero-based indices into `records` that have already been reverted cleanly (prevents replaying completed steps on retry).
    public var completedRecordIndices: [Int]
    public var revertedAtISO8601: String?

    public var isReverted: Bool {
        revertedAtISO8601 != nil
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case createdAtISO8601
        case profile
        case role
        case enabledModules
        case macOSVersion
        case backupDirectory
        case records
        case completedRecordIndices
        case revertedAtISO8601
    }

    public init(
        id: String,
        createdAtISO8601: String,
        profile: Profile,
        role: HostRole = .laptop,
        enabledModules: [OptInModule] = [],
        macOSVersion: String,
        backupDirectory: String,
        records: [RevertRecord],
        completedRecordIndices: [Int] = [],
        revertedAtISO8601: String? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.createdAtISO8601 = createdAtISO8601
        self.profile = profile
        self.role = role
        self.enabledModules = enabledModules.sorted()
        self.macOSVersion = macOSVersion
        self.backupDirectory = backupDirectory
        self.records = records
        self.completedRecordIndices = completedRecordIndices
        self.revertedAtISO8601 = revertedAtISO8601
    }

    /// Backward-compatible decoder supporting both v1 (pre-v0.4.0) and v2 receipts while rejecting unknown future versions.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version >= 1 && version <= Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: c,
                debugDescription: "Unsupported devmac receipt schemaVersion \(version) (supported: 1...\(Self.currentSchemaVersion))."
            )
        }
        self.schemaVersion = version
        self.id = try c.decode(String.self, forKey: .id)
        self.createdAtISO8601 = try c.decode(String.self, forKey: .createdAtISO8601)
        self.profile = try c.decode(Profile.self, forKey: .profile)
        self.role = try c.decodeIfPresent(HostRole.self, forKey: .role) ?? .laptop
        self.enabledModules = try c.decodeIfPresent([OptInModule].self, forKey: .enabledModules) ?? []
        self.macOSVersion = try c.decode(String.self, forKey: .macOSVersion)
        self.backupDirectory = try c.decode(String.self, forKey: .backupDirectory)
        self.records = try c.decode([RevertRecord].self, forKey: .records)
        self.completedRecordIndices = try c.decodeIfPresent([Int].self, forKey: .completedRecordIndices) ?? []
        self.revertedAtISO8601 = try c.decodeIfPresent(String.self, forKey: .revertedAtISO8601)
    }
}
