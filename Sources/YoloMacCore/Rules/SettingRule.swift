import Foundation

public struct SettingContext: Sendable {
    public let fs: FileSystemProviding
    public let runner: CommandRunner
    public let hardware: HardwareProfile
    public let profile: Profile
    public let rustOptions: RustOptions
    public let openGuidedPanes: Bool
    public let allowSudo: Bool
    public let explicitOptIns: Set<String>
    public let backupDirectory: String

    public init(
        fs: FileSystemProviding,
        runner: CommandRunner,
        hardware: HardwareProfile,
        profile: Profile,
        rustOptions: RustOptions = RustOptions(),
        openGuidedPanes: Bool = false,
        allowSudo: Bool = true,
        explicitOptIns: Set<String> = [],
        backupDirectory: String = ""
    ) {
        self.fs = fs
        self.runner = runner
        self.hardware = hardware
        self.profile = profile
        self.rustOptions = rustOptions
        self.openGuidedPanes = openGuidedPanes
        self.allowSudo = allowSudo
        self.explicitOptIns = explicitOptIns
        self.backupDirectory = backupDirectory
    }

    public var yolomacConfigDir: String {
        fs.expandTilde("~/.config/yolomac")
    }

    public var shellEnvFile: String {
        "\(yolomacConfigDir)/env.zsh"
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
    public static func snapshotFileForRevert(
        ruleID: String,
        path: String,
        context: SettingContext,
        records: inout [RevertRecord],
        summary: String
    ) throws {
        // Avoid duplicate snapshot of the same path within one receipt.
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

    /// Updates a named section in `~/.config/yolomac/env.zsh` and ensures `~/.zshrc` sources it.
    public static func upsertShellEnvSection(
        ruleID: String,
        section: String,
        body: String,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) throws -> Bool {
        let existingEnv = (try? context.fs.readString(atPath: context.shellEnvFile)) ?? """
        # Managed by yolomac — safe to inspect, reverted via `yolomac revert`
        """
        let updatedEnv = ManagedBlock.upsert(section: section, body: body, in: existingEnv)

        let existingZshrc = (try? context.fs.readString(atPath: context.zshrcFile)) ?? ""
        let hookBody = """
        # Load yolomac developer environment settings
        [[ -f "$HOME/.config/yolomac/env.zsh" ]] && source "$HOME/.config/yolomac/env.zsh"
        """
        let updatedZshrc = ManagedBlock.upsert(section: "shell", body: hookBody, in: existingZshrc)

        let envChanged = updatedEnv != existingEnv || !context.fs.fileExists(atPath: context.shellEnvFile)
        let zshrcChanged = updatedZshrc != existingZshrc || !context.fs.fileExists(atPath: context.zshrcFile)

        guard envChanged || zshrcChanged else {
            return false
        }

        if dryRun {
            return true
        }

        if envChanged {
            try snapshotFileForRevert(
                ruleID: ruleID,
                path: context.shellEnvFile,
                context: context,
                records: &records,
                summary: "Restore ~/.config/yolomac/env.zsh"
            )
            try context.fs.writeString(updatedEnv, toPath: context.shellEnvFile)
        }
        if zshrcChanged {
            try snapshotFileForRevert(
                ruleID: ruleID,
                path: context.zshrcFile,
                context: context,
                records: &records,
                summary: "Restore ~/.zshrc"
            )
            try context.fs.writeString(updatedZshrc, toPath: context.zshrcFile)
        }
        return true
    }

    public static func shellEnvContains(section: String, expectedSubstring: String, context: SettingContext) -> Bool {
        guard let env = try? context.fs.readString(atPath: context.shellEnvFile),
              let zshrc = try? context.fs.readString(atPath: context.zshrcFile) else {
            return false
        }
        return ManagedBlock.contains(section: section, in: env)
            && env.contains(expectedSubstring)
            && ManagedBlock.contains(section: "shell", in: zshrc)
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
