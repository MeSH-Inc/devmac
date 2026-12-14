import Foundation

public struct NetSocketTuningRule: SettingRule {
    public static let launchDaemonLabel = "dev.devmac.sysctl.net"
    public static let launchDaemonPath = "/Library/LaunchDaemons/dev.devmac.sysctl.net.plist"
    public static let targetSomaxconn = 4096
    public static let targetPortrangeFirst = 32768

    public let metadata = SettingMetadata(
        id: "net.socket-tuning",
        category: .netDev,
        title: "Raise localhost socket backlog & ephemeral port range (somaxconn=4096, ports 32768-65535)",
        summary: "Fixes macOS's tiny 128-connection `kern.ipc.somaxconn` backlog and 16k ephemeral port pool that drop connections under parallel Playwright, microservices, and local load tests.",
        module: .netDev,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public static func plistContent() throws -> String {
        try RuleHelpers.encodeXMLPlist([
            "Label": launchDaemonLabel,
            "ProgramArguments": [
                "/usr/sbin/sysctl",
                "-w",
                "kern.ipc.somaxconn=\(targetSomaxconn)",
                "net.inet.ip.portrange.first=\(targetPortrangeFirst)",
            ],
            "RunAtLoad": true,
            "ServiceIPC": false,
        ])
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let somax = RuleHelpers.readSysctl("kern.ipc.somaxconn", runner: context.runner).flatMap(Int.init)
        let firstPort = RuleHelpers.readSysctl("net.inet.ip.portrange.first", runner: context.runner).flatMap(Int.init)
        let plistText = try? context.fs.readString(atPath: Self.launchDaemonPath)
        let daemonMatches = plistText?.contains("kern.ipc.somaxconn=\(Self.targetSomaxconn)") == true
            && plistText?.contains("net.inet.ip.portrange.first=\(Self.targetPortrangeFirst)") == true

        if let s = somax, s >= Self.targetSomaxconn,
           let p = firstPort, p <= Self.targetPortrangeFirst,
           daemonMatches {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Localhost socket tuning active (somaxconn=\(s), portrange.first=\(p), boot-persistent LaunchDaemon installed)."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Socket defaults are somaxconn=\(somax.map(String.init) ?? "?") (macOS default 128), portrange.first=\(firstPort.map(String.init) ?? "?") (default 49152), daemon=\(daemonMatches ? "yes" : "no").",
            remediation: "Install \(Self.launchDaemonPath) and raise kern.ipc.somaxconn=\(Self.targetSomaxconn), net.inet.ip.portrange.first=\(Self.targetPortrangeFirst)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        guard context.allowSudo else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Skipped (--no-sudo specified).")
        }
        guard let priorSomax = RuleHelpers.readSysctl("kern.ipc.somaxconn", runner: context.runner),
              Int(priorSomax) != nil,
              let priorPort = RuleHelpers.readSysctl("net.inet.ip.portrange.first", runner: context.runner),
              Int(priorPort) != nil else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not read exact current values of kern.ipc.somaxconn and net.inet.ip.portrange.first via sysctl; refusing to mutate without exact rollback values."
            )
        }
        let cmds = [
            "sudo install -m 0644 \(Self.launchDaemonPath)",
            "sudo launchctl bootstrap system \(Self.launchDaemonPath)",
            "sudo sysctl -w kern.ipc.somaxconn=\(Self.targetSomaxconn) net.inet.ip.portrange.first=\(Self.targetPortrangeFirst)",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would raise kern.ipc.somaxconn to \(Self.targetSomaxconn) and net.inet.ip.portrange.first to \(Self.targetPortrangeFirst) with boot-persistent LaunchDaemon.",
                commands: cmds
            )
        }
        do {
            let existed = context.fs.fileExists(atPath: Self.launchDaemonPath)
            let priorLoaded = context.runner.run("/bin/launchctl", ["print", "system/\(Self.launchDaemonLabel)"]).succeeded
            var revertPayload: [String: String] = [
                "path": Self.launchDaemonPath,
                "label": Self.launchDaemonLabel,
                "existed": existed ? "true" : "false",
                "priorLoaded": priorLoaded ? "true" : "false",
                "restoreSysctl": "kern.ipc.somaxconn=\(priorSomax)\nnet.inet.ip.portrange.first=\(priorPort)",
            ]
            if existed {
                let backupPath = "\(context.backupDirectory)/Library__LaunchDaemons__\(Self.launchDaemonLabel).plist.bak"
                let data = try context.fs.readData(atPath: Self.launchDaemonPath)
                try context.fs.writeData(data, toPath: backupPath)
                revertPayload["backupPath"] = backupPath
            }

            let plistXML = try Self.plistContent()
            let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "net-sysctl", content: plistXML, context: context)
            defer { try? context.fs.removeItem(atPath: tempPath) }

            let install = context.runner.runSudo("/usr/bin/install", ["-m", "0644", "-o", "root", "-g", "wheel", tempPath, Self.launchDaemonPath])
            guard install.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: install.stderr.isEmpty ? install.stdout : install.stderr)
            }
            // Append revert record immediately after install succeeds so bootstrap/sysctl failure still has a valid receipt!
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .launchDaemonRemove,
                summary: existed ? "Restore prior \(Self.launchDaemonPath) and socket sysctls" : "Unload \(Self.launchDaemonPath) and restore socket sysctls",
                payload: revertPayload
            ))

            _ = context.runner.runSudo("/bin/launchctl", ["bootout", "system/\(Self.launchDaemonLabel)"])
            let boot = context.runner.runSudo("/bin/launchctl", ["bootstrap", "system", Self.launchDaemonPath])
            guard boot.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "launchctl bootstrap failed: \(boot.stderr.isEmpty ? boot.stdout : boot.stderr)")
            }
            let live = context.runner.runSudo("/usr/sbin/sysctl", [
                "-w",
                "kern.ipc.somaxconn=\(Self.targetSomaxconn)",
                "net.inet.ip.portrange.first=\(Self.targetPortrangeFirst)",
            ])
            guard live.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "sysctl failed: \(live.stderr.isEmpty ? live.stdout : live.stderr)")
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Raised kern.ipc.somaxconn=\(Self.targetSomaxconn) and net.inet.ip.portrange.first=\(Self.targetPortrangeFirst).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct NetSSHMuxRule: SettingRule {
    public static let dropInRelPath = "~/.config/devmac/ssh_mux.conf"

    public let metadata = SettingMetadata(
        id: "net.ssh-mux",
        category: .netDev,
        title: "Configure SSH connection multiplexing & macOS Keychain defaults",
        summary: "Writes ~/.config/devmac/ssh_mux.conf (0600) with ControlMaster/ControlPersist/IgnoreUnknown UseKeychain and appends a `Host *` + `Include` block at the bottom of ~/.ssh/config so per-host overrides above always win (immune to early `Include config.d/*`).",
        module: .netDev,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public static func dropInContent() -> String {
        """
        # Managed by devmac — SSH multiplexing & macOS Keychain fallback defaults
        # Included after a trailing `Host *` boundary in ~/.ssh/config so explicit per-Host blocks above always win.
        Host *
          ControlMaster auto
          ControlPath ~/.ssh/cm-%C
          ControlPersist 10m
          ServerAliveInterval 30
          ServerAliveCountMax 3
          AddKeysToAgent yes
          IgnoreUnknown UseKeychain
          UseKeychain yes
        """
    }

    /// Trailing `Host *` resets any preceding `Host`/`Match` scope in `~/.ssh/config` before `Include`!
    public static let includeBlockBody: String = """
    Host *
      Include ~/.config/devmac/ssh_mux.conf
    """

    public func audit(context: SettingContext) -> AuditReportItem {
        let dropIn = context.fs.expandTilde(Self.dropInRelPath)
        let sshConfig = context.fs.expandTilde("~/.ssh/config")
        let sshConfigContent: String
        switch RuleHelpers.inspectExistingUTF8(atPath: sshConfig, fs: context.fs) {
        case .absent: sshConfigContent = ""
        case .content(let text): sshConfigContent = text
        case .unreadable(let err):
            return AuditReportItem(metadata: metadata, status: .error, detail: err)
        }
        let expectedDropIn = Self.dropInContent() + "\n"
        let hasDropIn = (try? context.fs.readString(atPath: dropIn)) == expectedDropIn
        let sshSection = ManagedBlock.extract(section: "ssh-mux", from: sshConfigContent)
        let hasProperInclude = sshSection == Self.includeBlockBody
        if hasDropIn && hasProperInclude {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "SSH multiplexing active via \(dropIn) included after trailing `Host *` boundary in \(sshConfig)."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "SSH multiplexing drop-in not configured or out of date (drop-in=\(hasDropIn ? "ok" : "needs-update"), bottom Host * + Include=\(hasProperInclude ? "ok" : "needs-update")).",
            remediation: "Run `devmac apply --net-dev`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .error {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: auditItem.detail)
        }
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let sshDir = context.fs.expandTilde("~/.ssh")
        let dropIn = context.fs.expandTilde(Self.dropInRelPath)
        let sshConfig = "\(sshDir)/config"
        let cmds = [
            "Write \(dropIn) (mode 0600, ControlMaster auto, ControlPath ~/.ssh/cm-%C, IgnoreUnknown UseKeychain)",
            "Append managed `Host *` + `Include \(Self.dropInRelPath)` block at bottom of \(sshConfig) (mode 0600)",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would configure SSH multiplexing in \(dropIn) and append trailing `Host *` + `Include` in \(sshConfig).",
                commands: cmds
            )
        }
        do {
            let existingConfig: String
            switch RuleHelpers.inspectExistingUTF8(atPath: sshConfig, fs: context.fs) {
            case .absent: existingConfig = ""
            case .content(let text): existingConfig = text
            case .unreadable(let err):
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: err)
            }
            if !context.fs.isDirectory(atPath: sshDir) {
                try context.fs.createDirectory(atPath: sshDir, posixPermissions: 0o700)
                records.append(RevertRecord(ruleID: metadata.id, kind: .removeDirectoryIfEmpty, summary: "Remove \(sshDir) if empty", payload: ["path": sshDir]))
            }

            let expectedDropIn = Self.dropInContent() + "\n"
            if (try? context.fs.readString(atPath: dropIn)) != expectedDropIn {
                try RuleHelpers.writeManagedFile(
                    ruleID: metadata.id,
                    path: dropIn,
                    content: expectedDropIn,
                    posixPermissions: 0o600,
                    summary: "Restore or remove \(dropIn)",
                    context: context,
                    records: &records
                )
            }

            let updatedConfig = ManagedBlock.upsert(section: "ssh-mux", body: Self.includeBlockBody, in: existingConfig)
            if updatedConfig != existingConfig {
                try RuleHelpers.writeManagedFile(
                    ruleID: metadata.id,
                    path: sshConfig,
                    content: updatedConfig,
                    posixPermissions: 0o600,
                    managedSection: "ssh-mux",
                    summary: "Restore \(sshConfig)",
                    context: context,
                    records: &records
                )
            }

            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured SSH multiplexing in \(dropIn) and appended trailing `Host *` + `Include` in \(sshConfig).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct NetMDNSAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "net.mdns-audit",
        category: .netDev,
        title: "Audit /etc/hosts for .local mDNS 5-second stall traps & localhost IPv4/IPv6",
        summary: "Detects `.local` hostnames in /etc/hosts (which conflict with macOS Bonjour mDNS and stall lookups by 5 seconds) and verifies both 127.0.0.1 and ::1 localhost mappings.",
        module: .netDev,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let hosts = try? context.fs.readString(atPath: "/etc/hosts") else {
            return AuditReportItem(metadata: metadata, status: .warning, detail: "Could not read /etc/hosts.")
        }
        var hasIPv4Localhost = false
        var hasIPv6Localhost = false
        var dotLocalEntries: [String] = []

        for raw in hosts.components(separatedBy: .newlines) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard tokens.count >= 2 else { continue }
            let ip = tokens[0]
            let names = Array(tokens.dropFirst())
            if ip == "127.0.0.1" && names.contains("localhost") { hasIPv4Localhost = true }
            if ip == "::1" && names.contains("localhost") { hasIPv6Localhost = true }
            for name in names where name.lowercased().hasSuffix(".local") {
                dotLocalEntries.append("\(ip) \(name)")
            }
        }

        var issues: [String] = []
        if !hasIPv4Localhost { issues.append("Missing `127.0.0.1 localhost` mapping in /etc/hosts") }
        if !hasIPv6Localhost { issues.append("Missing `::1 localhost` mapping in /etc/hosts") }
        if !dotLocalEntries.isEmpty {
            issues.append("Found \(dotLocalEntries.count) `.local` entry(ies) in /etc/hosts (triggers 5s mDNS/Bonjour delays; rename to `.localhost` or `.test`): \(dotLocalEntries.prefix(4).joined(separator: ", "))")
        }

        if issues.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "/etc/hosts has 127.0.0.1 + ::1 localhost and no .local mDNS stall entries.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Found \(issues.count) /etc/hosts networking hazard(s).",
            remediation: "Prefer `.localhost` or `.test` for local dev hostnames instead of `.local`, and keep both 127.0.0.1 and ::1 localhost.",
            suggestedItems: issues
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let item = audit(context: context)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: item.status == .warning ? .warning : .alreadyConfigured,
            detail: item.detail,
            suggestedItems: item.suggestedItems
        )
    }
}
