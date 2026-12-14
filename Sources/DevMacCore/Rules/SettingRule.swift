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

public enum DefaultsReadResult: Sendable, Equatable {
    case present(String)
    case absent
    case unreadable(String)
}

public struct SettingContext: Sendable {
    public let fs: FileSystemProviding
    public let runner: CommandRunner
    public let hardware: HardwareProfile
    public let profile: Profile
    public let role: HostRole
    public let preset: Preset?
    public let externalVolumePath: String?
    public let gpuWiredLimitGiB: Int?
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
        role: HostRole = .laptop,
        preset: Preset? = nil,
        externalVolumePath: String? = nil,
        gpuWiredLimitGiB: Int? = nil,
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
        self.role = role
        self.preset = preset

        let resolvedExt = externalVolumePath ?? rustOptions.externalVolumePath
        self.externalVolumePath = resolvedExt
        self.gpuWiredLimitGiB = gpuWiredLimitGiB

        var mergedRust = rustOptions
        if mergedRust.externalVolumePath == nil, let resolvedExt {
            mergedRust.externalVolumePath = resolvedExt
        }
        self.rustOptions = mergedRust

        self.openGuidedPanes = openGuidedPanes
        self.allowSudo = allowSudo
        self.noShellRC = noShellRC

        var modules = enabledModules.subtracting(HostRole.allRoleModules).union(role.impliedModules)
        // Preserve explicit workstation/headless only if caller passed them directly with default .laptop role (e.g. unit tests)
        if role == .laptop {
            modules.formUnion(enabledModules.intersection(HostRole.allRoleModules))
        }
        if resolvedExt != nil {
            modules.insert(.extVolume)
        }
        if mergedRust.enabled {
            modules.insert(.rust)
        }
        self.enabledModules = modules
        self.backupDirectory = backupDirectory
    }

    public var detectedShell: DetectedShell {
        DetectedShell.from(loginShellPath: fs.loginShellPath)
    }

    public var devmacConfigDir: String {
        fs.expandTilde("~/.config/devmac")
    }

    public var privateTempDir: String {
        "\(devmacConfigDir)/tmp"
    }

    public var shellEnvFile: String {
        switch detectedShell {
        case .zsh: return "\(devmacConfigDir)/env.zsh"
        case .bash: return "\(devmacConfigDir)/env.sh"
        case .fish: return fs.expandTilde("~/.config/fish/conf.d/devmac.fish")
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

    public var localBuildRoot: String {
        fs.expandTilde("~/DevBuild.noindex")
    }

    /// Preferred cache root (external APFS volume if configured, else local Spotlight-excluded ~/DevBuild.noindex/cache).
    public var preferredCacheRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-cache.noindex"
        }
        return "\(localBuildRoot)/cache"
    }

    /// Preferred build root (external APFS volume if configured, else local ~/DevBuild.noindex).
    public var preferredBuildRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-build.noindex"
        }
        return localBuildRoot
    }

    /// Preferred model weight root (external APFS volume if configured, else local ~/DevBuild.noindex/models).
    public var preferredModelsRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-models.noindex"
        }
        return "\(localBuildRoot)/models"
    }

    /// Preferred agent worktrees root (external APFS volume if configured, else ~/Worktrees.noindex).
    public var preferredWorktreesRoot: String {
        if let ext = externalVolumePath {
            return "\(ext)/devmac-worktrees.noindex"
        }
        return fs.expandTilde("~/Worktrees.noindex")
    }
}

public protocol SettingRule: Sendable {
    var metadata: SettingMetadata { get }
    func audit(context: SettingContext) -> AuditReportItem
    func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome
}

// MARK: - Shared Helpers for Rules

public enum RuleHelpers {
    /// Escapes a literal string for safe inclusion inside POSIX double quotes (`"..."`).
    public static func shellDoubleQuoted(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            switch ch {
            case "\\", "\"", "$", "`":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return "\"\(out)\""
    }

    /// Escapes a literal string for safe inclusion inside POSIX single quotes (`'...'`).
    public static func shellSingleQuoted(_ raw: String) -> String {
        let escaped = raw.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Escapes a literal string for safe inclusion inside Fish single quotes (`'...'`).
    /// In Fish, only `\` and `'` are special inside single quotes.
    public static func fishSingleQuoted(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            if ch == "\\" || ch == "'" {
                out.append("\\")
            }
            out.append(ch)
        }
        return "'\(out)'"
    }

    /// Escapes a string as a valid TOML basic string literal (`"..."`).
    public static func tomlBasicString(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            switch ch {
            case "\\": out.append("\\\\")
            case "\"": out.append("\\\"")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            default: out.append(ch)
            }
        }
        return "\"\(out)\""
    }

    /// Serializes a property list dictionary cleanly via `PropertyListSerialization` (prevents XML injection/malformed entities).
    public static func encodeXMLPlist(_ dictionary: [String: Any]) throws -> String {
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
        guard let str = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "DevMacCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed encoding XML plist as UTF-8."])
        }
        return str
    }

    /// Creates a temporary file inside a user-private `0700` directory (`~/.config/devmac/tmp`)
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

    /// Stages arbitrary bytes inside the user-private `0700` directory (`~/.config/devmac/tmp`).
    public static func writePrivateTempData(
        prefix: String,
        data: Data,
        fs: FileSystemProviding
    ) throws -> String {
        let tmpDir = fs.expandTilde("~/.config/devmac/tmp")
        try fs.createDirectory(atPath: tmpDir, posixPermissions: 0o700)
        let path = "\(tmpDir)/\(prefix)-\(UUID().uuidString)"
        try fs.writeData(data, toPath: path)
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

    /// Renders a mount-aware shell block that uses `externalRoot` when mounted and silently falls back
    /// to `localFallbackRoot` when unplugged. Uses literal quoting for spaces/special chars and declares
    /// Fish variables in the outer scope (avoiding `if`-block scope loss).
    public static func renderMountAwareEnv(
        rootVarName: String,
        externalRoot: String?,
        localFallbackRoot: String,
        exports: [(key: String, subpath: String?)],
        extraStaticExports: [(key: String, value: String)] = [],
        for shell: DetectedShell
    ) -> String {
        var lines: [String] = []
        switch shell {
        case .zsh, .bash:
            let localLit = shellSingleQuoted(localFallbackRoot)
            if let ext = externalRoot {
                let extLit = shellSingleQuoted(ext)
                lines.append("if [ -d \(extLit) ]; then")
                lines.append("  \(rootVarName)=\(extLit)")
                lines.append("else")
                lines.append("  \(rootVarName)=\(localLit)")
                lines.append("fi")
            } else {
                lines.append("\(rootVarName)=\(localLit)")
            }
            for item in exports {
                if let sub = item.subpath, !sub.isEmpty {
                    let subEsc = shellDoubleQuoted(sub).dropFirst().dropLast()
                    lines.append("export \(item.key)=\"${\(rootVarName)}/\(subEsc)\"")
                } else {
                    lines.append("export \(item.key)=\"${\(rootVarName)}\"")
                }
            }
            for item in extraStaticExports {
                lines.append("export \(item.key)=\(shellSingleQuoted(item.value))")
            }
        case .fish:
            let localLit = fishSingleQuoted(localFallbackRoot)
            // Declare in outer scope BEFORE conditional so `set` inside `if ... end` persists after `end`!
            lines.append("set -l \(rootVarName) \(localLit)")
            if let ext = externalRoot {
                let extLit = fishSingleQuoted(ext)
                lines.append("if test -d \(extLit)")
                lines.append("  set \(rootVarName) \(extLit)")
                lines.append("end")
            }
            for item in exports {
                if let sub = item.subpath, !sub.isEmpty {
                    lines.append("set -gx \(item.key) (string join '/' -- $\(rootVarName) \(fishSingleQuoted(sub)))")
                } else {
                    lines.append("set -gx \(item.key) $\(rootVarName)")
                }
            }
            for item in extraStaticExports {
                lines.append("set -gx \(item.key) \(fishSingleQuoted(item.value))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Updates a named section in `~/.config/devmac/env.{zsh,sh}` (or fish conf.d)
    /// and hooks `~/.zshrc` / `~/.bash_profile` unless `context.noShellRC` is set.
    public static func upsertShellEnvSection(
        ruleID: String,
        section: String,
        body: String,
        preFormatted: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) throws -> Bool {
        let shell = context.detectedShell
        let formattedBody = preFormatted ? body : renderShellBody(posixLines: body, for: shell)
        let envFile = context.shellEnvFile

        let existingEnv = (try? context.fs.readString(atPath: envFile)) ?? """
        # Managed by devmac — safe to inspect, reverted via `devmac revert`
        """
        let updatedEnv = ManagedBlock.upsert(section: section, body: formattedBody, in: existingEnv)
        let envChanged = updatedEnv != existingEnv || !context.fs.fileExists(atPath: envFile)

        var rcChanged = false
        var updatedRC = ""
        if !context.noShellRC, let rcFile = context.shellRCFile {
            let existingRC = (try? context.fs.readString(atPath: rcFile)) ?? ""
            let envRel = shell == .bash ? "$HOME/.config/devmac/env.sh" : "$HOME/.config/devmac/env.zsh"
            let hookBody = """
            # Load devmac developer environment settings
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

    /// Checks strictly inside the named managed section of `context.shellEnvFile` (never matches unrelated sections).
    public static func shellEnvContains(section: String, expectedSubstring: String, context: SettingContext) -> Bool {
        guard let env = try? context.fs.readString(atPath: context.shellEnvFile),
              let sectionBody = ManagedBlock.extract(section: section, from: env) else {
            return false
        }
        guard sectionBody.contains(expectedSubstring) else {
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
    /// modular `~/.config/zsh/conf.d/*.zsh`, `~/.config/fish/conf.d/*.fish`, or devmac's named managed section.
    public static func isEnvConfigured(
        varName: String,
        expectedSubstring: String,
        section: String,
        context: SettingContext
    ) -> Bool {
        if let live = context.fs.environmentVariable(varName), live.contains(expectedSubstring) {
            return true
        }
        if shellEnvContains(section: section, expectedSubstring: varName, context: context),
           shellEnvContains(section: section, expectedSubstring: expectedSubstring, context: context) {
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

    /// Reads the persisted per-user Go env file (`go env GOENV`) rather than effective defaults or shell env vars.
    public static func readPersistedGoEnv(key: String, goBin: String, runner: CommandRunner, fs: FileSystemProviding) -> String? {
        let goEnvPathRes = runner.run(goBin, ["env", "GOENV"])
        let goEnvPath = goEnvPathRes.succeeded
            ? goEnvPathRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            : fs.expandTilde("~/Library/Application Support/go/env")
        guard !goEnvPath.isEmpty, let content = try? fs.readString(atPath: goEnvPath) else {
            return nil
        }
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if k == key {
                return String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Resolves a usable `git` binary, respecting Xcode CLT so Apple's `/usr/bin/git` stub is never invoked without CLT.
    public static func resolveUsableGit(runner: CommandRunner) -> String? {
        guard let gitPath = runner.which("git") else { return nil }
        if gitPath == "/usr/bin/git" {
            return XcodeCLTRule.isInstalled(runner: runner) ? gitPath : nil
        }
        return gitPath
    }

    public static func readSysctl(_ key: String, runner: CommandRunner) -> String? {
        let res = runner.run("/usr/sbin/sysctl", ["-n", key])
        guard res.succeeded else { return nil }
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func inspectDefault(domain: String, key: String, runner: CommandRunner) -> DefaultsReadResult {
        let res = runner.run("/usr/bin/defaults", ["read", domain, key])
        if res.succeeded {
            return .present(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let err = res.stderr.lowercased()
        if err.contains("does not exist") || err.contains("not found") || err.contains("missing") || err.isEmpty {
            return .absent
        }
        return .unreadable(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func readDefault(domain: String, key: String, runner: CommandRunner) -> String? {
        if case .present(let val) = inspectDefault(domain: domain, key: key, runner: runner) {
            return val
        }
        return nil
    }

    private static func writeDefaultTyped(
        ruleID: String,
        domain: String,
        key: String,
        type: String,
        serializedValue: String,
        useSudo: Bool,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        if dryRun {
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let priorState = inspectDefault(domain: domain, key: key, runner: context.runner)
        if case .unreadable(let msg) = priorState {
            return CommandResult(exitCode: 1, stdout: "", stderr: "Refusing to overwrite unreadable default \(domain) \(key): \(msg)")
        }
        let priorString: String
        switch priorState {
        case .present(let v): priorString = v
        case .absent: priorString = "__ABSENT__"
        case .unreadable: priorString = "__ABSENT__"
        }

        let args = ["write", domain, key, "-\(type)", serializedValue]
        let res = useSudo
            ? context.runner.runSudo("/usr/bin/defaults", args)
            : context.runner.run("/usr/bin/defaults", args)
        if res.succeeded {
            var payload: [String: String] = [
                "domain": domain,
                "key": key,
                "type": type,
                "prior": priorString,
            ]
            if useSudo { payload["sudo"] = "true" }
            records.append(RevertRecord(
                ruleID: ruleID,
                kind: .defaultsRestore,
                summary: "Restore defaults \(domain) \(key)",
                payload: payload
            ))
        }
        return res
    }

    public static func writeDefaultBool(
        ruleID: String,
        domain: String,
        key: String,
        value: Bool,
        useSudo: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "bool",
            serializedValue: value ? "true" : "false",
            useSudo: useSudo,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func writeDefaultInt(
        ruleID: String,
        domain: String,
        key: String,
        value: Int,
        useSudo: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "int",
            serializedValue: "\(value)",
            useSudo: useSudo,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func writeDefaultFloat(
        ruleID: String,
        domain: String,
        key: String,
        value: Double,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "float",
            serializedValue: String(format: "%g", value),
            useSudo: false,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func writeDefaultString(
        ruleID: String,
        domain: String,
        key: String,
        value: String,
        useSudo: Bool = false,
        context: SettingContext,
        dryRun: Bool,
        records: inout [RevertRecord]
    ) -> CommandResult {
        writeDefaultTyped(
            ruleID: ruleID,
            domain: domain,
            key: key,
            type: "string",
            serializedValue: value,
            useSudo: useSudo,
            context: context,
            dryRun: dryRun,
            records: &records
        )
    }

    public static func openSystemSettingsURL(_ url: String, context: SettingContext, dryRun: Bool) {
        guard context.openGuidedPanes && !dryRun else { return }
        _ = context.runner.run("/usr/bin/open", [url])
    }
}
