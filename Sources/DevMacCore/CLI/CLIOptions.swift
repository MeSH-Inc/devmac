import Foundation

public enum CLISubcommand: String, CaseIterable, Sendable, Equatable {
    case wizard
    case status
    case audit
    case apply
    case revert
    case receipts
    case list
    case volumes
    case ext
    case rust
    case diskAudit = "disk-audit"
    case gc
    case ack
    case completions
    case openPanes = "open-panes"
    case unquarantine
    case awake
    case help
    case version
}

public struct CLIInvocation: Sendable, Equatable {
    public var subcommand: CLISubcommand
    public var profile: Profile
    public var profileExplicitlySet: Bool
    public var role: HostRole
    public var roleExplicitlySet: Bool
    public var preset: Preset?
    /// True only when `--preset` was explicitly passed on this invocation (prevents saved manifest provenance from re-enabling wizard opt-outs).
    public var presetExplicitlySet: Bool
    public var configPath: String?
    public var useSavedManifest: Bool
    public var saveManifest: Bool
    public var saveManifestExplicitlySet: Bool
    public var externalVolumePath: String?
    /// Expected external volume UUID inherited from the saved manifest (prevents silent rebinding when a different drive shares the same mount name).
    public var expectedExternalVolumeUUID: String?
    public var gpuWiredLimitGiB: Int?
    public var dryRun: Bool
    public var explicitApply: Bool
    public var gcIncludeExtended: Bool
    public var assumeYes: Bool
    public var allowSudo: Bool
    public var allowRoot: Bool
    public var noShellRC: Bool
    public var noShellRCExplicitlySet: Bool
    public var strictExit: Bool
    public var revertAll: Bool
    public var listAll: Bool
    public var copyToClipboard: Bool
    public var revealInFinder: Bool
    public var clearState: Bool
    public var openPanes: Bool
    public var jsonOutput: Bool
    public var onlyIDs: Set<String>
    public var skipIDs: Set<String>
    /// Explicitly chosen non-role, non-preset modules (kept separate from `role` and `preset` so overrides stay clean).
    public var explicitModules: Set<OptInModule>
    public var rustOptions: RustOptions
    public var rustExplicitFields: Set<String>
    public var receiptPath: String?
    public var positionalArgs: [String]

    /// Effective enabled modules derived cleanly from `role` + explicit `--preset` + `explicitModules`.
    public var enabledModules: Set<OptInModule> {
        var set = explicitModules.subtracting(HostRole.allRoleModules)
        if presetExplicitlySet, let preset {
            set.formUnion(preset.extraModules)
        }
        set.formUnion(role.impliedModules)
        if externalVolumePath != nil {
            set.insert(.extVolume)
        }
        if rustOptions.enabled {
            set.insert(.rust)
        }
        return set
    }

    public var hasExplicitPostureFlags: Bool {
        profileExplicitlySet
            || roleExplicitlySet
            || presetExplicitlySet
            || !explicitModules.isEmpty
            || externalVolumePath != nil
            || !onlyIDs.isEmpty
    }

    public init(
        subcommand: CLISubcommand = .wizard,
        profile: Profile = .standard,
        profileExplicitlySet: Bool = false,
        role: HostRole = .laptop,
        roleExplicitlySet: Bool = false,
        preset: Preset? = nil,
        presetExplicitlySet: Bool? = nil,
        configPath: String? = nil,
        useSavedManifest: Bool = true,
        saveManifest: Bool = true,
        saveManifestExplicitlySet: Bool = false,
        externalVolumePath: String? = nil,
        expectedExternalVolumeUUID: String? = nil,
        gpuWiredLimitGiB: Int? = nil,
        dryRun: Bool = false,
        explicitApply: Bool = false,
        gcIncludeExtended: Bool = false,
        assumeYes: Bool = false,
        allowSudo: Bool = true,
        allowRoot: Bool = false,
        noShellRC: Bool = false,
        noShellRCExplicitlySet: Bool = false,
        strictExit: Bool = false,
        revertAll: Bool = false,
        listAll: Bool = false,
        copyToClipboard: Bool = false,
        revealInFinder: Bool = false,
        clearState: Bool = false,
        openPanes: Bool = false,
        jsonOutput: Bool = false,
        onlyIDs: Set<String> = [],
        skipIDs: Set<String> = [],
        enabledModules: Set<OptInModule> = [],
        rustOptions: RustOptions = RustOptions(),
        rustExplicitFields: Set<String> = [],
        receiptPath: String? = nil,
        positionalArgs: [String] = []
    ) {
        self.subcommand = subcommand
        self.profile = profile
        self.profileExplicitlySet = profileExplicitlySet
        self.role = role
        self.roleExplicitlySet = roleExplicitlySet
        self.preset = preset
        self.presetExplicitlySet = presetExplicitlySet ?? (preset != nil)
        self.configPath = configPath
        self.useSavedManifest = useSavedManifest
        self.saveManifest = saveManifest
        self.saveManifestExplicitlySet = saveManifestExplicitlySet
        let normalizedExt = externalVolumePath.map { RuleHelpers.normalizeMountPath($0) }
        self.externalVolumePath = normalizedExt
        self.expectedExternalVolumeUUID = expectedExternalVolumeUUID
        self.gpuWiredLimitGiB = gpuWiredLimitGiB
        self.dryRun = dryRun
        self.explicitApply = explicitApply
        self.gcIncludeExtended = gcIncludeExtended
        self.assumeYes = assumeYes
        self.allowSudo = allowSudo
        self.allowRoot = allowRoot
        self.noShellRC = noShellRC
        self.noShellRCExplicitlySet = noShellRCExplicitlySet
        self.strictExit = strictExit
        self.revertAll = revertAll
        self.listAll = listAll
        self.copyToClipboard = copyToClipboard
        self.revealInFinder = revealInFinder
        self.clearState = clearState
        self.openPanes = openPanes
        self.jsonOutput = jsonOutput
        self.onlyIDs = onlyIDs
        self.skipIDs = skipIDs
        self.explicitModules = enabledModules.subtracting(HostRole.allRoleModules)
        var syncedRust = rustOptions
        if syncedRust.externalVolumePath == nil {
            syncedRust.externalVolumePath = normalizedExt
        }
        self.rustOptions = syncedRust
        self.rustExplicitFields = rustExplicitFields
        self.receiptPath = receiptPath
        self.positionalArgs = positionalArgs
    }

    /// Merges a loaded `HostManifest` into this invocation while honoring explicit CLI overrides
    /// and never inheriting one-time dangerous authorizations (`.disableBootSpotlight`, `forceCargoConfigMerge`).
    public func applyingManifest(_ manifest: HostManifest) -> CLIInvocation {
        var copy = self
        if !copy.profileExplicitlySet && !copy.presetExplicitlySet {
            copy.profile = manifest.profile
        }
        if !copy.roleExplicitlySet && !copy.presetExplicitlySet {
            copy.role = manifest.role
        }
        if copy.preset == nil {
            // Keep manifest preset as provenance only — never re-expand preset defaults over wizard opt-outs!
            copy.preset = manifest.preset
            copy.presetExplicitlySet = false
        }
        let manifestNonRole = Set(manifest.enabledModules)
            .subtracting(HostRole.allRoleModules)
            .subtracting([.disableBootSpotlight])
        copy.explicitModules.formUnion(manifestNonRole)

        if copy.externalVolumePath == nil {
            copy.externalVolumePath = manifest.externalVolumePath.map { RuleHelpers.normalizeMountPath($0) }
            copy.expectedExternalVolumeUUID = manifest.externalVolumeUUID
        }
        if copy.gpuWiredLimitGiB == nil {
            copy.gpuWiredLimitGiB = manifest.gpuWiredLimitGiB
        }

        var mergedRust = manifest.rustOptions
        mergedRust.forceCargoConfigMerge = false
        if copy.rustOptions.enabled { mergedRust.enabled = true }
        if copy.rustExplicitFields.contains("routingMode") { mergedRust.routingMode = copy.rustOptions.routingMode }
        if copy.rustExplicitFields.contains("cacheBackend") { mergedRust.cacheBackend = copy.rustOptions.cacheBackend }
        if copy.rustExplicitFields.contains("cacheSizeGiB") { mergedRust.cacheSizeGiB = copy.rustOptions.cacheSizeGiB }
        if copy.rustExplicitFields.contains("ssdFriendlyDebugProfile") { mergedRust.ssdFriendlyDebugProfile = copy.rustOptions.ssdFriendlyDebugProfile }
        if copy.rustExplicitFields.contains("ephemeralNonIncremental") { mergedRust.ephemeralNonIncremental = copy.rustOptions.ephemeralNonIncremental }
        if copy.rustExplicitFields.contains("agenticConcurrency") { mergedRust.agenticConcurrency = copy.rustOptions.agenticConcurrency }
        if copy.rustExplicitFields.contains("forceCargoConfigMerge") { mergedRust.forceCargoConfigMerge = copy.rustOptions.forceCargoConfigMerge }
        mergedRust.externalVolumePath = copy.externalVolumePath
        copy.rustOptions = mergedRust

        // Explicit `--only <id>` overrides ONLY inherited manifest `skipIDs`, NEVER an explicit CLI `--skip <id>`!
        let inheritedSkips = Set(manifest.skipIDs).subtracting(copy.onlyIDs)
        copy.skipIDs.formUnion(inheritedSkips)
        if !copy.noShellRCExplicitlySet {
            copy.noShellRC = manifest.noShellRC
        }
        return copy
    }
}

/// Shared manifest resolution helper living in DevMacCore so CLI & unit tests exercise the exact same path.
public enum CLIResolver {
    public static func resolveEffectiveInvocation(
        _ raw: CLIInvocation,
        fs: FileSystemProviding
    ) throws -> (invocation: CLIInvocation, manifestSource: String?) {
        var resolved = raw
        var source: String? = nil
        let store = HostManifestStore(fs: fs)

        if let explicitPath = raw.configPath {
            let expanded = fs.expandTilde(explicitPath)
            let manifest = try store.load(fromPath: expanded)
            resolved = raw.applyingManifest(manifest)
            source = expanded
        } else if raw.useSavedManifest && store.exists() {
            // ALWAYS merge saved manifest unless `--no-manifest` is passed, so incremental flags
            // (`devmac apply --git-pro` or `devmac apply --only ext.volume-prep`) preserve saved posture!
            let manifest = try store.load()
            resolved = raw.applyingManifest(manifest)
            source = store.defaultPath
        }

        // One-off `--no-manifest` invocations never overwrite an existing saved profile.json.
        if !resolved.useSavedManifest && !resolved.saveManifestExplicitlySet {
            resolved.saveManifest = false
        }

        // If `--only` explicitly selects any `rust.*` rule, enable rustOptions so the rule doesn't silently skip.
        if resolved.onlyIDs.contains(where: { $0.hasPrefix("rust.") }) {
            resolved.rustOptions.enabled = true
        }

        return (resolved, source)
    }
}

public enum CLIParseError: Error, LocalizedError, Equatable {
    case unknownSubcommand(String)
    case unknownFlag(String)
    case missingValue(String)
    case unexpectedValue(flag: String, value: String)
    case invalidValue(flag: String, value: String, allowed: String)
    case unknownRuleID(flag: String, id: String, suggestion: String?)

    public var errorDescription: String? {
        switch self {
        case .unknownSubcommand(let cmd):
            return "Unknown subcommand '\(cmd)'. Run `devmac --help` to see available commands."
        case .unknownFlag(let flag):
            return "Unknown option '\(flag)'. Run `devmac --help` for usage."
        case .missingValue(let flag):
            return "Option '\(flag)' requires a value (for values starting with '-', use `\(flag)=<value>`)."
        case .unexpectedValue(let flag, let value):
            return "Flag '\(flag)' is a boolean switch and does not accept a value ('\(value)')."
        case .invalidValue(let flag, let value, let allowed):
            return "Invalid value '\(value)' for '\(flag)'. Allowed: \(allowed)."
        case .unknownRuleID(let flag, let id, let suggestion):
            let hint = suggestion.map { " Did you mean '\($0)'?" } ?? ""
            return "Unknown rule ID '\(id)' passed to \(flag).\(hint) Run `devmac list --all` to view all rule IDs."
        }
    }
}

public enum CLIParser {
    public static let versionString = "0.4.0"

    private static let valueAcceptingLongFlags: Set<String> = [
        "--profile", "--role", "--preset", "--config", "--only", "--skip",
        "--ext-volume", "--gpu-wired-gb", "--rust-routing", "--rust-cache",
        "--rust-cache-gb", "--receipt",
    ]

    /// Splits `--flag=value` tokens ONLY for options that accept values; marks inline values so literal
    /// hyphen-prefixed paths remain possible via `--flag=-value` while space-separated `--flag --dry-run` is rejected!
    private static func normalizeEqualsArgs(_ rawArgs: [String]) throws -> [(token: String, fromEquals: Bool)] {
        var result: [(String, Bool)] = []
        var passthrough = false
        for arg in rawArgs {
            if passthrough {
                result.append((arg, false))
                continue
            }
            if arg == "--" {
                passthrough = true
                result.append((arg, false))
                continue
            }
            if arg.hasPrefix("--"), let eqIdx = arg.firstIndex(of: "=") {
                let flag = String(arg[..<eqIdx])
                let val = String(arg[arg.index(after: eqIdx)...])
                guard valueAcceptingLongFlags.contains(flag) else {
                    throw CLIParseError.unexpectedValue(flag: flag, value: val)
                }
                if val.isEmpty {
                    throw CLIParseError.missingValue(flag)
                }
                result.append((flag, false))
                result.append((val, true))
            } else {
                result.append((arg, false))
            }
        }
        return result
    }

    public static func parse(_ rawArgs: [String]) throws -> CLIInvocation {
        if rawArgs.isEmpty {
            return CLIInvocation(subcommand: .wizard)
        }

        if rawArgs[0] == "-h" || rawArgs[0] == "--help" {
            return CLIInvocation(subcommand: .help)
        }
        if rawArgs[0] == "-V" || rawArgs[0] == "--version" {
            return CLIInvocation(subcommand: .version)
        }

        guard let sub = CLISubcommand(rawValue: rawArgs[0]) else {
            throw CLIParseError.unknownSubcommand(rawArgs[0])
        }

        var inv = CLIInvocation(subcommand: sub)

        if sub == .awake {
            var i = 1
            while i < rawArgs.count {
                if rawArgs[i] == "--" {
                    i += 1
                    break
                }
                if rawArgs[i] == "-h" || rawArgs[i] == "--help" {
                    inv.subcommand = .help
                    return inv
                }
                break
            }
            inv.positionalArgs = Array(rawArgs[i...])
            return inv
        }

        let args = try normalizeEqualsArgs(rawArgs)
        var i = 1

        func nextValue(for flag: String) throws -> String {
            i += 1
            guard i < args.count else {
                throw CLIParseError.missingValue(flag)
            }
            let item = args[i]
            // NEVER let a missing value silently swallow another flag like `--dry-run`, `--yes`, or `--help`!
            if !item.fromEquals && item.token.hasPrefix("-") {
                throw CLIParseError.missingValue(flag)
            }
            return item.token
        }

        while i < args.count {
            let arg = args[i].token
            switch arg {
            case "-h", "--help":
                inv.subcommand = .help
                return inv
            case "-V", "--version":
                inv.subcommand = .version
                return inv
            case "--profile", "-p":
                let val = try nextValue(for: arg)
                guard let profile = Profile(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: Profile.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.profile = profile
                inv.profileExplicitlySet = true
            case "--role":
                let val = try nextValue(for: arg)
                guard let role = HostRole(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: HostRole.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.role = role
                inv.roleExplicitlySet = true
            case "--preset":
                let val = try nextValue(for: arg)
                guard let preset = Preset(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: Preset.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.preset = preset
                inv.presetExplicitlySet = true
                if !inv.profileExplicitlySet {
                    inv.profile = preset.profile
                }
                if !inv.roleExplicitlySet {
                    inv.role = preset.role
                }
            case "--config":
                inv.configPath = try nextValue(for: arg)
            case "--no-manifest":
                inv.useSavedManifest = false
            case "--save-manifest":
                inv.saveManifest = true
                inv.saveManifestExplicitlySet = true
            case "--no-save-manifest":
                inv.saveManifest = false
                inv.saveManifestExplicitlySet = true
            case "--dry-run", "-n":
                inv.dryRun = true
            case "--apply":
                inv.explicitApply = true
            case "--include-extended":
                inv.gcIncludeExtended = true
            case "--yes", "-y":
                inv.assumeYes = true
            case "--no-sudo":
                inv.allowSudo = false
            case "--allow-root":
                inv.allowRoot = true
            case "--no-shell-rc":
                inv.noShellRC = true
                inv.noShellRCExplicitlySet = true
            case "--shell-rc":
                inv.noShellRC = false
                inv.noShellRCExplicitlySet = true
            case "--strict":
                inv.strictExit = true
            case "--all":
                inv.revertAll = true
                inv.listAll = true
            case "--copy":
                inv.copyToClipboard = true
            case "--reveal":
                inv.revealInFinder = true
            case "--clear":
                inv.clearState = true
            case "--open-panes":
                inv.openPanes = true
            case "--json":
                inv.jsonOutput = true
            case "--only":
                let val = try nextValue(for: arg)
                let ids = val.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if ids.isEmpty {
                    throw CLIParseError.missingValue(arg)
                }
                inv.onlyIDs.formUnion(ids)
            case "--skip":
                let val = try nextValue(for: arg)
                let ids = val.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if ids.isEmpty {
                    throw CLIParseError.missingValue(arg)
                }
                inv.skipIDs.formUnion(ids)

            // Layer 1 · Host Role & Compute
            case "--always-on":
                inv.role = .workstation
                inv.roleExplicitlySet = true
            case "--high-power":
                inv.explicitModules.insert(.highPower)
            case "--disable-boot-spotlight":
                inv.explicitModules.insert(.disableBootSpotlight)

            // Layer 2 · Toolchains & Shared APFS Offload
            case "--ext-volume":
                let val = RuleHelpers.normalizeMountPath(try nextValue(for: arg))
                inv.externalVolumePath = val
                inv.rustOptions.externalVolumePath = val
                inv.explicitModules.insert(.extVolume)
            case "--rust":
                inv.rustOptions.enabled = true
                inv.explicitModules.insert(.rust)
            case "--xcode":
                inv.explicitModules.insert(.xcode)
            case "--caches":
                inv.explicitModules.insert(.caches)
            case "--containers":
                inv.explicitModules.insert(.containers)
            case "--local-ai":
                inv.explicitModules.insert(.localAI)
            case "--gpu-wired-gb":
                let val = try nextValue(for: arg)
                guard let gb = Int(val), gb >= 8, gb <= 512 else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: "integer GiB between 8 and 512")
                }
                inv.gpuWiredLimitGiB = gb
                inv.explicitModules.insert(.localAI)
            case "--jvm-mobile":
                inv.explicitModules.insert(.jvmMobile)

            // Layer 3 · Craft, Ergonomics & System Tuning
            case "--agent-budget":
                inv.explicitModules.insert(.agentBudget)
            case "--net-dev":
                inv.explicitModules.insert(.netDev)
            case "--git-pro":
                inv.explicitModules.insert(.gitPro)
            case "--desktop-qol":
                inv.explicitModules.insert(.desktopQoL)
            case "--quiet-cli":
                inv.explicitModules.insert(.quietCLI)
            case "--storage-gc":
                inv.explicitModules.insert(.storageGC)

            // Rust fine-tuning options
            case "--rust-routing":
                let val = try nextValue(for: arg)
                guard let mode = RustRoutingMode(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: RustRoutingMode.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.rustOptions.enabled = true
                inv.explicitModules.insert(.rust)
                inv.rustOptions.routingMode = mode
                inv.rustExplicitFields.insert("routingMode")
            case "--rust-cache":
                let val = try nextValue(for: arg)
                guard let backend = RustCacheBackend(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: RustCacheBackend.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.rustOptions.enabled = true
                inv.explicitModules.insert(.rust)
                inv.rustOptions.cacheBackend = backend
                inv.rustExplicitFields.insert("cacheBackend")
            case "--rust-cache-gb":
                let val = try nextValue(for: arg)
                guard let gb = Int(val), gb >= 1, gb <= 2048 else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: "integer GiB between 1 and 2048")
                }
                inv.rustOptions.enabled = true
                inv.explicitModules.insert(.rust)
                inv.rustOptions.cacheSizeGiB = gb
                inv.rustExplicitFields.insert("cacheSizeGiB")
            case "--no-rust-ssd-profile":
                inv.rustOptions.ssdFriendlyDebugProfile = false
                inv.rustExplicitFields.insert("ssdFriendlyDebugProfile")
            case "--rust-no-incremental":
                inv.rustOptions.enabled = true
                inv.explicitModules.insert(.rust)
                inv.rustOptions.ephemeralNonIncremental = true
                inv.rustExplicitFields.insert("ephemeralNonIncremental")
            case "--single-dev":
                inv.rustOptions.agenticConcurrency = false
                inv.rustExplicitFields.insert("agenticConcurrency")
            case "--force-cargo-merge":
                inv.rustOptions.forceCargoConfigMerge = true
                inv.rustExplicitFields.insert("forceCargoConfigMerge")

            case "--receipt":
                inv.receiptPath = try nextValue(for: arg)
            case "--":
                let rest = args[(i + 1)...].map(\.token)
                inv.positionalArgs.append(contentsOf: rest)
                i = args.count
                continue
            default:
                if arg.hasPrefix("-") {
                    throw CLIParseError.unknownFlag(arg)
                }
                inv.positionalArgs.append(arg)
            }
            i += 1
        }

        if let bad = RuleRegistry.validateRuleIDs(inv.onlyIDs).first {
            throw CLIParseError.unknownRuleID(flag: "--only", id: bad.unknown, suggestion: bad.suggestion)
        }
        if let bad = RuleRegistry.validateRuleIDs(inv.skipIDs).first {
            throw CLIParseError.unknownRuleID(flag: "--skip", id: bad.unknown, suggestion: bad.suggestion)
        }

        return inv
    }

    public static func usageText() -> String {
        """
        devmac \(versionString) — macOS developer, workstation & agentic setup CLI

        USAGE:
          devmac [subcommand] [options]

        SUBCOMMANDS:
          wizard                   Auto-detect-first 4-step interactive setup wizard (default on TTY)
          status                   One-screen dashboard: saved posture, drift, ext-volume health & APFS headroom
          audit                    Read-only drift & health check (merges ~/.config/devmac/profile.json unless --no-manifest)
          apply                    Preview & apply profile + optional layers (saves receipt & profile.json)
          revert                   Revert the latest active receipt (or --all / --receipt <path>)
          receipts                 List saved apply receipts and their active/reverted state
          list                     Show rules & 3-layer optional taxonomy + preset expansions (use --all)
          volumes                  Inspect mounted external drives for APFS qualification
          ext <status|pause|resume>
                                   Inspect or incrementally pause/resume persistent external APFS offload bindings
          rust <status|pause|resume>
                                   Inspect Rust routing/sccache stats or pause/resume via shared ext manager
          disk-audit               Read-only breakdown of APFS snapshots, build caches, simulators, VMs & models
          gc [--dry-run|--apply]   Disposable cache pruning (defaults to --dry-run; add --include-extended for brew/simulators)
          ack [<rule-id>|--clear]  Acknowledge completed manual GUI checks so audit stays quiet
          open-panes [pane]        Open System Settings panes (spotlight|devtools|local-network|fda|accessibility|automation|all)
          unquarantine <path>...   Strip com.apple.quarantine recursively from specific trusted path(s)
          awake -- <cmd>           Run a command under `caffeinate -dims` without changing pmset
          completions <zsh|bash|fish>
                                   Print shell completion script

        CORE PROFILES, PRESETS & MANIFEST:
          -p, --profile <standard|agentic>        Base profile (default: standard; zero security weakening)
              --preset <laptop|agent-workstation|ci-mini|ai-studio>
                                                  Transparent composable preset (expands into role + modules)
              --config <path>                     Load declarative host manifest JSON (merged with explicit flags)
              --no-manifest                       Ignore saved ~/.config/devmac/profile.json (and do not overwrite it unless --save-manifest)
              --save-manifest                     Explicitly write ~/.config/devmac/profile.json after live apply/wizard
              --no-save-manifest                  Do not update ~/.config/devmac/profile.json after live apply/wizard
          -n, --dry-run                           Preview exact actions without modifying the system
              --apply                             Execute live cache pruning (for `devmac gc`)
              --include-extended                  For `devmac gc`: also run `brew cleanup --prune=14` & `xcrun simctl delete unavailable`
          -y, --yes                               Skip confirmation prompt on apply (required for non-TTY & --json live apply)
              --no-sudo                           Skip rules requiring sudo (apply user-level tweaks only)
              --no-shell-rc                       Write ~/.config/devmac/env.* without modifying ~/.zshrc or ~/.bash_profile
              --open-panes                        Automatically open System Settings deep-links for guided rules
              --only <id1,id2>                    Run only specific rule IDs (validated strictly; never overwrites profile.json)
              --skip <id1,id2>                    Exclude specific rule IDs (validated strictly)
              --strict                            For `audit`: exit 1 if any automated fix is still pending
              --all                               For `list`: show full 3-layer matrix; for `revert`: revert all receipts
              --json                              Emit machine-readable JSON output
              --receipt <path>                    Specific receipt JSON file for `revert`
              --allow-root                        Override safety check against running `sudo devmac`

        LAYER 1 · HOST ROLE & COMPUTE:
              --role <laptop|workstation|headless>
                                                  Set host role (`--always-on` aliases `--role workstation`)
              --high-power                        Enable AC High Power Mode (`pmset -c powermode 2` on supported Macs)
              --disable-boot-spotlight            CLI-only headless CI opt-in: `mdutil -i off /` (breaks Cmd+Space; never saved in profile.json)

        LAYER 2 · TOOLCHAINS & SHARED APFS OFFLOAD:
              --ext-volume </Volumes/Name>        Shared external APFS SSD (.noindex roots, Spotlight off, TM excluded)
              --rust                              Cargo 1.91+ build-dir, sccache/kache/zccache, concurrency & SSD profile
              --xcode                             DerivedData offload, RAM-aware Swift compile cap & simulator bloat audit
              --caches                            Mount-aware Go/uv/pip/npm/bun/Playwright/Homebrew & CMake ccache offload
              --containers                        Container VM disk TM exclusions, VirtioFS/RAM/DOCKER_HOST audit & BuildKit
              --local-ai                          Apple Silicon GPU wired-memory cap, Ollama/HF cache offload & flash-attention
              --gpu-wired-gb <N>                  Override GPU wired memory cap in GiB (implies --local-ai; keeps >=6 GiB OS floor)
              --jvm-mobile                        Android AVD, Flutter pub & CocoaPods offload + hardware-sized Gradle RAM caps

        LAYER 3 · CRAFT, ERGONOMICS & SYSTEM TUNING:
              --agent-budget                      Cross-toolchain multi-agent thread caps, Worktrees.noindex & process audit
              --net-dev                           Localhost somaxconn/ephemeral ports, ~/.config/devmac/ssh_mux.conf & .local mDNS audit
              --git-pro                           Background `git maintenance`, histogram diffs, zdiff3 conflicts & rerere
              --desktop-qol                       Finder, Vim key-repeat, fast typing/smart-quotes off, save-local & snappy UI
              --quiet-cli                         Cross-ecosystem CLI telemetry & update-nag suppression (`DO_NOT_TRACK=1`, ...)
              --storage-gc                        Weekly disposable-cache pruning LaunchAgent (uv/pnpm)

        RUST FINE-TUNING OPTIONS (pair with --rust):
              --rust-routing <mode>               auto | build-dir | wrapper | global-target | none (implies --rust)
              --rust-cache <backend>              sccache | kache | zccache | none (implies --rust)
              --rust-cache-gb <N>                 Override compiler cache size cap in GiB (implies --rust)
              --rust-no-incremental               Set CARGO_INCREMENTAL=0 (implies --rust)
              --no-rust-ssd-profile               Modifier: omit SSD-friendly split-debuginfo/line-tables-only dev profile
              --single-dev                        Modifier: use single-developer job count instead of multi-agent caps
              --force-cargo-merge                 Modifier: back up and replace conflicting ~/.cargo/config.toml tables (never saved in profile.json)

        EXAMPLES:
          devmac list --all
          devmac status
          devmac apply --preset agent-workstation --ext-volume /Volumes/DevSSD --rust --xcode --dry-run
          devmac apply --preset ci-mini --dry-run
          devmac ext status && devmac ext pause && devmac ext resume
          devmac disk-audit && devmac gc --dry-run
          devmac receipts && devmac revert --dry-run
        """
    }
}

public enum ShellCompletions {
    public static func generate(for shell: DetectedShell) -> String {
        let subcommands = CLISubcommand.allCases
            .filter { $0 != .help && $0 != .version }
            .map(\.rawValue)
            .joined(separator: " ")
        let ruleIDs = RuleRegistry.allRuleIDs().sorted().joined(separator: " ")
        let presets = Preset.allCases.map(\.rawValue).joined(separator: " ")
        let roles = HostRole.allCases.map(\.rawValue).joined(separator: " ")

        switch shell {
        case .zsh:
            return """
            #compdef devmac
            # Generated by `devmac completions zsh`

            _devmac() {
              local -a subcommands rules profiles roles presets ext_cmds
              subcommands=(\(subcommands))
              rules=(\(ruleIDs))
              profiles=(standard agentic)
              roles=(\(roles))
              presets=(\(presets))
              ext_cmds=(status pause resume)

              if (( CURRENT == 2 )); then
                _describe 'command' subcommands
                return
              fi

              case "$words[2]" in
                ext|rust)
                  _describe 'action' ext_cmds
                  ;;
                ack)
                  _describe 'rule id' rules
                  ;;
                open-panes)
                  _values 'pane' spotlight devtools local-network fda accessibility automation all
                  ;;
                completions)
                  _values 'shell' zsh bash fish
                  ;;
                *)
                  _arguments \\
                    '(-p --profile)'{-p,--profile}'[Base profile]:profile:(standard agentic)' \\
                    '--role[Host role]:role:(\(roles))' \\
                    '--preset[Composable preset]:preset:(\(presets))' \\
                    '--config[Host manifest path]:file:_files' \\
                    '--no-manifest[Ignore saved profile.json]' \\
                    '--save-manifest[Explicitly save profile.json after apply/wizard]' \\
                    '--no-save-manifest[Do not save profile.json after apply/wizard]' \\
                    '(-n --dry-run)'{-n,--dry-run}'[Preview without mutating]' \\
                    '--apply[Execute live cache pruning (gc)]' \\
                    '--include-extended[Also run brew cleanup & unavailable simulator removal in gc]' \\
                    '(-y --yes)'{-y,--yes}'[Skip confirmation prompt]' \\
                    '--no-sudo[Skip sudo rules]' \\
                    '--allow-root[Override guard against running as root]' \\
                    '--no-shell-rc[Do not touch ~/.zshrc or ~/.bash_profile]' \\
                    '--shell-rc[Re-enable shell RC wiring when overriding saved noShellRC=true]' \\
                    '--open-panes[Open System Settings panes]' \\
                    '--copy[Copy detected Spotlight paths to clipboard]' \\
                    '--reveal[Reveal detected Spotlight paths in Finder]' \\
                    '--clear[Clear acknowledged manual GUI checks]' \\
                    '--only[Run specific rule IDs]:rule:(\(ruleIDs))' \\
                    '--skip[Skip specific rule IDs]:rule:(\(ruleIDs))' \\
                    '--strict[Exit non-zero if fixes needed]' \\
                    '--all[Show all rules or revert all receipts]' \\
                    '--receipt[Specific receipt JSON file for revert]:file:_files' \\
                    '--always-on[Alias for --role workstation]' \\
                    '--high-power[Enable AC High Power Mode]' \\
                    '--disable-boot-spotlight[Headless CI: disable Spotlight on /]' \\
                    '--ext-volume[Shared external APFS SSD mount]:directory:_directories' \\
                    '--rust[Enable agentic Rust pack]' \\
                    '--xcode[Enable Xcode & Swift pack]' \\
                    '--caches[Enable multi-stack cache offload pack]' \\
                    '--containers[Enable container runtime pack]' \\
                    '--local-ai[Enable Apple Silicon local AI pack]' \\
                    '--gpu-wired-gb[Override GPU wired memory limit in GiB]:gb:' \\
                    '--jvm-mobile[Enable JVM/Android/Flutter pack]' \\
                    '--agent-budget[Enable multi-agent concurrency & worktrees pack]' \\
                    '--net-dev[Enable localhost socket & SSH mux pack]' \\
                    '--git-pro[Enable Git workflow & maintenance pack]' \\
                    '--desktop-qol[Enable developer Finder, typing & snappy UI pack]' \\
                    '--quiet-cli[Enable CLI telemetry & update-nag suppression]' \\
                    '--storage-gc[Enable weekly disposable-cache pruning LaunchAgent]' \\
                    '--rust-routing[Cargo routing mode]:mode:(auto build-dir wrapper global-target none)' \\
                    '--rust-cache[Compiler cache backend]:backend:(sccache kache zccache none)' \\
                    '--rust-cache-gb[Override Rust cache cap in GiB]:gb:' \\
                    '--no-rust-ssd-profile[Omit SSD-friendly dev debug profile]' \\
                    '--rust-no-incremental[Set CARGO_INCREMENTAL=0]' \\
                    '--single-dev[Use single-dev Rust job count]' \\
                    '--force-cargo-merge[Replace conflicting ~/.cargo/config.toml tables]' \\
                    '--json[JSON output]'
                  ;;
              esac
            }

            compdef _devmac devmac
            """

        case .bash:
            return """
            # Generated by `devmac completions bash`
            _devmac_completions() {
              local cur prev
              cur="${COMP_WORDS[COMP_CWORD]}"
              prev="${COMP_WORDS[COMP_CWORD-1]}"
              if [[ ${COMP_CWORD} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "\(subcommands)" -- "$cur") )
                return
              fi
              case "$prev" in
                --profile|-p)
                  COMPREPLY=( $(compgen -W "standard agentic" -- "$cur") )
                  ;;
                --role)
                  COMPREPLY=( $(compgen -W "\(roles)" -- "$cur") )
                  ;;
                --preset)
                  COMPREPLY=( $(compgen -W "\(presets)" -- "$cur") )
                  ;;
                --only|--skip|ack)
                  COMPREPLY=( $(compgen -W "\(ruleIDs)" -- "$cur") )
                  ;;
                --rust-cache)
                  COMPREPLY=( $(compgen -W "sccache kache zccache none" -- "$cur") )
                  ;;
                --rust-routing)
                  COMPREPLY=( $(compgen -W "auto build-dir wrapper global-target none" -- "$cur") )
                  ;;
                ext|rust)
                  COMPREPLY=( $(compgen -W "status pause resume" -- "$cur") )
                  ;;
                open-panes)
                  COMPREPLY=( $(compgen -W "spotlight devtools local-network fda accessibility automation all" -- "$cur") )
                  ;;
                completions)
                  COMPREPLY=( $(compgen -W "zsh bash fish" -- "$cur") )
                  ;;
                *)
                  COMPREPLY=( $(compgen -W "--profile --role --preset --config --no-manifest --save-manifest --no-save-manifest --dry-run --apply --include-extended --yes --no-sudo --allow-root --no-shell-rc --shell-rc --open-panes --copy --reveal --clear --only --skip --strict --all --receipt --always-on --high-power --disable-boot-spotlight --ext-volume --rust --xcode --caches --containers --local-ai --gpu-wired-gb --jvm-mobile --agent-budget --net-dev --git-pro --desktop-qol --quiet-cli --storage-gc --rust-routing --rust-cache --rust-cache-gb --no-rust-ssd-profile --rust-no-incremental --single-dev --force-cargo-merge --json" -- "$cur") )
                  ;;
              esac
            }
            complete -F _devmac_completions devmac
            """

        case .fish:
            var lines = ["# Generated by `devmac completions fish`"]
            for sub in CLISubcommand.allCases where sub != .help && sub != .version {
                lines.append("complete -c devmac -n '__fish_use_subcommand' -a '\(sub.rawValue)'")
            }
            lines.append("complete -c devmac -l profile -s p -xa 'standard agentic'")
            lines.append("complete -c devmac -l role -xa '\(roles)'")
            lines.append("complete -c devmac -l preset -xa '\(presets)'")
            lines.append("complete -c devmac -l config -r")
            lines.append("complete -c devmac -l no-manifest")
            lines.append("complete -c devmac -l save-manifest")
            lines.append("complete -c devmac -l no-save-manifest")
            lines.append("complete -c devmac -l dry-run -s n")
            lines.append("complete -c devmac -l apply")
            lines.append("complete -c devmac -l include-extended")
            lines.append("complete -c devmac -l yes -s y")
            lines.append("complete -c devmac -l no-sudo")
            lines.append("complete -c devmac -l allow-root")
            lines.append("complete -c devmac -l no-shell-rc")
            lines.append("complete -c devmac -l open-panes")
            lines.append("complete -c devmac -l copy")
            lines.append("complete -c devmac -l reveal")
            lines.append("complete -c devmac -l clear")
            lines.append("complete -c devmac -l strict")
            lines.append("complete -c devmac -l all")
            lines.append("complete -c devmac -l receipt -r")
            lines.append("complete -c devmac -l always-on")
            lines.append("complete -c devmac -l high-power")
            lines.append("complete -c devmac -l disable-boot-spotlight")
            lines.append("complete -c devmac -l ext-volume -r")
            lines.append("complete -c devmac -l rust")
            lines.append("complete -c devmac -l xcode")
            lines.append("complete -c devmac -l caches")
            lines.append("complete -c devmac -l containers")
            lines.append("complete -c devmac -l local-ai")
            lines.append("complete -c devmac -l gpu-wired-gb -r")
            lines.append("complete -c devmac -l jvm-mobile")
            lines.append("complete -c devmac -l agent-budget")
            lines.append("complete -c devmac -l net-dev")
            lines.append("complete -c devmac -l git-pro")
            lines.append("complete -c devmac -l desktop-qol")
            lines.append("complete -c devmac -l quiet-cli")
            lines.append("complete -c devmac -l storage-gc")
            lines.append("complete -c devmac -l rust-cache -xa 'sccache kache zccache none'")
            lines.append("complete -c devmac -l rust-routing -xa 'auto build-dir wrapper global-target none'")
            lines.append("complete -c devmac -l rust-cache-gb -r")
            lines.append("complete -c devmac -l no-rust-ssd-profile")
            lines.append("complete -c devmac -l rust-no-incremental")
            lines.append("complete -c devmac -l single-dev")
            lines.append("complete -c devmac -l force-cargo-merge")
            lines.append("complete -c devmac -l json")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from ext rust' -xa 'status pause resume'")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from open-panes' -xa 'spotlight devtools local-network fda accessibility automation all'")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from completions' -xa 'zsh bash fish'")
            return lines.joined(separator: "\n")
        }
    }
}
