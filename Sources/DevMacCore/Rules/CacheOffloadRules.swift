import Foundation

public struct MultiStackCacheOffloadRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "caches.multi-stack-offload",
        category: .caches,
        title: "Mount-aware multi-stack cache offload (Go, uv/pip, npm/bun, Playwright, Homebrew)",
        summary: "Routes heavy package/browser caches to external APFS .noindex with automatic ~/DevBuild.noindex fallback on unplug (preserves pnpm's same-volume hardlink store).",
        module: .caches,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private static let cacheExports: [(key: String, subpath: String?)] = [
        ("GOCACHE", "go/build"),
        ("GOMODCACHE", "go/mod"),
        ("UV_CACHE_DIR", "uv"),
        ("PIP_CACHE_DIR", "pip"),
        ("npm_config_cache", "npm"),
        ("BUN_INSTALL_CACHE_DIR", "bun"),
        ("PLAYWRIGHT_BROWSERS_PATH", "playwright"),
        ("HOMEBREW_CACHE", "homebrew"),
    ]

    private func renderBody(context: SettingContext) -> (body: String, activeRoot: String) {
        let extCacheRoot = context.externalVolumePath.map { "\($0)/devmac-cache.noindex" }
        let localCacheRoot = "\(context.localBuildRoot)/cache"
        let activeRoot = extCacheRoot ?? localCacheRoot
        let body = RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_CACHE_ROOT",
            externalRoot: extCacheRoot,
            localFallbackRoot: localCacheRoot,
            exports: Self.cacheExports,
            extraStaticExports: [("UV_LINK_MODE", "clone")],
            for: context.detectedShell
        )
        return (body, activeRoot)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (expectedBody, activeRoot) = renderBody(context: context)
        let shellMatches = RuleHelpers.shellEnvSectionMatches(section: "caches", expectedBody: expectedBody, preFormatted: true, context: context)
        var goNeedsUpdate = false
        var goNote = ""
        if let goBin = context.runner.which("go") {
            switch RuleHelpers.inspectPersistedGoEnv(goBin: goBin, runner: context.runner, fs: context.fs) {
            case .values(_, let map):
                if map["GOCACHE"] != "\(activeRoot)/go/build" || map["GOMODCACHE"] != "\(activeRoot)/go/mod" {
                    goNeedsUpdate = true
                    goNote = " (persisted Go GOENV needs update)"
                }
            case .disabled:
                goNote = " (GOENV=off: shell exports only)"
            case .unreadable(let err):
                return AuditReportItem(
                    metadata: metadata,
                    status: .warning,
                    detail: "Cannot inspect persisted Go GOENV: \(err)",
                    remediation: "Check `go env GOENV` permissions and syntax."
                )
            }
        }
        if shellMatches && !goNeedsUpdate {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Mount-aware multi-stack caches configured at \(activeRoot) (with UV_LINK_MODE=clone; pnpm store kept on workspace volume)\(goNote)."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Multi-stack cache offload needs update (target: \(activeRoot))\(goNote).",
            remediation: "Run `devmac apply --caches` (add `--ext-volume /Volumes/<APFS>` to offload off internal SSD)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let auditItem = audit(context: context)
        if auditItem.status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Multi-stack cache offload already configured.")
        }
        if let ext = context.externalVolumePath {
            if case .rejected(let reason, _) = VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
            }
        }

        let (body, activeRoot) = renderBody(context: context)
        let goBin = context.runner.which("go")
        let goState: PersistedGoEnvMapResult? = goBin.map { RuleHelpers.inspectPersistedGoEnv(goBin: $0, runner: context.runner, fs: context.fs) }
        var cmds = ["Write mount-aware cache env block to \(context.shellEnvFile) (root: \(activeRoot))"]
        if case .values(_, let map) = goState,
           (map["GOCACHE"] != "\(activeRoot)/go/build" || map["GOMODCACHE"] != "\(activeRoot)/go/mod") {
            cmds.append("go env -w GOCACHE=\"\(activeRoot)/go/build\" GOMODCACHE=\"\(activeRoot)/go/mod\"")
        }

        if dryRun {
            let goNote: String
            if case .disabled = goState {
                goNote = " (GOENV=off: shell exports only, skipping `go env -w`)"
            } else {
                goNote = ""
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would route Go, uv (APFS clone), pip, npm, bun, Playwright & Homebrew caches to \(activeRoot) with automatic local fallback (pnpm hardlink store preserved)\(goNote).",
                commands: cmds
            )
        }

        do {
            for item in Self.cacheExports {
                if let sub = item.subpath {
                    let dir = "\(activeRoot)/\(sub)"
                    if !context.fs.isDirectory(atPath: dir) {
                        try context.fs.createDirectory(atPath: dir)
                        records.append(RuleHelpers.makeDirectoryRevertRecord(
                            ruleID: metadata.id,
                            path: dir,
                            summary: "Remove \(dir) if empty",
                            context: context
                        ))
                    }
                }
            }
            if !RuleHelpers.shellEnvSectionMatches(section: "caches", expectedBody: body, preFormatted: true, context: context) {
                _ = try RuleHelpers.upsertShellEnvSection(
                    ruleID: metadata.id,
                    section: "caches",
                    body: body,
                    preFormatted: true,
                    context: context,
                    dryRun: false,
                    records: &records
                )
            }

            var goDisabledNote = ""
            if let goBin, let goState {
                switch goState {
                case .unreadable(let err):
                    return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "Refusing to mutate Go env: \(err)")
                case .disabled:
                    goDisabledNote = " (GOENV=off: skipped `go env -w`)"
                case .values(let goEnvPath, let map):
                    let goEnv = RuleHelpers.goCommandEnvironment(goEnvOverride: goEnvPath)
                    for (key, sub) in [("GOCACHE", "go/build"), ("GOMODCACHE", "go/mod")] {
                        let prior = map[key]
                        let target = "\(activeRoot)/\(sub)"
                        if prior != target {
                            let res = context.runner.run(goBin, arguments: ["env", "-w", "\(key)=\(target)"], environment: goEnv, timeoutSeconds: 15)
                            if res.succeeded {
                                records.append(RevertRecord(
                                    ruleID: metadata.id,
                                    kind: .goEnvRestore,
                                    summary: "Restore go env \(key)",
                                    payload: ["key": key, "prior": prior ?? "__ABSENT__", "appliedValue": target, "goEnvPath": goEnvPath]
                                ))
                                try context.persistRecords(records)
                            } else {
                                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "go env -w \(key) failed: \(res.stderr)")
                            }
                        }
                    }
                }
            }

            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured mount-aware multi-stack caches at \(activeRoot) (pnpm store left on workspace volume for hardlinks)\(goDisabledNote).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct CMakeCompilerLauncherRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "caches.cmake-launcher",
        category: .caches,
        title: "Configure C/C++ compiler cache launcher for CMake (sccache / ccache)",
        summary: "Auto-detects sccache or ccache and exports CMAKE_C_COMPILER_LAUNCHER, CMAKE_CXX_COMPILER_LAUNCHER, and mount-aware CCACHE_DIR.",
        module: .caches,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private func detectLauncher(runner: CommandRunner) -> (name: String, path: String)? {
        if let p = runner.which("sccache") { return ("sccache", p) }
        if let p = runner.which("ccache") { return ("ccache", p) }
        return nil
    }

    private func renderBody(launcher: (name: String, path: String), context: SettingContext) -> String {
        let extCacheRoot = context.externalVolumePath.map { "\($0)/devmac-cache.noindex" }
        let localCacheRoot = "\(context.localBuildRoot)/cache"
        let exports: [(key: String, subpath: String?)] = launcher.name == "ccache" ? [("CCACHE_DIR", "ccache")] : []
        return RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_CCACHE_ROOT",
            externalRoot: extCacheRoot,
            localFallbackRoot: localCacheRoot,
            exports: exports,
            extraStaticExports: [
                ("CMAKE_C_COMPILER_LAUNCHER", launcher.path),
                ("CMAKE_CXX_COMPILER_LAUNCHER", launcher.path),
            ],
            for: context.detectedShell
        )
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let launcher = detectLauncher(runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Neither `sccache` nor `ccache` found on PATH for C/C++ CMake build caching.",
                remediation: "Install via `brew install sccache` or `brew install ccache`, then re-run `devmac apply --caches`."
            )
        }
        let body = renderBody(launcher: launcher, context: context)
        if RuleHelpers.shellEnvSectionMatches(section: "cmake-cache", expectedBody: body, preFormatted: true, context: context) {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "CMake C/C++ compiler launcher configured with \(launcher.name) (\(launcher.path))."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Detected \(launcher.name) at \(launcher.path), but CMAKE_*_COMPILER_LAUNCHER env needs configuration.",
            remediation: "Run `devmac apply --caches`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        guard let launcher = detectLauncher(runner: context.runner) else {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .warning,
                detail: "Neither sccache nor ccache installed; skipped CMake launcher setup (`brew install sccache` or `brew install ccache`)."
            )
        }
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }

        let extCacheRoot = context.externalVolumePath.map { "\($0)/devmac-cache.noindex" }
        let localCacheRoot = "\(context.localBuildRoot)/cache"
        let body = renderBody(launcher: launcher, context: context)
        let cmd = "Export CMAKE_C/CXX_COMPILER_LAUNCHER=\(launcher.path) in \(context.shellEnvFile)"
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would configure CMake C/C++ compiler caching via \(launcher.name).", commands: [cmd])
        }
        do {
            if launcher.name == "ccache" {
                let ccacheDir = "\(extCacheRoot ?? localCacheRoot)/ccache"
                if !context.fs.isDirectory(atPath: ccacheDir) {
                    try context.fs.createDirectory(atPath: ccacheDir)
                    records.append(RuleHelpers.makeDirectoryRevertRecord(
                        ruleID: metadata.id,
                        path: ccacheDir,
                        summary: "Remove \(ccacheDir) if empty",
                        context: context
                    ))
                }
            }
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "cmake-cache",
                body: body,
                preFormatted: true,
                context: context,
                dryRun: false,
                records: &records
            )
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured CMake compiler caching with \(launcher.name).",
                commands: [cmd]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}
