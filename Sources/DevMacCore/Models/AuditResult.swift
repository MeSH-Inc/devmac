import Foundation

public enum AuditStatus: String, Codable, Sendable {
    case configured
    case needsAction = "needs-action"
    case guidedRequired = "guided-required"
    case warning
    case notApplicable = "not-applicable"
    case error
}

public struct AuditReportItem: Codable, Sendable, Equatable {
    public let metadata: SettingMetadata
    public let status: AuditStatus
    public let detail: String
    public let remediation: String?
    public let guidedURLs: [String]
    public let suggestedItems: [String]

    public init(
        metadata: SettingMetadata,
        status: AuditStatus,
        detail: String,
        remediation: String? = nil,
        guidedURLs: [String] = [],
        suggestedItems: [String] = []
    ) {
        self.metadata = metadata
        self.status = status
        self.detail = detail
        self.remediation = remediation
        self.guidedURLs = guidedURLs
        self.suggestedItems = suggestedItems
    }
}

public enum ActionStatus: String, Codable, Sendable {
    case applied
    case wouldApply = "would-apply"
    case alreadyConfigured = "already-configured"
    case guided
    case warning
    case skipped
    case failed
    case reverted
}

public enum RevertDisposition: String, Codable, Sendable {
    case reverted
    case alreadyClean = "already-clean"
    case wouldRevert = "would-revert"
    case preservedNonEmptyDirectory = "preserved-non-empty-dir"
    case deferredSudo = "deferred-sudo"
    case deferredUnmountedVolume = "deferred-unmounted-volume"
    case conflict
    case failed
}

public struct ActionOutcome: Codable, Sendable, Equatable {
    public let ruleID: String
    public let title: String
    public let status: ActionStatus
    public let detail: String
    public let commands: [String]
    public let guidedURLs: [String]
    public let suggestedItems: [String]
    public let revertDisposition: RevertDisposition?
    public let recordIndex: Int?
    public let automation: AutomationMode?

    public init(
        ruleID: String,
        title: String,
        status: ActionStatus,
        detail: String,
        commands: [String] = [],
        guidedURLs: [String] = [],
        suggestedItems: [String] = [],
        revertDisposition: RevertDisposition? = nil,
        recordIndex: Int? = nil,
        automation: AutomationMode? = nil
    ) {
        self.ruleID = ruleID
        self.title = title
        self.status = status
        self.detail = detail
        self.commands = commands
        self.guidedURLs = guidedURLs
        self.suggestedItems = suggestedItems
        self.revertDisposition = revertDisposition
        self.recordIndex = recordIndex
        self.automation = automation
    }

    public func withAutomation(_ mode: AutomationMode) -> ActionOutcome {
        ActionOutcome(
            ruleID: ruleID,
            title: title,
            status: status,
            detail: detail,
            commands: commands,
            guidedURLs: guidedURLs,
            suggestedItems: suggestedItems,
            revertDisposition: revertDisposition,
            recordIndex: recordIndex,
            automation: mode
        )
    }
}
