import Foundation

public enum Profile: String, CaseIterable, Codable, Sendable {
    case standard
    case agentic
    case yolo

    public var rank: Int {
        switch self {
        case .standard: return 1
        case .agentic: return 2
        case .yolo: return 3
        }
    }

    public func includes(_ tier: Profile) -> Bool {
        self.rank >= tier.rank
    }

    public var tagline: String {
        switch self {
        case .standard:
            return "Safe Apple-sanctioned developer defaults (Spotlight/TM exclusions, Developer Tools, DevToolsSecurity, Touch ID sudo, maxfiles, Git perf)"
        case .agentic:
            return "Standard + high-velocity agentic defaults (App Nap off, Local Network & TCC pre-flight, Homebrew no-quarantine/no-autoupdate)"
        case .yolo:
            return "Agentic + aggressive opt-in tweaks (LaunchServices quarantine alert off, AC idle sleep off, dev Finder/key-repeat QoL)"
        }
    }
}
