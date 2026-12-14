import Foundation

public enum Profile: String, CaseIterable, Codable, Sendable {
    case standard
    case agentic

    public var rank: Int {
        switch self {
        case .standard: return 1
        case .agentic: return 2
        }
    }

    public func includes(_ tier: Profile) -> Bool {
        self.rank >= tier.rank
    }

    public var tagline: String {
        switch self {
        case .standard:
            return "Universal Apple-sanctioned developer defaults for any Mac (Spotlight/TM exclusions, Developer Tools, DevToolsSecurity, Touch ID sudo, maxfiles, Git perf)"
        case .agentic:
            return "Standard + anti-stall defaults for coding agents & parallel toolchains (App Nap off, Local Network & scoped TCC pre-flight, Homebrew no-autoupdate)"
        }
    }
}

/// Orthogonal opt-in modules selected independently of the base profile (`standard` / `agentic`)
/// because they carry explicit hardware, host-role, or personal-UX tradeoffs.
public enum OptInModule: String, CaseIterable, Codable, Sendable, Hashable, Comparable {
    case rust = "rust"
    case alwaysOn = "always-on"
    case desktopQoL = "desktop-qol"
    case disableBootSpotlight = "disable-boot-spotlight"

    public var cliFlag: String {
        "--\(rawValue)"
    }

    public var tagline: String {
        switch self {
        case .rust:
            return "External APFS SSD routing (Cargo 1.91+ build-dir), sccache/kache/zccache, and multi-agent concurrency caps"
        case .alwaysOn:
            return "Prevent idle sleep on AC power (sleep=0, displaysleep=30; battery untouched) for docked workstations & overnight runners"
        case .desktopQoL:
            return "Developer Finder visibility (extensions, dotfiles, path bar) & editor key-repeat (disables press-and-hold accents)"
        case .disableBootSpotlight:
            return "Headless/CI build-box opt-in: disable Spotlight on / (breaks Cmd+Space, Finder, Mail, and Settings search)"
        }
    }

    public static func < (lhs: OptInModule, rhs: OptInModule) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
