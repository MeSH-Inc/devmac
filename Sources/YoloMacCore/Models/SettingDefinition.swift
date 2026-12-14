import Foundation

public enum SettingCategory: String, CaseIterable, Codable, Sendable {
    case prerequisites = "Prerequisites (CLT & Rosetta)"
    case spotlight = "Spotlight & Indexing"
    case security = "Developer Security & Permissions"
    case storage = "Storage, Time Machine & iCloud"
    case limits = "Limits, Concurrency & Power"
    case devHygiene = "Tooling Hygiene (Git & Homebrew)"
    case desktop = "Desktop & Keyboard UX"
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
    /// Non-nil for rules included in a core profile (`standard` or `agentic`).
    public let profile: Profile?
    /// Non-nil for rules gated behind an orthogonal opt-in module flag (`--rust`, `--always-on`, `--desktop-qol`, `--disable-boot-spotlight`).
    public let module: OptInModule?
    public let automation: AutomationMode
    public let reversible: Bool

    public var scopeLabel: String {
        if let module { return module.cliFlag }
        if let profile { return profile.rawValue }
        return "custom"
    }

    public var isOptInModule: Bool {
        module != nil
    }

    public init(
        id: String,
        category: SettingCategory,
        title: String,
        summary: String,
        profile: Profile? = nil,
        module: OptInModule? = nil,
        automation: AutomationMode,
        reversible: Bool
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.summary = summary
        self.profile = profile
        self.module = module
        self.automation = automation
        self.reversible = reversible
    }
}
