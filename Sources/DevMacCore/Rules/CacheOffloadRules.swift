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

    public func audit(context: SettingContext) -> AuditReportItem {
        let targetRoot = context.preferredCacheRoot
        let configured = RuleHelpers.shellEnvContains(section: "caches", expectedSubstring: targetRoot, context: context)
            && RuleHelpers.shellEnvContains(section: "caches", expectedSubstring: "UV_LINK_MODE", context: context)
        if configured {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Mount-aware multi-stack caches configured at \(targetRoot) (with UV_LINK_MODE=clone; pnpm store kept on workspace volume)."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Multi-stack cache offload env not yet configured (target: \(targetRoot)).",
            remediation: "Run `devmac apply --caches` (add `--ext-volume /Volumes/<APFS>` to offload off internal SSD)."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Multi-stack cache offload already configured.")
        }
        if let ext = context.externalVolumePath {
            if case .rejected(let reason, _) = VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
            }
        }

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

        let goBin = context.runner.which("go")
        var cmds = ["Write mount-aware cache env block to \(context.shellEnvFile) (root: \(activeRoot))"]
        if goBin != nil {
            cmds.append("go env -w GOCACHE=\"\(activeRoot)/go/build\" GOMODCACHE=\"\(activeRoot)/go/mod\"")
        }

        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would route Go, uv (APFS clone), pip, npm, bun, Playwright & Homebrew caches to \(activeRoot) with automatic local fallback (pnpm hardlink store preserved).",
                commands: cmds
            )
        }

        do {
            for item in Self.cacheExports {
                if let sub = item.subpath {
                    try context.fs.createDirectory(atPath: "\(activeRoot)/\(sub)")
                }
            }
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "caches",
                body: body,
                preFormatted: true,
                context: context,
                dryRun: false,
                records: &records
            )

            if let goBin {
                for (key, sub) in [("GOCACHE", "go/build"), ("GOMODCACHE", "go/mod")] {
                    let prior = RuleHelpers.readPersistedGoEnv(key: key, goBin: goBin, runner: context.runner, fs: context.fs)
                    let target = "\(activeRoot)/\(sub)"
                    if prior != target {
                        let res = context.runner.run(goBin, ["env", "-w", "\(key)=\(target)"])
                        if res.succeeded {
                            records.append(RevertRecord(
                                ruleID: metadata.id,
                                kind: .goEnvRestore,
                                summary: "Restore go env \(key)",
                                payload: ["key": key, "prior": prior ?? "__ABSENT__"]
                            ))
                        } else {
                            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: "go env -w \(key) failed: \(res.stderr)")
                        }
                    }
                }
            }

            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured mount-aware multi-stack caches at \(activeRoot) (pnpm store left on workspace volume for hardlinks).",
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

    public func audit(context: SettingContext) -> AuditReportItem {
        guard let launcher = detectLauncher(runner: context.runner) else {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Neither `sccache` nor `ccache` found on PATH for C/C++ CMake build caching.",
                remediation: "Install via `brew install sccache` or `brew install ccache`, then re-run `devmac apply --caches`."
            )
        }
        if RuleHelpers.shellEnvContains(section: "cmake-cache", expectedSubstring: launcher.path, context: context) {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "CMake C/C++ compiler launcher configured with \(launcher.name) (\(launcher.path))."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Detected \(launcher.name) at \(launcher.path), but CMAKE_*_COMPILER_LAUNCHER is not configured.",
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
        let exports: [(key: String, subpath: String?)] = launcher.name == "ccache" ? [("CCACHE_DIR", "ccache")] : []
        let body = RuleHelpers.renderMountAwareEnv(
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
        let cmd = "Export CMAKE_C/CXX_COMPILER_LAUNCHER=\(launcher.path) in \(context.shellEnvFile)"
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would configure CMake C/C++ compiler caching via \(launcher.name).", commands: [cmd])
        }
        do {
            if launcher.name == "ccache" {
                try context.fs.createDirectory(atPath: "\(extCacheRoot ?? localCacheRoot)/ccache")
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
