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

    public static func plistContent(soft: Int = softLimit, hard: String = "\(hardLimit)") -> String {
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
                <string>\(soft)</string>
                <string>\(hard)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>ServiceIPC</key>
            <false/>
        </dict>
        </plist>
        """
    }

    private static func parsePlistMaxfilesLimits(atPath path: String, fs: FileSystemProviding) -> (soft: Int, hard: Int)? {
        guard let data = try? fs.readData(atPath: path),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let args = dict["ProgramArguments"] as? [String],
              args.count >= 5,
              args[1] == "limit",
              args[2] == "maxfiles",
              let s = parseLimitNumeric(args[3]),
              let h = parseLimitNumeric(args[4]) else {
            return nil
        }
        return (s, h)
    }

    private static func hasExternalPersistentMaxfilesDaemon(fs: FileSystemProviding) -> Bool {
        let dir = "/Library/LaunchDaemons"
        for file in fs.listDirectory(atPath: dir) where file.hasSuffix(".plist") {
            let full = "\(dir)/\(file)"
            if full == launchDaemonPath { continue }
            if let parsed = parsePlistMaxfilesLimits(atPath: full, fs: fs),
               parsed.soft >= softLimit,
               parsed.hard >= hardLimit {
                return true
            }
        }
        return false
    }

    private static func parseLimitNumeric(_ raw: String) -> Int? {
        if raw.lowercased() == "unlimited" { return Int.max }
        return Int(raw)
    }

    public static func currentLimits(runner: CommandRunner) -> (soft: String, hard: String, softInt: Int?, hardInt: Int?)? {
        let res = runner.run("/bin/launchctl", ["limit", "maxfiles"])
        guard res.succeeded else { return nil }
        let tokens = res.stdout.split(whereSeparator: { $0.isWhitespace })
        // Format: "maxfiles    256            unlimited"
        guard tokens.count >= 3 else { return nil }
        let soft = String(tokens[1])
        let hard = String(tokens[2])
        return (soft, hard, parseLimitNumeric(soft), parseLimitNumeric(hard))
    }

    private func currentLaunchdLimits(runner: CommandRunner) -> (soft: String, hard: String, softInt: Int?, hardInt: Int?)? {
        Self.currentLimits(runner: runner)
    }

    /// Renders a soft-only shell `ulimit -Sn` guard that raises the open-file soft limit ONLY when below
    /// `softLimit`, never lowering a stronger inherited soft or hard limit in zsh, bash, or fish (R6-18).
    public static func renderShellUlimitBody(for shell: DetectedShell) -> String {
        switch shell {
        case .fish:
            return """
            set -l _devmac_nofile (ulimit -Sn 2>/dev/null)
            if test "$_devmac_nofile" != "unlimited"; and string match -rq '^[0-9]+$' -- "$_devmac_nofile"; and test "$_devmac_nofile" -lt \(softLimit)
              ulimit -Sn \(softLimit) 2>/dev/null; or true
            end
            set -e _devmac_nofile
            """
        case .zsh, .bash:
            return """
            _devmac_nofile="$(ulimit -Sn 2>/dev/null || echo 0)"
            if [ "$_devmac_nofile" != "unlimited" ] && [ "${_devmac_nofile:-0}" -lt \(softLimit) ] 2>/dev/null; then
              ulimit -Sn \(softLimit) 2>/dev/null || true
            fi
            unset _devmac_nofile
            """
        }
    }

    private func shellAlreadyRaisesUlimit(context: SettingContext) -> Bool {
        let expectedBody = Self.renderShellUlimitBody(for: context.detectedShell)
        if RuleHelpers.shellEnvSectionMatches(section: "limits", expectedBody: expectedBody, preFormatted: true, context: context) {
            return true
        }
        // Respect modular zsh conf.d setups (e.g., ~/.config/zsh/conf.d/*.zsh) only when zsh is the active shell.
        if context.detectedShell == .zsh {
            let legacyTarget = "ulimit -n \(Self.softLimit)"
            let softTarget = "ulimit -Sn \(Self.softLimit)"
            let confD = context.fs.expandTilde("~/.config/zsh/conf.d")
            for file in context.fs.listDirectory(atPath: confD) where file.hasSuffix(".zsh") {
                if let body = try? context.fs.readString(atPath: "\(confD)/\(file)"),
                   (body.contains(softTarget) || body.contains(legacyTarget)) {
                    return true
                }
            }
        }
        return false
    }

    private struct MaxFilesState {
        let limits: (soft: String, hard: String, softInt: Int?, hardInt: Int?)?
        let daemonExists: Bool
        let daemonMatches: Bool
        let daemonLoaded: Bool
        let externalDaemonReady: Bool
        let shellSet: Bool

        var liveSoftOK: Bool { (limits?.softInt ?? -1) >= MaxFilesLimitRule.softLimit }
        var liveHardOK: Bool { (limits?.hardInt ?? -1) >= MaxFilesLimitRule.hardLimit }
        var liveOK: Bool { liveSoftOK && liveHardOK }
        var hasExternalStrongerLimit: Bool {
            !daemonExists && liveOK && (((limits?.softInt ?? -1) > MaxFilesLimitRule.softLimit) || externalDaemonReady)
        }
        var daemonPersistentReady: Bool {
            hasExternalStrongerLimit || (daemonMatches && daemonLoaded)
        }
        var fullyConfigured: Bool {
            liveOK && daemonPersistentReady && shellSet
        }
    }

    private func inspectState(context: SettingContext) -> MaxFilesState {
        let limits = currentLaunchdLimits(runner: context.runner)
        let daemonExists = context.fs.fileExists(atPath: Self.launchDaemonPath)
        let daemonMatches: Bool
        if daemonExists, let parsed = Self.parsePlistMaxfilesLimits(atPath: Self.launchDaemonPath, fs: context.fs) {
            let minSoft = max(Self.softLimit, limits?.softInt ?? Self.softLimit)
            let minHard = max(Self.hardLimit, limits?.hardInt ?? Self.hardLimit)
            daemonMatches = parsed.soft >= minSoft && parsed.hard >= minHard
        } else {
            daemonMatches = false
        }
        let daemonLoaded = context.runner.run("/bin/launchctl", ["print", "system/\(Self.launchDaemonLabel)"]).succeeded
        let externalDaemonReady = !daemonExists && Self.hasExternalPersistentMaxfilesDaemon(fs: context.fs)
        let shellSet = shellAlreadyRaisesUlimit(context: context)
        return MaxFilesState(
            limits: limits,
            daemonExists: daemonExists,
            daemonMatches: daemonMatches,
            daemonLoaded: daemonLoaded,
            externalDaemonReady: externalDaemonReady,
            shellSet: shellSet
        )
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let state = inspectState(context: context)
        guard let limits = state.limits, limits.softInt != nil, limits.hardInt != nil else {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Could not read current launchd maxfiles limits via `launchctl limit maxfiles`; unable to verify or determine safe rollback state.",
                remediation: "Inspect `launchctl limit maxfiles` manually."
            )
        }

        if state.fullyConfigured {
            let persistenceDesc = state.hasExternalStrongerLimit
                ? "stronger preexisting launchd limit preserved"
                : "boot-persistent LaunchDaemon active"
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "launchd maxfiles is \(limits.soft)/\(limits.hard) (\(persistenceDesc)) and non-lowering shell `ulimit -Sn \(Self.softLimit)` guard is configured."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "launchd maxfiles is \(limits.soft)/\(limits.hard) (daemon matches: \(state.daemonMatches ? "yes" : "no"), daemon loaded: \(state.daemonLoaded ? "yes" : "no"), shell ulimit: \(state.shellSet ? "yes" : "no")).",
            remediation: "Install/load \(Self.launchDaemonPath) and configure non-lowering `ulimit -Sn \(Self.softLimit)` guard in \(context.shellEnvFile)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let state = inspectState(context: context)
        if state.fullyConfigured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "launchd maxfiles and shell ulimit already configured.")
        }

        let needsShellEdit = !state.shellSet
        let needsDaemonWrite = !state.hasExternalStrongerLimit && !state.daemonMatches
        let needsDaemonBootstrap = !state.hasExternalStrongerLimit && (needsDaemonWrite || !state.daemonLoaded)
        let needsLiveRaise = !state.liveOK
        let needsSudoWork = needsDaemonWrite || needsDaemonBootstrap || needsLiveRaise

        if needsSudoWork && context.allowSudo && (state.limits == nil || state.limits?.softInt == nil || state.limits?.hardInt == nil) {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not read exact current launchd maxfiles limits via `launchctl limit maxfiles`; refusing to mutate limits without exact rollback values."
            )
        }

        // Compute effective limits BEFORE building dry-run preview & live commands (R6-27 / Opus N-1)!
        let effectiveSoft = max(Self.softLimit, state.limits?.softInt ?? Self.softLimit)
        let effectiveHard: String = {
            guard let lim = state.limits else { return "\(Self.hardLimit)" }
            if lim.hard.lowercased() == "unlimited" { return "unlimited" }
            return String(max(Self.hardLimit, lim.hardInt ?? Self.hardLimit))
        }()

        var cmds: [String] = []
        if needsShellEdit {
            cmds.append("Write non-lowering `ulimit -Sn \(Self.softLimit)` guard to \(context.shellEnvFile)")
        }
        if context.allowSudo {
            if needsDaemonWrite {
                cmds.append("sudo install -m 0644 \(Self.launchDaemonPath)")
            }
            if needsDaemonBootstrap {
                cmds.append("sudo launchctl bootstrap system \(Self.launchDaemonPath)")
            }
            if needsLiveRaise {
                cmds.append("sudo launchctl limit maxfiles \(effectiveSoft) \(effectiveHard)")
            }
        }

        if dryRun {
            if needsSudoWork && !context.allowSudo && !needsShellEdit {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .skipped,
                    detail: "Shell ulimit already configured; skipped system LaunchDaemon because --no-sudo was specified."
                )
            }
            let detail: String
            if !needsSudoWork {
                detail = "Would configure non-lowering shell `ulimit -Sn \(Self.softLimit)` guard in \(context.shellEnvFile) (preserving stronger preexisting launchd limits)."
            } else if context.allowSudo {
                detail = "Would ensure boot-persistent maxfiles LaunchDaemon (\(effectiveSoft)/\(effectiveHard))" + (needsShellEdit ? " and configure non-lowering shell `ulimit -Sn \(Self.softLimit)` guard." : " (shell ulimit already configured).")
            } else {
                detail = "Would configure non-lowering shell `ulimit -Sn \(Self.softLimit)` guard in \(context.shellEnvFile) (skipping system LaunchDaemon because --no-sudo was specified)."
            }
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
                    body: Self.renderShellUlimitBody(for: context.detectedShell),
                    preFormatted: true,
                    context: context,
                    dryRun: false,
                    records: &records
                )
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }
        }

        if !needsSudoWork {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured non-lowering shell `ulimit -Sn \(Self.softLimit)` guard in \(context.shellEnvFile) (preserved stronger preexisting launchd limits).",
                commands: cmds
            )
        }

        if !context.allowSudo {
            if needsShellEdit {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .applied,
                    detail: "Configured non-lowering shell `ulimit -Sn \(Self.softLimit)` guard in \(context.shellEnvFile) (skipped system LaunchDaemon because --no-sudo was specified).",
                    commands: ["Write non-lowering `ulimit -Sn \(Self.softLimit)` guard to \(context.shellEnvFile)"]
                )
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .skipped,
                detail: "Shell ulimit already configured; skipped system LaunchDaemon because --no-sudo was specified."
            )
        }

        guard let priorLimits = state.limits else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not read exact current launchd maxfiles limits; refusing to mutate without exact rollback values."
            )
        }

        do {
            let existed = state.daemonExists
            let priorLoaded = state.daemonLoaded
            // Preserve stronger existing soft/hard limits (never lower `unlimited` to 524288 on RunAtLoad bootstrap!).
            let effectiveSoft = max(Self.softLimit, priorLimits.softInt ?? Self.softLimit)
            let effectiveHard: String = (priorLimits.hard.lowercased() == "unlimited")
                ? "unlimited"
                : String(max(Self.hardLimit, priorLimits.hardInt ?? Self.hardLimit))
            let finalPlist = Self.plistContent(soft: effectiveSoft, hard: effectiveHard) + "\n"
            var payload: [String: String] = [
                "path": Self.launchDaemonPath,
                "label": Self.launchDaemonLabel,
                "existed": existed ? "true" : "false",
                "priorLoaded": priorLoaded ? "true" : "false",
                "fileChanged": needsDaemonWrite ? "true" : "false",
                "bootstrapPerformed": needsDaemonBootstrap ? "true" : "false",
            ]
            // Record prior & applied soft/hard limits whenever RunAtLoad bootstrap OR direct live raise can alter limits!
            if needsDaemonBootstrap || needsLiveRaise {
                payload["restoreMaxfiles"] = "\(priorLimits.soft) \(priorLimits.hard)"
                payload["appliedMaxfiles"] = "\(effectiveSoft) \(effectiveHard)"
            }
            let intendedSHA = RuleHelpers.sha256Hex(of: Data(finalPlist.utf8))
            if needsDaemonWrite {
                if existed {
                    try RuleHelpers.ensureBackupDirectory(context: context)
                    let backupPath = "\(context.backupDirectory)/\(Self.launchDaemonLabel).plist.bak"
                    let data = try context.fs.readData(atPath: Self.launchDaemonPath)
                    try context.fs.writeData(data, toPath: backupPath)
                    payload["backupPath"] = backupPath
                    payload["backupSHA256"] = RuleHelpers.sha256Hex(of: data)
                }
                payload["postApplySHA256"] = intendedSHA
            }

            // DM-02: Persist recovery record BEFORE running `sudo install` / `launchctl` so interruptions never orphan mutations.
            let recIdx = records.count
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .launchDaemonRemove,
                summary: "Restore or remove \(Self.launchDaemonPath)",
                payload: payload
            ))
            do {
                try context.persistRecords(records)
            } catch {
                records.remove(at: recIdx)
                throw error
            }

            if needsDaemonWrite {
                let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "maxfiles", content: finalPlist, context: context)
                defer { try? context.fs.removeItem(atPath: tempPath) }
                let install = context.runner.runSudo("/usr/bin/install", ["-m", "0644", "-o", "root", "-g", "wheel", tempPath, Self.launchDaemonPath])
                guard install.succeeded else {
                    records.remove(at: recIdx)
                    try? context.persistRecords(records)
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: install.stderr.isEmpty ? install.stdout : install.stderr)
                }
                if let installedData = try? context.fs.readData(atPath: Self.launchDaemonPath),
                   RuleHelpers.sha256Hex(of: installedData) != intendedSHA {
                    return ActionOutcome(
                        ruleID: metadata.id,
                        title: metadata.title,
                        status: .failed,
                        detail: "Post-install SHA-256 verification failed on \(Self.launchDaemonPath): installed file does not match staged content."
                    )
                }
            }

            if needsDaemonBootstrap {
                _ = context.runner.runSudo("/bin/launchctl", ["bootout", "system/\(Self.launchDaemonLabel)"])
                let boot = context.runner.runSudo("/bin/launchctl", ["bootstrap", "system", Self.launchDaemonPath])
                guard boot.succeeded else {
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Installed \(Self.launchDaemonPath) but `launchctl bootstrap` failed: \(boot.stderr.isEmpty ? boot.stdout : boot.stderr)")
                }
            }
            if needsLiveRaise {
                let lim = context.runner.runSudo("/bin/launchctl", ["limit", "maxfiles", "\(effectiveSoft)", effectiveHard])
                guard lim.succeeded else {
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Bootstrapped LaunchDaemon but `launchctl limit maxfiles` failed: \(lim.stderr.isEmpty ? lim.stdout : lim.stderr)")
                }
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Ensured launchd maxfiles (\(effectiveSoft)/\(effectiveHard)) with boot-persistent LaunchDaemon and shell ulimit.",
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
        if RuleHelpers.isPreferenceManagedByMDM(domain: "com.apple.CrashReporter", key: "DialogType", runner: context.runner) {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "com.apple.CrashReporter.DialogType is enforced by a macOS MDM / Managed Preferences profile and cannot be overridden locally.",
                remediation: "Skip this rule with `--skip \(metadata.id)` on MDM-managed Macs."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "CrashReporter DialogType is '\(cur ?? "default")'.",
            remediation: "defaults write com.apple.CrashReporter DialogType -string none"
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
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

    private func candidateProcessNames(for app: DetectedApp) -> [String] {
        let appStem = URL(fileURLWithPath: app.appPath).deletingPathExtension().lastPathComponent
        var names = [appStem, app.name]
        switch app.bundleID {
        case "com.googlecode.iterm2": names.append("iTerm2")
        case "com.microsoft.VSCode": names.append(contentsOf: ["Code", "Electron"])
        case "com.todesktop.230313mzl4w4u92": names.append("Cursor")
        case "com.exafunction.windsurf": names.append("Windsurf")
        case "com.mitchellh.ghostty": names.append("ghostty")
        case "com.github.wez.wezterm": names.append("wezterm-gui")
        case "net.kovidgoyal.kitty": names.append("kitty")
        case "dev.zed.Zed": names.append("zed")
        default: break
        }
        return names
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let apps = targetApps(context: context)
        var missing: [String] = []
        var mdmForced: [String] = []
        for app in apps {
            let cur = RuleHelpers.readDefault(domain: app.bundleID, key: "NSAppSleepDisabled", runner: context.runner)
            if cur != "1" && cur?.lowercased() != "true" {
                if RuleHelpers.isPreferenceManagedByMDM(domain: app.bundleID, key: "NSAppSleepDisabled", runner: context.runner) {
                    mdmForced.append("\(app.name) (\(app.bundleID))")
                } else {
                    missing.append("\(app.name) (\(app.bundleID))")
                }
            }
        }
        if missing.isEmpty && mdmForced.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "App Nap is disabled across all \(apps.count) detected terminals/IDEs.")
        }
        if missing.isEmpty && !mdmForced.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "App Nap setting is enforced by an MDM profile for \(mdmForced.count) app(s) and cannot be overridden locally.",
                remediation: "Skip this rule with `--skip \(metadata.id)` or adjust via MDM.",
                suggestedItems: mdmForced
            )
        }
        let mdmNote = mdmForced.isEmpty ? "" : " (\(mdmForced.count) additional app(s) enforced by MDM)"
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "App Nap is still enabled on \(missing.count) detected app(s)\(mdmNote).",
            remediation: "Set NSAppSleepDisabled=true for each detected terminal/IDE.",
            suggestedItems: missing
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let apps = targetApps(context: context)
        var pending: [DetectedApp] = []
        var mdmForced: [String] = []
        for app in apps {
            let cur = RuleHelpers.readDefault(domain: app.bundleID, key: "NSAppSleepDisabled", runner: context.runner)
            if cur != "1" && cur?.lowercased() != "true" {
                if RuleHelpers.isPreferenceManagedByMDM(domain: app.bundleID, key: "NSAppSleepDisabled", runner: context.runner) {
                    mdmForced.append("\(app.name) (\(app.bundleID))")
                } else {
                    pending.append(app)
                }
            }
        }
        if pending.isEmpty && mdmForced.isEmpty {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "App Nap already disabled on all detected terminals/IDEs.")
        }
        if pending.isEmpty && !mdmForced.isEmpty {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .warning,
                detail: "Skipped: NSAppSleepDisabled is enforced by an MDM profile for \(mdmForced.joined(separator: ", ")).",
                suggestedItems: mdmForced
            )
        }
        var cmds: [String] = []
        var runningToRestart: [String] = []
        let allCandidateNames = pending.flatMap { candidateProcessNames(for: $0) }
        let activeProcSet = Set(RuleHelpers.runningProcesses(matchingNames: allCandidateNames, runner: context.runner))
        for app in pending {
            if candidateProcessNames(for: app).contains(where: { activeProcSet.contains($0) }) {
                runningToRestart.append(app.name)
            }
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
        let restartNote = runningToRestart.isEmpty
            ? ""
            : " Running app(s) detected (\(runningToRestart.joined(separator: ", "))) — restart them for App Nap disable to take effect."
        let mdmNote = mdmForced.isEmpty ? "" : " (skipped \(mdmForced.count) MDM-managed app(s))"
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: dryRun ? .wouldApply : .applied,
            detail: (dryRun
                ? "Would disable App Nap on \(pending.count) terminal/IDE app(s)\(mdmNote)."
                : "Disabled App Nap on \(pending.count) terminal/IDE app(s)\(mdmNote).") + restartNote,
            commands: cmds,
            suggestedItems: pending.map { "\($0.name) (\($0.bundleID))" }
        )
    }
}
