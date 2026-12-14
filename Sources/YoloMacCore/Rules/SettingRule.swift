import Foundation

public enum DetectedShell: String, Sendable, Equatable {
    case zsh
    case bash
    case fish

    public static func from(loginShellPath: String) -> DetectedShell {
        let lower = URL(fileURLWithPath: loginShellPath).lastPathComponent.lowercased()
        if lower == "fish" { return .fish }
        if lower == "bash" { return .bash }
        return .zsh
    }
}

public struct SettingContext: Sendable {
    public let fs: FileSystemProviding
    public let runner: CommandRunner
    public let hardware: HardwareProfile
    public let profile: Profile
    public let rustOptions: RustOptions
    public let openGuidedPanes: Bool
    public let allowSudo: Bool
    public let noShellRC: Bool
    public let enabledModules: Set<OptInModule>
    public let backupDirectory: String

    public init(
        fs: FileSystemProviding,
        runner: CommandRunner,
        hardware: HardwareProfile,
        profile: Profile,
        rustOptions: RustOptions = RustOptions(),
        openGuidedPanes: Bool = false,
        allowSudo: Bool = true,
        noShellRC: Bool = false,
        enabledModules: Set<OptInModule> = [],
        backupDirectory: String = ""
    ) {
        self.fs = fs
        self.runner = runner
        self.hardware = hardware
        self.profile = profile
        self.rustOptions = rustOptions
        self.openGuidedPanes = openGuidedPanes
        self.allowSudo = allowSudo
        self.noShellRC = noShellRC
        var modules = enabledModules
        if rustOptions.enabled {
            modules.insert(.rust)
        }
        self.enabledModules = modules
        self.backupDirectory = backupDirectory
    }

    public var detectedShell: DetectedShell {
        DetectedShell.from(loginShellPath: fs.loginShellPath)
    }

    public var yolomacConfigDir: String {
        fs.expandTilde("~/.config/yolomac")
    }

    public var privateTempDir: String {
        "\(yolomacConfigDir)/tmp"
    }

    public var shellEnvFile: String {
        switch detectedShell {
        case .zsh: return "\(yolomacConfigDir)/env.zsh"
        case .bash: return "\(yolomacConfigDir)/env.sh"
        case .fish: return fs.expandTilde("~/.config/fish/conf.d/yolomac.fish")
        }
    }

    public var shellRCFile: String? {
        switch detectedShell {
        case .zsh: return fs.expandTilde("~/.zshrc")
        case .bash: return fs.expandTilde("~/.bash_profile")
        case .fish: return nil // fish auto-loads ~/.config/fish/conf.d/*.fish natively
        }
    }

    public var zshrcFile: String {
        fs.expandTilde("~/.zshrc")
    }

    public var cargoConfigFile: String {
        fs.expandTilde("~/.cargo/config.toml")
    }
}

public protocol SettingRule: Sendable {
    var metadata: SettingMetadata { get }
    func audit(context: SettingContext) -> AuditReportItem
    func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome
}

// MARK: - Shared Helpers for Rules

public enum RuleHelpers {
    /// Creates a temporary file inside a user-private `0700` directory (`~/.config/yolomac/tmp`)
    /// rather than world-writable `/tmp`, preventing symlink/TOCTOU risks before `sudo install`.
    public static func writePrivateTempFile(
        prefix: String,
        content: String,
        context: SettingContext
    ) throws -> String {
        try context.fs.createDirectory(atPath: context.privateTempDir, posixPermissions: 0o700)
        let path = "\(context.privateTempDir)/\(prefix)-\(UUID().uuidString)"
        try context.fs.writeString(content, toPath: path, posixPermissions: 0o600)
        return path
    }

    public static func snapshotFileForRevert(
        ruleID: String,
        path: String,
        context: SettingContext,
        records: inout [RevertRecord],
        summary: String
    ) throws {
        if records.contains(where: { $0.kind == .restoreFile && $0.payload["path"] == path }) {
            return
        }
        let existed = context.fs.fileExists(atPath: path)
        var payload: [String: String] = [
            "path": path,
            "existed": existed ? "true" : "false",
        ]
        if existed {
            let safeName = path
                .replacingOccurrences(of: "/", with: "__")
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            let backupPath = "\(context.backupDirectory)/\(safeName).bak"
            let data = try context.fs.readData(atPath: path)
            try context.fs.writeData(data, toPath: backupPath)
            payload["backupPath"] = backupPath
        }
        records.append(RevertRecord(
            ruleID: ruleID,
            kind: .restoreFile,
            summary: summary,
            payload: payload
        ))
    }

    /// Converts simple POSIX `export KEY="VALUE"` lines into fish `set -gx KEY "VALUE"` when shell == .fish.
    public static func renderShellBody(posixLines: String, for shell: DetectedShell) -> String {
        guard shell == .fish else { return posixLines }
        return posixLines.components(separatedBy: .newlines).map { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export "), let eqIdx = line.firstIndex(of: "=") {
                let key = String(line[line.index(line.startIndex, offsetBy: 7)..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                return "set -gx \(key) \(val)"
            }
            if line.hasPrefix("ulimit -n ") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 3 {
                    return "ulimit -n \(parts[2]) 2>/dev/null; or true"
                }
            }
            return raw
        }.joined(separator: "\n")
    }

    /// Updates a named section in `~/.config/yolomac/env.{zsh,sh}` (or fish conf.d)
    /// and hooks `~/.zshrc` / `~/.bash_profile` unless `context.noShellRC` is set.
    public static func upsertShellEnvSection(
        ruleID: String,
        section: String,
        body: String,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) throws -> Bool {
        let shell = context.detectedShell
        let formattedBody = renderShellBody(posixLines: body, for: shell)
        let envFile = context.shellEnvFile

        let existingEnv = (try? context.fs.readString(atPath: envFile)) ?? """
        # Managed by yolomac — safe to inspect, reverted via `yolomac revert`
        """
        let updatedEnv = ManagedBlock.upsert(section: section, body: formattedBody, in: existingEnv)
        let envChanged = updatedEnv != existingEnv || !context.fs.fileExists(atPath: envFile)

        var rcChanged = false
        var updatedRC = ""
        if !context.noShellRC, let rcFile = context.shellRCFile {
            let existingRC = (try? context.fs.readString(atPath: rcFile)) ?? ""
            let envRel = shell == .bash ? "$HOME/.config/yolomac/env.sh" : "$HOME/.config/yolomac/env.zsh"
            let hookBody = """
            # Load yolomac developer environment settings
            [ -f "\(envRel)" ] && . "\(envRel)"
            """
            updatedRC = ManagedBlock.upsert(section: "shell", body: hookBody, in: existingRC)
            rcChanged = updatedRC != existingRC || !context.fs.fileExists(atPath: rcFile)
        }

        guard envChanged || rcChanged else {
            return false
        }

        if dryRun {
            return true
        }

        if envChanged {
            try snapshotFileForRevert(
                ruleID: ruleID,
                path: envFile,
                context: context,
                records: &records,
                summary: "Restore \(envFile)"
            )
            try context.fs.writeString(updatedEnv, toPath: envFile)
        }
        if rcChanged, let rcFile = context.shellRCFile {
            try snapshotFileForRevert(
                ruleID: ruleID,
                path: rcFile,
                context: context,
                records: &records,
                summary: "Restore \(rcFile)"
            )
            try context.fs.writeString(updatedRC, toPath: rcFile)
        }
        return true
    }

    public static func shellEnvContains(section: String, expectedSubstring: String, context: SettingContext) -> Bool {
        guard let env = try? context.fs.readString(atPath: context.shellEnvFile) else {
            return false
        }
        guard ManagedBlock.contains(section: section, in: env) && env.contains(expectedSubstring) else {
            return false
        }
        if context.noShellRC || context.shellRCFile == nil {
            return true
        }
        if let rcFile = context.shellRCFile,
           let rc = try? context.fs.readString(atPath: rcFile) {
            return ManagedBlock.contains(section: "shell", in: rc)
        }
        return false
    }

    /// Checks whether an environment setting is already active either in the live process environment,
    /// modular `~/.config/zsh/conf.d/*.zsh`, `~/.config/fish/conf.d/*.fish`, or yolomac's managed shell env.
    public static func isEnvConfigured(
        varName: String,
        expectedSubstring: String,
        section: String,
        context: SettingContext
    ) -> Bool {
        if let live = context.fs.environmentVariable(varName), live.contains(expectedSubstring) {
            return true
        }
        if shellEnvContains(section: section, expectedSubstring: expectedSubstring, context: context) {
            return true
        }
        let zshConfD = context.fs.expandTilde("~/.config/zsh/conf.d")
        for file in context.fs.listDirectory(atPath: zshConfD) where file.hasSuffix(".zsh") {
            if let text = try? context.fs.readString(atPath: "\(zshConfD)/\(file)"),
               text.contains(varName) && text.contains(expectedSubstring) {
                return true
            }
        }
        let fishConfD = context.fs.expandTilde("~/.config/fish/conf.d")
        for file in context.fs.listDirectory(atPath: fishConfD) where file.hasSuffix(".fish") {
            if let text = try? context.fs.readString(atPath: "\(fishConfD)/\(file)"),
               text.contains(varName) && text.contains(expectedSubstring) {
                return true
            }
        }
        return false
    }

    public static func readDefault(domain: String, key: String, runner: CommandRunner) -> String? {
        let res = runner.run("/usr/bin/defaults", ["read", domain, key])
        guard res.succeeded else { return nil }
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func writeDefaultBool(
        ruleID: String,
        domain: String,
        key: String,
        value: Bool,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        let prior = readDefault(domain: domain, key: key, runner: context.runner)
        if !dryRun {
            records.append(RevertRecord(
                ruleID: ruleID,
                kind: .defaultsRestore,
                summary: "Restore defaults \(domain) \(key)",
                payload: [
                    "domain": domain,
                    "key": key,
                    "type": "bool",
                    "prior": prior ?? "__ABSENT__",
                ]
            ))
            return context.runner.run("/usr/bin/defaults", ["write", domain, key, "-bool", value ? "true" : "false"])
        }
        return CommandResult(exitCode: 0, stdout: "", stderr: "")
    }

    public static func writeDefaultString(
        ruleID: String,
        domain: String,
        key: String,
        value: String,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        let prior = readDefault(domain: domain, key: key, runner: context.runner)
        if !dryRun {
            records.append(RevertRecord(
                ruleID: ruleID,
                kind: .defaultsRestore,
                summary: "Restore defaults \(domain) \(key)",
                payload: [
                    "domain": domain,
                    "key": key,
                    "type": "string",
                    "prior": prior ?? "__ABSENT__",
                ]
            ))
            return context.runner.run("/usr/bin/defaults", ["write", domain, key, "-string", value])
        }
        return CommandResult(exitCode: 0, stdout: "", stderr: "")
    }

    public static func openSystemSettingsURL(_ url: String, context: SettingContext, dryRun: Bool) {
        guard context.openGuidedPanes && !dryRun else { return }
        _ = context.runner.run("/usr/bin/open", [url])
    }
}
