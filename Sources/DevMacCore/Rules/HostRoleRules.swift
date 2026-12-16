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
        var args = ["-c"]
        var restorePayload: [String: String] = ["scope": "-c"]
        if priorSleep != "0" {
            args.append(contentsOf: ["sleep", "0"])
            restorePayload["sleep"] = priorSleep
            restorePayload["applied_sleep"] = "0"
        }
        if priorDisplay != "30" {
            args.append(contentsOf: ["displaysleep", "30"])
            restorePayload["displaysleep"] = priorDisplay
            restorePayload["applied_displaysleep"] = "30"
        }
        if let priorTTY = ac["ttyskeepawake"], priorTTY != "1" {
            args.append(contentsOf: ["ttyskeepawake", "1"])
            restorePayload["ttyskeepawake"] = priorTTY
            restorePayload["applied_ttyskeepawake"] = "1"
        }
        if let priorNap = ac["powernap"], priorNap != "0" {
            args.append(contentsOf: ["powernap", "0"])
            restorePayload["powernap"] = priorNap
            restorePayload["applied_powernap"] = "0"
        }
        guard args.count > 1 else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "AC Power workstation policy already configured.")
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
        let recIdx = records.count
        records.append(RevertRecord(
            ruleID: metadata.id,
            kind: .pmsetRestore,
            summary: "Restore AC Power pmset workstation settings",
            payload: restorePayload
        ))
        do {
            try context.persistRecords(records)
        } catch {
            records.remove(at: recIdx)
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Failed persisting receipt checkpoint before pmset: \(error.localizedDescription)")
        }
        let res = context.runner.runSudo("/usr/bin/pmset", args)
        guard res.succeeded else {
            records.remove(at: recIdx)
            try? context.persistRecords(records)
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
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
        let recIdx = records.count
        records.append(RevertRecord(
            ruleID: metadata.id,
            kind: .pmsetRestore,
            summary: "Restore AC pmset powermode",
            payload: ["scope": "-c", "powermode": prior, "applied_powermode": "2"]
        ))
        do {
            try context.persistRecords(records)
        } catch {
            records.remove(at: recIdx)
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Failed persisting receipt checkpoint before pmset: \(error.localizedDescription)")
        }
        let res = context.runner.runSudo("/usr/bin/pmset", ["-c", "powermode", "2"])
        guard res.succeeded else {
            records.remove(at: recIdx)
            try? context.persistRecords(records)
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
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
            restorePayload["applied_autorestart"] = "1"
        }
        if let priorWomp = ac["womp"], priorWomp != "1" {
            args.append(contentsOf: ["womp", "1"])
            restorePayload["womp"] = priorWomp
            restorePayload["applied_womp"] = "1"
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
        let recIdx = records.count
        records.append(RevertRecord(
            ruleID: metadata.id,
            kind: .pmsetRestore,
            summary: "Restore AC pmset headless resilience settings",
            payload: restorePayload
        ))
        do {
            try context.persistRecords(records)
        } catch {
            records.remove(at: recIdx)
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Failed persisting receipt checkpoint before pmset: \(error.localizedDescription)")
        }
        let res = context.runner.runSudo("/usr/bin/pmset", args)
        guard res.succeeded else {
            records.remove(at: recIdx)
            try? context.persistRecords(records)
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
        }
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
        if RuleHelpers.isPreferenceManagedByMDM(domain: Self.domain, key: Self.key, runner: context.runner) {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "\(Self.domain).\(Self.key) is enforced by a macOS MDM / Managed Preferences profile (current: '\(cur ?? "managed")') and cannot be overridden locally.",
                remediation: "Contact your MDM administrator or skip this rule with `--skip \(metadata.id)`."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "AutomaticallyInstallMacOSUpdates is '\(cur ?? "default/true")' — overnight builds/agents may be interrupted by automatic OS reboots.",
            remediation: "sudo defaults write \(Self.domain) \(Self.key) -bool false"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Unattended OS auto-reboots already disabled.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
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
        title: "Audit Remote Login SSH key-only hardening posture",
        summary: "Read-only SSH audit: checks Remote Login, validates ~/.ssh/authorized_keys with `ssh-keygen -lf`, inspects effective sshd settings, and prints manual hardening commands without mutating /etc/ssh (eliminates remote lockout risk).",
        module: .headless,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public static func dropInContent() -> String {
        """
        # Update-safe SSH key-only hardening drop-in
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

    private static func verifyEffectiveSSHDHardening(context: SettingContext) -> SSHVerification {
        let user = context.fs.currentUser
        var specs: [(label: String, spec: String)] = []
        if let ip = activeSSHClientIP(fs: context.fs) {
            specs.append(("active SSH client \(ip)", "user=\(user),host=\(ip),addr=\(ip)"))
        }
        specs.append(("remote host (198.51.100.1)", "user=\(user),host=remote.invalid,addr=198.51.100.1"))

        for target in specs {
            let res = context.runner.run("/usr/sbin/sshd", ["-T", "-C", target.spec])
            guard res.succeeded, !res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let reason = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .unavailable(reason.isEmpty ? "sshd -T requires root privileges to read host keys" : reason)
            }
            var map: [String: String] = [:]
            for raw in res.stdout.components(separatedBy: .newlines) {
                let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
                if parts.count == 2 {
                    map[String(parts[0]).lowercased()] = String(parts[1]).trimmingCharacters(in: .whitespaces).lowercased()
                }
            }
            if map["pubkeyauthentication"] != "yes" {
                return .mismatched("Effective `sshd -T` for \(target.label) reports pubkeyauthentication=\(map["pubkeyauthentication"] ?? "?") (must be `yes` before disabling password authentication).")
            }
            if map["passwordauthentication"] != "no" || map["kbdinteractiveauthentication"] != "no" || map["permitrootlogin"] != "no" {
                return .mismatched("Effective `sshd -T` for \(target.label) reports passwordauthentication=\(map["passwordauthentication"] ?? "?"), kbdinteractiveauthentication=\(map["kbdinteractiveauthentication"] ?? "?"), permitrootlogin=\(map["permitrootlogin"] ?? "?").")
            }
        }
        return .confirmed
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard Self.isRemoteLoginActive(runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .notApplicable,
                detail: "Remote Login (sshd) is not active; SSH hardening not needed."
            )
        }
        if Self.dropInFileMatches(fs: context.fs) {
            switch Self.verifyEffectiveSSHDHardening(context: context) {
            case .confirmed:
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "SSH key-only hardening drop-in is active at \(Self.dropInPath) and verified via `sshd -T`."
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
                detail: "Remote Login is active, and ~/.ssh/authorized_keys is missing or failed `ssh-keygen -lf` validation.",
                remediation: "Install your public key in ~/.ssh/authorized_keys, confirm you hold the matching private key on your client, and verify key-based login in a second terminal before manually disabling SSH password authentication."
            )
        }
        let matchNote = Self.hasActiveSSHDMatchBlocks(fs: context.fs)
            ? " Active `Match` directives were detected in /etc/ssh/sshd_config*; check effective policy with `sudo sshd -T -C user=\(context.fs.currentUser),host=<client-ip>,addr=<client-ip>`."
            : ""
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Remote Login is active and ~/.ssh/authorized_keys passed `ssh-keygen -lf`, but \(Self.dropInPath) is not installed (audit-only — devmac never modifies /etc/ssh automatically to avoid remote lockout).\(matchNote)",
            remediation: "First verify you possess the matching private key on your client and test key-only SSH login in a second shell before disconnecting. Then install \(Self.dropInPath) manually with `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, and `PermitRootLogin no`, and confirm with `sudo sshd -T`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let item = audit(context: context)
        let status: ActionStatus
        switch item.status {
        case .notApplicable: status = .skipped
        case .configured: status = .alreadyConfigured
        default: status = .warning
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: status,
            detail: item.detail
        )
    }
}
