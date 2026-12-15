import Foundation

// MARK: - Shared pmset Parser

enum PMSetParser {
    static func parseCustomAC(runner: CommandRunner) -> [String: String]? {
        let res = runner.run("/usr/bin/pmset", ["-g", "custom"])
        guard res.succeeded else { return nil }
        var inAC = false
        var sawACHeader = false
        var values: [String: String] = [:]
        for raw in res.stdout.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("AC Power:") {
                inAC = true
                sawACHeader = true
                continue
            }
            if line.hasPrefix("Battery Power:") {
                inAC = false
                continue
            }
            guard inAC else { continue }
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 2 {
                values[String(parts[0])] = String(parts[1])
            }
        }
        return sawACHeader ? values : nil
    }

    static func parseCurrent(runner: CommandRunner) -> [String: String] {
        let res = runner.run("/usr/bin/pmset", ["-g"])
        guard res.succeeded else { return [:] }
        var values: [String: String] = [:]
        for raw in res.stdout.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 2 {
                values[String(parts[0])] = String(parts[1])
            }
        }
        return values
    }
}

// MARK: - Layer 1: Workstation Power (`--role workstation` / `--always-on`)

public struct WorkstationPowerRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "power.ac-awake",
        category: .hostRole,
        title: "Keep AC-powered Mac awake (sleep=0, displaysleep=30, powernap=0, ttyskeepawake=1)",
        summary: "Workstation role opt-in for docked Macs, Mac Studio nodes, and overnight agent runners (battery sleep is untouched; MacBook travelers can use `devmac awake -- <cmd>` instead).",
        module: .workstation,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let ac = PMSetParser.parseCustomAC(runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Could not read AC Power settings from `pmset -g custom`."
            )
        }
        let sleepOK = ac["sleep"] == "0"
        let displayOK = ac["displaysleep"] == "30"
        let powerNapOK = ac["powernap"] == nil || ac["powernap"] == "0"
        let ttyOK = ac["ttyskeepawake"] == nil || ac["ttyskeepawake"] == "1"
        if sleepOK && displayOK && powerNapOK && ttyOK {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "AC Power workstation policy active (sleep=0, displaysleep=30, powernap=\(ac["powernap"] ?? "n/a"), ttyskeepawake=\(ac["ttyskeepawake"] ?? "n/a"))."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "AC Power settings need update (sleep=\(ac["sleep"] ?? "?"), displaysleep=\(ac["displaysleep"] ?? "?"), powernap=\(ac["powernap"] ?? "n/a"), ttyskeepawake=\(ac["ttyskeepawake"] ?? "n/a")).",
            remediation: "sudo pmset -c sleep 0 displaysleep 30 powernap 0 ttyskeepawake 1"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "AC Power workstation policy already configured.")
        }
        guard let ac = PMSetParser.parseCustomAC(runner: context.runner),
              let priorSleep = ac["sleep"],
              let priorDisplay = ac["displaysleep"] else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Could not read current AC Power sleep/displaysleep values from `pmset -g custom`; refusing to mutate without exact rollback values.")
        }
        var args = ["-c", "sleep", "0", "displaysleep", "30"]
        var restorePayload: [String: String] = [
            "scope": "-c",
            "sleep": priorSleep,
            "displaysleep": priorDisplay,
        ]
        if let priorTTY = ac["ttyskeepawake"] {
            args.append(contentsOf: ["ttyskeepawake", "1"])
            restorePayload["ttyskeepawake"] = priorTTY
        }
        if let priorNap = ac["powernap"] {
            args.append(contentsOf: ["powernap", "0"])
            restorePayload["powernap"] = priorNap
        }
        let cmd = "sudo pmset " + args.joined(separator: " ")
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would apply workstation AC power settings (battery untouched).",
                commands: [cmd]
            )
        }
        let res = context.runner.runSudo("/usr/bin/pmset", args)
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
        records.append(RevertRecord(
            ruleID: metadata.id,
            kind: .pmsetRestore,
            summary: "Restore AC Power pmset workstation settings",
            payload: restorePayload
        ))
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .applied,
            detail: "Configured AC Power workstation policy (sleep=0, displaysleep=30; battery untouched).",
            commands: [cmd]
        )
    }
}

// MARK: - Layer 1: High Power Mode (`--high-power`)

public struct HighPowerModeRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "power.high-power",
        category: .hostRole,
        title: "Enable High Power Mode on AC (pmset -c powermode 2)",
        summary: "Reduces thermal throttling under sustained builds and local AI workloads on supported Apple Silicon Max/Ultra/M4 Pro Macs (tradeoff: louder fans and higher AC draw).",
        module: .highPower,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let ac = PMSetParser.parseCustomAC(runner: context.runner) ?? [:]
        let capOut = context.runner.run("/usr/bin/pmset", ["-g", "cap"]).stdout
        let supported = context.hardware.supportsHighPowerMode
            || HardwareInspector.supportsHighPowerMode(pmsetCapOutput: capOut, pmsetLiveOutput: "")
            || ac["highpowermode"] != nil
        guard supported else {
            return AuditReportItem(
                metadata: metadata,
                status: .notApplicable,
                detail: "This Mac hardware does not expose macOS High Power Mode (`highpowermode` in `pmset -g cap`)."
            )
        }
        guard let ac = PMSetParser.parseCustomAC(runner: context.runner),
              let mode = ac["powermode"] else {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Could not read AC `powermode` from `pmset -g custom`."
            )
        }
        if mode == "2" {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "AC High Power Mode is active (powermode=2).")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "AC powermode is '\(mode)' (expected 2 = High Power).",
            remediation: "sudo pmset -c powermode 2"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .notApplicable {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: auditItem.detail)
        }
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: auditItem.detail)
        }
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        guard let ac = PMSetParser.parseCustomAC(runner: context.runner),
              let prior = ac["powermode"] else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Could not read exact AC `powermode` from `pmset -g custom`; refusing to mutate without exact rollback value.")
        }
        let cmd = "sudo pmset -c powermode 2"
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would enable High Power Mode on AC power (battery untouched).", commands: [cmd])
        }
        let res = context.runner.runSudo("/usr/bin/pmset", ["-c", "powermode", "2"])
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
        records.append(RevertRecord(
            ruleID: metadata.id,
            kind: .pmsetRestore,
            summary: "Restore AC pmset powermode",
            payload: ["scope": "-c", "powermode": prior]
        ))
        if let postAC = PMSetParser.parseCustomAC(runner: context.runner),
           let postMode = postAC["powermode"],
           postMode != "2" {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .warning,
                detail: "`pmset -c powermode 2` exited 0, but `pmset -g custom` still reports AC powermode='\(postMode)' (hardware or policy may have rejected High Power Mode).",
                commands: [cmd]
            )
        }
        return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .applied, detail: "Enabled High Power Mode on AC (powermode=2).", commands: [cmd])
    }
}

// MARK: - Layer 1: Headless / Server Node Rules (`--role headless`)

public struct HeadlessPowerResilienceRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "headless.power-resilience",
        category: .hostRole,
        title: "Enable auto-restart after power loss & Wake-on-LAN (AC power)",
        summary: "Sets `pmset -c autorestart 1` and `pmset -c womp 1` so dedicated Mac mini / Mac Studio build & agent nodes recover automatically after power interruptions.",
        module: .headless,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let ac = PMSetParser.parseCustomAC(runner: context.runner) else {
            return AuditReportItem(metadata: metadata, status: .warning, detail: "Could not read AC Power settings from `pmset -g custom`.")
        }
        let autoOK = ac["autorestart"] == nil || ac["autorestart"] == "1"
        let wompOK = ac["womp"] == nil || ac["womp"] == "1"
        if ac["autorestart"] == nil && ac["womp"] == nil {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "This Mac hardware does not expose AC `autorestart` or `womp` pmset controls.")
        }
        if autoOK && wompOK {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Headless AC power resilience active (autorestart=\(ac["autorestart"] ?? "n/a"), womp=\(ac["womp"] ?? "n/a"))."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Headless AC power resilience incomplete (autorestart=\(ac["autorestart"] ?? "n/a"), womp=\(ac["womp"] ?? "n/a")).",
            remediation: "sudo pmset -c autorestart 1 womp 1"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .notApplicable {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: auditItem.detail)
        }
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Headless power resilience already configured.")
        }
        guard let ac = PMSetParser.parseCustomAC(runner: context.runner) else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Could not read AC power values from `pmset -g custom`.")
        }

        var args = ["-c"]
        var restorePayload: [String: String] = ["scope": "-c"]
        if let priorAuto = ac["autorestart"], priorAuto != "1" {
            args.append(contentsOf: ["autorestart", "1"])
            restorePayload["autorestart"] = priorAuto
        }
        if let priorWomp = ac["womp"], priorWomp != "1" {
            args.append(contentsOf: ["womp", "1"])
            restorePayload["womp"] = priorWomp
        }
        guard args.count > 1 else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let cmd = "sudo pmset " + args.joined(separator: " ")
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would enable AC autorestart after power failure and Wake-on-LAN.", commands: [cmd])
        }
        let res = context.runner.runSudo("/usr/bin/pmset", args)
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
        records.append(RevertRecord(
            ruleID: metadata.id,
            kind: .pmsetRestore,
            summary: "Restore AC pmset headless resilience settings",
            payload: restorePayload
        ))
        return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .applied, detail: "Enabled AC auto-restart on power loss and Wake-on-LAN.", commands: [cmd])
    }
}

public struct HeadlessUpdateGuardRule: SettingRule {
    public static let domain = "/Library/Preferences/com.apple.SoftwareUpdate"
    public static let key = "AutomaticallyInstallMacOSUpdates"

    public let metadata = SettingMetadata(
        id: "headless.update-guard",
        category: .hostRole,
        title: "Prevent unattended macOS auto-reboots during overnight runs",
        summary: "Sets AutomaticallyInstallMacOSUpdates=false so macOS never force-reboots a headless node at 3 AM and strands FileVault pre-boot (tradeoff: apply OS updates manually).",
        module: .headless,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let cur = RuleHelpers.readDefault(domain: Self.domain, key: Self.key, runner: context.runner)
        if cur == "0" || cur?.lowercased() == "false" {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Unattended macOS auto-install reboots are disabled (AutomaticallyInstallMacOSUpdates=false).")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "AutomaticallyInstallMacOSUpdates is '\(cur ?? "default/true")' — overnight builds/agents may be interrupted by automatic OS reboots.",
            remediation: "sudo defaults write \(Self.domain) \(Self.key) -bool false"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Unattended OS auto-reboots already disabled.")
        }
        let cmd = "sudo defaults write \(Self.domain) \(Self.key) -bool false"
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would disable unattended macOS update reboots.", commands: [cmd])
        }
        let res = RuleHelpers.writeDefaultBool(
            ruleID: metadata.id,
            domain: Self.domain,
            key: Self.key,
            value: false,
            useSudo: true,
            context: context,
            dryRun: false,
            records: &records
        )
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
        return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .applied, detail: "Disabled unattended macOS auto-reboots (apply security updates manually on schedule).", commands: [cmd])
    }
}

public struct HeadlessFileVaultAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "headless.filevault-audit",
        category: .hostRole,
        title: "Audit FileVault headless-reboot readiness (fdesetup authrestart)",
        summary: "Checks FileVault encryption state without weakening it, surfacing `sudo fdesetup authrestart` so remote reboots do not hang at pre-boot unlock.",
        module: .headless,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let res = context.runner.run("/usr/bin/fdesetup", ["status"])
        let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.localizedCaseInsensitiveContains("FileVault is On") {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "FileVault is On — a normal reboot requires local keyboard/console unlock before SSH comes up.",
                remediation: "Keep FileVault enabled for disk security; use `sudo fdesetup authrestart` whenever rebooting this node remotely."
            )
        }
        if out.localizedCaseInsensitiveContains("FileVault is Off") {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "FileVault is Off (headless reboots reach SSH directly without pre-boot unlock)."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .configured,
            detail: "FileVault status: \(out.isEmpty ? "unavailable" : out)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let item = audit(context: context)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: item.status == .warning ? .warning : .alreadyConfigured,
            detail: item.detail
        )
    }
}

public struct HeadlessSSHHardeningRule: SettingRule {
    public static let dropInPath = "/etc/ssh/sshd_config.d/100-devmac.conf"

    public let metadata = SettingMetadata(
        id: "headless.ssh-hardening",
        category: .hostRole,
        title: "Harden Remote Login SSH via update-safe drop-in (key-only auth)",
        summary: "Installs /etc/ssh/sshd_config.d/100-devmac.conf disabling SSH password/root login ONLY when Remote Login is active and ~/.ssh/authorized_keys passes `ssh-keygen -lf` validation.",
        module: .headless,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public static func dropInContent() -> String {
        """
        # Managed by devmac — update-safe SSH hardening drop-in
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        PermitRootLogin no
        """
    }

    /// Validates a specific authorized_keys file via `/usr/bin/ssh-keygen -lf`.
    public static func isAuthorizedKeysFileValid(atPath authKeysPath: String, fs: FileSystemProviding, runner: CommandRunner) -> Bool {
        guard fs.fileExists(atPath: authKeysPath),
              let text = try? fs.readString(atPath: authKeysPath),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let check = runner.run("/usr/bin/ssh-keygen", ["-lf", authKeysPath])
        guard check.succeeded else { return false }
        let lines = check.stdout.components(separatedBy: .newlines).filter {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && (t.contains("SHA256:") || t.contains("MD5:"))
        }
        return !lines.isEmpty
    }

    /// Validates `~/.ssh/authorized_keys` via real `/usr/bin/ssh-keygen -lf` (rejects malformed or corrupted keys).
    public static func hasValidAuthorizedKeys(fs: FileSystemProviding, runner: CommandRunner) -> Bool {
        isAuthorizedKeysFileValid(atPath: fs.expandTilde("~/.ssh/authorized_keys"), fs: fs, runner: runner)
    }

    /// Resolves effective OpenSSH `AuthorizedKeysFile` paths from `sshd -T` and checks `StrictModes` permissions
    /// (`~`, `~/.ssh`, and matched authorized_keys file must not be group/world-writable when StrictModes is on).
    private static func verifyUsableAuthorizedKeys(
        sshdMap: [String: String],
        rawMap: [String: String],
        fs: FileSystemProviding,
        runner: CommandRunner
    ) -> String? {
        let rawSpec = rawMap["authorizedkeysfile"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens: [String]
        if let rawSpec, !rawSpec.isEmpty {
            if rawSpec.lowercased() == "none" {
                return "Effective `sshd -T` has AuthorizedKeysFile=none; public-key authentication cannot load any authorized_keys file."
            }
            tokens = rawSpec.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        } else {
            tokens = [".ssh/authorized_keys"]
        }

        let resolvedPaths: [String] = tokens.map { tok in
            let expanded = tok
                .replacingOccurrences(of: "%%", with: "%")
                .replacingOccurrences(of: "%h", with: fs.homeDirectory)
                .replacingOccurrences(of: "%u", with: fs.currentUser)
            if expanded.hasPrefix("/") { return expanded }
            return "\(fs.homeDirectory)/\(expanded)"
        }

        guard let validKeyFile = resolvedPaths.first(where: { isAuthorizedKeysFileValid(atPath: $0, fs: fs, runner: runner) }) else {
            return "No effective AuthorizedKeysFile (\(resolvedPaths.joined(separator: ", "))) passed `ssh-keygen -lf` validation; refusing to disable password auth."
        }

        let strictModes = sshdMap["strictmodes"] != "no"
        if strictModes {
            var pathsToCheck = [validKeyFile]
            if validKeyFile.hasPrefix(fs.homeDirectory + "/") {
                var cur = URL(fileURLWithPath: validKeyFile).deletingLastPathComponent().path
                while cur == fs.homeDirectory || cur.hasPrefix(fs.homeDirectory + "/") {
                    pathsToCheck.append(cur)
                    if cur == fs.homeDirectory { break }
                    let next = URL(fileURLWithPath: cur).deletingLastPathComponent().path
                    if next == cur { break }
                    cur = next
                }
            } else {
                let parent = URL(fileURLWithPath: validKeyFile).deletingLastPathComponent().path
                if !parent.isEmpty && parent != "/" {
                    pathsToCheck.append(parent)
                }
            }
            for p in pathsToCheck {
                if let perm = fs.posixPermissions(atPath: p), (perm & 0o022) != 0 {
                    return "OpenSSH StrictModes would reject \(validKeyFile) because '\(p)' is group/world-writable (mode \(String(format: "%04o", perm))); fix permissions (`chmod go-w \"\(p)\"`) before disabling password auth."
                }
            }
        }
        return nil
    }

    public static func isRemoteLoginActive(runner: CommandRunner) -> Bool {
        let res = runner.run("/bin/launchctl", ["print", "system/com.openssh.sshd"])
        if res.succeeded { return true }
        let list = runner.run("/usr/sbin/systemsetup", ["-getremotelogin"])
        return list.succeeded && list.stdout.localizedCaseInsensitiveContains("On")
    }

    private enum SSHVerification {
        case confirmed
        case mismatched(String)
        case unavailable(String)
    }

    private static func dropInFileMatches(fs: FileSystemProviding) -> Bool {
        guard let existing = try? fs.readString(atPath: Self.dropInPath) else { return false }
        var directives: [String: String] = [:]
        for rawLine in existing.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "=" }).map(String.init)
            if parts.count >= 2 {
                let key = parts[0].lowercased()
                if directives[key] == nil {
                    directives[key] = parts[1].lowercased()
                }
            }
        }
        return directives["passwordauthentication"] == "no"
            && directives["kbdinteractiveauthentication"] == "no"
            && directives["permitrootlogin"] == "no"
    }

    private enum SSHDQueryResult {
        case values(lower: [String: String], raw: [String: String])
        case unavailable(String)
    }

    /// Sanitizes an IP address extracted from `SSH_CONNECTION` / `SSH_CLIENT`.
    private static func activeSSHClientIP(fs: FileSystemProviding) -> String? {
        for key in ["SSH_CONNECTION", "SSH_CLIENT"] {
            if let raw = fs.environmentVariable(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let first = raw.split(whereSeparator: { $0.isWhitespace }).first {
                let ip = String(first)
                let valid = !ip.isEmpty && ip.allSatisfy { ch in
                    ch.isASCII && (ch.isHexDigit || ch == "." || ch == ":")
                }
                if valid { return ip }
            }
        }
        return nil
    }

    /// Detects active (non-comment) `Match` blocks in `/etc/ssh/sshd_config` or `/etc/ssh/sshd_config.d/*`
    /// that can make authentication policy depend on the remote client's address/host.
    private static func hasActiveSSHDMatchBlocks(fs: FileSystemProviding) -> Bool {
        var files = ["/etc/ssh/sshd_config"]
        let dropInDir = "/etc/ssh/sshd_config.d"
        for entry in fs.listDirectory(atPath: dropInDir).sorted() where entry.hasSuffix(".conf") {
            let full = "\(dropInDir)/\(entry)"
            if full != Self.dropInPath {
                files.append(full)
            }
        }
        for path in files {
            guard let text = try? fs.readString(atPath: path) else { continue }
            for raw in text.components(separatedBy: .newlines) {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                let first = trimmed.split(whereSeparator: { $0.isWhitespace }).first?.lowercased()
                if first == "match" { return true }
            }
        }
        return false
    }

    /// Evaluates remote-appropriate `sshd -T -C` contexts (never relying solely on `localhost/127.0.0.1`!).
    private static func sshdEvaluationContexts(context: SettingContext) -> [(label: String, spec: String)] {
        let user = context.fs.currentUser
        var list: [(String, String)] = []
        if let clientIP = activeSSHClientIP(fs: context.fs) {
            list.append(("active SSH client \(clientIP)", "user=\(user),host=\(clientIP),addr=\(clientIP)"))
        }
        list.append(("remote host (198.51.100.1)", "user=\(user),host=remote.invalid,addr=198.51.100.1"))
        return list
    }

    /// Parses effective `sshd -T -C ...` key/value pairs for a specific connection spec.
    private static func queryEffectiveSSHDConfig(spec: String, context: SettingContext, useSudo: Bool) -> SSHDQueryResult {
        let args = ["-T", "-C", spec]
        let res = useSudo
            ? context.runner.runSudo("/usr/sbin/sshd", args)
            : context.runner.run("/usr/sbin/sshd", args)
        guard res.succeeded, !res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let reason = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .unavailable(reason.isEmpty ? "sshd -T requires root privileges to read host keys" : reason)
        }
        var lowerMap: [String: String] = [:]
        var rawMap: [String: String] = [:]
        for raw in res.stdout.components(separatedBy: .newlines) {
            let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            if parts.count == 2 {
                let key = String(parts[0]).lowercased()
                let val = String(parts[1]).trimmingCharacters(in: .whitespaces)
                rawMap[key] = val
                lowerMap[key] = val.lowercased()
            }
        }
        return .values(lower: lowerMap, raw: rawMap)
    }

    /// Inspects effective `sshd -T -C ...` config across remote contexts to verify no earlier directive overrides our drop-in
    /// AND that public-key authentication remains positively enabled (`pubkeyauthentication yes`).
    private static func verifyEffectiveSSHDHardening(context: SettingContext, useSudo: Bool) -> SSHVerification {
        for target in sshdEvaluationContexts(context: context) {
            switch queryEffectiveSSHDConfig(spec: target.spec, context: context, useSudo: useSudo) {
            case .unavailable(let reason):
                return .unavailable(reason)
            case .values(let map, _):
                let pubkeyOn = map["pubkeyauthentication"] == "yes"
                let pwOff = map["passwordauthentication"] == "no"
                let kbdOff = map["kbdinteractiveauthentication"] == "no"
                let rootOff = map["permitrootlogin"] == "no"
                if !pubkeyOn {
                    return .mismatched("Effective `sshd -T` for \(target.label) reports pubkeyauthentication=\(map["pubkeyauthentication"] ?? "?") (must be `yes` before disabling password authentication to prevent remote lockout).")
                }
                if !(pwOff && kbdOff && rootOff) {
                    return .mismatched("Effective `sshd -T` for \(target.label) still reports passwordauthentication=\(map["passwordauthentication"] ?? "?"), kbdinteractiveauthentication=\(map["kbdinteractiveauthentication"] ?? "?"), permitrootlogin=\(map["permitrootlogin"] ?? "?") (an earlier file in /etc/ssh/sshd_config.d/ or /etc/ssh/sshd_config may take precedence).")
                }
            }
        }
        return .confirmed
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard Self.isRemoteLoginActive(runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .notApplicable,
                detail: "Remote Login (sshd) is not active; SSH hardening drop-in not needed."
            )
        }
        if Self.dropInFileMatches(fs: context.fs) {
            switch Self.verifyEffectiveSSHDHardening(context: context, useSudo: false) {
            case .confirmed:
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "Update-safe SSH key-only hardening drop-in is active at \(Self.dropInPath) and verified via `sshd -T`."
                )
            case .mismatched(let msg):
                return AuditReportItem(
                    metadata: metadata,
                    status: .warning,
                    detail: "\(Self.dropInPath) exists, but is shadowed by earlier SSH config: \(msg)",
                    remediation: "Inspect /etc/ssh/sshd_config and earlier /etc/ssh/sshd_config.d/* files (OpenSSH uses first-match-wins)."
                )
            case .unavailable(let reason):
                return AuditReportItem(
                    metadata: metadata,
                    status: .warning,
                    detail: "\(Self.dropInPath) exists, but effective SSH daemon config could not be verified without root (\(reason)).",
                    remediation: "Run `sudo /usr/sbin/sshd -T -C user=\(context.fs.currentUser),host=remote.invalid,addr=198.51.100.1 | grep -Ei '^(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|permitrootlogin) '` to confirm remote key-only policy."
                )
            }
        }
        guard Self.hasValidAuthorizedKeys(fs: context.fs, runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Remote Login is active, but ~/.ssh/authorized_keys is missing or failed `ssh-keygen -lf` validation — refusing to disable password auth to prevent remote lockout.",
                remediation: "Install a valid public key in ~/.ssh/authorized_keys (verify with `ssh-keygen -lf ~/.ssh/authorized_keys` and test key login in a separate terminal), then re-run `devmac apply --role headless`."
            )
        }
        if Self.hasActiveSSHDMatchBlocks(fs: context.fs) && Self.activeSSHClientIP(fs: context.fs) == nil {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Remote Login is active, but conditional `Match` directives exist in /etc/ssh/sshd_config* and no remote SSH session (`SSH_CONNECTION`) is active — refusing to guess remote admin policy.",
                remediation: "Run `devmac apply --role headless` from your verified key-authenticated SSH session or install \(Self.dropInPath) manually."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Remote Login is active and ~/.ssh/authorized_keys passed `ssh-keygen -lf`, but \(Self.dropInPath) is not installed (note: applies system-wide to all SSH accounts).",
            remediation: "Install \(Self.dropInPath) via `devmac apply --role headless` after verifying key login for all admin accounts."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard Self.isRemoteLoginActive(runner: context.runner) else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Remote Login (sshd) is not active; SSH hardening drop-in not needed.")
        }
        if Self.dropInFileMatches(fs: context.fs) {
            if !dryRun && context.allowSudo {
                switch Self.verifyEffectiveSSHDHardening(context: context, useSudo: true) {
                case .confirmed:
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "SSH key-only hardening drop-in at \(Self.dropInPath) verified via `sudo sshd -T`.")
                case .mismatched(let msg):
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: "\(Self.dropInPath) exists, but is shadowed by earlier SSH config: \(msg)")
                case .unavailable(let reason):
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: "\(Self.dropInPath) exists, but effective `sudo sshd -T` verification failed: \(reason)")
                }
            }
            let item = audit(context: context)
            if item.status == .configured {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: item.detail)
            }
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: item.detail)
        }
        guard Self.hasValidAuthorizedKeys(fs: context.fs, runner: context.runner) else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .warning,
                detail: "Remote Login is active, but ~/.ssh/authorized_keys is missing or failed `ssh-keygen -lf` validation — refusing to disable password auth to prevent remote lockout."
            )
        }

        let cmd = "sudo install -m 0644 \(Self.dropInPath) (PasswordAuthentication no, KbdInteractiveAuthentication no, PermitRootLogin no)"
        // R7-05: Respect `--no-sudo` before privileged SSH refusal so user-only applies skip cleanly!
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }

        // Opus P2-4: Evaluate the Match-block / no-SSH-session refusal BEFORE `if dryRun` so dry-run never promises an install that live apply will refuse!
        if Self.hasActiveSSHDMatchBlocks(fs: context.fs) && Self.activeSSHClientIP(fs: context.fs) == nil {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Detected conditional `Match` directives in /etc/ssh/sshd_config* without an active remote SSH session (`SSH_CONNECTION`); refusing to disable password authentication without verifying the remote admin connection context (run from your key-authenticated SSH session or install \(Self.dropInPath) manually)."
            )
        }

        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would install system-wide key-only SSH hardening drop-in at \(Self.dropInPath) (verified via `ssh-keygen -lf ~/.ssh/authorized_keys`; test key login in a second shell before disconnecting).",
                commands: [cmd]
            )
        }

        do {
            // Pre-flight check BEFORE writing drop-in across every remote evaluation context:
            // confirm PubkeyAuthentication=yes, effective AuthorizedKeysFile, and StrictModes perms!
            for target in Self.sshdEvaluationContexts(context: context) {
                switch Self.queryEffectiveSSHDConfig(spec: target.spec, context: context, useSudo: true) {
                case .unavailable(let reason):
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Pre-flight `sudo sshd -T` verification for \(target.label) failed (\(reason)); refusing to disable password authentication without confirming PubkeyAuthentication is enabled."
                    )
                case .values(let preMap, let preRaw):
                    guard preMap["pubkeyauthentication"] == "yes" else {
                        return ActionOutcome(
                            ruleID: metadata.id,
                            title: metadata.title,
                            status: .failed,
                            detail: "Pre-flight `sudo sshd -T` for \(target.label) reports pubkeyauthentication=\(preMap["pubkeyauthentication"] ?? "?"); refusing to install \(Self.dropInPath) because disabling passwords without PubkeyAuthentication=yes would lock out SSH logins."
                        )
                    }
                    if let keyErr = Self.verifyUsableAuthorizedKeys(sshdMap: preMap, rawMap: preRaw, fs: context.fs, runner: context.runner) {
                        return ActionOutcome(
                            ruleID: metadata.id,
                            title: metadata.title,
                            status: .failed,
                            detail: "\(target.label): \(keyErr)"
                        )
                    }
                }
            }

            let existed = context.fs.fileExists(atPath: Self.dropInPath)
            let finalDropIn = Self.dropInContent() + "\n"
            var backupPath: String? = nil
            var backupData: Data? = nil
            var revertPayload: [String: String] = [
                "path": Self.dropInPath,
                "existed": existed ? "true" : "false",
                "mode": "0644",
            ]
            if existed {
                try RuleHelpers.ensureBackupDirectory(context: context)
                let bPath = "\(context.backupDirectory)/etc__ssh__sshd_config.d__100-devmac.conf.bak"
                let data = try context.fs.readData(atPath: Self.dropInPath)
                try context.fs.writeData(data, toPath: bPath)
                backupPath = bPath
                backupData = data
                revertPayload["backupPath"] = bPath
                revertPayload["backupSHA256"] = RuleHelpers.sha256Hex(of: data)
            }
            let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "sshd-dropin", content: finalDropIn, context: context)
            defer { try? context.fs.removeItem(atPath: tempPath) }

            let res = context.runner.runSudo("/usr/bin/install", ["-m", "0644", "-o", "root", "-g", "wheel", tempPath, Self.dropInPath])
            guard res.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
            }
            revertPayload["postApplySHA256"] = RuleHelpers.sha256Hex(of: Data(finalDropIn.utf8))

            func rollbackInstalledDropIn() -> String? {
                if existed, let data = backupData {
                    do {
                        let staged = try RuleHelpers.writePrivateTempData(prefix: "sshd-rollback", data: data, fs: context.fs)
                        defer { try? context.fs.removeRegularFile(atPath: staged) }
                        let restore = context.runner.runSudo("/usr/bin/install", ["-m", "0644", "-o", "root", "-g", "wheel", staged, Self.dropInPath])
                        return restore.succeeded ? nil : (restore.stderr.isEmpty ? restore.stdout : restore.stderr)
                    } catch {
                        return error.localizedDescription
                    }
                } else {
                    let rm = context.runner.runSudo("/bin/rm", ["-f", Self.dropInPath])
                    return rm.succeeded ? nil : (rm.stderr.isEmpty ? rm.stdout : rm.stderr)
                }
            }

            switch Self.verifyEffectiveSSHDHardening(context: context, useSudo: true) {
            case .confirmed:
                records.append(RevertRecord(
                    ruleID: metadata.id,
                    kind: .sudoFileRestore,
                    summary: "Restore or remove \(Self.dropInPath)",
                    payload: revertPayload
                ))
                try context.persistRecords(records)
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .applied,
                    detail: "Installed update-safe SSH key-only hardening drop-in at \(Self.dropInPath) and verified via `sudo sshd -T` (test key login in a second shell before disconnecting).",
                    commands: [cmd]
                )
            case .mismatched(let msg):
                if let rbErr = rollbackInstalledDropIn() {
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .sudoFileRestore,
                        summary: "Restore or remove \(Self.dropInPath)",
                        payload: revertPayload
                    ))
                    try? context.persistRecords(records)
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Post-install `sudo sshd -T` verification failed (\(msg)), and automatic rollback also failed (\(rbErr)). Backup at \(backupPath ?? "none").",
                        commands: [cmd]
                    )
                }
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Post-install `sudo sshd -T` verification failed (\(msg)); automatically rolled back \(Self.dropInPath) to preserve existing SSH configuration.",
                    commands: [cmd]
                )
            case .unavailable(let reason):
                if let rbErr = rollbackInstalledDropIn() {
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .sudoFileRestore,
                        summary: "Restore or remove \(Self.dropInPath)",
                        payload: revertPayload
                    ))
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Post-install `sudo sshd -T` verification was unavailable (\(reason)), and automatic rollback also failed (\(rbErr)).",
                        commands: [cmd]
                    )
                }
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Post-install `sudo sshd -T` verification was unavailable (\(reason)); automatically rolled back \(Self.dropInPath) to avoid leaving an unverified SSH configuration.",
                    commands: [cmd]
                )
            }
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}
