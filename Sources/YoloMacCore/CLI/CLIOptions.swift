import Foundation

public enum CLISubcommand: String, Sendable, Equatable {
    case wizard
    case audit
    case apply
    case revert
    case list
    case volumes
    case openPanes = "open-panes"
    case unquarantine
    case awake
    case help
    case version
}

public struct CLIInvocation: Sendable, Equatable {
    public var subcommand: CLISubcommand
    public var profile: Profile
    public var dryRun: Bool
    public var assumeYes: Bool
    public var allowSudo: Bool
    public var openPanes: Bool
    public var jsonOutput: Bool
    public var onlyIDs: Set<String>
    public var skipIDs: Set<String>
    public var explicitOptIns: Set<String>
    public var rustOptions: RustOptions
    public var receiptPath: String?
    public var positionalArgs: [String]

    public init(
        subcommand: CLISubcommand = .wizard,
        profile: Profile = .standard,
        dryRun: Bool = false,
        assumeYes: Bool = false,
        allowSudo: Bool = true,
        openPanes: Bool = false,
        jsonOutput: Bool = false,
        onlyIDs: Set<String> = [],
        skipIDs: Set<String> = [],
        explicitOptIns: Set<String> = [],
        rustOptions: RustOptions = RustOptions(),
        receiptPath: String? = nil,
        positionalArgs: [String] = []
    ) {
        self.subcommand = subcommand
        self.profile = profile
        self.dryRun = dryRun
        self.assumeYes = assumeYes
        self.allowSudo = allowSudo
        self.openPanes = openPanes
        self.jsonOutput = jsonOutput
        self.onlyIDs = onlyIDs
        self.skipIDs = skipIDs
        self.explicitOptIns = explicitOptIns
        self.rustOptions = rustOptions
        self.receiptPath = receiptPath
        self.positionalArgs = positionalArgs
    }
}

public enum CLIParseError: Error, LocalizedError, Equatable {
    case unknownSubcommand(String)
    case unknownFlag(String)
    case missingValue(String)
    case invalidValue(flag: String, value: String, allowed: String)

    public var errorDescription: String? {
        switch self {
        case .unknownSubcommand(let cmd):
            return "Unknown subcommand '\(cmd)'. Run `yolomac --help` to see available commands."
        case .unknownFlag(let flag):
            return "Unknown option '\(flag)'. Run `yolomac --help` for usage."
        case .missingValue(let flag):
            return "Option '\(flag)' requires a value."
        case .invalidValue(let flag, let value, let allowed):
            return "Invalid value '\(value)' for '\(flag)'. Allowed: \(allowed)."
        }
    }
}

public enum CLIParser {
    public static let versionString = "0.1.0"

    public static func parse(_ args: [String]) throws -> CLIInvocation {
        // Strip executable name if passed as args[0] is handled by caller (pass CommandLine.arguments.dropFirst()).
        if args.isEmpty {
            return CLIInvocation(subcommand: .wizard)
        }

        if args[0] == "-h" || args[0] == "--help" {
            return CLIInvocation(subcommand: .help)
        }
        if args[0] == "-V" || args[0] == "--version" {
            return CLIInvocation(subcommand: .version)
        }

        guard let sub = CLISubcommand(rawValue: args[0]) else {
            throw CLIParseError.unknownSubcommand(args[0])
        }

        var inv = CLIInvocation(subcommand: sub)
        var i = 1

        // For `awake`, pass everything after optional `--` straight through as positional command args.
        if sub == .awake {
            while i < args.count {
                if args[i] == "--" {
                    i += 1
                    break
                }
                if args[i] == "-h" || args[i] == "--help" {
                    inv.subcommand = .help
                    return inv
                }
                break
            }
            inv.positionalArgs = Array(args[i...])
            return inv
        }

        func nextValue(for flag: String) throws -> String {
            i += 1
            guard i < args.count else {
                throw CLIParseError.missingValue(flag)
            }
            return args[i]
        }

        while i < args.count {
            let arg = args[i]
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
            case "--dry-run", "-n":
                inv.dryRun = true
            case "--yes", "-y":
                inv.assumeYes = true
            case "--no-sudo":
                inv.allowSudo = false
            case "--open-panes":
                inv.openPanes = true
            case "--json":
                inv.jsonOutput = true
            case "--only":
                let val = try nextValue(for: arg)
                inv.onlyIDs.formUnion(val.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) })
            case "--skip":
                let val = try nextValue(for: arg)
                inv.skipIDs.formUnion(val.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) })
            case "--disable-boot-spotlight":
                inv.explicitOptIns.insert("spotlight.global-disable")
            case "--rust":
                inv.rustOptions.enabled = true
            case "--ext-volume":
                let val = try nextValue(for: arg)
                inv.rustOptions.enabled = true
                inv.rustOptions.externalVolumePath = val
            case "--rust-routing":
                let val = try nextValue(for: arg)
                guard let mode = RustRoutingMode(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: RustRoutingMode.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.rustOptions.enabled = true
                inv.rustOptions.routingMode = mode
            case "--rust-cache":
                let val = try nextValue(for: arg)
                guard let backend = RustCacheBackend(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: RustCacheBackend.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.rustOptions.enabled = true
                inv.rustOptions.cacheBackend = backend
            case "--rust-cache-gb":
                let val = try nextValue(for: arg)
                guard let gb = Int(val), gb >= 1, gb <= 2048 else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: "integer GiB between 1 and 2048")
                }
                inv.rustOptions.enabled = true
                inv.rustOptions.cacheSizeGiB = gb
            case "--no-rust-ssd-profile":
                inv.rustOptions.ssdFriendlyDebugProfile = false
            case "--rust-no-incremental":
                inv.rustOptions.enabled = true
                inv.rustOptions.ephemeralNonIncremental = true
            case "--single-dev":
                inv.rustOptions.agenticConcurrency = false
            case "--force-cargo-merge":
                inv.rustOptions.forceCargoConfigMerge = true
            case "--receipt":
                inv.receiptPath = try nextValue(for: arg)
            default:
                if arg.hasPrefix("-") {
                    throw CLIParseError.unknownFlag(arg)
                }
                inv.positionalArgs.append(arg)
            }
            i += 1
        }

        return inv
    }

    public static func usageText() -> String {
        """
        yolomac \(versionString) — One-time macOS developer & agentic workflow setup CLI

        USAGE:
          yolomac [subcommand] [options]

        SUBCOMMANDS:
          wizard           Interactive one-time setup wizard (default when run with no args)
          audit            Read-only health check of macOS Spotlight, Security/TCC, Storage, Limits & Rust
          apply            Apply selected profile (supports --dry-run, saves state receipt for revert)
          revert           Revert changes from the latest (or --receipt <path>) apply run
          list             Tabulate all settings, profiles, and automation modes
          volumes          Inspect mounted external drives for APFS qualification
          open-panes       Open macOS System Settings panes (spotlight|devtools|local-network|fda|accessibility|automation|all)
          unquarantine     Strip com.apple.quarantine recursively from path(s)
          awake -- <cmd>   Run a build or agent loop under `caffeinate -dims` without changing pmset

        PROFILES & CORE OPTIONS:
          -p, --profile <standard|agentic|yolo>   Target profile (default: standard)
          -n, --dry-run                           Preview exact actions without modifying the system
          -y, --yes                               Skip confirmation prompt on apply
              --no-sudo                           Skip rules requiring sudo (apply user-level tweaks only)
              --open-panes                        Automatically open System Settings deep-links for guided rules
              --only <id1,id2>                    Run only specific rule IDs
              --skip <id1,id2>                    Exclude specific rule IDs
              --disable-boot-spotlight            Explicitly opt in to disabling Spotlight on / (breaks Cmd+Space)
              --json                              Emit machine-readable JSON output
              --receipt <path>                    Specific receipt JSON file for `revert`

        OPTIONAL EXTERNAL-SSD & AGENTIC RUST OPTIONS:
              --rust                              Enable the high-velocity agentic Rust module
              --ext-volume </Volumes/Name>        Route Rust builds & cache to an external APFS SSD (rejects ExFAT)
              --rust-routing <mode>               auto | build-dir | wrapper | global-target | none (default: auto)
              --rust-cache <backend>              sccache | kache | zccache | none (default: sccache)
              --rust-cache-gb <N>                 Override compiler cache size cap in GiB
              --no-rust-ssd-profile               Do not add SSD-friendly split-debuginfo/line-tables-only dev profile
              --rust-no-incremental               Set CARGO_INCREMENTAL=0 (maximizes sccache hits in ephemeral worktrees)
              --single-dev                        Use single-developer job count instead of multi-agent concurrency caps
              --force-cargo-merge                 Back up and replace conflicting ~/.cargo/config.toml tables

        EXAMPLES:
          yolomac audit --profile agentic --rust
          yolomac apply --profile agentic --dry-run
          yolomac apply --profile agentic --rust --ext-volume /Volumes/DevSSD --rust-cache sccache --dry-run
          yolomac revert --dry-run
          yolomac open-panes devtools
        """
    }
}
