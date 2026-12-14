import Foundation

public struct MaxFilesLimitRule: SettingRule {
    public static let launchDaemonLabel = "dev.devmac.limit.maxfiles"
    public static let launchDaemonPath = "/Library/LaunchDaemons/dev.devmac.limit.maxfiles.plist"
    public static let softLimit = 65536
    public static let hardLimit = 524288

    public let metadata = SettingMetadata(
        id: "limits.maxfiles",
        category: .limits,
        title: "Raise maxfiles file-descriptor limit (65536 / 524288)",
        summary: "Fixes macOS launchd's default 256 soft maxfiles limit that triggers EMFILE under Vite, Cargo, chokidar, Playwright, and parallel agents.",
        profile: .standard,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public static func plistContent() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(launchDaemonLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>/bin/launchctl</string>
                <string>limit</string>
                <string>maxfiles</string>
                <string>\(softLimit)</string>
                <string>\(hardLimit)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>ServiceIPC</key>
            <false/>
        </dict>
        </plist>
        """
    }

    private func currentLaunchdLimits(runner: CommandRunner) -> (soft: String, hard: String, softInt: Int?)? {
        let res = runner.run("/bin/launchctl", ["limit", "maxfiles"])
        guard res.succeeded else { return nil }
        let tokens = res.stdout.split(whereSeparator: { $0.isWhitespace })
        // Format: "maxfiles    256            unlimited"
        guard tokens.count >= 3 else { return nil }
        let soft = String(tokens[1])
        let hard = String(tokens[2])
        return (soft, hard, Int(soft))
    }

    private func currentLaunchdSoftLimit(runner: CommandRunner) -> Int? {
        currentLaunchdLimits(runner: runner)?.softInt
    }

    private func shellAlreadyRaisesUlimit(context: SettingContext) -> Bool {
        let target = "ulimit -n \(Self.softLimit)"
        if RuleHelpers.shellEnvContains(section: "limits", expectedSubstring: target, context: context) {
            return true
        }
        // Respect modular zsh conf.d setups (e.g., ~/.config/zsh/conf.d/*.zsh) without mutating ~/.zshrc.
        let confD = context.fs.expandTilde("~/.config/zsh/conf.d")
        for file in context.fs.listDirectory(atPath: confD) where file.hasSuffix(".zsh") {
            if let body = try? context.fs.readString(atPath: "\(confD)/\(file)"), body.contains(target) {
                return true
            }
        }
        return false
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let soft = currentLaunchdSoftLimit(runner: context.runner)
        let daemonExists = context.fs.fileExists(atPath: Self.launchDaemonPath)
        let shellSet = shellAlreadyRaisesUlimit(context: context)

        if let s = soft, s >= Self.softLimit, shellSet {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "launchd maxfiles soft limit is \(s) and shell ulimit -n \(Self.softLimit) is configured.")
        }
        let softDesc = soft.map(String.init) ?? "unknown"
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "launchd maxfiles soft limit is \(softDesc) (daemon installed: \(daemonExists ? "yes" : "no"), shell ulimit: \(shellSet ? "yes" : "no")).",
            remediation: "Install \(Self.launchDaemonPath) and set `ulimit -n \(Self.softLimit)` in your shell config."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: auditItem.detail)
        }
        let needsShellEdit = !shellAlreadyRaisesUlimit(context: context)
        var cmds: [String] = []
        if needsShellEdit {
            cmds.append("Write ulimit -n \(Self.softLimit) to ~/.config/devmac/env.zsh")
        }
        if context.allowSudo {
            cmds.append("sudo install -m 0644 \(Self.launchDaemonPath)")
            cmds.append("sudo launchctl limit maxfiles \(Self.softLimit) \(Self.hardLimit)")
        }
        if dryRun {
            if !context.allowSudo && !needsShellEdit {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .skipped,
                    detail: "Shell ulimit already configured; skipped system LaunchDaemon because --no-sudo was specified."
                )
            }
            let detail = context.allowSudo
                ? ("Would raise launchd maxfiles to \(Self.softLimit)/\(Self.hardLimit)" + (needsShellEdit ? " and configure shell ulimit -n \(Self.softLimit)." : " (shell ulimit already configured)."))
                : "Would configure shell `ulimit -n \(Self.softLimit)` (skipping system LaunchDaemon because --no-sudo was specified)."
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: detail,
                commands: cmds
            )
        }
        if needsShellEdit {
            do {
                _ = try RuleHelpers.upsertShellEnvSection(
                    ruleID: metadata.id,
                    section: "limits",
                    body: "ulimit -n \(Self.softLimit) 2>/dev/null || true",
                    context: context,
                    dryRun: false,
                    records: &records
                )
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }
        }

        if !context.allowSudo {
            if needsShellEdit {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .applied,
                    detail: "Configured shell `ulimit -n \(Self.softLimit)` (skipped system LaunchDaemon because --no-sudo was specified).",
                    commands: ["Write ulimit -n \(Self.softLimit) to ~/.config/devmac/env.zsh"]
                )
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .skipped,
                detail: "Shell ulimit already configured; skipped system LaunchDaemon because --no-sudo was specified."
            )
        }

        do {
            let priorLimits = currentLaunchdLimits(runner: context.runner)
            let existed = context.fs.fileExists(atPath: Self.launchDaemonPath)
            let priorLoaded = context.runner.run("/bin/launchctl", ["print", "system/\(Self.launchDaemonLabel)"]).succeeded
            var payload: [String: String] = [
                "path": Self.launchDaemonPath,
                "label": Self.launchDaemonLabel,
                "existed": existed ? "true" : "false",
                "priorLoaded": priorLoaded ? "true" : "false",
            ]
            if let priorLimits {
                payload["restoreMaxfiles"] = "\(priorLimits.soft) \(priorLimits.hard)"
            }
            if existed {
                let backupPath = "\(context.backupDirectory)/\(Self.launchDaemonLabel).plist.bak"
                let data = try context.fs.readData(atPath: Self.launchDaemonPath)
                try context.fs.writeData(data, toPath: backupPath)
                payload["backupPath"] = backupPath
            }
            let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "maxfiles", content: Self.plistContent() + "\n", context: context)
            defer { try? context.fs.removeItem(atPath: tempPath) }
            let install = context.runner.runSudo("/usr/bin/install", ["-m", "0644", "-o", "root", "-g", "wheel", tempPath, Self.launchDaemonPath])
            guard install.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: install.stderr.isEmpty ? install.stdout : install.stderr)
            }
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .launchDaemonRemove,
                summary: "Restore or remove \(Self.launchDaemonPath)",
                payload: payload
            ))
            _ = context.runner.runSudo("/bin/launchctl", ["bootout", "system/\(Self.launchDaemonLabel)"])
            let boot = context.runner.runSudo("/bin/launchctl", ["bootstrap", "system", Self.launchDaemonPath])
            guard boot.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Installed \(Self.launchDaemonPath) but `launchctl bootstrap` failed: \(boot.stderr.isEmpty ? boot.stdout : boot.stderr)")
            }
            let lim = context.runner.runSudo("/bin/launchctl", ["limit", "maxfiles", "\(Self.softLimit)", "\(Self.hardLimit)"])
            guard lim.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Bootstrapped LaunchDaemon but `launchctl limit maxfiles` failed: \(lim.stderr.isEmpty ? lim.stdout : lim.stderr)")
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Raised launchd maxfiles to \(Self.softLimit)/\(Self.hardLimit) with boot-persistent LaunchDaemon and shell ulimit.",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct CrashReporterDialogRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "limits.crash-reporter",
        category: .limits,
        title: "Suppress Crash Reporter modal dialogs",
        summary: "Prevents crashing test binaries, fuzzers, or killed agent processes from popping modal crash windows.",
        profile: .standard,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        let cur = RuleHelpers.readDefault(domain: "com.apple.CrashReporter", key: "DialogType", runner: context.runner)
        if cur?.lowercased() == "none" {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "CrashReporter DialogType is set to none.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "CrashReporter DialogType is '\(cur ?? "default")'.",
            remediation: "defaults write com.apple.CrashReporter DialogType -string none"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let res = RuleHelpers.writeDefaultString(
            ruleID: metadata.id,
            domain: "com.apple.CrashReporter",
            key: "DialogType",
            value: "none",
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
            detail: dryRun ? "Would set com.apple.CrashReporter DialogType=none." : "Suppressed CrashReporter modal dialogs.",
            commands: ["defaults write com.apple.CrashReporter DialogType -string none"]
        )
    }
}

public struct AppNapDisableRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "limits.app-nap-off",
        category: .limits,
        title: "Disable App Nap on detected terminals & IDEs",
        summary: "Stops macOS from throttling backgrounded terminals and IDEs running long builds or agent loops.",
        profile: .agentic,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private func targetApps(context: SettingContext) -> [DetectedApp] {
        AppDetector.detectInstalledApps(fs: context.fs, runner: context.runner)
            .filter { $0.kind == .terminal || $0.kind == .ide }
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let apps = targetApps(context: context)
        var missing: [String] = []
        for app in apps {
            let cur = RuleHelpers.readDefault(domain: app.bundleID, key: "NSAppSleepDisabled", runner: context.runner)
            if cur != "1" && cur?.lowercased() != "true" {
                missing.append("\(app.name) (\(app.bundleID))")
            }
        }
        if missing.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "App Nap is disabled across all \(apps.count) detected terminals/IDEs.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "App Nap is still enabled on \(missing.count) detected app(s).",
            remediation: "Set NSAppSleepDisabled=true for each detected terminal/IDE.",
            suggestedItems: missing
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let apps = targetApps(context: context)
        var pending: [DetectedApp] = []
        for app in apps {
            let cur = RuleHelpers.readDefault(domain: app.bundleID, key: "NSAppSleepDisabled", runner: context.runner)
            if cur != "1" && cur?.lowercased() != "true" {
                pending.append(app)
            }
        }
        if pending.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "App Nap already disabled on all detected terminals/IDEs.")
        }
        var cmds: [String] = []
        for app in pending {
            cmds.append("defaults write \(app.bundleID) NSAppSleepDisabled -bool true")
            let res = RuleHelpers.writeDefaultBool(
                ruleID: metadata.id,
                domain: app.bundleID,
                key: "NSAppSleepDisabled",
                value: true,
                context: context,
                dryRun: dryRun,
                records: &records
            )
            if !res.succeeded {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "\(app.bundleID): \(res.stderr)")
            }
        }
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: dryRun ? "Would disable App Nap on \(pending.count) terminal/IDE app(s)." : "Disabled App Nap on \(pending.count) terminal/IDE app(s).",
            commands: cmds,
            suggestedItems: pending.map { "\($0.name) (\($0.bundleID))" }
        )
    }
}
