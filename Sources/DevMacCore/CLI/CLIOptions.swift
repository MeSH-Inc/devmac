import Foundation

public enum CLISubcommand: String, CaseIterable, Sendable, Equatable {
    case wizard
    case guide
    case discover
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
    public var verbose: Bool
    public var showAdvancedHelp: Bool
    public var showAgentGuide: Bool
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
        verbose: Bool = false,
        showAdvancedHelp: Bool = false,
        showAgentGuide: Bool = false,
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
        self.verbose = verbose
        self.showAdvancedHelp = showAdvancedHelp
        self.showAgentGuide = showAgentGuide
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

    /// Merges a loaded `HostManifest` into this invocation while honoring explicit CLI overrides.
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
        copy.explicitModules.formUnion(manifestNonRole)

        if copy.externalVolumePath == nil {
            copy.externalVolumePath = manifest.externalVolumePath.map { RuleHelpers.normalizeMountPath($0) }
            copy.expectedExternalVolumeUUID = manifest.externalVolumeUUID
        }
        if copy.gpuWiredLimitGiB == nil {
            copy.gpuWiredLimitGiB = manifest.gpuWiredLimitGiB
        }

        var mergedRust = manifest.rustOptions
        if copy.rustOptions.enabled { mergedRust.enabled = true }
        if copy.rustExplicitFields.contains("routingMode") { mergedRust.routingMode = copy.rustOptions.routingMode }
        if copy.rustExplicitFields.contains("cacheBackend") { mergedRust.cacheBackend = copy.rustOptions.cacheBackend }
        if copy.rustExplicitFields.contains("cacheSizeGiB") { mergedRust.cacheSizeGiB = copy.rustOptions.cacheSizeGiB }
        if copy.rustExplicitFields.contains("ssdFriendlyDebugProfile") { mergedRust.ssdFriendlyDebugProfile = copy.rustOptions.ssdFriendlyDebugProfile }
        if copy.rustExplicitFields.contains("ephemeralNonIncremental") { mergedRust.ephemeralNonIncremental = copy.rustOptions.ephemeralNonIncremental }
        if copy.rustExplicitFields.contains("agenticConcurrency") { mergedRust.agenticConcurrency = copy.rustOptions.agenticConcurrency }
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
    public static let versionString = "0.6.1"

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
            let adv = rawArgs.dropFirst().contains(where: { $0 == "--advanced" || $0 == "--all" })
            return CLIInvocation(subcommand: .help, showAdvancedHelp: adv)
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
            case "--verbose", "-v":
                inv.verbose = true
            case "--advanced":
                inv.showAdvancedHelp = true
            case "--agent":
                inv.showAgentGuide = true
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

        // DM-10: Reject ambiguous or silently-ignored argument combinations on `devmac revert` so a user
        // attempting a narrow rollback never inadvertently reverts unrelated settings.
        if inv.subcommand == .revert {
            if inv.revertAll && inv.receiptPath != nil {
                throw CLIParseError.invalidValue(
                    flag: "--all",
                    value: "--receipt \(inv.receiptPath!)",
                    allowed: "either `--all` or `--receipt <path>`, not both"
                )
            }
            if !inv.onlyIDs.isEmpty {
                throw CLIParseError.invalidValue(
                    flag: "--only",
                    value: inv.onlyIDs.sorted().joined(separator: ","),
                    allowed: "not supported on `devmac revert` (reverts an entire receipt; use `--receipt <path>` to target a specific run)"
                )
            }
            if !inv.skipIDs.isEmpty {
                throw CLIParseError.invalidValue(
                    flag: "--skip",
                    value: inv.skipIDs.sorted().joined(separator: ","),
                    allowed: "not supported on `devmac revert` (reverts an entire receipt; use `--receipt <path>` to target a specific run)"
                )
            }
            if let extraPos = inv.positionalArgs.first {
                throw CLIParseError.invalidValue(
                    flag: "revert",
                    value: extraPos,
                    allowed: "no positional arguments (use `--receipt \(extraPos)` to target a specific receipt)"
                )
            }
        }

        return inv
    }

    public static func usageText(advanced: Bool = false) -> String {
        let core = """
        devmac \(versionString) — macOS developer, workstation & agentic setup CLI

        USAGE:
          devmac [subcommand] [options]

        SUBCOMMANDS:
          wizard                   Auto-detect-first 4-step interactive setup wizard (default on TTY)
          guide                    Print the concise AI-agent operator playbook (also `help --agent`)
          discover                 Fast (<1s) read-only host/toolchain/volume/dotfile probe (`--json`)
          status                   One-screen dashboard: saved posture, drift, ext-volume health & headroom
          audit                    Read-only drift & health check (actionable-only; pass -v/--verbose for all)
          apply                    Preview & apply profile + optional layers (saves receipt & profile.json)
          revert                   Revert latest active receipt (`--all` or `--receipt <path>`)
          receipts                 List saved apply receipts and their active/reverted state
          list                     Show rules & 3-layer optional taxonomy + presets (`--all` for full matrix)
          volumes                  Inspect mounted external drives for APFS qualification
          ext <status|pause|resume>
                                   Inspect or pause/resume persistent external APFS offload bindings
          rust [status]            Inspect Rust Cargo routing and sccache telemetry
          disk-audit               Read-only breakdown of APFS snapshots, build caches, simulators & VMs
          gc [--dry-run|--apply]   Disposable cache pruning (defaults to --dry-run)
          ack [<rule-id>|--clear]  Acknowledge completed manual GUI checks so audit stays quiet
          open-panes [pane]        Open System Settings panes (spotlight|devtools|local-network|fda|all)
          unquarantine <path>...   Strip com.apple.quarantine from trusted path(s) (checks signatures)
          awake -- <cmd>           Run a command under `caffeinate -dims` without changing pmset
          completions <zsh|bash|fish>
                                   Print shell completion script

        CORE OPTIONS:
          -p, --profile <standard|agentic>        Base profile (default: standard; zero security weakening)
              --preset <laptop|agent-workstation|ci-mini|ai-studio>
                                                  Composable preset (expands cleanly into role + modules)
              --config <path>                     Load host manifest JSON (`--no-manifest` ignores profile.json)
          -n, --dry-run                           Preview exact actions without modifying the system
          -y, --yes                               Skip confirmation prompt on apply / unquarantine (required for non-TTY)
          -v, --verbose                           For `audit`: show passing `[OK]` and `[N/A]` rules too
              --no-sudo                           Skip rules requiring sudo (apply user-level tweaks only)
              --no-shell-rc                       Write ~/.config/devmac/env.* without editing shell rc files
              --only <id1,id2> / --skip <id1,id2> Include or exclude specific rule IDs
              --strict / --all / --json           CI exit code (`audit`), full list/revert, or JSON output

        OPTIONAL LAYERS:
          Layer 1 (Host Role):    --role <laptop|workstation|headless> (`--always-on`), --high-power
          Layer 2 (Offload/SDKs): --ext-volume </Volumes/Name>, --rust, --xcode, --caches,
                                  --containers, --local-ai (`--gpu-wired-gb <N>`), --jvm-mobile
          Layer 3 (Craft/Tuning): --agent-budget, --net-dev, --git-pro, --desktop-qol,
                                  --quiet-cli, --storage-gc

        Run `devmac help --advanced` for Rust fine-tuning, manifest overrides, and GC/pane flags.
        Run `devmac guide` for the concise AI coding-agent setup & interview protocol.
        """
        guard advanced else { return core }
        return core + """


        ADVANCED OPTIONS:
          Manifest & Execution:
              --save-manifest / --no-save-manifest   Control writing ~/.config/devmac/profile.json
              --shell-rc                             Re-enable shell RC wiring over saved noShellRC=true
              --open-panes                           Auto-open System Settings deep-links during apply
              --copy / --reveal                      Copy or reveal detected Spotlight paths in `open-panes`
              --clear                                Clear acknowledged manual checks in `ack`
              --apply / --include-extended           Execute `gc` / include `brew cleanup` & unavailable sims
              --receipt <path>                       Target a specific receipt JSON file in `revert`
              --allow-root                           Override safety guard against running `sudo devmac`

          Rust Fine-Tuning (pair with --rust):
              --rust-routing <mode>                  auto | build-dir | wrapper | global-target | none
              --rust-cache <backend>                 sccache | kache | zccache | none
              --rust-cache-gb <N>                    Override compiler cache size cap in GiB
              --rust-no-incremental                  Set CARGO_INCREMENTAL=0
              --no-rust-ssd-profile                  Omit SSD-friendly split-debuginfo/line-tables-only profile
              --single-dev                           Use single-developer job count instead of multi-agent caps

          Notes on sharp edges:
              --ext-volume                           Shell caches auto-fallback; run `devmac ext pause` before unplugging persistent bindings
              --local-ai / --gpu-wired-gb <N>        Wired GPU memory is non-pageable; oversized models near the cap can freeze WindowServer or panic macOS
              --role headless / --git-pro            SSH hardening and `git maintenance` are read-only audits (no auto `/etc/ssh` edits or hourly remote fetches)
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
                ext)
                  _describe 'action' ext_cmds
                  ;;
                rust)
                  _values 'action' status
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
                    '(-v --verbose)'{-v,--verbose}'[Show passing rules in audit]' \\
                    '--advanced[Show advanced help options]' \\
                    '--agent[Print the AI coding-agent operator guide]' \\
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
                ext)
                  COMPREPLY=( $(compgen -W "status pause resume" -- "$cur") )
                  ;;
                rust)
                  COMPREPLY=( $(compgen -W "status" -- "$cur") )
                  ;;
                open-panes)
                  COMPREPLY=( $(compgen -W "spotlight devtools local-network fda accessibility automation all" -- "$cur") )
                  ;;
                completions)
                  COMPREPLY=( $(compgen -W "zsh bash fish" -- "$cur") )
                  ;;
                *)
                  COMPREPLY=( $(compgen -W "--profile --role --preset --config --no-manifest --save-manifest --no-save-manifest --dry-run --apply --include-extended --yes --verbose --advanced --agent --no-sudo --allow-root --no-shell-rc --shell-rc --open-panes --copy --reveal --clear --only --skip --strict --all --receipt --always-on --high-power --ext-volume --rust --xcode --caches --containers --local-ai --gpu-wired-gb --jvm-mobile --agent-budget --net-dev --git-pro --desktop-qol --quiet-cli --storage-gc --rust-routing --rust-cache --rust-cache-gb --no-rust-ssd-profile --rust-no-incremental --single-dev --json" -- "$cur") )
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
            lines.append("complete -c devmac -l verbose -s v")
            lines.append("complete -c devmac -l advanced")
            lines.append("complete -c devmac -l agent")
            lines.append("complete -c devmac -l no-sudo")
            lines.append("complete -c devmac -l allow-root")
            lines.append("complete -c devmac -l no-shell-rc")
            lines.append("complete -c devmac -l shell-rc")
            lines.append("complete -c devmac -l open-panes")
            lines.append("complete -c devmac -l copy")
            lines.append("complete -c devmac -l reveal")
            lines.append("complete -c devmac -l clear")
            lines.append("complete -c devmac -l only -xa '\(ruleIDs)'")
            lines.append("complete -c devmac -l skip -xa '\(ruleIDs)'")
            lines.append("complete -c devmac -l strict")
            lines.append("complete -c devmac -l all")
            lines.append("complete -c devmac -l receipt -r")
            lines.append("complete -c devmac -l always-on")
            lines.append("complete -c devmac -l high-power")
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
            lines.append("complete -c devmac -l json")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from ext' -xa 'status pause resume'")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from rust' -xa 'status'")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from ack' -xa '\(ruleIDs)'")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from open-panes' -xa 'spotlight devtools local-network fda accessibility automation all'")
            lines.append("complete -c devmac -n '__fish_seen_subcommand_from completions' -xa 'zsh bash fish'")
            return lines.joined(separator: "\n")
        }
    }
}
