import Foundation

public enum RevertActionKind: String, Codable, Sendable {
    case restoreFile = "restore-file"
    case removeDirectoryIfEmpty = "remove-dir-if-empty"
    case defaultsRestore = "defaults-restore"
    case gitGlobalRestore = "git-global-restore"
    case mdutilRestore = "mdutil-restore"
    case tmutilRemoveExclusions = "tmutil-remove-exclusions"
    case tmutilRemoveVolumeExclusion = "tmutil-remove-volume-exclusion"
    case devToolsSecurityRestore = "devtools-security-restore"
    case sudoLocalRestore = "sudo-local-restore"
    case launchDaemonRemove = "launch-daemon-remove"
    case launchAgentRemove = "launch-agent-remove"
    case pmsetACRestore = "pmset-ac-restore"
}

public struct RevertRecord: Codable, Sendable, Equatable {
    public let ruleID: String
    public let kind: RevertActionKind
    public let summary: String
    public let payload: [String: String]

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
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let id: String
    public let createdAtISO8601: String
    public let profile: Profile
    public let macOSVersion: String
    public let backupDirectory: String
    public let records: [RevertRecord]
    public var revertedAtISO8601: String?

    public var isReverted: Bool {
        revertedAtISO8601 != nil
    }

    public init(
        id: String,
        createdAtISO8601: String,
        profile: Profile,
        macOSVersion: String,
        backupDirectory: String,
        records: [RevertRecord],
        revertedAtISO8601: String? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.createdAtISO8601 = createdAtISO8601
        self.profile = profile
        self.macOSVersion = macOSVersion
        self.backupDirectory = backupDirectory
        self.records = records
        self.revertedAtISO8601 = revertedAtISO8601
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, createdAtISO8601, profile, macOSVersion, backupDirectory, records, revertedAtISO8601
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.id = try c.decode(String.self, forKey: .id)
        self.createdAtISO8601 = try c.decode(String.self, forKey: .createdAtISO8601)
        let rawProfile = try c.decode(String.self, forKey: .profile)
        // Preserve revert compatibility for legacy v0.1.0 receipts written with profile="yolo".
        self.profile = Profile(rawValue: rawProfile) ?? (rawProfile == "yolo" ? .agentic : .standard)
        self.macOSVersion = try c.decode(String.self, forKey: .macOSVersion)
        self.backupDirectory = try c.decode(String.self, forKey: .backupDirectory)
        self.records = try c.decode([RevertRecord].self, forKey: .records)
        self.revertedAtISO8601 = try c.decodeIfPresent(String.self, forKey: .revertedAtISO8601)
    }
}
