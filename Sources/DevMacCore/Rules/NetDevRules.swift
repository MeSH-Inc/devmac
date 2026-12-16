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

    public static func plistContent(somaxconn: Int = targetSomaxconn, portrangeFirst: Int = targetPortrangeFirst) throws -> String {
        try RuleHelpers.encodeXMLPlist([
            "Label": launchDaemonLabel,
            "ProgramArguments": [
                "/usr/sbin/sysctl",
                "-w",
                "kern.ipc.somaxconn=\(somaxconn)",
                "net.inet.ip.portrange.first=\(portrangeFirst)",
            ],
            "RunAtLoad": true,
            "ServiceIPC": false,
        ])
    }

    private static func daemonPlistMatches(atPath path: String, minSomaxconn: Int, maxPortrangeFirst: Int, fs: FileSystemProviding) -> Bool {
        guard let data = try? fs.readData(atPath: path),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let args = dict["ProgramArguments"] as? [String] else {
            return false
        }
        var plistSomax: Int? = nil
        var plistPort: Int? = nil
        for arg in args {
            if arg.hasPrefix("kern.ipc.somaxconn="), let v = Int(arg.dropFirst("kern.ipc.somaxconn=".count)) {
                plistSomax = v
            } else if arg.hasPrefix("net.inet.ip.portrange.first="), let v = Int(arg.dropFirst("net.inet.ip.portrange.first=".count)) {
                plistPort = v
            }
        }
        guard let s = plistSomax, let p = plistPort else { return false }
        return s >= minSomaxconn && p <= maxPortrangeFirst
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let somax = RuleHelpers.readSysctl("kern.ipc.somaxconn", runner: context.runner).flatMap(Int.init)
        let firstPort = RuleHelpers.readSysctl("net.inet.ip.portrange.first", runner: context.runner).flatMap(Int.init)
        let effectiveSomax = max(Self.targetSomaxconn, somax ?? Self.targetSomaxconn)
        let effectivePort = min(Self.targetPortrangeFirst, firstPort ?? Self.targetPortrangeFirst)
        let daemonMatches = Self.daemonPlistMatches(
            atPath: Self.launchDaemonPath,
            minSomaxconn: effectiveSomax,
            maxPortrangeFirst: effectivePort,
            fs: context.fs
        )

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
            remediation: "Install \(Self.launchDaemonPath) and raise kern.ipc.somaxconn=\(effectiveSomax), net.inet.ip.portrange.first=\(effectivePort)."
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
              let priorSomaxInt = Int(priorSomax),
              let priorPort = RuleHelpers.readSysctl("net.inet.ip.portrange.first", runner: context.runner),
              let priorPortInt = Int(priorPort) else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "Could not read exact current values of kern.ipc.somaxconn and net.inet.ip.portrange.first via sysctl; refusing to mutate without exact rollback values."
            )
        }
        // Preserve any stronger preexisting values (never lower somaxconn or narrow portrange.first!).
        let effectiveSomax = max(Self.targetSomaxconn, priorSomaxInt)
        let effectivePort = min(Self.targetPortrangeFirst, priorPortInt)
        let cmds = [
            "sudo install -m 0644 \(Self.launchDaemonPath)",
            "sudo launchctl bootstrap system \(Self.launchDaemonPath)",
            "sudo sysctl -w kern.ipc.somaxconn=\(effectiveSomax) net.inet.ip.portrange.first=\(effectivePort)",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would ensure kern.ipc.somaxconn=\(effectiveSomax) and net.inet.ip.portrange.first=\(effectivePort) with boot-persistent LaunchDaemon.",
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
                "fileChanged": "true",
                "bootstrapPerformed": "true",
                "restoreSysctl": "kern.ipc.somaxconn=\(priorSomax)\nnet.inet.ip.portrange.first=\(priorPort)",
            ]
            if existed {
                try RuleHelpers.ensureBackupDirectory(context: context)
                let backupPath = "\(context.backupDirectory)/Library__LaunchDaemons__\(Self.launchDaemonLabel).plist.bak"
                let data = try context.fs.readData(atPath: Self.launchDaemonPath)
                try context.fs.writeData(data, toPath: backupPath)
                revertPayload["backupPath"] = backupPath
                revertPayload["backupSHA256"] = RuleHelpers.sha256Hex(of: data)
            }

            let plistXML = try Self.plistContent(somaxconn: effectiveSomax, portrangeFirst: effectivePort)
            let intendedSHA = RuleHelpers.sha256Hex(of: Data(plistXML.utf8))
            revertPayload["postApplySHA256"] = intendedSHA
            revertPayload["appliedSysctl"] = "kern.ipc.somaxconn=\(effectiveSomax)\nnet.inet.ip.portrange.first=\(effectivePort)"

            // DM-02: Persist recovery record BEFORE running `sudo install` so an interruption cannot leave a root LaunchDaemon untracked.
            let recIdx = records.count
            records.append(RevertRecord(
                ruleID: metadata.id,
                kind: .launchDaemonRemove,
                summary: existed ? "Restore prior \(Self.launchDaemonPath) and socket sysctls" : "Unload \(Self.launchDaemonPath) and restore socket sysctls",
                payload: revertPayload
            ))
            do {
                try context.persistRecords(records)
            } catch {
                records.remove(at: recIdx)
                throw error
            }

            let tempPath = try RuleHelpers.writePrivateTempFile(prefix: "net-sysctl", content: plistXML, context: context)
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

            _ = context.runner.runSudo("/bin/launchctl", ["bootout", "system/\(Self.launchDaemonLabel)"])
            let boot = context.runner.runSudo("/bin/launchctl", ["bootstrap", "system", Self.launchDaemonPath])
            guard boot.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "launchctl bootstrap failed: \(boot.stderr.isEmpty ? boot.stdout : boot.stderr)")
            }
            let live = context.runner.runSudo("/usr/sbin/sysctl", [
                "-w",
                "kern.ipc.somaxconn=\(effectiveSomax)",
                "net.inet.ip.portrange.first=\(effectivePort)",
            ])
            guard live.succeeded else {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "sysctl failed: \(live.stderr.isEmpty ? live.stdout : live.stderr)")
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured kern.ipc.somaxconn=\(effectiveSomax) and net.inet.ip.portrange.first=\(effectivePort).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public enum SSHControlPathResolution: Sendable, Equatable {
    case ok(configValue: String, estimatedMaxBytes: Int)
    case tooLong(homeBytes: Int, estimatedMinBytes: Int, limitBytes: Int)
}

public struct NetSSHMuxRule: SettingRule {
    public static let dropInRelPath = "~/.config/devmac/ssh_mux.conf"
    /// macOS `sockaddr_un.sun_path` is 104 bytes including NUL (103 usable bytes).
    public static let macOSSunPathMaxBytes = 103
    /// OpenSSH expands `%C` to 40 hex chars and appends a 17-byte `.XXXXXXXXXXXXXXXX` atomic suffix.
    public static let openSSHControlSuffixBytes = 40 + 17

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

    /// Computes a macOS `sun_path`-safe `ControlPath` under `~/.ssh/` accounting for `%C` (40 bytes)
    /// plus OpenSSH's 17-byte atomic temp suffix. Falls back to `~/.ssh/%C` for 38–40 byte `$HOME`
    /// and refuses to install a broken `ControlPath` when `$HOME` exceeds 40 bytes.
    public static func resolveControlPath(homeDirectory: String) -> SSHControlPathResolution {
        let home = RuleHelpers.normalizeMountPath(homeDirectory)
        let homeBytes = home.utf8.count
        let primaryEst = homeBytes + "/.ssh/cm-".utf8.count + openSSHControlSuffixBytes
        if primaryEst <= macOSSunPathMaxBytes {
            return .ok(configValue: "~/.ssh/cm-%C", estimatedMaxBytes: primaryEst)
        }
        let compactEst = homeBytes + "/.ssh/".utf8.count + openSSHControlSuffixBytes
        if compactEst <= macOSSunPathMaxBytes {
            return .ok(configValue: "~/.ssh/%C", estimatedMaxBytes: compactEst)
        }
        return .tooLong(homeBytes: homeBytes, estimatedMinBytes: compactEst, limitBytes: macOSSunPathMaxBytes)
    }

    public static func dropInContent(
        includeMacOSKeychain: Bool = true,
        controlPath: String = "~/.ssh/cm-%C"
    ) -> String {
        var lines = [
            "# Managed by devmac — SSH multiplexing & macOS Keychain fallback defaults",
            "# Included after a trailing `Host *` boundary in ~/.ssh/config so explicit per-Host blocks above always win.",
            "Host *",
            "  ControlMaster auto",
            "  ControlPath \(controlPath)",
            "  ControlPersist 10m",
            "  ServerAliveInterval 30",
            "  ServerAliveCountMax 3",
            "  AddKeysToAgent yes",
        ]
        if includeMacOSKeychain {
            lines.append("  IgnoreUnknown UseKeychain")
            lines.append("  UseKeychain yes")
        }
        return lines.joined(separator: "\n")
    }

    private static func simpleGlobMatches(pattern: String, filename: String) -> Bool {
        let p = Array(pattern)
        let s = Array(filename)
        var pi = 0, si = 0, starIdx = -1, matchIdx = 0
        while si < s.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == s[si]) {
                pi += 1; si += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi; matchIdx = si; pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1; matchIdx += 1; si = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    /// Parses OpenSSH `Include` patterns from a single config line, supporting both `Include pattern...`
    /// and `Include=pattern...` / `Include = "dir with spaces/*.conf"` quote-aware syntax.
    private static func parseSSHIncludePatterns(fromLine trimmed: String) -> [String]? {
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("include") else { return nil }
        let afterKeyword = trimmed.dropFirst("include".count)
        guard let firstChar = afterKeyword.first, firstChar.isWhitespace || firstChar == "=" else {
            return nil
        }
        var rest = afterKeyword.drop(while: { $0.isWhitespace })
        if rest.first == "=" {
            rest = rest.dropFirst().drop(while: { $0.isWhitespace })
        }
        var patterns: [String] = []
        var current = ""
        var quote: Character? = nil
        for ch in rest {
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    patterns.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            patterns.append(current)
        }
        return patterns.isEmpty ? nil : patterns
    }

    /// Recursively expands `Include` directives from `~/.ssh/config` (relative to `~/.ssh/`, supporting
    /// multi-component directory globs like `teams/*/config`, ignoring devmac's own drop-in, and guarding
    /// against cycles) so `IgnoreUnknown` directives in included sub-files are respected just like top-level ones.
    private static func collectExternalSSHConfigScan(
        rootConfigPath: String,
        rootConfigText: String,
        fs: FileSystemProviding
    ) -> (texts: [String], incomplete: Bool) {
        let sshDir = fs.expandTilde("~/.ssh")
        let ownDropIn = URL(fileURLWithPath: fs.expandTilde(Self.dropInRelPath)).standardizedFileURL.path
        let strippedRoot = ManagedBlock.remove(section: "ssh-mux", from: rootConfigText)
        var collected: [String] = [strippedRoot]
        var visited: Set<String> = [URL(fileURLWithPath: rootConfigPath).standardizedFileURL.path, ownDropIn]
        var incomplete = false
        let maxExpandedFiles = 64

        func expandIncludePattern(_ rawPattern: String) -> [String] {
            var pat = rawPattern
            if (pat.hasPrefix("\"") && pat.hasSuffix("\"")) || (pat.hasPrefix("'") && pat.hasSuffix("'")), pat.count >= 2 {
                pat = String(pat.dropFirst().dropLast())
            }
            let expanded: String
            if pat.hasPrefix("~/") || pat == "~" {
                expanded = fs.expandTilde(pat)
            } else if pat.hasPrefix("/") {
                expanded = pat
            } else {
                expanded = "\(sshDir)/\(pat)"
            }
            let normalized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            if !normalized.contains("*") && !normalized.contains("?") {
                return fs.fileExists(atPath: normalized) && !fs.isDirectory(atPath: normalized) ? [normalized] : []
            }
            // DM-12: Expand path segments component-by-component starting from the longest static directory prefix
            // so directory globs like `teams/*/config` resolve cleanly without walking ancestor mount/sandbox roots.
            let segments = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            let firstGlobIdx = segments.firstIndex(where: { $0.contains("*") || $0.contains("?") }) ?? segments.count
            let staticPrefix = firstGlobIdx == 0 ? "/" : "/" + segments[..<firstGlobIdx].joined(separator: "/")
            guard fs.isDirectory(atPath: staticPrefix) else { return [] }
            var frontier: [String] = [staticPrefix]
            for segIdx in firstGlobIdx..<segments.count {
                let seg = segments[segIdx]
                let isLast = (segIdx == segments.count - 1)
                var nextFrontier: [String] = []
                for base in frontier {
                    if seg.contains("*") || seg.contains("?") {
                        guard fs.isDirectory(atPath: base) else { continue }
                        let entries = fs.listDirectory(atPath: base)
                            .sorted()
                            .filter { !seg.hasPrefix(".") ? !$0.hasPrefix(".") : true }
                            .filter { simpleGlobMatches(pattern: seg, filename: $0) }
                        for entry in entries {
                            let candidate = base == "/" ? "/\(entry)" : "\(base)/\(entry)"
                            if isLast {
                                if !fs.isDirectory(atPath: candidate) {
                                    nextFrontier.append(candidate)
                                }
                            } else if fs.isDirectory(atPath: candidate) {
                                nextFrontier.append(candidate)
                            }
                            if nextFrontier.count >= maxExpandedFiles {
                                incomplete = true
                                break
                            }
                        }
                    } else {
                        let candidate = base == "/" ? "/\(seg)" : "\(base)/\(seg)"
                        if isLast {
                            if fs.fileExists(atPath: candidate) && !fs.isDirectory(atPath: candidate) {
                                nextFrontier.append(candidate)
                            }
                        } else if fs.isDirectory(atPath: candidate) {
                            nextFrontier.append(candidate)
                        }
                    }
                    if nextFrontier.count >= maxExpandedFiles {
                        incomplete = true
                        break
                    }
                }
                frontier = nextFrontier
                if frontier.isEmpty { break }
            }
            return frontier
        }

        func walk(text: String, depth: Int) {
            if depth >= 8 {
                incomplete = true
                return
            }
            for raw in text.components(separatedBy: .newlines) {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                guard let patterns = parseSSHIncludePatterns(fromLine: trimmed) else { continue }
                for pattern in patterns {
                    for matchPath in expandIncludePattern(pattern) {
                        let norm = URL(fileURLWithPath: matchPath).standardizedFileURL.path
                        guard visited.insert(norm).inserted else { continue }
                        if collected.count >= maxExpandedFiles {
                            incomplete = true
                            return
                        }
                        if let subText = try? fs.readString(atPath: norm) {
                            collected.append(subText)
                            walk(text: subText, depth: depth + 1)
                        } else {
                            incomplete = true
                        }
                    }
                }
            }
        }

        walk(text: strippedRoot, depth: 0)
        return (collected, incomplete)
    }

    public static func collectExternalSSHConfigTexts(
        rootConfigPath: String,
        rootConfigText: String,
        fs: FileSystemProviding
    ) -> [String] {
        collectExternalSSHConfigScan(rootConfigPath: rootConfigPath, rootConfigText: rootConfigText, fs: fs).texts
    }

    /// Detects an earlier user `IgnoreUnknown` directive outside the devmac block that does not allow `UseKeychain`.
    /// Because OpenSSH uses first-match-wins for `IgnoreUnknown`, emitting `UseKeychain yes` underneath such a
    /// directive would break non-Apple OpenSSH (Homebrew/Nix) with `Bad configuration option: usekeychain`.
    public static func hasConflictingIgnoreUnknown(in sshConfig: String) -> Bool {
        let stripped = ManagedBlock.remove(section: "ssh-mux", from: sshConfig)
        for raw in stripped.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "=" }).map(String.init)
            guard tokens.count >= 2, tokens[0].lowercased() == "ignoreunknown" else { continue }
            let patterns = tokens.dropFirst().joined(separator: ",").split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            let allowsUseKeychain = patterns.contains("usekeychain") || patterns.contains("*")
            if !allowsUseKeychain {
                return true
            }
        }
        return false
    }

    public static func hasConflictingIgnoreUnknown(
        rootConfigPath: String,
        rootConfigText: String,
        fs: FileSystemProviding
    ) -> Bool {
        let scan = collectExternalSSHConfigScan(rootConfigPath: rootConfigPath, rootConfigText: rootConfigText, fs: fs)
        if scan.incomplete {
            return true
        }
        return scan.texts.contains(where: { hasConflictingIgnoreUnknown(in: $0) })
    }

    /// Trailing `Host *` resets any preceding `Host`/`Match` scope in `~/.ssh/config` before `Include`!
    public static let includeBlockBody: String = """
    Host *
      Include ~/.config/devmac/ssh_mux.conf
    """

    public func audit(context: SettingContext) -> AuditReportItem {
        let sshDir = context.fs.expandTilde("~/.ssh")
        let dropIn = context.fs.expandTilde(Self.dropInRelPath)
        let sshConfig = context.fs.expandTilde("~/.ssh/config")
        let sshConfigContent: String
        switch RuleHelpers.inspectExistingUTF8(atPath: sshConfig, fs: context.fs) {
        case .absent: sshConfigContent = ""
        case .content(let text): sshConfigContent = text
        case .unreadable(let err):
            return AuditReportItem(metadata: metadata, status: .error, detail: err)
        }
        do {
            try ManagedBlock.validate(section: "ssh-mux", in: sshConfigContent)
        } catch {
            return AuditReportItem(metadata: metadata, status: .error, detail: "\(sshConfig): \(error.localizedDescription)")
        }

        let controlPathValue: String
        switch Self.resolveControlPath(homeDirectory: context.fs.homeDirectory) {
        case .ok(let pathVal, _):
            controlPathValue = pathVal
        case .tooLong(let homeBytes, let estBytes, let limit):
            let hasExisting = context.fs.fileExists(atPath: dropIn) || ManagedBlock.contains(section: "ssh-mux", in: sshConfigContent)
            let upgradeNote = hasExisting
                ? " An existing devmac SSH mux config is already present and may fail with ControlPath too long — run `devmac revert` or remove \(dropIn) and the `# >>> devmac:ssh-mux >>>` block from \(sshConfig)."
                : ""
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Home directory '\(context.fs.homeDirectory)' (\(homeBytes) bytes) makes ~/.ssh/%C expand to ~\(estBytes) bytes (including OpenSSH's 40-char %C hash + 17-char atomic suffix), exceeding macOS's \(limit)-byte Unix domain socket (`sun_path`) limit; refusing to install a broken ControlPath.\(upgradeNote)",
                remediation: hasExisting
                    ? "Run `devmac revert` (or remove \(dropIn) and the `devmac:ssh-mux` block in ~/.ssh/config), then configure a short user-private ControlPath manually."
                    : "Configure a short user-private ControlPath manually in ~/.ssh/config or skip with `--skip \(metadata.id)`."
            )
        }

        let includeKeychain = !Self.hasConflictingIgnoreUnknown(rootConfigPath: sshConfig, rootConfigText: sshConfigContent, fs: context.fs)
        let expectedDropIn = Self.dropInContent(includeMacOSKeychain: includeKeychain, controlPath: controlPathValue) + "\n"
        let hasDropIn = (try? context.fs.readString(atPath: dropIn)) == expectedDropIn
        let sshSection = ManagedBlock.extract(section: "ssh-mux", from: sshConfigContent)
        let atBottom = ManagedBlock.isAtBottom(section: "ssh-mux", in: sshConfigContent)
        let hasProperInclude = (sshSection == Self.includeBlockBody) && atBottom

        var permIssues: [String] = []
        if let dirPerm = context.fs.posixPermissions(atPath: sshDir), (dirPerm & 0o022) != 0 {
            permIssues.append("\(sshDir) is group/world-writable (\(String(format: "%04o", dirPerm)); OpenSSH requires non-group/world-writable mode such as 0700)")
        }
        if let cfgPerm = context.fs.posixPermissions(atPath: sshConfig), (cfgPerm & 0o022) != 0 {
            permIssues.append("\(sshConfig) is group/world-writable (\(String(format: "%04o", cfgPerm)); OpenSSH rejects group/world-writable config — use 0600)")
        }
        if let dropPerm = context.fs.posixPermissions(atPath: dropIn), (dropPerm & 0o022) != 0 {
            permIssues.append("\(dropIn) is group/world-writable (\(String(format: "%04o", dropPerm)); OpenSSH rejects group/world-writable Include files — use 0600)")
        }

        if hasDropIn && hasProperInclude && permIssues.isEmpty {
            let kcNote = includeKeychain ? "" : " (omitted UseKeychain to respect existing IgnoreUnknown)"
            let cpNote = controlPathValue == "~/.ssh/cm-%C" ? "" : " (using compact ControlPath \(controlPathValue) for macOS sun_path limit)"
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "SSH multiplexing active via \(dropIn) included at bottom of \(sshConfig)\(kcNote)\(cpNote)."
            )
        }
        if hasDropIn && hasProperInclude && !permIssues.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: permIssues.joined(separator: "; "),
                remediation: "Run `chmod 0700 ~/.ssh && chmod 0600 ~/.ssh/config \(Self.dropInRelPath)`."
            )
        }
        let posNote = (sshSection == Self.includeBlockBody && !atBottom) ? " (block not at bottom — trailing Host entries override precedence)" : ""
        let permNote = permIssues.isEmpty ? "" : " Permission warning: \(permIssues.joined(separator: "; "))."
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "SSH multiplexing drop-in not configured or out of date (drop-in=\(hasDropIn ? "ok" : "needs-update"), bottom Host * + Include=\(hasProperInclude ? "ok" : "needs-update"))\(posNote).\(permNote)",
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
        if auditItem.status == .warning {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
        }
        let controlPathValue: String
        switch Self.resolveControlPath(homeDirectory: context.fs.homeDirectory) {
        case .ok(let pathVal, _):
            controlPathValue = pathVal
        case .tooLong:
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .warning, detail: auditItem.detail)
        }
        let sshDir = context.fs.expandTilde("~/.ssh")
        let dropIn = context.fs.expandTilde(Self.dropInRelPath)
        let sshConfig = "\(sshDir)/config"
        let existingConfig: String
        switch RuleHelpers.inspectExistingUTF8(atPath: sshConfig, fs: context.fs) {
        case .absent: existingConfig = ""
        case .content(let text): existingConfig = text
        case .unreadable(let err):
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: err)
        }
        let includeKeychain = !Self.hasConflictingIgnoreUnknown(rootConfigPath: sshConfig, rootConfigText: existingConfig, fs: context.fs)
        let cmds = [
            "Write \(dropIn) (mode 0600, ControlMaster auto, ControlPath \(controlPathValue)\(includeKeychain ? ", IgnoreUnknown UseKeychain" : ""))",
            "Ensure managed `Host *` + `Include \(Self.dropInRelPath)` block sits at bottom of \(sshConfig) (mode 0600)",
        ]
        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would configure SSH multiplexing in \(dropIn) and place trailing `Host *` + `Include` at bottom of \(sshConfig).",
                commands: cmds
            )
        }
        do {
            let updatedConfig = try ManagedBlock.safeUpsert(
                section: "ssh-mux",
                body: Self.includeBlockBody,
                in: existingConfig,
                moveToBottom: true
            )
            if !context.fs.isDirectory(atPath: sshDir) {
                try context.fs.createDirectory(atPath: sshDir, posixPermissions: 0o700)
                records.append(RevertRecord(ruleID: metadata.id, kind: .removeDirectoryIfEmpty, summary: "Remove \(sshDir) if empty", payload: ["path": sshDir]))
            }

            let expectedDropIn = Self.dropInContent(includeMacOSKeychain: includeKeychain, controlPath: controlPathValue) + "\n"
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

            if updatedConfig != existingConfig || !context.fs.fileExists(atPath: sshConfig) {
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

            let kcNote = includeKeychain ? "" : " (omitted UseKeychain to avoid conflicting with existing IgnoreUnknown)"
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured SSH multiplexing in \(dropIn) and placed trailing `Host *` + `Include` at bottom of \(sshConfig)\(kcNote).",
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
