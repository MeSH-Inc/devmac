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
        reversible: false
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
        var commands = context.allowSudo
            ? ["sudo spctl developer-mode enable-terminal", "open \"\(Self.settingsURL)\""]
            : ["open \"\(Self.settingsURL)\""]
        var detail = dryRun && context.allowSudo
            ? "Would register Terminal via `sudo spctl developer-mode enable-terminal` (one-way TCC registration not undone by `devmac revert` — toggle off in System Settings > Privacy & Security > Developer Tools if undesired) and open Developer Tools for your detected terminals/IDEs/multiplexers."
            : "Toggle all detected terminals, IDEs, and multiplexers ON in System Settings > Privacy & Security > Developer Tools."

        if !dryRun && context.allowSudo {
            let res = context.runner.runSudo("/usr/sbin/spctl", ["developer-mode", "enable-terminal"])
            if res.succeeded {
                detail = "Registered Terminal via `spctl developer-mode enable-terminal` (one-way TCC registration; remove in System Settings > Privacy & Security > Developer Tools if undesired). Also enable your other detected terminals/IDEs/multiplexers."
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

    private enum TriState: Equatable {
        case enabled
        case disabled
        case unknown(String)
    }

    private func probeDevToolsSecurity(runner: CommandRunner) -> TriState {
        let dts = runner.run("/usr/sbin/DevToolsSecurity", ["-status"])
        guard dts.succeeded else {
            let err = dts.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .unknown(err.isEmpty ? "DevToolsSecurity -status exited \(dts.exitCode)" : err)
        }
        let lower = dts.stdout.lowercased()
        if lower.contains("enabled") { return .enabled }
        if lower.contains("disabled") { return .disabled }
        return .unknown("unrecognized DevToolsSecurity output: '\(dts.stdout.trimmingCharacters(in: .whitespacesAndNewlines))'")
    }

    private func probeDeveloperGroup(context: SettingContext) -> TriState {
        let grp = context.runner.run("/usr/sbin/dseditgroup", ["-o", "checkmember", "-m", context.fs.currentUser, "_developer"])
        let lower = grp.stdout.lowercased()
        // On macOS, `dseditgroup -o checkmember` exits 0 for "yes ..." and exits 67 (EX_NOUSER / non-member) for "no ..."!
        if grp.succeeded && lower.contains("yes ") { return .enabled }
        if (grp.exitCode == 0 || grp.exitCode == 67) && lower.contains("no ") { return .disabled }
        let err = grp.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let out = grp.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !grp.succeeded {
            return .unknown(err.isEmpty ? "dseditgroup checkmember exited \(grp.exitCode)\(out.isEmpty ? "" : ": \(out)")" : err)
        }
        return .unknown("unrecognized dseditgroup output: '\(out)'")
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let dtsState = probeDevToolsSecurity(runner: context.runner)
        let grpState = probeDeveloperGroup(context: context)

        if dtsState == .enabled && grpState == .enabled {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "DevToolsSecurity is enabled and \(context.fs.currentUser) is in _developer.")
        }
        var missing: [String] = []
        var unknowns: [String] = []
        switch dtsState {
        case .enabled: break
        case .disabled: missing.append("DevToolsSecurity is disabled")
        case .unknown(let msg): unknowns.append("DevToolsSecurity status unknown (\(msg))")
        }
        switch grpState {
        case .enabled: break
        case .disabled: missing.append("\(context.fs.currentUser) is not in _developer group")
        case .unknown(let msg): unknowns.append("_developer group membership unknown (\(msg))")
        }
        if !unknowns.isEmpty && missing.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: unknowns.joined(separator: "; "),
                remediation: "Inspect `DevToolsSecurity -status` and `dseditgroup -o checkmember -m \(context.fs.currentUser) _developer`."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: (missing + unknowns).joined(separator: "; "),
            remediation: "sudo DevToolsSecurity -enable && sudo dseditgroup -o edit -a \(context.fs.currentUser) -t user _developer"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let dtsState = probeDevToolsSecurity(runner: context.runner)
        let grpState = probeDeveloperGroup(context: context)

        if dtsState == .enabled && grpState == .enabled {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "DevToolsSecurity and _developer membership already configured.")
        }
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        var unknownErrors: [String] = []
        if case .unknown(let msg) = dtsState {
            unknownErrors.append("Cannot verify prior DevToolsSecurity state (\(msg)); refusing to mutate without exact rollback state.")
        }
        if case .unknown(let msg) = grpState {
            unknownErrors.append("Cannot verify prior _developer group membership (\(msg)); refusing to mutate without exact rollback state.")
        }
        if !unknownErrors.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: unknownErrors.joined(separator: " "))
        }

        let needsEnable = (dtsState == .disabled)
        let needsGroupAdd = (grpState == .disabled)
        var cmds: [String] = []
        if needsEnable { cmds.append("sudo DevToolsSecurity -enable") }
        if needsGroupAdd { cmds.append("sudo dseditgroup -o edit -a \(context.fs.currentUser) -t user _developer") }

        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would enable DevToolsSecurity / _developer group.", commands: cmds)
        }
        if needsEnable {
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
            do {
                try context.persistRecords(records)
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Enabled DevToolsSecurity but failed persisting receipt checkpoint: \(error.localizedDescription)")
            }
        }
        if needsGroupAdd {
            let r2 = context.runner.runSudo("/usr/sbin/dseditgroup", ["-o", "edit", "-a", context.fs.currentUser, "-t", "user", "_developer"])
            guard r2.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: r2.stderr.isEmpty ? r2.stdout : r2.stderr)
            }
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .groupMembershipRestore,
                summary: "Remove \(context.fs.currentUser) from _developer group",
                payload: ["user": context.fs.currentUser, "group": "_developer"]
            ))
            do {
                try context.persistRecords(records)
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Added \(context.fs.currentUser) to _developer but failed persisting receipt checkpoint: \(error.localizedDescription)")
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
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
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
        let existed = context.fs.fileExists(atPath: Self.sudoLocalPath)
        var priorContent = ""
        var payload: [String: String] = ["existed": existed ? "true" : "false"]
        do {
            if existed {
                let rawData = try context.fs.readData(atPath: Self.sudoLocalPath)
                guard let decoded = String(data: rawData, encoding: .utf8) else {
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Existing \(Self.sudoLocalPath) is not valid UTF-8; refusing to overwrite."
                    )
                }
                priorContent = decoded
                try RuleHelpers.ensureBackupDirectory(context: context)
                let backupPath = "\(context.backupDirectory)/sudo_local.bak"
                try context.fs.writeData(rawData, toPath: backupPath)
                payload["backupPath"] = backupPath
                payload["backupSHA256"] = RuleHelpers.sha256Hex(of: rawData)
            }
            var pamLines = ["# sudo_local: managed by devmac (survives macOS updates)"]
            if let reattachPath = pamReattach {
                pamLines.append("auth       optional       \(reattachPath)")
            }
            pamLines.append("auth       sufficient     pam_tid.so")
            let pamContent = pamLines.joined(separator: "\n")
            let finalContent = existed ? (priorContent + "\n" + pamContent + "\n") : (pamContent + "\n")
            let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "sudo_local", content: finalContent, context: context)
            defer { try? context.fs.removeItem(atPath: tempPath) }
            let res = context.runner.runSudo("/usr/bin/install", ["-m", "0444", "-o", "root", "-g", "wheel", tempPath, Self.sudoLocalPath])
            guard res.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: res.stderr.isEmpty ? res.stdout : res.stderr)
            }
            payload["postApplySHA256"] = RuleHelpers.sha256Hex(of: Data(finalContent.utf8))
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
        title: "Review optional TCC permissions for agent hosts (FDA, Accessibility, Automation)",
        summary: "Guided review only (never mutates TCC.db): grant only what your workflow needs — Full Disk Access for protected dirs, Accessibility/Automation only if agents drive GUI apps.",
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
            detail: "Optional per-workflow review: grant Full Disk Access only if tools read protected dirs, and Accessibility/Automation only if agents drive GUI apps.",
            remediation: "Review only needed panes via `devmac open-panes fda|accessibility|automation`, then `devmac ack security.tcc-preflight`.",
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
            status: dryRun ? .wouldApply : .guided,
            detail: "Optional review: grant Full Disk Access only for protected folders, and Accessibility/Automation only if agents drive UI.",
            commands: ["open \"\(Self.fullDiskURL)\""],
            guidedURLs: [Self.fullDiskURL, Self.accessibilityURL, Self.automationURL],
            suggestedItems: apps
        )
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
