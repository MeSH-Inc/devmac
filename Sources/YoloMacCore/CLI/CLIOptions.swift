import Foundation

public enum CLISubcommand: String, CaseIterable, Sendable, Equatable {
    case wizard
    case audit
    case apply
    case revert
    case receipts
    case list
    case volumes
    case rust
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
    public var dryRun: Bool
    public var assumeYes: Bool
    public var allowSudo: Bool
    public var allowRoot: Bool
    public var noShellRC: Bool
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
    public var enabledModules: Set<OptInModule>
    public var rustOptions: RustOptions
    public var receiptPath: String?
    public var positionalArgs: [String]

    public init(
        subcommand: CLISubcommand = .wizard,
        profile: Profile = .standard,
        profileExplicitlySet: Bool = false,
        dryRun: Bool = false,
        assumeYes: Bool = false,
        allowSudo: Bool = true,
        allowRoot: Bool = false,
        noShellRC: Bool = false,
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
        receiptPath: String? = nil,
        positionalArgs: [String] = []
    ) {
        self.subcommand = subcommand
        self.profile = profile
        self.profileExplicitlySet = profileExplicitlySet
        self.dryRun = dryRun
        self.assumeYes = assumeYes
        self.allowSudo = allowSudo
        self.allowRoot = allowRoot
        self.noShellRC = noShellRC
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
        var modules = enabledModules
        if rustOptions.enabled {
            modules.insert(.rust)
        }
        self.enabledModules = modules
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
    case removedProfile(String)
    case unknownRuleID(flag: String, id: String, suggestion: String?, retiredNote: String? = nil)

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
        case .removedProfile(let message):
            return message
        case .unknownRuleID(let flag, let id, let suggestion, let retiredNote):
            if let note = retiredNote {
                return "Rule ID '\(id)' passed to \(flag) is no longer present. \(note)"
            }
            let hint = suggestion.map { " Did you mean '\($0)'?" } ?? ""
            return "Unknown rule ID '\(id)' passed to \(flag).\(hint) Run `yolomac list --all` to view all rule IDs."
        }
    }
}

public enum CLIParser {
    public static let versionString = "0.2.0"

    /// Splits `--flag=value` tokens into `["--flag", "value"]` (stops splitting after `--`).
    private static func normalizeEqualsArgs(_ rawArgs: [String]) -> [String] {
        var result: [String] = []
        var passthrough = false
        for arg in rawArgs {
            if passthrough {
                result.append(arg)
                continue
            }
            if arg == "--" {
                passthrough = true
                result.append(arg)
                continue
            }
            if arg.hasPrefix("--"), let eqIdx = arg.firstIndex(of: "=") {
                let flag = String(arg[..<eqIdx])
                let val = String(arg[arg.index(after: eqIdx)...])
                result.append(flag)
                result.append(val)
            } else {
                result.append(arg)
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

        // For `awake`, preserve raw command tokens verbatim without `--flag=value` splitting.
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

        let args = normalizeEqualsArgs(rawArgs)
        var i = 1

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
                if val.lowercased() == "yolo" {
                    throw CLIParseError.removedProfile(
                        "Profile 'yolo' was split into explicit opt-in flags: use `--profile agentic --always-on` (docked/overnight hosts), `--desktop-qol` (Finder & key-repeat), and/or `--disable-boot-spotlight` (headless build boxes)."
                    )
                }
                guard let profile = Profile(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: Profile.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.profile = profile
                inv.profileExplicitlySet = true
            case "--dry-run", "-n":
                inv.dryRun = true
            case "--yes", "-y":
                inv.assumeYes = true
            case "--no-sudo":
                inv.allowSudo = false
            case "--allow-root":
                inv.allowRoot = true
            case "--no-shell-rc":
                inv.noShellRC = true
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
            case "--always-on":
                inv.enabledModules.insert(.alwaysOn)
            case "--desktop-qol":
                inv.enabledModules.insert(.desktopQoL)
            case "--disable-boot-spotlight":
                inv.enabledModules.insert(.disableBootSpotlight)
            case "--rust":
                inv.rustOptions.enabled = true
                inv.enabledModules.insert(.rust)
            case "--ext-volume":
                let val = try nextValue(for: arg)
                inv.rustOptions.enabled = true
                inv.enabledModules.insert(.rust)
                inv.rustOptions.externalVolumePath = val
            case "--rust-routing":
                let val = try nextValue(for: arg)
                guard let mode = RustRoutingMode(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: RustRoutingMode.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.rustOptions.enabled = true
                inv.enabledModules.insert(.rust)
                inv.rustOptions.routingMode = mode
            case "--rust-cache":
                let val = try nextValue(for: arg)
                guard let backend = RustCacheBackend(rawValue: val) else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: RustCacheBackend.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.rustOptions.enabled = true
                inv.enabledModules.insert(.rust)
                inv.rustOptions.cacheBackend = backend
            case "--rust-cache-gb":
                let val = try nextValue(for: arg)
                guard let gb = Int(val), gb >= 1, gb <= 2048 else {
                    throw CLIParseError.invalidValue(flag: arg, value: val, allowed: "integer GiB between 1 and 2048")
                }
                inv.rustOptions.enabled = true
                inv.enabledModules.insert(.rust)
                inv.rustOptions.cacheSizeGiB = gb
            case "--no-rust-ssd-profile":
                inv.rustOptions.ssdFriendlyDebugProfile = false
            case "--rust-no-incremental":
                inv.rustOptions.enabled = true
                inv.enabledModules.insert(.rust)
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

        // Strict validation of --only / --skip rule IDs so typos never silently pass.
        if let bad = RuleRegistry.validateRuleIDs(inv.onlyIDs).first {
            throw CLIParseError.unknownRuleID(flag: "--only", id: bad.unknown, suggestion: bad.suggestion, retiredNote: bad.retiredNote)
        }
        if let bad = RuleRegistry.validateRuleIDs(inv.skipIDs).first {
            throw CLIParseError.unknownRuleID(flag: "--skip", id: bad.unknown, suggestion: bad.suggestion, retiredNote: bad.retiredNote)
        }

        return inv
    }

    public static func usageText() -> String {
        """
        yolomac \(versionString) — One-time macOS developer & agentic workflow setup CLI

        USAGE:
          yolomac [subcommand] [options]

        SUBCOMMANDS:
          wizard                   Interactive one-time setup wizard (default when run with no args)
          audit                    Read-only health check of Spotlight, Security/TCC, Storage, Limits & modules
          apply                    Apply selected profile + opt-in modules (supports --dry-run, saves revert receipt)
          revert                   Revert the latest unreverted receipt (or --all / --receipt <path>)
          receipts                 List saved apply receipts and their active/reverted state
          list                     Tabulate rules, profiles, opt-in modules, and automation modes (use --all for full matrix)
          volumes                  Inspect mounted external drives for APFS qualification
          rust <status|pause|resume>
                                   Inspect Rust routing/sccache state or pause/resume external SSD build-dir
          ack [<rule-id>|--clear]  Acknowledge completed manual GUI checks so audit stays quiet
          open-panes [pane]        Open System Settings panes (spotlight|devtools|local-network|fda|accessibility|automation|all)
                                   Supports `--copy` (copy detected paths) and `--reveal` (open Finder) for spotlight
          unquarantine <path>...   Strip com.apple.quarantine recursively from specific trusted path(s)
          awake -- <cmd>           Run a build or agent loop under `caffeinate -dims` without changing pmset
          completions <zsh|bash|fish>
                                   Print shell completion script

        CORE PROFILES & OPTIONS:
          -p, --profile <standard|agentic>        Base profile (default: standard; zero security weakening)
          -n, --dry-run                           Preview exact actions without modifying the system
          -y, --yes                               Skip confirmation prompt on apply
              --no-sudo                           Skip rules requiring sudo (apply user-level tweaks only)
              --no-shell-rc                       Write ~/.config/yolomac/env.* without modifying ~/.zshrc or ~/.bash_profile
              --open-panes                        Automatically open System Settings deep-links for guided rules
              --only <id1,id2>                    Run only specific rule IDs (validated strictly)
              --skip <id1,id2>                    Exclude specific rule IDs (validated strictly)
              --strict                            For `audit`: exit 1 if any automated fix is still pending
              --all                               For `list`: show all profiles & opt-in modules; for `revert`: revert all active receipts
              --json                              Emit machine-readable JSON output
              --receipt <path>                    Specific receipt JSON file for `revert`
              --allow-root                        Override safety check against running `sudo yolomac`

        ORTHOGONAL OPT-IN MODULES (pick only what fits your Mac's role & taste):
              --always-on                         Keep AC-powered Mac awake (pmset -c sleep 0 displaysleep 30; battery untouched)
              --desktop-qol                       Developer Finder defaults (extensions/dotfiles/pathbar) + editor key-repeat
                                                  (disables press-and-hold accents; use `--skip desktop.key-repeat` to keep accents)
              --disable-boot-spotlight            Headless/CI build-box only: disable Spotlight on / (breaks Cmd+Space & Settings search)
              --rust                              Enable the external-SSD & high-velocity agentic Rust module

        OPTIONAL EXTERNAL-SSD & AGENTIC RUST OPTIONS (implies --rust):
              --ext-volume </Volumes/Name>        Route Rust builds & cache to an external APFS SSD (rejects ExFAT)
              --rust-routing <mode>               auto | build-dir | wrapper | global-target | none (default: auto)
              --rust-cache <backend>              sccache | kache | zccache | none (default: sccache)
              --rust-cache-gb <N>                 Override compiler cache size cap in GiB
              --no-rust-ssd-profile               Do not add SSD-friendly split-debuginfo/line-tables-only dev profile
              --rust-no-incremental               Set CARGO_INCREMENTAL=0 (maximizes sccache hits in ephemeral worktrees)
              --single-dev                        Use single-developer job count instead of multi-agent concurrency caps
              --force-cargo-merge                 Back up and replace conflicting ~/.cargo/config.toml tables

        EXAMPLES:
          yolomac list --all
          yolomac audit --profile agentic --rust
          yolomac apply --profile=agentic --dry-run
          yolomac apply --profile agentic --desktop-qol --dry-run
          yolomac apply --profile agentic --always-on --dry-run
          yolomac apply --profile agentic --always-on --disable-boot-spotlight --dry-run
          yolomac apply --profile agentic --rust --ext-volume /Volumes/DevSSD --rust-cache sccache --dry-run
          yolomac rust pause && yolomac rust resume
          yolomac receipts && yolomac revert --dry-run
          yolomac open-panes spotlight --copy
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

        switch shell {
        case .zsh:
            return """
            #compdef yolomac
            # Generated by `yolomac completions zsh`

            _yolomac() {
              local -a subcommands rules profiles rust_cmds
              subcommands=(\(subcommands))
              rules=(\(ruleIDs))
              profiles=(standard agentic)
              rust_cmds=(status pause resume)

              if (( CURRENT == 2 )); then
                _describe 'command' subcommands
                return
              fi

              case "$words[2]" in
                rust)
                  _describe 'rust action' rust_cmds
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
                    '(-n --dry-run)'{-n,--dry-run}'[Preview without mutating]' \\
                    '(-y --yes)'{-y,--yes}'[Skip confirmation prompt]' \\
                    '--no-sudo[Skip sudo rules]' \\
                    '--no-shell-rc[Do not touch ~/.zshrc or ~/.bash_profile]' \\
                    '--open-panes[Open System Settings panes]' \\
                    '--only[Run specific rule IDs]:rule:(\(ruleIDs))' \\
                    '--skip[Skip specific rule IDs]:rule:(\(ruleIDs))' \\
                    '--strict[Exit non-zero if fixes needed]' \\
                    '--all[Show all rules or revert all receipts]' \\
                    '--always-on[Keep AC-powered Mac awake (pmset -c sleep 0)]' \\
                    '--desktop-qol[Developer Finder & editor key-repeat defaults]' \\
                    '--disable-boot-spotlight[Headless build box: disable Spotlight on /]' \\
                    '--rust[Enable agentic Rust module]' \\
                    '--ext-volume[External APFS SSD mount]:directory:_directories' \\
                    '--rust-routing[Cargo routing mode]:mode:(auto build-dir wrapper global-target none)' \\
                    '--rust-cache[Compiler cache backend]:backend:(sccache kache zccache none)' \\
                    '--json[JSON output]'
                  ;;
              esac
            }

            compdef _yolomac yolomac
            """

        case .bash:
            return """
            # Generated by `yolomac completions bash`
            _yolomac_completions() {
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
                --only|--skip|ack)
                  COMPREPLY=( $(compgen -W "\(ruleIDs)" -- "$cur") )
                  ;;
                --rust-cache)
                  COMPREPLY=( $(compgen -W "sccache kache zccache none" -- "$cur") )
                  ;;
                --rust-routing)
                  COMPREPLY=( $(compgen -W "auto build-dir wrapper global-target none" -- "$cur") )
                  ;;
                rust)
                  COMPREPLY=( $(compgen -W "status pause resume" -- "$cur") )
                  ;;
                open-panes)
                  COMPREPLY=( $(compgen -W "spotlight devtools local-network fda accessibility automation all" -- "$cur") )
                  ;;
                completions)
                  COMPREPLY=( $(compgen -W "zsh bash fish" -- "$cur") )
                  ;;
                *)
                  COMPREPLY=( $(compgen -W "--profile --dry-run --yes --no-sudo --no-shell-rc --open-panes --only --skip --strict --all --always-on --desktop-qol --disable-boot-spotlight --rust --ext-volume --rust-routing --rust-cache --json" -- "$cur") )
                  ;;
              esac
            }
            complete -F _yolomac_completions yolomac
            """

        case .fish:
            var lines = ["# Generated by `yolomac completions fish`"]
            for sub in CLISubcommand.allCases where sub != .help && sub != .version {
                lines.append("complete -c yolomac -n '__fish_use_subcommand' -a '\(sub.rawValue)'")
            }
            lines.append("complete -c yolomac -l profile -s p -xa 'standard agentic'")
            lines.append("complete -c yolomac -l dry-run -s n")
            lines.append("complete -c yolomac -l yes -s y")
            lines.append("complete -c yolomac -l no-sudo")
            lines.append("complete -c yolomac -l no-shell-rc")
            lines.append("complete -c yolomac -l strict")
            lines.append("complete -c yolomac -l all")
            lines.append("complete -c yolomac -l always-on")
            lines.append("complete -c yolomac -l desktop-qol")
            lines.append("complete -c yolomac -l disable-boot-spotlight")
            lines.append("complete -c yolomac -l rust")
            lines.append("complete -c yolomac -l rust-cache -xa 'sccache kache zccache none'")
            lines.append("complete -c yolomac -l rust-routing -xa 'auto build-dir wrapper global-target none'")
            lines.append("complete -c yolomac -l json")
            lines.append("complete -c yolomac -n '__fish_seen_subcommand_from rust' -xa 'status pause resume'")
            lines.append("complete -c yolomac -n '__fish_seen_subcommand_from open-panes' -xa 'spotlight devtools local-network fda accessibility automation all'")
            lines.append("complete -c yolomac -n '__fish_seen_subcommand_from completions' -xa 'zsh bash fish'")
            return lines.joined(separator: "\n")
        }
    }
}
