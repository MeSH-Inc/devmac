import Foundation

public enum SettingCategory: String, CaseIterable, Codable, Sendable {
    // Base profiles
    case prerequisites = "Prerequisites (CLT & Rosetta)"
    case spotlight = "Spotlight & Indexing"
    case security = "Developer Security & Permissions"
    case storage = "Storage, Time Machine & iCloud"
    case limits = "Limits, Concurrency & Power"
    case devHygiene = "Tooling Hygiene (Git & Homebrew)"

    // Layer 1 · Host Role & Compute
    case hostRole = "Host Role & Headless Resilience"

    // Layer 2 · Toolchains & Shared APFS Offload
    case externalOffload = "Shared External APFS Offload"
    case rust = "Agentic Rust Toolchain"
    case xcode = "Xcode & Swift Toolchain"
    case caches = "Multi-Stack Cache Offload"
    case containers = "Container Runtimes (Docker/OrbStack/Podman)"
    case localAI = "Local AI & Apple Silicon Unified Memory"
    case jvmMobile = "JVM, Android & Flutter Toolchains"

    // Layer 3 · Craft, Ergonomics & System Tuning
    case agentBudget = "Multi-Agent Resource Budgeting"
    case netDev = "Local Networking & SSH Multiplexing"
    case gitPro = "Git Workflow & Background Maintenance"
    case desktop = "Desktop & Keyboard UX"
    case storageGC = "Scheduled Cache Hygiene"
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
    /// Non-nil for rules gated behind an orthogonal opt-in module.
    public let module: OptInModule?
    public let automation: AutomationMode
    public let reversible: Bool

    public var optionalLayer: OptionalLayer? {
        module?.layer
    }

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
