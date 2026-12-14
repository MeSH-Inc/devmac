import Foundation

public struct DeveloperToolsTCCRule: SettingRule {
    public static let settingsURL = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_DevTools"

    public let metadata = SettingMetadata(
        id: "security.dev-tools",
        category: .security,
        title: "Enable Developer Tools exemption (bypass per-binary XProtect/syspolicyd lag)",
        summary: "Single biggest speedup for cargo test / nextest / go test on macOS: registers Terminal and guides adding your terminals, IDEs, and tmux/zellij to Privacy & Security > Developer Tools.",
        profile: .standard,
        automation: .guidedGUI,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let apps = AppDetector.detectInstalledApps(fs: context.fs, runner: context.runner)
        let suggestions = apps.map { "\($0.name) (\($0.kind.rawValue)): \($0.appPath)" }
        let muxNote = apps.contains(where: { $0.kind == .multiplexer })
            ? " Note: tmux/zellij detected — add multiplexer binaries too so child processes inherit exemption."
            : ""
        return AuditReportItem(
            metadata: metadata,
            status: .guidedRequired,
            detail: "Detected \(apps.count) terminal/IDE/multiplexer hosts to enable under Developer Tools.\(muxNote)",
            remediation: "Run `sudo spctl developer-mode enable-terminal` and toggle each listed app ON in System Settings > Privacy & Security > Developer Tools.",
            guidedURLs: [Self.settingsURL],
            suggestedItems: suggestions
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let apps = AppDetector.detectInstalledApps(fs: context.fs, runner: context.runner)
        let suggestions = apps.map { "\($0.name) (\($0.kind.rawValue)): \($0.appPath)" }
        var commands = ["sudo spctl developer-mode enable-terminal", "open \"\(Self.settingsURL)\""]
        var detail = "Toggle all detected terminals, IDEs, and multiplexers ON in System Settings > Privacy & Security > Developer Tools."

        if !dryRun && context.allowSudo {
            let res = context.runner.runSudo("/usr/sbin/spctl", ["developer-mode", "enable-terminal"])
            if res.succeeded {
                detail = "Registered Terminal via `spctl developer-mode enable-terminal`. Also enable your other detected terminals/IDEs/multiplexers in Developer Tools."
            } else {
                detail = "Could not run `spctl developer-mode enable-terminal` (\(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))); toggle apps manually in Developer Tools."
                commands = ["open \"\(Self.settingsURL)\""]
            }
        }
        RuleHelpers.openSystemSettingsURL(Self.settingsURL, context: context, dryRun: dryRun)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .guided,
            detail: detail,
            commands: commands,
            guidedURLs: [Self.settingsURL],
            suggestedItems: suggestions
        )
    }
}

public struct DevToolsSecurityRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "security.devtools-security",
        category: .security,
        title: "Enable DevToolsSecurity & _developer group membership",
        summary: "Eliminates interactive authorization prompts for lldb, Instruments, dtrace, samply, and cargo-flamegraph.",
        profile: .standard,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let dts = context.runner.run("/usr/sbin/DevToolsSecurity", ["-status"])
        let enabled = dts.stdout.lowercased().contains("enabled")
        let grp = context.runner.run("/usr/sbin/dseditgroup", ["-o", "checkmember", "-m", context.fs.currentUser, "_developer"])
        let inGroup = grp.stdout.lowercased().contains("yes ")

        if enabled && inGroup {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "DevToolsSecurity is enabled and \(context.fs.currentUser) is in _developer.")
        }
        var missing: [String] = []
        if !enabled { missing.append("DevToolsSecurity is disabled") }
        if !inGroup { missing.append("\(context.fs.currentUser) is not in _developer group") }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: missing.joined(separator: "; "),
            remediation: "sudo DevToolsSecurity -enable && sudo dseditgroup -o edit -a \(context.fs.currentUser) -t user _developer"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let dts = context.runner.run("/usr/sbin/DevToolsSecurity", ["-status"])
        let alreadyEnabled = dts.stdout.lowercased().contains("enabled")
        let grp = context.runner.run("/usr/sbin/dseditgroup", ["-o", "checkmember", "-m", context.fs.currentUser, "_developer"])
        let alreadyInGroup = grp.stdout.lowercased().contains("yes ")

        if alreadyEnabled && alreadyInGroup {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "DevToolsSecurity and _developer membership already configured.")
        }
        var cmds: [String] = []
        if !alreadyEnabled { cmds.append("sudo DevToolsSecurity -enable") }
        if !alreadyInGroup { cmds.append("sudo dseditgroup -o edit -a \(context.fs.currentUser) -t user _developer") }

        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would enable DevToolsSecurity / _developer group.", commands: cmds)
        }
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        if !alreadyEnabled {
            let r1 = context.runner.runSudo("/usr/sbin/DevToolsSecurity", ["-enable"])
            guard r1.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: r1.stderr.isEmpty ? r1.stdout : r1.stderr)
            }
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .devToolsSecurityRestore,
                summary: "Restore DevToolsSecurity to disabled",
                payload: ["priorEnabled": "false"]
            ))
        }
        if !alreadyInGroup {
            let r2 = context.runner.runSudo("/usr/sbin/dseditgroup", ["-o", "edit", "-a", context.fs.currentUser, "-t", "user", "_developer"])
            guard r2.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: r2.stderr.isEmpty ? r2.stdout : r2.stderr)
            }
        }
        return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .applied, detail: "Enabled DevToolsSecurity and verified _developer group membership.", commands: cmds)
    }
}

public struct TouchIDSudoRule: SettingRule {
    public static let sudoLocalPath = "/etc/pam.d/sudo_local"
    public static let sudoTemplatePath = "/etc/pam.d/sudo_local.template"

    public let metadata = SettingMetadata(
        id: "security.touchid-sudo",
        category: .security,
        title: "Enable update-safe Touch ID for sudo (/etc/pam.d/sudo_local)",
        summary: "Configures macOS's native /etc/pam.d/sudo_local with pam_tid.so (survives OS upgrades).",
        profile: .standard,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    private func findPamReattach(fs: FileSystemProviding) -> String? {
        for candidate in ["/opt/homebrew/lib/pam/pam_reattach.so", "/usr/local/lib/pam/pam_reattach.so"] {
            if fs.fileExists(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let hasTmux = context.runner.which("tmux") != nil
        if let content = try? context.fs.readString(atPath: Self.sudoLocalPath),
           content.components(separatedBy: .newlines).contains(where: {
               let t = $0.trimmingCharacters(in: .whitespaces)
               return !t.hasPrefix("#") && t.contains("pam_tid.so")
           }) {
            let hasReattachLine = content.components(separatedBy: .newlines).contains(where: {
                let t = $0.trimmingCharacters(in: .whitespaces)
                return !t.hasPrefix("#") && t.contains("pam_reattach.so")
            })
            if hasTmux && !hasReattachLine {
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "Touch ID for sudo is active in /etc/pam.d/sudo_local. Tip: tmux detected — install `brew install pam-reattach` if you also want Touch ID inside tmux."
                )
            }
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Touch ID for sudo is active in /etc/pam.d/sudo_local.")
        }
        guard context.fs.fileExists(atPath: Self.sudoTemplatePath) else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "/etc/pam.d/sudo_local.template not found (requires macOS Sonoma 14+).")
        }
        let tmuxTip = hasTmux && findPamReattach(fs: context.fs) == nil
            ? " (tmux detected: install `brew install pam-reattach` for Touch ID inside tmux)"
            : ""
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Touch ID is not yet enabled in /etc/pam.d/sudo_local.\(tmuxTip)",
            remediation: "Create /etc/pam.d/sudo_local with `auth sufficient pam_tid.so`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: auditItem.detail)
        }
        if auditItem.status == .notApplicable {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: auditItem.detail)
        }
        let pamReattach = findPamReattach(fs: context.fs)
        let cmd = "sudo install -m 0444 -o root -g wheel <private-tmp> /etc/pam.d/sudo_local"
        if dryRun {
            let reattachNote = pamReattach != nil ? " (including detected pam_reattach.so for tmux)" : ""
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would write update-safe /etc/pam.d/sudo_local enabling pam_tid.so\(reattachNote).",
                commands: [cmd]
            )
        }
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        let existed = context.fs.fileExists(atPath: Self.sudoLocalPath)
        var priorContent = ""
        if existed {
            priorContent = (try? context.fs.readString(atPath: Self.sudoLocalPath)) ?? ""
        }
        var pamLines = ["# sudo_local: managed by yolomac (survives macOS updates)"]
        if let reattachPath = pamReattach {
            pamLines.append("auth       optional       \(reattachPath)")
        }
        pamLines.append("auth       sufficient     pam_tid.so")
        let pamContent = pamLines.joined(separator: "\n")
        do {
            let finalContent = existed ? (priorContent + "\n" + pamContent + "\n") : (pamContent + "\n")
            let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "sudo_local", content: finalContent, context: context)
            defer { try? context.fs.removeItem(atPath: tempPath) }
            let res = context.runner.runSudo("/usr/bin/install", ["-m", "0444", "-o", "root", "-g", "wheel", tempPath, Self.sudoLocalPath])
            guard res.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
            }
            var payload: [String: String] = ["existed": existed ? "true" : "false"]
            if existed {
                let backupPath = "\(context.backupDirectory)/sudo_local.bak"
                try context.fs.writeString(priorContent, toPath: backupPath)
                payload["backupPath"] = backupPath
            }
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .sudoLocalRestore,
                summary: "Restore /etc/pam.d/sudo_local",
                payload: payload
            ))
            let tmuxNote = (context.runner.which("tmux") != nil && pamReattach == nil)
                ? " Tip: install `brew install pam-reattach` if you also want Touch ID inside tmux."
                : (pamReattach != nil ? " (with pam_reattach.so for tmux)" : "")
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .applied, detail: "Enabled Touch ID for sudo in /etc/pam.d/sudo_local.\(tmuxNote)", commands: [cmd])
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct LocalNetworkPreflightRule: SettingRule {
    public static let settingsURL = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocalNetwork"

    public let metadata = SettingMetadata(
        id: "security.local-network",
        category: .security,
        title: "Pre-flight Local Network privacy (macOS 15/26)",
        summary: "Triggers the Local Network consent prompt once so unattended dev servers and CLI agents do not silently hit EHOSTUNREACH.",
        profile: .agentic,
        automation: .guidedGUI,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        AuditReportItem(
            metadata: metadata,
            status: .guidedRequired,
            detail: "macOS 15+ enforces Local Network privacy per host app; cannot be queried from CLI.",
            remediation: "Trigger once via `dns-sd -B _ssh._tcp local` (2s) and approve your terminal/IDE under Privacy & Security > Local Network.",
            guidedURLs: [Self.settingsURL]
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if !dryRun {
            // Short 1.5s Bonjour probe forces macOS to surface the Local Network prompt for the active terminal/IDE.
            _ = context.runner.run("/usr/bin/dns-sd", arguments: ["-B", "_ssh._tcp", "local"], environment: nil, timeoutSeconds: 1.5)
        }
        RuleHelpers.openSystemSettingsURL(Self.settingsURL, context: context, dryRun: dryRun)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .guided,
            detail: "Triggered Bonjour probe (`dns-sd -B _ssh._tcp local`) to register Local Network consent. Verify your terminal/IDE is ON under Privacy & Security > Local Network (and bind local dev servers to 127.0.0.1 when LAN access isn't needed).",
            commands: ["dns-sd -B _ssh._tcp local (1.5s timeout)", "open \"\(Self.settingsURL)\""],
            guidedURLs: [Self.settingsURL]
        )
    }
}

public struct TCCPreflightRule: SettingRule {
    public static let fullDiskURL = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
    public static let accessibilityURL = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
    public static let automationURL = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation"

    public let metadata = SettingMetadata(
        id: "security.tcc-preflight",
        category: .security,
        title: "Pre-flight TCC permissions for agent hosts (FDA, Accessibility, Automation)",
        summary: "Prevents unattended agent loops from hanging on modal macOS permission popups without disabling SIP or tampering with TCC.db.",
        profile: .agentic,
        automation: .guidedGUI,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let apps = AppDetector.detectInstalledApps(fs: context.fs, runner: context.runner)
            .filter { $0.kind != .multiplexer }
            .map { "\($0.name): \($0.appPath)" }
        return AuditReportItem(
            metadata: metadata,
            status: .guidedRequired,
            detail: "Verify Full Disk Access (and Accessibility/Automation if driving UI) for your terminal/IDE host apps.",
            remediation: "Review Privacy & Security panes for your agent host apps.",
            guidedURLs: [Self.fullDiskURL, Self.accessibilityURL, Self.automationURL],
            suggestedItems: apps
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let apps = AppDetector.detectInstalledApps(fs: context.fs, runner: context.runner)
            .filter { $0.kind != .multiplexer }
            .map { "\($0.name): \($0.appPath)" }
        RuleHelpers.openSystemSettingsURL(Self.fullDiskURL, context: context, dryRun: dryRun)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: .guided,
            detail: "Review Full Disk Access, Accessibility, and Automation for the listed host apps to eliminate mid-run modal popups.",
            commands: ["open \"\(Self.fullDiskURL)\""],
            guidedURLs: [Self.fullDiskURL, Self.accessibilityURL, Self.automationURL],
            suggestedItems: apps
        )
    }
}

public struct BrewNoQuarantineRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "security.brew-no-quarantine",
        category: .security,
        title: "Export HOMEBREW_CASK_OPTS=\"--no-quarantine\"",
        summary: "Prevents Homebrew-installed CLI tools and GUI dev apps from being stalled by com.apple.quarantine prompts.",
        profile: .agentic,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        if RuleHelpers.isEnvConfigured(varName: "HOMEBREW_CASK_OPTS", expectedSubstring: "--no-quarantine", section: "quarantine", context: context) {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "HOMEBREW_CASK_OPTS=\"--no-quarantine\" is active.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "HOMEBREW_CASK_OPTS=\"--no-quarantine\" is not configured.",
            remediation: "Run `yolomac apply --profile agentic`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "HOMEBREW_CASK_OPTS=\"--no-quarantine\" is already configured.")
        }
        let body = """
        export HOMEBREW_CASK_OPTS="--no-quarantine"
        """
        do {
            let changed = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "quarantine",
                body: body,
                context: context,
                dryRun: dryRun,
                records: &records
            )
            if !changed {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured in \(context.shellEnvFile).")
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: dryRun ? .wouldApply : .applied,
                detail: dryRun ? "Would export HOMEBREW_CASK_OPTS=\"--no-quarantine\" in \(context.shellEnvFile)" : "Exported HOMEBREW_CASK_OPTS=\"--no-quarantine\" in \(context.shellEnvFile).",
                commands: ["export HOMEBREW_CASK_OPTS=\"--no-quarantine\""]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct FirewallAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "security.firewall-audit",
        category: .security,
        title: "Audit macOS Application Firewall state",
        summary: "Read-only check so local dev server blocks are surfaced explicitly without silently disabling firewall protection.",
        profile: .standard,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let res = context.runner.run("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"])
        let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.lowercased().contains("disabled") || out.contains("State = 0") {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Application Firewall is disabled (no incoming local-dev port popups).")
        }
        if out.lowercased().contains("enabled") || out.contains("State = 1") || out.contains("State = 2") {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Application Firewall is enabled (\(out)). Unsigned local dev servers may trigger incoming-connection prompts.",
                remediation: "Bind local dev servers to 127.0.0.1 or allowlist your runtime in System Settings > Network > Firewall."
            )
        }
        return AuditReportItem(metadata: metadata, status: .configured, detail: out.isEmpty ? "Firewall state unreadable without sudo." : out)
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

public struct LSQuarantineOffRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "security.ls-quarantine-off",
        category: .security,
        title: "Suppress LaunchServices \"downloaded from Internet\" dialog",
        summary: "YOLO opt-in: removes the first-open quarantine dialog (note: macOS 15+ Gatekeeper notarization still applies).",
        profile: .yolo,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let val = RuleHelpers.readDefault(domain: "com.apple.LaunchServices", key: "LSQuarantine", runner: context.runner)
        if val == "0" || val?.lowercased() == "false" {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "LSQuarantine dialog is suppressed.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "LSQuarantine dialog is enabled (macOS default).",
            remediation: "defaults write com.apple.LaunchServices LSQuarantine -bool false"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "LSQuarantine already disabled.")
        }
        let res = RuleHelpers.writeDefaultBool(
            ruleID: metadata.id,
            domain: "com.apple.LaunchServices",
            key: "LSQuarantine",
            value: false,
            context: context,
            dryRun: dryRun,
            records: &records
        )
        guard res.succeeded else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr)
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would set com.apple.LaunchServices LSQuarantine=false." : "Disabled LaunchServices quarantine dialog.",
            commands: ["defaults write com.apple.LaunchServices LSQuarantine -bool false"]
        )
    }
}
