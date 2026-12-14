import Foundation

public enum SettingCategory: String, CaseIterable, Codable, Sendable {
    case prerequisites = "Prerequisites (CLT & Rosetta)"
    case spotlight = "Spotlight & Indexing"
    case security = "Security, Gatekeeper & TCC"
    case storage = "Storage, Time Machine & iCloud"
    case limits = "Limits, Concurrency & Sleep"
    case devHygiene = "Git & Homebrew Hygiene"
    case rust = "External SSD & Agentic Rust"
}

public enum AutomationMode: String, Codable, Sendable {
    case autoUser = "auto-user"
    case autoSudo = "auto-sudo"
    case guidedGUI = "guided-gui"
    case auditOnly = "audit-only"

    public var badge: String {
        switch self {
        case .autoUser: return "auto"
        case .autoSudo: return "auto(sudo)"
        case .guidedGUI: return "guided-gui"
        case .auditOnly: return "audit"
        }
    }
}

public struct SettingMetadata: Codable, Sendable, Equatable {
    public let id: String
    public let category: SettingCategory
    public let title: String
    public let summary: String
    public let profile: Profile
    public let automation: AutomationMode
    public let reversible: Bool
    public let explicitOptInOnly: Bool

    public init(
        id: String,
        category: SettingCategory,
        title: String,
        summary: String,
        profile: Profile,
        automation: AutomationMode,
        reversible: Bool,
        explicitOptInOnly: Bool = false
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.summary = summary
        self.profile = profile
        self.automation = automation
        self.reversible = reversible
        self.explicitOptInOnly = explicitOptInOnly
    }
}
