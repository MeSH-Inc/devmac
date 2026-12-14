import Foundation
import Darwin

public struct RustExternalVolumePrepRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "rust.ext-volume-prep",
        category: .rust,
        title: "Prepare external APFS SSD for Rust builds (disable Spotlight & Time Machine)",
        summary: "Validates APFS (rejects ExFAT/FAT32), creates .noindex build/cache dirs, disables Spotlight indexing, and excludes the volume from Time Machine.",
        profile: .standard,
        automation: .autoSudo,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.rustOptions.enabled, let volPath = context.rustOptions.externalVolumePath else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "External Rust build volume not enabled (pass --ext-volume /Volumes/<name>).")
        }
        switch VolumeInspector.validateForRustBuilds(atPath: volPath, runner: context.runner, fs: context.fs) {
        case .rejected(let reason, _):
            return AuditReportItem(metadata: metadata, status: .error, detail: reason, remediation: "Format external build SSD as APFS (not ExFAT) and ensure it is mounted and writable.")
        case .valid(let info):
            let buildDir = "\(info.mountPoint)/yolomac-build.noindex"
            let cacheDir = "\(info.mountPoint)/yolomac-cache.noindex"
            let mdRes = context.runner.run("/usr/bin/mdutil", ["-s", info.mountPoint])
            let spotlightOff = mdRes.stdout.lowercased().contains("indexing disabled")
            let tmRes = context.runner.run("/usr/bin/tmutil", ["isexcluded", info.mountPoint])
            let tmExcluded = tmRes.stdout.contains("[Excluded]")
            let dirsExist = context.fs.isDirectory(atPath: buildDir) && context.fs.isDirectory(atPath: cacheDir)
            if dirsExist && spotlightOff && tmExcluded {
                return AuditReportItem(
                    metadata: metadata,
                    status: .configured,
                    detail: "APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) is prepared with Spotlight off, TM excluded, and .noindex dirs ready."
                )
            }
            var gaps: [String] = []
            if !dirsExist { gaps.append("create .noindex build/cache dirs") }
            if !spotlightOff { gaps.append("disable Spotlight (mdutil -i off)") }
            if !tmExcluded { gaps.append("exclude from Time Machine (tmutil addexclusion -v)") }
            return AuditReportItem(
                metadata: metadata,
                status: .needsAction,
                detail: "APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) needs: \(gaps.joined(separator: ", ")).",
                remediation: "Run `yolomac apply --rust --ext-volume \"\(info.mountPoint)\"`."
            )
        }
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard context.rustOptions.enabled, let volPath = context.rustOptions.externalVolumePath else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "External Rust build volume not requested.")
        }
        switch VolumeInspector.validateForRustBuilds(atPath: volPath, runner: context.runner, fs: context.fs) {
        case .rejected(let reason, _):
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
        case .valid(let info):
            let buildDir = "\(info.mountPoint)/yolomac-build.noindex"
            let cacheDir = "\(info.mountPoint)/yolomac-cache.noindex"
            let mdRes = context.runner.run("/usr/bin/mdutil", ["-s", info.mountPoint])
            let spotlightOff = mdRes.stdout.lowercased().contains("indexing disabled")
            let tmRes = context.runner.run("/usr/bin/tmutil", ["isexcluded", info.mountPoint])
            let tmExcluded = tmRes.stdout.contains("[Excluded]")
            let dirsExist = context.fs.isDirectory(atPath: buildDir) && context.fs.isDirectory(atPath: cacheDir)

            if dirsExist && spotlightOff && tmExcluded {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "External APFS volume '\(info.volumeName)' already prepared.")
            }

            var cmds: [String] = []
            if !dirsExist {
                cmds.append("mkdir -p \"\(buildDir)\" \"\(cacheDir)\"")
            }
            if !spotlightOff {
                cmds.append("sudo mdutil -i off \"\(info.mountPoint)\"")
            }
            if !tmExcluded {
                cmds.append("sudo tmutil addexclusion -v \"\(info.mountPoint)\"")
            }

            if dryRun {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .wouldApply,
                    detail: "Would prepare APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) with .noindex dirs, Spotlight off, and TM volume exclusion.",
                    commands: cmds
                )
            }

            do {
                if !context.fs.isDirectory(atPath: buildDir) {
                    try context.fs.createDirectory(atPath: buildDir)
                    records.append(RevertRecord(ruleID: metadata.id, kind: .removeDirectoryIfEmpty, summary: "Remove \(buildDir) if empty", payload: ["path": buildDir]))
                }
                if !context.fs.isDirectory(atPath: cacheDir) {
                    try context.fs.createDirectory(atPath: cacheDir)
                    records.append(RevertRecord(ruleID: metadata.id, kind: .removeDirectoryIfEmpty, summary: "Remove \(cacheDir) if empty", payload: ["path": cacheDir]))
                }
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }

            var warnings: [String] = []
            if !spotlightOff {
                if context.allowSudo {
                    let res = context.runner.runSudo("/usr/bin/mdutil", ["-i", "off", info.mountPoint])
                    if res.succeeded {
                        records.append(RevertRecord(
                            ruleID: metadata.id,
                            kind: .mdutilRestore,
                            summary: "Re-enable Spotlight on \(info.mountPoint)",
                            payload: ["volume": info.mountPoint, "priorState": "on"]
                        ))
                    } else {
                        warnings.append("mdutil failed: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                    }
                } else {
                    warnings.append("skipped mdutil (--no-sudo)")
                }
            }

            if !tmExcluded {
                if context.allowSudo {
                    let res = context.runner.runSudo("/usr/bin/tmutil", ["addexclusion", "-v", info.mountPoint])
                    if res.succeeded {
                        records.append(RevertRecord(
                            ruleID: metadata.id,
                            kind: .tmutilRemoveVolumeExclusion,
                            summary: "Remove Time Machine volume exclusion on \(info.mountPoint)",
                            payload: ["volume": info.mountPoint]
                        ))
                    } else {
                        warnings.append("tmutil -v failed: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                    }
                } else {
                    warnings.append("skipped tmutil -v (--no-sudo)")
                }
            }

            let suffix = warnings.isEmpty ? "" : " (notes: \(warnings.joined(separator: "; ")))"
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Prepared APFS volume '\(info.volumeName)' (\(info.freeGiB) GiB free) for Rust builds\(suffix).",
                commands: cmds
            )
        }
    }
}

public struct RustCargoConfigRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "rust.cargo-config",
        category: .rust,
        title: "Configure agentic Cargo routing, compiler cache, jobs & SSD profile",
        summary: "Configures native Cargo 1.91+ build.build-dir (or per-workspace wrapper), sccache/kache/zccache rustc-wrapper, hardware-sized concurrency caps, Cargo 1.88+ cache GC, and SSD-friendly debuginfo.",
        profile: .standard,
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
        if let ext = context.rustOptions.externalVolumePath {
            buildRoot = "\(ext)/yolomac-build.noindex"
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
            lines.append("build-dir = \"\(buildRoot)/{workspace-path-hash}\"")
        case .globalTargetDir:
            lines.append("# Single shared target dir (note: serializes concurrent Cargo builds across workspaces)")
            lines.append("target-dir = \"\(buildRoot)/shared-target\"")
        case .workspaceWrapper, .none, .auto:
            break
        }

        if let wrapper = cacheWrapperPath {
            lines.append("rustc-wrapper = \"\(wrapper)\"")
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
        """
        #!/usr/bin/env bash
        # Managed by yolomac — per-workspace external target routing for Cargo < 1.91
        set -euo pipefail
        EXT_VOL="\(externalVolumePath)"
        REAL_CARGO="${YOLOMAC_REAL_CARGO:-$(PATH="${PATH#"$HOME/.local/bin:"}" command -v cargo)}"
        if [[ -z "${CARGO_TARGET_DIR:-}" && -d "$EXT_VOL" ]]; then
          ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
          SLUG="$(basename "$ROOT" | tr -cd 'A-Za-z0-9._-')"
          HASH="$(printf '%s' "$ROOT" | /usr/bin/shasum -a 256 | cut -c1-12)"
          export CARGO_TARGET_DIR="$EXT_VOL/yolomac-build.noindex/${SLUG}-${HASH}/target"
          mkdir -p "$CARGO_TARGET_DIR"
        elif [[ ! -d "$EXT_VOL" ]]; then
          echo "[yolomac-cargo] Warning: external volume $EXT_VOL not mounted; using local target/" >&2
        fi
        exec "$REAL_CARGO" "$@"
        """
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.rustOptions.enabled else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Optional Rust module not enabled (pass --rust to include).")
        }
        let existing = (try? context.fs.readString(atPath: context.cargoConfigFile)) ?? ""
        if ManagedBlock.contains(section: "rust", in: existing) {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Managed yolomac Rust block is active in \(context.cargoConfigFile).")
        }
        let cargoVer = Self.detectCargoVersion(runner: context.runner)
        let resolved = Self.resolveRoutingMode(
            requested: context.rustOptions.routingMode,
            cargoVersion: cargoVer,
            hasExternalVolume: context.rustOptions.externalVolumePath != nil
        )
        let plan = context.hardware.rustConcurrencyPlan(agentic: context.rustOptions.agenticConcurrency)
        let externalTables = ManagedBlock.externalTOMLTables(in: existing, ignoringSection: "rust")
        if !externalTables.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Existing \(context.cargoConfigFile) defines custom TOML tables (\(externalTables.sorted().joined(separator: ", "))). Plan: routing=\(resolved.rawValue), jobs=\(plan.cargoJobs), cache=\(context.rustOptions.cacheBackend.rawValue).",
                remediation: "Run `yolomac apply --rust` to emit a non-destructive snippet at ~/.config/yolomac/cargo-recommended.toml, or pass `--force-cargo-merge` to back up and replace cleanly."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Not configured yet. Plan: routing=\(resolved.rawValue), jobs=\(plan.cargoJobs), test_threads=\(plan.testThreads), cache=\(context.rustOptions.cacheBackend.rawValue).",
            remediation: "Run `yolomac apply --rust`."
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
                cacheMissingNote = "\(binName) is not installed yet — omitted rustc-wrapper so Cargo won't fail (install via: \(context.rustOptions.cacheBackend.installHint), then re-run `yolomac apply --rust`)."
            }
        }

        let rendered = Self.renderCargoTOML(
            context: context,
            resolvedRouting: resolvedRouting,
            cacheWrapperPath: cacheWrapperPath,
            cargoVersion: cargoVer
        )

        let existing = (try? context.fs.readString(atPath: context.cargoConfigFile)) ?? ""
        let externalTables = ManagedBlock.externalTOMLTables(in: existing, ignoringSection: "rust")
        let conflicts = externalTables.intersection(rendered.tables).sorted()

        var cmds: [String] = []

        if !conflicts.isEmpty && !context.rustOptions.forceCargoConfigMerge {
            let recommendedPath = "\(context.yolomacConfigDir)/cargo-recommended.toml"
            cmds.append("Write recommended Cargo snippet to \(recommendedPath)")
            if dryRun {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .warning,
                    detail: "Existing \(context.cargoConfigFile) already defines [\(conflicts.joined(separator: "], ["))]. Would write non-destructive snippet to \(recommendedPath) instead of creating duplicate TOML headers (pass --force-cargo-merge to back up and replace).",
                    commands: cmds
                )
            }
            do {
                let snippet = ManagedBlock.upsert(section: "rust", body: rendered.toml, in: "")
                try RuleHelpers.snapshotFileForRevert(
                    ruleID: metadata.id,
                    path: recommendedPath,
                    context: context,
                    records: &records,
                    summary: "Remove recommended Cargo snippet"
                )
                try context.fs.writeString(snippet, toPath: recommendedPath)
                let note = cacheMissingNote.map { " \($0)" } ?? ""
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .warning,
                    detail: "Preserved your existing \(context.cargoConfigFile) (conflicting tables: \(conflicts.joined(separator: ", "))). Wrote ready-to-merge config to \(recommendedPath). Pass --force-cargo-merge to back up & replace automatically.\(note)",
                    commands: cmds
                )
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }
        }

        let updatedConfig: String
        if !conflicts.isEmpty && context.rustOptions.forceCargoConfigMerge {
            updatedConfig = ManagedBlock.upsert(section: "rust", body: rendered.toml, in: "")
        } else {
            updatedConfig = ManagedBlock.upsert(section: "rust", body: rendered.toml, in: existing)
        }

        cmds.append("Update managed block in \(context.cargoConfigFile) (routing=\(resolvedRouting.rawValue))")
        let wrapperPath = context.fs.expandTilde("~/.local/bin/yolomac-cargo")
        if resolvedRouting == .workspaceWrapper, context.rustOptions.externalVolumePath != nil {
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
            try RuleHelpers.snapshotFileForRevert(
                ruleID: metadata.id,
                path: context.cargoConfigFile,
                context: context,
                records: &records,
                summary: "Restore ~/.cargo/config.toml"
            )
            try context.fs.writeString(updatedConfig, toPath: context.cargoConfigFile)

            if resolvedRouting == .workspaceWrapper, let ext = context.rustOptions.externalVolumePath {
                try RuleHelpers.snapshotFileForRevert(
                    ruleID: metadata.id,
                    path: wrapperPath,
                    context: context,
                    records: &records,
                    summary: "Restore ~/.local/bin/yolomac-cargo"
                )
                try context.fs.writeString(Self.renderWorkspaceWrapperScript(externalVolumePath: ext) + "\n", toPath: wrapperPath, posixPermissions: 0o755)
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
    public static let sccacheAgentLabel = "dev.yolomac.sccache-server"
    public static let sccacheAgentRelPath = "~/Library/LaunchAgents/dev.yolomac.sccache-server.plist"

    public let metadata = SettingMetadata(
        id: "rust.cache-env",
        category: .rust,
        title: "Configure Rust cache environment & stable-TMPDIR sccache LaunchAgent",
        summary: "Routes compiler cache storage to the external APFS SSD (or ~/DevBuild.noindex) and keeps sccache's server anchored to a stable host TMPDIR so sandboxed agents never poison it.",
        profile: .standard,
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
        var extraEnv = ""
        if let base = baseDirs, !base.isEmpty {
            extraEnv = """
                    <key>SCCACHE_BASEDIRS</key>
                    <string>\(base)</string>
            """
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(sccacheAgentLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(sccacheBinary)</string>
                <string>--start-server</string>
            </array>
            <key>EnvironmentVariables</key>
            <dict>
                <key>TMPDIR</key>
                <string>\(privateTmpDir)</string>
                <key>SCCACHE_DIR</key>
                <string>\(cacheDir)</string>
                <key>SCCACHE_CACHE_SIZE</key>
                <string>\(cacheSizeGiB)G</string>
                <key>SCCACHE_IDLE_TIMEOUT</key>
                <string>0</string>
        \(extraEnv)
            </dict>
            <key>RunAtLoad</key>
            <true/>
        </dict>
        </plist>
        """
    }

    /// Reads `size = <bytes>` from `~/Library/Application Support/Mozilla.sccache/config` if present.
    public static func readMozillaSccacheConfigSizeBytes(fs: FileSystemProviding) -> Int64? {
        let configPath = fs.expandTilde("~/Library/Application Support/Mozilla.sccache/config")
        guard let content = try? fs.readString(atPath: configPath) else { return nil }
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("size"), let eq = line.firstIndex(of: "=") else { continue }
            let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let bytes = Int64(val) {
                return bytes
            }
        }
        return nil
    }

    private func computeCacheRootAndSize(context: SettingContext) -> (cacheDir: String, sizeGiB: Int) {
        let backendName = context.rustOptions.cacheBackend.rawValue
        if let ext = context.rustOptions.externalVolumePath {
            let vol = VolumeInspector.inspectVolume(atPath: ext, runner: context.runner, fs: context.fs)
            let size = context.rustOptions.cacheSizeGiB ?? vol?.recommendedCacheGiB ?? 32
            return ("\(ext)/yolomac-cache.noindex/\(backendName)", size)
        }
        let localDir = context.fs.expandTilde("~/DevBuild.noindex/cache/\(backendName)")
        return (localDir, context.rustOptions.cacheSizeGiB ?? 20)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.rustOptions.enabled, context.rustOptions.cacheBackend != .none else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Rust compiler cache not enabled.")
        }
        let (cacheDir, sizeGiB) = computeCacheRootAndSize(context: context)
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
            if RuleHelpers.isEnvConfigured(varName: "SCCACHE_BASEDIRS", expectedSubstring: "/", section: "rust-cache", context: context) {
                return AuditReportItem(metadata: metadata, status: .configured, detail: "sccache configured via Mozilla.sccache/config (\(mozillaGiB) GiB) with SCCACHE_BASEDIRS active.")
            }
        }
        let configuredEnv = RuleHelpers.shellEnvContains(section: "rust-cache", expectedSubstring: cacheDir, context: context)
        if configuredEnv {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Rust cache (\(context.rustOptions.cacheBackend.rawValue)) configured at \(cacheDir) (\(sizeGiB)G).")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Rust cache env not yet configured (planned: \(context.rustOptions.cacheBackend.rawValue) at \(cacheDir), \(sizeGiB)G).",
            remediation: "Run `yolomac apply --rust`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard context.rustOptions.enabled, context.rustOptions.cacheBackend != .none else {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Rust compiler cache not enabled.")
        }
        let (cacheDir, sizeGiB) = computeCacheRootAndSize(context: context)
        let workspaceRoots = AppDetector.detectWorkspaceRoots(fs: context.fs)
        let baseDirs = workspaceRoots.isEmpty ? nil : workspaceRoots.joined(separator: ",")
        let privateTmpDir = context.fs.expandTilde("~/Library/Caches/yolomac-tmp")
        let envBody: String
        switch context.rustOptions.cacheBackend {
        case .sccache:
            var sccacheLines = [
                "export SCCACHE_DIR=\"\(cacheDir)\"",
                "export SCCACHE_CACHE_SIZE=\"\(sizeGiB)G\"",
                "export SCCACHE_IDLE_TIMEOUT=\"600\"",
            ]
            if let base = baseDirs {
                sccacheLines.append("export SCCACHE_BASEDIRS=\"\(base)\"")
            }
            envBody = sccacheLines.joined(separator: "\n")
        case .kache:
            envBody = """
            export KACHE_DIR="\(cacheDir)"
            """
        case .zccache:
            envBody = """
            export ZCCACHE_DIR="\(cacheDir)"
            """
        case .none:
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .skipped, detail: "Cache backend set to none.")
        }

        let agentPath = context.fs.expandTilde(Self.sccacheAgentRelPath)
        let sccacheBin = context.rustOptions.cacheBackend == .sccache ? context.runner.which("sccache") : nil

        var cmds = ["Configure rust-cache env in \(context.shellEnvFile) (\(cacheDir))"]
        if sccacheBin != nil {
            cmds.append("Install stable-TMPDIR sccache LaunchAgent at \(agentPath)")
        }

        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would route \(context.rustOptions.cacheBackend.rawValue) cache to \(cacheDir) (\(sizeGiB)G)" + (sccacheBin != nil ? " and install stable-TMPDIR LaunchAgent." : "."),
                commands: cmds
            )
        }

        do {
            try context.fs.createDirectory(atPath: cacheDir)
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "rust-cache",
                body: envBody,
                context: context,
                dryRun: false,
                records: &records
            )

            if let bin = sccacheBin {
                try context.fs.createDirectory(atPath: privateTmpDir, posixPermissions: 0o700)
                let plist = Self.renderSccacheAgentPlist(
                    sccacheBinary: bin,
                    cacheDir: cacheDir,
                    cacheSizeGiB: sizeGiB,
                    privateTmpDir: privateTmpDir,
                    baseDirs: baseDirs
                )
                try RuleHelpers.snapshotFileForRevert(
                    ruleID: metadata.id,
                    path: agentPath,
                    context: context,
                    records: &records,
                    summary: "Remove sccache LaunchAgent plist"
                )
                try context.fs.writeString(plist + "\n", toPath: agentPath)
                let uid = getuid()
                _ = context.runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(Self.sccacheAgentLabel)"])
                _ = context.runner.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", agentPath])
                records.append(RevertRecord(
                    ruleID: metadata.id,
                    kind: .launchAgentRemove,
                    summary: "Unload and remove \(agentPath)",
                    payload: ["path": agentPath, "label": Self.sccacheAgentLabel]
                ))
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
        profile: .standard,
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
    public let externalVolumeMounted: Bool?
    public let sccacheStats: String?
}

public enum RustExternalManager {
    private static func pausedStatePath(fs: FileSystemProviding) -> String {
        fs.expandTilde("~/.config/yolomac/rust-paused-build-dir.txt")
    }

    public static func extractBuildDirLine(from cargoToml: String) -> String? {
        for rawLine in cargoToml.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("build-dir"), let firstQuote = trimmed.firstIndex(of: "\""),
               let lastQuote = trimmed.lastIndex(of: "\""), firstQuote < lastQuote {
                return String(trimmed[trimmed.index(after: firstQuote)..<lastQuote])
            }
        }
        return nil
    }

    public static func status(fs: FileSystemProviding, runner: CommandRunner) -> RustExternalStatus {
        let cargoVer = RustCargoConfigRule.detectCargoVersion(runner: runner).map { "\($0.major).\($0.minor).\($0.patch)" }
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        let toml = (try? fs.readString(atPath: cargoPath)) ?? ""
        let activeBuildDir = extractBuildDirLine(from: toml)
        let paused = (try? fs.readString(atPath: pausedStatePath(fs: fs)))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pausedVal = (paused?.isEmpty == false) ? paused : nil

        var mounted: Bool? = nil
        if let dir = activeBuildDir ?? pausedVal, dir.hasPrefix("/Volumes/") {
            let comps = dir.split(separator: "/")
            if comps.count >= 2 {
                let volPath = "/Volumes/\(comps[1])"
                mounted = fs.isDirectory(atPath: volPath)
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
            pausedExternalBuildDir: pausedVal,
            externalVolumeMounted: mounted,
            sccacheStats: sccacheOut
        )
    }

    /// Temporarily switches external `/Volumes/...` `build-dir` in `~/.cargo/config.toml`
    /// to Spotlight-skipped local `~/DevBuild.noindex/cargo/{workspace-path-hash}` while unplugged.
    public static func pauseExternalBuildDir(fs: FileSystemProviding, dryRun: Bool) throws -> String {
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        guard let toml = try? fs.readString(atPath: cargoPath),
              let active = extractBuildDirLine(from: toml),
              active.hasPrefix("/Volumes/") else {
            return "No active external /Volumes/... build-dir found in \(cargoPath)."
        }
        let localFallback = fs.expandTilde("~/DevBuild.noindex/cargo/{workspace-path-hash}")
        if dryRun {
            return "Would pause external build-dir '\(active)' and switch to '\(localFallback)'."
        }
        try fs.createDirectory(atPath: fs.expandTilde("~/DevBuild.noindex/cargo"))
        try fs.writeString(active + "\n", toPath: pausedStatePath(fs: fs))
        let updated = toml.replacingOccurrences(of: "build-dir = \"\(active)\"", with: "build-dir = \"\(localFallback)\"")
        try fs.writeString(updated, toPath: cargoPath)
        return "Paused external build-dir '\(active)' -> local '\(localFallback)'. Run `yolomac rust resume` when reconnected."
    }

    /// Restores a previously paused external `/Volumes/...` `build-dir`.
    public static func resumeExternalBuildDir(fs: FileSystemProviding, dryRun: Bool) throws -> String {
        let stateFile = pausedStatePath(fs: fs)
        guard let saved = (try? fs.readString(atPath: stateFile))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !saved.isEmpty else {
            return "No paused external build-dir state found."
        }
        let comps = saved.split(separator: "/")
        if comps.count >= 2 {
            let volPath = "/Volumes/\(comps[1])"
            if !fs.isDirectory(atPath: volPath) {
                return "External volume \(volPath) is not mounted yet; mount it first before running `yolomac rust resume`."
            }
        }
        let cargoPath = fs.expandTilde("~/.cargo/config.toml")
        guard let toml = try? fs.readString(atPath: cargoPath),
              let current = extractBuildDirLine(from: toml) else {
            return "Could not find build-dir line in \(cargoPath) to restore."
        }
        if dryRun {
            return "Would resume external build-dir '\(saved)' (replacing '\(current)')."
        }
        let updated = toml.replacingOccurrences(of: "build-dir = \"\(current)\"", with: "build-dir = \"\(saved)\"")
        try fs.writeString(updated, toPath: cargoPath)
        try? fs.removeItem(atPath: stateFile)
        return "Resumed external build-dir '\(saved)'."
    }
}
