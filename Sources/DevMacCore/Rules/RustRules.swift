import Foundation
import Darwin

public struct RustCargoConfigRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "rust.cargo-config",
        category: .rust,
        title: "Configure agentic Cargo routing, compiler cache, jobs & SSD profile",
        summary: "Configures native Cargo 1.91+ build.build-dir (or per-workspace wrapper), sccache/kache/zccache rustc-wrapper, hardware-sized concurrency caps, Cargo 1.88+ cache GC, and SSD-friendly debuginfo.",
        module: .rust,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public static func detectCargoVersion(runner: CommandRunner) -> SemanticVersion? {
        let res = runner.run("cargo", ["--version"])
        guard res.succeeded else { return nil }
        return SemanticVersion.parse(from: res.stdout)
    }

    public static func resolveRoutingMode(
        requested: RustRoutingMode,
        cargoVersion: SemanticVersion?,
        hasExternalVolume: Bool
    ) -> RustRoutingMode {
        guard hasExternalVolume || requested == .nativeBuildDir || requested == .globalTargetDir else {
            return .none
        }
        switch requested {
        case .auto:
            if let v = cargoVersion, v >= SemanticVersion(1, 91, 0) {
                return .nativeBuildDir
            }
            return .workspaceWrapper
        default:
            return requested
        }
    }

    public static func renderCargoTOML(
        context: SettingContext,
        resolvedRouting: RustRoutingMode,
        cacheWrapperPath: String?,
        cargoVersion: SemanticVersion?
    ) -> (toml: String, tables: Set<String>) {
        let plan = context.hardware.rustConcurrencyPlan(agentic: context.rustOptions.agenticConcurrency)
        let buildRoot: String
        if let ext = context.externalVolumePath {
            buildRoot = "\(ext)/devmac-build.noindex/cargo"
        } else {
            buildRoot = context.fs.expandTilde("~/DevBuild.noindex/cargo")
        }

        var lines: [String] = []
        var tables = Set<String>()

        lines.append("# Hardware-sized for \(context.hardware.performanceCores)P/\(context.hardware.efficiencyCores)E cores, \(context.hardware.memoryGiB) GiB RAM (\(context.rustOptions.agenticConcurrency ? "agentic" : "single-dev") mode)")
        lines.append("[build]")
        tables.insert("build")
        lines.append("jobs = \(plan.cargoJobs)")

        switch resolvedRouting {
        case .nativeBuildDir:
            lines.append("# Cargo 1.91+ RFC 3371: isolates per-workspace intermediates with zero lock contention across parallel agents")
            lines.append("build-dir = \(RuleHelpers.tomlBasicString("\(buildRoot)/{workspace-path-hash}"))")
        case .globalTargetDir:
            lines.append("# Single shared target dir (note: serializes concurrent Cargo builds across workspaces)")
            lines.append("target-dir = \(RuleHelpers.tomlBasicString("\(buildRoot)/shared-target"))")
        case .workspaceWrapper, .none, .auto:
            break
        }

        if let wrapper = cacheWrapperPath {
            lines.append("rustc-wrapper = \(RuleHelpers.tomlBasicString(wrapper))")
        }

        if cargoVersion == nil || cargoVersion! >= SemanticVersion(1, 88, 0) {
            lines.append("")
            lines.append("[cache]")
            tables.insert("cache")
            lines.append("auto-clean-frequency = \"1 day\"")
        }

        lines.append("")
        lines.append("[env]")
        tables.insert("env")
        lines.append("RUST_TEST_THREADS = { value = \"\(plan.testThreads)\", force = false }")
        lines.append("NEXTEST_TEST_THREADS = { value = \"\(plan.testThreads)\", force = false }")
        lines.append("RAYON_NUM_THREADS = { value = \"\(plan.rayonThreads)\", force = false }")
        lines.append("CMAKE_BUILD_PARALLEL_LEVEL = { value = \"\(plan.cmakeParallel)\", force = false }")
        if context.rustOptions.ephemeralNonIncremental {
            lines.append("CARGO_INCREMENTAL = { value = \"0\", force = false }")
        }

        if context.rustOptions.ssdFriendlyDebugProfile {
            lines.append("")
            lines.append("[profile.dev]")
            tables.insert("profile.dev")
            lines.append("split-debuginfo = \"unpacked\"")
            lines.append("debug = \"line-tables-only\"")
            lines.append("")
            lines.append("[profile.dev.package.\"*\"]")
            tables.insert("profile.dev.package.\"*\"")
            lines.append("debug = false")
        }

        return (lines.joined(separator: "\n"), tables)
    }

    public static func renderWorkspaceWrapperScript(externalVolumePath: String) -> String {
        let quotedExt = RuleHelpers.shellSingleQuoted(externalVolumePath)
        return """
        #!/usr/bin/env bash
        # Managed by devmac — per-workspace external target routing for Cargo < 1.91
        set -euo pipefail
        EXT_VOL=\(quotedExt)
        REAL_CARGO="${DEVMAC_REAL_CARGO:-$(PATH="${PATH#"$HOME/.local/bin:"}" command -v cargo)}"
        if [[ -z "${CARGO_TARGET_DIR:-}" && -d "$EXT_VOL" ]]; then
          ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
          SLUG="$(basename "$ROOT" | tr -cd 'A-Za-z0-9._-')"
          HASH="$(printf '%s' "$ROOT" | /usr/bin/shasum -a 256 | cut -c1-12)"
          export CARGO_TARGET_DIR="$EXT_VOL/devmac-build.noindex/${SLUG}-${HASH}/target"
          mkdir -p "$CARGO_TARGET_DIR"
        elif [[ ! -d "$EXT_VOL" ]]; then
          echo "[devmac-cargo] Warning: external volume $EXT_VOL not mounted; using local target/" >&2
        fi
        exec "$REAL_CARGO" "$@"
        """
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.rustOptions.enabled else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Optional Rust module not enabled (pass --rust to include).")
        }
        let existing: String
        switch RuleHelpers.inspectExistingUTF8(atPath: context.cargoConfigFile, fs: context.fs) {
        case .absent: existing = ""
        case .content(let text): existing = text
        case .unreadable(let err):
            return AuditReportItem(metadata: metadata, status: .error, detail: err)
        }
        do {
            try ManagedBlock.validate(section: "rust", in: existing)
        } catch {
            return AuditReportItem(metadata: metadata, status: .error, detail: "\(context.cargoConfigFile): \(error.localizedDescription)")
        }
        let cargoVer = Self.detectCargoVersion(runner: context.runner)
        let resolved = Self.resolveRoutingMode(
            requested: context.rustOptions.routingMode,
            cargoVersion: cargoVer,
            hasExternalVolume: context.rustOptions.externalVolumePath != nil
        )
        let cacheWrapperPath = context.rustOptions.cacheBackend.binaryName.flatMap { context.runner.which($0) }
        let rendered = Self.renderCargoTOML(
            context: context,
            resolvedRouting: resolved,
            cacheWrapperPath: cacheWrapperPath,
            cargoVersion: cargoVer
        )
        let plan = context.hardware.rustConcurrencyPlan(agentic: context.rustOptions.agenticConcurrency)
        let tomlScan = ManagedBlock.scanExternalTOML(in: existing, ignoringSection: "rust")
        if tomlScan.hasUnterminatedStructure {
            return AuditReportItem(
                metadata: metadata,
                status: .error,
                detail: "\(context.cargoConfigFile) contains an unterminated multiline array, inline table, or string literal; refusing to modify.",
                remediation: "Fix syntax errors in \(context.cargoConfigFile) before applying Rust settings."
            )
        }
        let renderedScan = ManagedBlock.scanExternalTOML(in: rendered.toml, ignoringSection: "__none__")
        let conflicts = tomlScan.conflicts(withGenerated: renderedScan)

        if let currentSection = ManagedBlock.extract(section: "rust", from: existing) {
            let expectedSection = rendered.toml.trimmingCharacters(in: .whitespacesAndNewlines)
            let wrapperOK: Bool
            if resolved == .workspaceWrapper, let ext = context.rustOptions.externalVolumePath {
                let wrapperPath = context.fs.expandTilde("~/.local/bin/devmac-cargo")
                wrapperOK = (try? context.fs.readString(atPath: wrapperPath)) == (Self.renderWorkspaceWrapperScript(externalVolumePath: ext) + "\n")
            } else {
                wrapperOK = true
            }
            if currentSection == expectedSection && conflicts.isEmpty && wrapperOK {
                return AuditReportItem(metadata: metadata, status: .configured, detail: "Managed devmac Rust block is active and up to date in \(context.cargoConfigFile).")
            }
            if !conflicts.isEmpty {
                return AuditReportItem(
                    metadata: metadata,
                    status: .warning,
                    detail: "Existing \(context.cargoConfigFile) defines conflicting TOML tables (\(conflicts.joined(separator: ", "))) alongside devmac block.",
                    remediation: "Reconcile the conflicting tables manually using ~/.config/devmac/cargo-recommended.toml."
                )
            }
            return AuditReportItem(
                metadata: metadata,
                status: .needsAction,
                detail: "Managed devmac Rust block in \(context.cargoConfigFile) differs from current options (routing=\(resolved.rawValue), jobs=\(plan.cargoJobs), cache=\(context.rustOptions.cacheBackend.rawValue)).",
                remediation: "Run `devmac apply --rust` to update."
            )
        }
        if !conflicts.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Existing \(context.cargoConfigFile) defines custom TOML tables (\(conflicts.joined(separator: ", "))). Plan: routing=\(resolved.rawValue), jobs=\(plan.cargoJobs), cache=\(context.rustOptions.cacheBackend.rawValue).",
                remediation: "Run `devmac apply --rust` to emit a non-destructive snippet at ~/.config/devmac/cargo-recommended.toml and merge the desired keys manually."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Not configured yet. Plan: routing=\(resolved.rawValue), jobs=\(plan.cargoJobs), test_threads=\(plan.testThreads), cache=\(context.rustOptions.cacheBackend.rawValue).",
            remediation: "Run `devmac apply --rust`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard context.rustOptions.enabled else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Optional Rust module not enabled.")
        }
        if let ext = context.rustOptions.externalVolumePath {
            if case .rejected(let reason, _) = VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
            }
        }

        let existing: String
        switch RuleHelpers.inspectExistingUTF8(atPath: context.cargoConfigFile, fs: context.fs) {
        case .absent: existing = ""
        case .content(let text): existing = text
        case .unreadable(let err):
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: err)
        }

        let cargoVer = Self.detectCargoVersion(runner: context.runner)
        let resolvedRouting = Self.resolveRoutingMode(
            requested: context.rustOptions.routingMode,
            cargoVersion: cargoVer,
            hasExternalVolume: context.rustOptions.externalVolumePath != nil
        )

        var cacheWrapperPath: String? = nil
        var cacheMissingNote: String? = nil
        if let binName = context.rustOptions.cacheBackend.binaryName {
            if let found = context.runner.which(binName) {
                cacheWrapperPath = found
            } else {
                cacheMissingNote = "\(binName) is not installed yet — omitted rustc-wrapper so Cargo won't fail (install via: \(context.rustOptions.cacheBackend.installHint), then re-run `devmac apply --rust`)."
            }
        }

        let rendered = Self.renderCargoTOML(
            context: context,
            resolvedRouting: resolvedRouting,
            cacheWrapperPath: cacheWrapperPath,
            cargoVersion: cargoVer
        )

        let tomlScan = ManagedBlock.scanExternalTOML(in: existing, ignoringSection: "rust")
        if tomlScan.hasUnterminatedStructure {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .failed,
                detail: "\(context.cargoConfigFile) contains an unterminated multiline array, inline table, or string literal; refusing to modify."
            )
        }
        let renderedScan = ManagedBlock.scanExternalTOML(in: rendered.toml, ignoringSection: "__none__")
        let conflicts = tomlScan.conflicts(withGenerated: renderedScan)

        var cmds: [String] = []

        if !conflicts.isEmpty {
            let recommendedPath = "\(context.devmacConfigDir)/cargo-recommended.toml"
            let snippet = ManagedBlock.upsert(section: "rust", body: rendered.toml, in: "")
            cmds.append("Write recommended Cargo snippet to \(recommendedPath)")
            if dryRun {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .warning,
                    detail: "Existing \(context.cargoConfigFile) already defines [\(conflicts.joined(separator: "], ["))]. Would leave your Cargo config untouched and write a non-destructive snippet to \(recommendedPath) to merge manually.",
                    commands: cmds
                )
            }
            do {
                let existingSnippet = try? context.fs.readString(atPath: recommendedPath)
                if existingSnippet != snippet {
                    try RuleHelpers.writeManagedFile(
                        ruleID: metadata.id,
                        path: recommendedPath,
                        content: snippet,
                        summary: "Restore or remove recommended Cargo snippet",
                        context: context,
                        records: &records
                    )
                }
                let note = cacheMissingNote.map { " \($0)" } ?? ""
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .warning,
                    detail: "Preserved your existing \(context.cargoConfigFile) (conflicting tables: \(conflicts.joined(separator: ", "))). Wrote ready-to-merge config to \(recommendedPath) — merge only the keys you want.\(note)",
                    commands: cmds
                )
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }
        }

        let updatedConfig: String
        do {
            updatedConfig = try ManagedBlock.safeUpsert(section: "rust", body: rendered.toml, in: existing)
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "\(context.cargoConfigFile): \(error.localizedDescription)")
        }

        let wrapperPath = context.fs.expandTilde("~/.local/bin/devmac-cargo")
        let expectedWrapper: String? = (resolvedRouting == .workspaceWrapper)
            ? context.rustOptions.externalVolumePath.map { Self.renderWorkspaceWrapperScript(externalVolumePath: $0) + "\n" }
            : nil
        let existingWrapper = try? context.fs.readString(atPath: wrapperPath)
        let configNeedsWrite = updatedConfig != existing
        let wrapperNeedsWrite = expectedWrapper != nil && existingWrapper != expectedWrapper

        if !configNeedsWrite && !wrapperNeedsWrite {
            let note = cacheMissingNote.map { " Note: \($0)" } ?? ""
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .alreadyConfigured,
                detail: "Managed Rust config in \(context.cargoConfigFile) is already up to date.\(note)"
            )
        }

        if configNeedsWrite {
            cmds.append("Update managed block in \(context.cargoConfigFile) (routing=\(resolvedRouting.rawValue))")
        }
        if wrapperNeedsWrite {
            cmds.append("Install per-workspace wrapper at \(wrapperPath)")
        }

        if dryRun {
            let note = cacheMissingNote.map { " Note: \($0)" } ?? ""
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would write managed Rust config (routing=\(resolvedRouting.rawValue), cache=\(cacheWrapperPath ?? "none")).\(note)",
                commands: cmds
            )
        }

        do {
            if configNeedsWrite {
                try RuleHelpers.writeManagedFile(
                    ruleID: metadata.id,
                    path: context.cargoConfigFile,
                    content: updatedConfig,
                    managedSection: "rust",
                    summary: "Restore \(context.cargoConfigFile)",
                    context: context,
                    records: &records
                )
            }

            if wrapperNeedsWrite, let wrapperContent = expectedWrapper {
                try RuleHelpers.writeManagedFile(
                    ruleID: metadata.id,
                    path: wrapperPath,
                    content: wrapperContent,
                    posixPermissions: 0o755,
                    summary: "Restore ~/.local/bin/devmac-cargo",
                    context: context,
                    records: &records
                )
            }

            let note = cacheMissingNote.map { " Note: \($0)" } ?? ""
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Updated \(context.cargoConfigFile) (routing=\(resolvedRouting.rawValue), cache=\(cacheWrapperPath ?? "none")).\(note)",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct RustCacheEnvAndDaemonRule: SettingRule {
    public static let sccacheAgentLabel = "dev.devmac.sccache-server"
    public static let sccacheAgentRelPath = "~/Library/LaunchAgents/dev.devmac.sccache-server.plist"

    public let metadata = SettingMetadata(
        id: "rust.cache-env",
        category: .rust,
        title: "Configure Rust cache environment & stable-TMPDIR sccache LaunchAgent",
        summary: "Routes compiler cache storage to the external APFS SSD (or ~/DevBuild.noindex) and keeps sccache's server anchored to a stable host TMPDIR so sandboxed agents never poison it.",
        module: .rust,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    public static func renderSccacheAgentPlist(
        sccacheBinary: String,
        cacheDir: String,
        cacheSizeGiB: Int,
        privateTmpDir: String,
        baseDirs: String? = nil
    ) -> String {
        var env: [String: String] = [
            "TMPDIR": privateTmpDir,
            "SCCACHE_DIR": cacheDir,
            "SCCACHE_CACHE_SIZE": "\(cacheSizeGiB)G",
            "SCCACHE_IDLE_TIMEOUT": "0",
        ]
        if let base = baseDirs, !base.isEmpty {
            env["SCCACHE_BASEDIRS"] = base
        }
        let dict: [String: Any] = [
            "Label": sccacheAgentLabel,
            "ProgramArguments": [sccacheBinary, "--start-server"],
            "EnvironmentVariables": env,
            "RunAtLoad": true,
        ]
        return (try? RuleHelpers.encodeXMLPlist(dict)) ?? ""
    }

    /// Reads `size = <bytes>` strictly inside `[cache.disk]` (or root `cache.disk.size`) from
    /// `~/Library/Application Support/Mozilla.sccache/config`, stripping TOML comments outside quotes (R6-29).
    public static func readMozillaSccacheConfigSizeBytes(fs: FileSystemProviding) -> Int64? {
        let configPath = fs.expandTilde("~/Library/Application Support/Mozilla.sccache/config")
        guard let content = try? fs.readString(atPath: configPath) else { return nil }
        var currentTable: String? = nil
        for rawLine in content.components(separatedBy: .newlines) {
            let clean = ManagedBlock.stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            if let header = ManagedBlock.parseTOMLTableHeader(rawLine) {
                currentTable = header
                continue
            }
            if let eq = clean.firstIndex(of: "=") {
                let lhs = String(clean[..<eq]).trimmingCharacters(in: .whitespaces)
                let rhs = String(clean[clean.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                let isDiskSize = (currentTable == "cache.disk" && lhs == "size")
                    || (currentTable == nil && lhs == "cache.disk.size")
                if isDiskSize, let bytes = Int64(rhs) {
                    return bytes
                }
            }
        }
        return nil
    }

    private func computeCacheRootAndSize(context: SettingContext) -> (cacheDir: String, localFallback: String, externalRoot: String?, sizeGiB: Int) {
        let backendName = context.rustOptions.cacheBackend.rawValue
        let localDir = context.fs.expandTilde("~/DevBuild.noindex/cache/\(backendName)")
        if let ext = context.externalVolumePath {
            let vol = VolumeInspector.inspectVolume(atPath: ext, runner: context.runner, fs: context.fs)
            let size = context.rustOptions.cacheSizeGiB ?? vol?.recommendedCacheGiB ?? 32
            let extDir = "\(ext)/devmac-cache.noindex/\(backendName)"
            return (extDir, localDir, "\(ext)/devmac-cache.noindex", size)
        }
        return (localDir, localDir, nil, context.rustOptions.cacheSizeGiB ?? 20)
    }

    private func resolvedBaseDirs(fs: FileSystemProviding) -> String? {
        var seen = Set<String>()
        var canonical: [String] = []
        for root in AppDetector.detectWorkspaceRoots(fs: fs) {
            let resolved = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            if seen.insert(resolved).inserted {
                canonical.append(resolved)
            }
        }
        // On Unix/macOS, sccache parses SCCACHE_BASEDIRS via std::env::split_paths (colon-delimited).
        return canonical.isEmpty ? nil : canonical.joined(separator: ":")
    }

    private func renderEnvBody(context: SettingContext, extRoot: String?, sizeGiB: Int, baseDirs: String?) -> String? {
        let backendName = context.rustOptions.cacheBackend.rawValue
        let localCacheRoot = context.fs.expandTilde("~/DevBuild.noindex/cache")
        switch context.rustOptions.cacheBackend {
        case .sccache:
            var extra: [(key: String, value: String)] = [
                ("SCCACHE_CACHE_SIZE", "\(sizeGiB)G"),
                ("SCCACHE_IDLE_TIMEOUT", "600"),
            ]
            if let base = baseDirs {
                extra.append(("SCCACHE_BASEDIRS", base))
            }
            return RuleHelpers.renderMountAwareEnv(
                rootVarName: "_DEVMAC_RUST_CACHE",
                externalRoot: extRoot,
                localFallbackRoot: localCacheRoot,
                exports: [("SCCACHE_DIR", backendName)],
                extraStaticExports: extra,
                for: context.detectedShell
            )
        case .kache:
            return RuleHelpers.renderMountAwareEnv(
                rootVarName: "_DEVMAC_RUST_CACHE",
                externalRoot: extRoot,
                localFallbackRoot: localCacheRoot,
                exports: [("KACHE_DIR", backendName)],
                for: context.detectedShell
            )
        case .zccache:
            return RuleHelpers.renderMountAwareEnv(
                rootVarName: "_DEVMAC_RUST_CACHE",
                externalRoot: extRoot,
                localFallbackRoot: localCacheRoot,
                exports: [("ZCCACHE_DIR", backendName)],
                for: context.detectedShell
            )
        case .none:
            return nil
        }
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.rustOptions.enabled, context.rustOptions.cacheBackend != .none else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Rust compiler cache not enabled.")
        }
        let (cacheDir, _, extRoot, sizeGiB) = computeCacheRootAndSize(context: context)
        let baseDirs = resolvedBaseDirs(fs: context.fs)
        guard let envBody = renderEnvBody(context: context, extRoot: extRoot, sizeGiB: sizeGiB, baseDirs: baseDirs) else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Rust compiler cache not enabled.")
        }

        if context.rustOptions.cacheBackend == .sccache,
           let mozillaSize = Self.readMozillaSccacheConfigSizeBytes(fs: context.fs) {
            let mozillaGiB = Int(mozillaSize / (1024 * 1024 * 1024))
            if mozillaGiB < sizeGiB {
                return AuditReportItem(
                    metadata: metadata,
                    status: .warning,
                    detail: "Existing ~/Library/Application Support/Mozilla.sccache/config caps sccache at \(mozillaGiB) GiB (recommended: \(sizeGiB) GiB).",
                    remediation: "Increase `size` in ~/Library/Application Support/Mozilla.sccache/config and restart `sccache --stop-server`."
                )
            }
        }

        let configuredEnv = RuleHelpers.shellEnvSectionMatches(section: "rust-cache", expectedBody: envBody, preFormatted: true, context: context)
        let sccacheBin = context.rustOptions.cacheBackend == .sccache ? context.runner.which("sccache") : nil
        let agentPath = context.fs.expandTilde(Self.sccacheAgentRelPath)
        var agentReady = true
        var agentDetail = ""
        if let bin = sccacheBin {
            let privateTmpDir = context.fs.expandTilde("~/Library/Caches/devmac-tmp")
            let expectedPlist = Self.renderSccacheAgentPlist(
                sccacheBinary: bin,
                cacheDir: cacheDir,
                cacheSizeGiB: sizeGiB,
                privateTmpDir: privateTmpDir,
                baseDirs: baseDirs
            )
            let existingPlist = try? context.fs.readString(atPath: agentPath)
            let loaded = context.runner.run("/bin/launchctl", ["print", "gui/\(getuid())/\(Self.sccacheAgentLabel)"]).succeeded
            if existingPlist != expectedPlist {
                agentReady = false
                agentDetail = " (sccache LaunchAgent plist needs update)"
            } else if !loaded {
                agentReady = false
                agentDetail = " (sccache LaunchAgent is not loaded in launchd)"
            }
        }
        if configuredEnv && agentReady {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Rust cache (\(context.rustOptions.cacheBackend.rawValue)) configured at \(cacheDir) (\(sizeGiB)G).")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Rust cache env/agent needs configuration (planned: \(context.rustOptions.cacheBackend.rawValue) at \(cacheDir), \(sizeGiB)G)\(agentDetail).",
            remediation: "Run `devmac apply --rust`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard context.rustOptions.enabled, context.rustOptions.cacheBackend != .none else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Rust compiler cache not enabled.")
        }
        let (cacheDir, _, extRoot, sizeGiB) = computeCacheRootAndSize(context: context)
        let baseDirs = resolvedBaseDirs(fs: context.fs)
        let privateTmpDir = context.fs.expandTilde("~/Library/Caches/devmac-tmp")
        guard let envBody = renderEnvBody(context: context, extRoot: extRoot, sizeGiB: sizeGiB, baseDirs: baseDirs) else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Cache backend set to none.")
        }

        let agentPath = context.fs.expandTilde(Self.sccacheAgentRelPath)
        let sccacheBin = context.rustOptions.cacheBackend == .sccache ? context.runner.which("sccache") : nil
        let envMatches = RuleHelpers.shellEnvSectionMatches(section: "rust-cache", expectedBody: envBody, preFormatted: true, context: context)
        let expectedPlist: String? = sccacheBin.map {
            Self.renderSccacheAgentPlist(
                sccacheBinary: $0,
                cacheDir: cacheDir,
                cacheSizeGiB: sizeGiB,
                privateTmpDir: privateTmpDir,
                baseDirs: baseDirs
            )
        }
        let existingPlist = try? context.fs.readString(atPath: agentPath)
        let uid = getuid()
        let agentLoaded = sccacheBin == nil || context.runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(Self.sccacheAgentLabel)"]).succeeded
        let plistNeedsWrite = expectedPlist != nil && existingPlist != expectedPlist
        let needsBootstrap = sccacheBin != nil && (plistNeedsWrite || !agentLoaded)

        if envMatches && !plistNeedsWrite && !needsBootstrap {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .alreadyConfigured,
                detail: "Rust cache (\(context.rustOptions.cacheBackend.rawValue)) and LaunchAgent already configured."
            )
        }

        var cmds: [String] = []
        if !envMatches {
            cmds.append("Configure mount-aware rust-cache env in \(context.shellEnvFile) (\(cacheDir))")
        }
        if plistNeedsWrite {
            cmds.append("Install stable-TMPDIR sccache LaunchAgent at \(agentPath)")
        } else if needsBootstrap {
            cmds.append("Bootstrap sccache LaunchAgent \(Self.sccacheAgentLabel)")
        }

        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would route \(context.rustOptions.cacheBackend.rawValue) cache to \(cacheDir) (\(sizeGiB)G)" + (sccacheBin != nil ? " and ensure stable-TMPDIR LaunchAgent is active." : "."),
                commands: cmds
            )
        }

        do {
            if !context.fs.isDirectory(atPath: cacheDir) {
                try context.fs.createDirectory(atPath: cacheDir)
                records.append(RuleHelpers.makeDirectoryRevertRecord(
                    ruleID: metadata.id,
                    path: cacheDir,
                    summary: "Remove \(cacheDir) if empty",
                    context: context
                ))
            }
            if !envMatches {
                _ = try RuleHelpers.upsertShellEnvSection(
                    ruleID: metadata.id,
                    section: "rust-cache",
                    body: envBody,
                    preFormatted: true,
                    context: context,
                    dryRun: false,
                    records: &records
                )
            }

            if let plist = expectedPlist, (plistNeedsWrite || needsBootstrap) {
                if !context.fs.isDirectory(atPath: privateTmpDir) {
                    try context.fs.createDirectory(atPath: privateTmpDir, posixPermissions: 0o700)
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .removeDirectoryIfEmpty,
                        summary: "Remove \(privateTmpDir) if empty",
                        payload: ["path": privateTmpDir]
                    ))
                }
                let wasSymlink = context.fs.isSymlink(atPath: agentPath)
                let existed = context.fs.fileExists(atPath: agentPath)
                let resolvedAgentTarget = wasSymlink ? context.fs.resolveSymlinkTarget(atPath: agentPath) : agentPath
                let priorMode = existed ? context.fs.posixPermissions(atPath: resolvedAgentTarget) : nil
                var agentPayload: [String: String] = [
                    "path": agentPath,
                    "label": Self.sccacheAgentLabel,
                    "existed": existed ? "true" : "false",
                    "priorLoaded": agentLoaded ? "true" : "false",
                    "fileChanged": plistNeedsWrite ? "true" : "false",
                    "bootstrapPerformed": needsBootstrap ? "true" : "false",
                    "manageFile": "true",
                ]
                if wasSymlink && !existed {
                    agentPayload["wasDanglingSymlink"] = "true"
                    agentPayload["resolvedTargetPath"] = resolvedAgentTarget
                }
                if let priorMode {
                    agentPayload["posixPermissions"] = String(format: "%04o", priorMode)
                }
                if plistNeedsWrite {
                    let intendedSHA = RuleHelpers.sha256Hex(of: Data(plist.utf8))
                    agentPayload["postApplySHA256"] = intendedSHA
                    if existed {
                        try RuleHelpers.ensureBackupDirectory(context: context)
                        let backupPath = "\(context.backupDirectory)/\(Self.sccacheAgentLabel).plist.bak"
                        let priorData = try context.fs.readData(atPath: agentPath)
                        try context.fs.writeData(priorData, toPath: backupPath)
                        agentPayload["backupPath"] = backupPath
                        agentPayload["backupSHA256"] = RuleHelpers.sha256Hex(of: priorData)
                    }
                    // Pre-checkpoint intended LaunchAgent record (including postApplySHA256!) BEFORE writing plist!
                    let agentRecIdx = records.count
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .launchAgentRemove,
                        summary: "Unload and restore or remove \(agentPath)",
                        payload: agentPayload
                    ))
                    do {
                        try context.persistRecords(records)
                    } catch {
                        records.remove(at: agentRecIdx)
                        throw error
                    }
                    do {
                        try context.fs.writeString(plist, toPath: agentPath, posixPermissions: priorMode)
                    } catch {
                        records.remove(at: agentRecIdx)
                        try? context.persistRecords(records)
                        throw error
                    }
                    let postData = (try? context.fs.readData(atPath: agentPath)) ?? Data(plist.utf8)
                    let postSHA = RuleHelpers.sha256Hex(of: postData)
                    if postSHA != intendedSHA {
                        records[agentRecIdx].payload["postApplySHA256"] = postSHA
                        try context.persistRecords(records)
                    }
                } else {
                    records.append(RevertRecord(
                        ruleID: metadata.id,
                        kind: .launchAgentRemove,
                        summary: "Unload LaunchAgent \(Self.sccacheAgentLabel)",
                        payload: agentPayload
                    ))
                    try context.persistRecords(records)
                }

                if needsBootstrap {
                    _ = context.runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(Self.sccacheAgentLabel)"])
                    let boot = context.runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", agentPath])
                    guard boot.succeeded else {
                        return ActionOutcome(
                            ruleID: metadata.id,
                            title: metadata.title,
                            status: .failed,
                            detail: "Configured \(agentPath) but `launchctl bootstrap` failed: \(boot.stderr.isEmpty ? boot.stdout : boot.stderr)"
                        )
                    }
                }
            }

            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured \(context.rustOptions.cacheBackend.rawValue) cache at \(cacheDir) (\(sizeGiB)G)" + (sccacheBin != nil ? " with stable-TMPDIR LaunchAgent." : "."),
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct RustToolingAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "rust.tooling-audit",
        category: .rust,
        title: "Audit Rust toolchain, cache backend, nextest, binstall, hakari & sweep",
        summary: "Verifies Cargo version (1.91+ build.build-dir, 1.88+ cache GC), compiler cache binary (sccache/kache/zccache), cargo-nextest, cargo-binstall, cargo-hakari, and cargo-sweep.",
        module: .rust,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.rustOptions.enabled else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Optional Rust module not enabled.")
        }
        var installed: [String] = []
        var missingRequired: [String] = []
        var recommendedTools: [String] = []

        if let ver = RustCargoConfigRule.detectCargoVersion(runner: context.runner) {
            if ver >= SemanticVersion(1, 91, 0) {
                installed.append("Cargo \(ver.major).\(ver.minor).\(ver.patch) (native build.build-dir + cache GC)")
            } else if ver >= SemanticVersion(1, 88, 0) {
                installed.append("Cargo \(ver.major).\(ver.minor).\(ver.patch) (cache GC; upgrade ≥1.91 for build.build-dir)")
            } else {
                installed.append("Cargo \(ver.major).\(ver.minor).\(ver.patch) (upgrade ≥1.91 for build.build-dir)")
            }
        } else {
            missingRequired.append("cargo not found on PATH (install via rustup)")
        }

        if let bin = context.rustOptions.cacheBackend.binaryName {
            if let path = context.runner.which(bin) {
                installed.append("\(bin): \(path)")
            } else {
                missingRequired.append("\(bin) missing — \(context.rustOptions.cacheBackend.installHint)")
            }
        }

        let hasBinstall = context.runner.which("cargo-binstall") != nil
        if let path = context.runner.which("cargo-binstall") {
            installed.append("cargo-binstall: \(path)")
        } else {
            recommendedTools.append("cargo-binstall (fast pre-built ARM64 installs): brew install cargo-binstall")
        }

        let installPrefix = hasBinstall ? "cargo binstall -y" : "cargo install"

        if let nextest = context.runner.which("cargo-nextest") {
            installed.append("cargo-nextest: \(nextest)")
        } else {
            missingRequired.append("cargo-nextest (fast parallel tests + per-test timeouts): brew install cargo-nextest (or `\(installPrefix) cargo-nextest`)")
        }

        if let hakari = context.runner.which("cargo-hakari") {
            installed.append("cargo-hakari: \(hakari)")
        } else {
            recommendedTools.append("cargo-hakari (unifies workspace features to stop duplicate dep rebuilds): \(installPrefix) cargo-hakari")
        }

        if let sweep = context.runner.which("cargo-sweep") {
            installed.append("cargo-sweep: \(sweep)")
        } else {
            recommendedTools.append("cargo-sweep (safe stale target/ pruning): \(installPrefix) cargo-sweep")
        }

        let allMissing = missingRequired + recommendedTools
        if allMissing.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: installed.joined(separator: " | ")
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: installed.joined(separator: " | ") + (installed.isEmpty ? "" : " | ") + "\(allMissing.count) recommended tool(s) not installed.",
            remediation: "Install missing tools (start with `brew install cargo-binstall` to fetch pre-built ARM64 binaries instead of compiling from source).",
            suggestedItems: allMissing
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

/// Laptop ergonomics: inspect Rust external-SSD routing state, and pause/resume external `build-dir`
/// when unplugging an external APFS drive on the road.
public struct RustExternalStatus: Codable, Sendable, Equatable {
    public let cargoVersion: String?
    public let cargoConfigPath: String
    public let activeBuildDir: String?
    public let pausedExternalBuildDir: String?
    public let activeTargetDir: String?
    public let pausedExternalTargetDir: String?
    public let externalVolumeMounted: Bool?
    public let sccacheStats: String?
    public let stateWarning: String?

    public init(
        cargoVersion: String?,
        cargoConfigPath: String,
        activeBuildDir: String?,
        pausedExternalBuildDir: String?,
        activeTargetDir: String? = nil,
        pausedExternalTargetDir: String? = nil,
        externalVolumeMounted: Bool?,
        sccacheStats: String?,
        stateWarning: String? = nil
    ) {
        self.cargoVersion = cargoVersion
        self.cargoConfigPath = cargoConfigPath
        self.activeBuildDir = activeBuildDir
        self.pausedExternalBuildDir = pausedExternalBuildDir
        self.activeTargetDir = activeTargetDir
        self.pausedExternalTargetDir = pausedExternalTargetDir
        self.externalVolumeMounted = externalVolumeMounted
        self.sccacheStats = sccacheStats
        self.stateWarning = stateWarning
    }
}

public enum RustExternalManager {
    public static func extractBuildDirLine(from cargoToml: String) -> String? {
        ManagedBlock.extractCargoBuildString(key: "build-dir", from: cargoToml)
    }

    public static func status(
        fs: FileSystemProviding,
        runner: CommandRunner,
        manifestPath: String? = nil,
        useSavedManifest: Bool = true
    ) -> RustExternalStatus {
        let cargoVer = RustCargoConfigRule.detectCargoVersion(runner: runner).map { "\($0.major).\($0.minor).\($0.patch)" }
        let cargoPath = RuleHelpers.resolveCargoConfigPath(fs: fs)
        let toml = (try? fs.readString(atPath: cargoPath)) ?? ""
        let activeBuildDir = extractBuildDirLine(from: toml)
        let activeTargetDir = ManagedBlock.extractCargoBuildString(key: "target-dir", from: toml)
        let extStatus = ExternalOffloadManager.status(
            fs: fs,
            runner: runner,
            manifestPath: manifestPath,
            useSavedManifest: useSavedManifest
        )
        let pausedBuildVal: String?
        let pausedTargetVal: String?
        switch ExternalOffloadManager.loadPausedStateResult(fs: fs) {
        case .loaded(let st):
            pausedBuildVal = st.cargoBuildDir
            pausedTargetVal = st.cargoTargetDir
        case .absent, .corrupt:
            pausedBuildVal = nil
            pausedTargetVal = nil
        }
        let stateWarning = extStatus.stateWarning

        var mounted: Bool? = nil
        // R7-07: Reuse per-binding UUID-verified mount state from `ExternalOffloadManager.status` across multi-volume setups!
        let cargoBindings = extStatus.bindings.filter {
            ($0.name == "Cargo build-dir" || $0.name == "Cargo target-dir")
                && ($0.activePath.hasPrefix("/Volumes/") || $0.pausedExternalPath?.hasPrefix("/Volumes/") == true)
        }
        if !cargoBindings.isEmpty {
            let anyExternalActive = cargoBindings.contains { $0.state == .externalMounted || $0.state == .externalUnmounted }
            if anyExternalActive {
                mounted = cargoBindings
                    .filter { $0.state == .externalMounted || $0.state == .externalUnmounted }
                    .allSatisfy { $0.state == .externalMounted }
            } else {
                // Paused external Cargo bindings: verify the volume directly against extStatus summary if matching.
                mounted = extStatus.volumeMounted
            }
        } else if let dir = [activeBuildDir, activeTargetDir, pausedBuildVal, pausedTargetVal]
            .compactMap({ $0 })
            .first(where: { $0.hasPrefix("/Volumes/") }) {
            let comps = dir.split(separator: "/")
            if comps.count >= 2 {
                let volPath = "/Volumes/\(comps[1])"
                if let configured = extStatus.configuredVolume,
                   RuleHelpers.normalizeMountPath(configured) == RuleHelpers.normalizeMountPath(volPath) {
                    mounted = extStatus.volumeMounted
                } else {
                    mounted = fs.isDirectory(atPath: volPath)
                }
            }
        }

        var sccacheOut: String? = nil
        if runner.which("sccache") != nil {
            let res = runner.run("sccache", ["--show-stats"])
            if res.succeeded {
                let lines = res.stdout.components(separatedBy: .newlines).filter {
                    $0.contains("Cache location") || $0.contains("Cache size") || $0.contains("Max cache size")
                        || $0.contains("Base directories") || $0.contains("Cache hits") || $0.contains("Compile requests")
                }
                sccacheOut = lines.joined(separator: "\n")
            }
        }

        return RustExternalStatus(
            cargoVersion: cargoVer,
            cargoConfigPath: cargoPath,
            activeBuildDir: activeBuildDir,
            pausedExternalBuildDir: pausedBuildVal,
            activeTargetDir: activeTargetDir,
            pausedExternalTargetDir: pausedTargetVal,
            externalVolumeMounted: mounted,
            sccacheStats: sccacheOut,
            stateWarning: stateWarning
        )
    }

    /// Delegates to the unified `ExternalOffloadManager.pause` lifecycle so `devmac rust pause`
    /// and `devmac ext pause` share `ext-paused-state.json` and UUID/APFS safety checks.
    public static func pauseExternalBuildDir(
        fs: FileSystemProviding,
        runner: CommandRunner = LiveCommandRunner(),
        dryRun: Bool,
        manifestPath: String? = nil,
        useSavedManifest: Bool = true
    ) throws -> ExternalTransitionResult {
        try ExternalOffloadManager.pause(
            fs: fs,
            runner: runner,
            dryRun: dryRun,
            manifestPath: manifestPath,
            useSavedManifest: useSavedManifest
        )
    }

    /// Delegates to the unified `ExternalOffloadManager.resume` lifecycle.
    public static func resumeExternalBuildDir(
        fs: FileSystemProviding,
        runner: CommandRunner = LiveCommandRunner(),
        dryRun: Bool
    ) throws -> ExternalTransitionResult {
        try ExternalOffloadManager.resume(fs: fs, runner: runner, dryRun: dryRun)
    }
}
