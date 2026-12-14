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

/// Three-layer organizational hierarchy for the optional tier so high sophistication remains legible.
public enum OptionalLayer: String, CaseIterable, Codable, Sendable, Comparable {
    case hostRole = "host-role"
    case toolchainOffload = "toolchain-offload"
    case craftTuning = "craft-tuning"

    public var sortOrder: Int {
        switch self {
        case .hostRole: return 1
        case .toolchainOffload: return 2
        case .craftTuning: return 3
        }
    }

    public var displayTitle: String {
        switch self {
        case .hostRole:
            return "Layer 1 · Host Role & Compute"
        case .toolchainOffload:
            return "Layer 2 · Toolchains & Shared APFS Offload"
        case .craftTuning:
            return "Layer 3 · Craft, Ergonomics & System Tuning"
        }
    }

    public static func < (lhs: OptionalLayer, rhs: OptionalLayer) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }
}

/// Physical & operational role of the Mac.
public enum HostRole: String, CaseIterable, Codable, Sendable {
    case laptop
    case workstation
    case headless

    public var tagline: String {
        switch self {
        case .laptop:
            return "Daily-driver MacBook — preserves battery/AC sleep; use `devmac awake -- <cmd>` per job"
        case .workstation:
            return "Docked MacBook / Mac Studio — keeps AC power awake (sleep=0, displaysleep=30, powernap=0; battery untouched)"
        case .headless:
            return "Dedicated Mac mini / CI / overnight agent node — workstation power + autorestart/WoL, OS auto-reboot guard, FileVault authrestart audit & key-guarded SSH hardening"
        }
    }

    /// Optional modules automatically implied by this host role.
    public var impliedModules: Set<OptInModule> {
        switch self {
        case .laptop:
            return []
        case .workstation:
            return [.workstation]
        case .headless:
            return [.workstation, .headless]
        }
    }

    /// All role-derived modules so role overrides cleanly strip superseded role modules.
    public static let allRoleModules: Set<OptInModule> = [.workstation, .headless]
}

/// Orthogonal opt-in modules selected independently of the base profile (`standard` / `agentic`)
/// because they carry explicit hardware, toolchain, host-role, or personal-UX tradeoffs.
public enum OptInModule: String, CaseIterable, Codable, Sendable, Hashable, Comparable {
    // Layer 1 · Host Role & Compute
    case workstation = "workstation"
    case headless = "headless"
    case highPower = "high-power"
    case disableBootSpotlight = "disable-boot-spotlight"

    // Layer 2 · Toolchains & Shared APFS Offload
    case extVolume = "ext-volume"
    case rust = "rust"
    case xcode = "xcode"
    case caches = "caches"
    case containers = "containers"
    case localAI = "local-ai"
    case jvmMobile = "jvm-mobile"

    // Layer 3 · Craft, Ergonomics & System Tuning
    case agentBudget = "agent-budget"
    case netDev = "net-dev"
    case gitPro = "git-pro"
    case desktopQoL = "desktop-qol"
    case quietCLI = "quiet-cli"
    case storageGC = "storage-gc"

    public var layer: OptionalLayer {
        switch self {
        case .workstation, .headless, .highPower, .disableBootSpotlight:
            return .hostRole
        case .extVolume, .rust, .xcode, .caches, .containers, .localAI, .jvmMobile:
            return .toolchainOffload
        case .agentBudget, .netDev, .gitPro, .desktopQoL, .quietCLI, .storageGC:
            return .craftTuning
        }
    }

    public var cliFlag: String {
        switch self {
        case .workstation: return "--role workstation"
        case .headless: return "--role headless"
        case .extVolume: return "--ext-volume"
        default: return "--\(rawValue)"
        }
    }

    public var isCLIOnly: Bool {
        self == .disableBootSpotlight
    }

    public var tagline: String {
        switch self {
        case .workstation:
            return "Keep AC-powered Mac awake (sleep=0, displaysleep=30, powernap=0, ttyskeepawake=1; battery untouched)"
        case .headless:
            return "Dedicated node resilience: autorestart after power loss, WoL, OS auto-reboot guard, FileVault authrestart audit & key-guarded SSH drop-in"
        case .highPower:
            return "Enable macOS High Power Mode on AC (pmset -c powermode 2) on supported Apple Silicon Max/Ultra/M4 Pro Macs"
        case .disableBootSpotlight:
            return "Headless/CI build-box only: disable Spotlight on / (breaks Cmd+Space, Finder, Mail, and Settings search)"
        case .extVolume:
            return "Prepare a shared external APFS SSD (.noindex layout, Spotlight off, Time Machine excluded) for all offload packs"
        case .rust:
            return "Cargo 1.91+ build.build-dir routing, sccache/kache/zccache, hardware concurrency caps, Cargo GC & SSD debug profile"
        case .xcode:
            return "Relocate DerivedData (.noindex or ext APFS), RAM-aware Swift compile concurrency cap, build duration & CoreSimulator bloat audit"
        case .caches:
            return "Mount-aware multi-stack cache offload (Go, uv APFS clone, pip, npm/bun, Playwright, Homebrew, CMake ccache/sccache)"
        case .containers:
            return "Container VM disk Time Machine exclusions (Docker/OrbStack/Podman/Colima), VirtioFS/RAM/DOCKER_HOST audit & BuildKit env"
        case .localAI:
            return "Apple Silicon GPU wired-memory cap (iogpu.wired_limit_mb), Ollama/HF model cache offload, flash-attention & q8_0 KV cache"
        case .jvmMobile:
            return "Android AVD, Flutter pub & CocoaPods cache offload + hardware-sized Gradle JVM/worker caps & mobile bloat audit"
        case .agentBudget:
            return "Cross-toolchain multi-agent thread caps (Go/OMP/Make/CMake/uv), Worktrees.noindex root & maxproc/zombie-browser audit"
        case .netDev:
            return "Localhost socket tuning (somaxconn=4096, wider ephemeral ports), ~/.ssh/config.d multiplexing + Keychain & .local mDNS audit"
        case .gitPro:
            return "Background `git maintenance`, histogram diffs, zdiff3 conflict markers, rerere, fetch.prune & osxkeychain/SSH-signing audit"
        case .desktopQoL:
            return "Developer Finder, Vim key-repeat, fast typing/anti-smart-quotes, save-to-disk default & snappy Dock/window UX"
        case .quietCLI:
            return "Cross-ecosystem CLI telemetry & update-nag suppression (DO_NOT_TRACK=1, Next/Turbo/Expo/dotnet/pip/npm)"
        case .storageGC:
            return "Weekly strictly disposable cache pruning LaunchAgent (uv/pnpm/cargo-sweep) logging to ~/.config/devmac/logs/gc.log"
        }
    }

    public var tradeoff: String {
        switch self {
        case .workstation:
            return "Mac stays awake on AC power (battery sleep untouched)."
        case .headless:
            return "Disables unattended macOS auto-reboots; SSH password auth disabled only after ssh-keygen validation & effective sshd verification."
        case .highPower:
            return "Louder fan profile and higher AC power draw under sustained load."
        case .disableBootSpotlight:
            return "Breaks Cmd+Space app launch, Finder search, Mail search, and System Settings search. Never persisted in profile.json."
        case .extVolume:
            return "Requires writable external APFS drive (>=10 GiB); use `devmac ext pause` when unplugging persistent build dirs."
        case .rust:
            return "Manages a block in ~/.cargo/config.toml and installs a stable-TMPDIR sccache LaunchAgent."
        case .xcode:
            return "Moves DerivedData outside ~/Library/Developer/Xcode/DerivedData; caps concurrent swift-frontend tasks."
        case .caches:
            return "Redirects package/browser caches via mount-aware shell env; leaves pnpm store on workspace volume for hardlinks."
        case .containers:
            return "Excludes container VM disks from Time Machine backups (ephemeral containers won't be snapshotted)."
        case .localAI:
            return "Raises wired GPU memory ceiling (keeps >=6-8 GiB OS headroom), offloads HF_HUB_CACHE (keeps auth local), and uses q8_0 KV cache."
        case .jvmMobile:
            return "Manages a block in ~/.gradle/gradle.properties (keeps Gradle home coherent) and excludes Android AVD images from Time Machine."
        case .agentBudget:
            return "Caps single-command thread parallelism so 3-6 concurrent agents do not thrash CPU/RAM."
        case .netDev:
            return "Installs sysctl LaunchDaemon for localhost sockets; SSH ControlMaster sockets can occasionally need reset after VPN switches."
        case .gitPro:
            return "Changes global Git diff/conflict style and registers detected workspace repos with background `git maintenance` (includes background prefetch)."
        case .desktopQoL:
            return "Shows dotfiles, disables press-and-hold accents and smart quotes (skip any sub-rule with `--skip`)."
        case .quietCLI:
            return "Exports ~12 opt-out env vars and hides CLI update banners."
        case .storageGC:
            return "Weekly LaunchAgent prunes strictly disposable caches (uv, pnpm store, cargo-sweep); never removes brew formulas, simulators, or source files."
        }
    }

    private var sortOrder: Int {
        Self.allCases.firstIndex(of: self) ?? 999
    }

    public static func < (lhs: OptInModule, rhs: OptInModule) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }
}

/// Transparent composable presets that expand cleanly into explicit profile + role + non-role modules.
public enum Preset: String, CaseIterable, Codable, Sendable {
    case laptop = "laptop"
    case agentWorkstation = "agent-workstation"
    case ciMini = "ci-mini"
    case aiStudio = "ai-studio"

    public var profile: Profile {
        .agentic
    }

    public var role: HostRole {
        switch self {
        case .laptop: return .laptop
        case .agentWorkstation: return .workstation
        case .ciMini: return .headless
        case .aiStudio: return .workstation
        }
    }

    /// Non-role modules included by this preset (kept separate from `role.impliedModules` so `--role` overrides stay clean).
    public var extraModules: Set<OptInModule> {
        switch self {
        case .laptop:
            return [.desktopQoL, .gitPro, .netDev]
        case .agentWorkstation:
            return [.agentBudget, .gitPro, .netDev, .caches, .storageGC]
        case .ciMini:
            // Intentionally excludes `.disableBootSpotlight` so breaking Cmd+Space/Settings search is always explicit.
            return [.highPower, .agentBudget, .netDev, .caches, .quietCLI, .storageGC]
        case .aiStudio:
            return [.highPower, .localAI, .agentBudget, .gitPro, .netDev, .caches, .storageGC]
        }
    }

    public var modules: Set<OptInModule> {
        role.impliedModules.union(extraModules)
    }

    public var summary: String {
        switch self {
        case .laptop:
            return "Daily-driver coding-agent MacBook (agentic + laptop role + desktop-qol + git-pro + net-dev)"
        case .agentWorkstation:
            return "Docked multi-agent workstation (agentic + workstation role + agent-budget + caches + git-pro + net-dev + storage-gc)"
        case .ciMini:
            return "Dedicated Mac mini CI / overnight runner (agentic + headless role + high-power + agent-budget + caches + net-dev + quiet-cli + storage-gc)"
        case .aiStudio:
            return "High-RAM Mac Studio for local LLMs + agents (agentic + workstation + high-power + local-ai + agent-budget + caches + git-pro + net-dev + storage-gc)"
        }
    }
}
