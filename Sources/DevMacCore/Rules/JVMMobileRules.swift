import Foundation

public struct JVMCacheOffloadRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "jvm.cache-offload",
        category: .jvmMobile,
        title: "Offload Flutter pub, CocoaPods & Android AVD caches + Gradle/AVD Time Machine exclusions",
        summary: "Routes PUB_CACHE, CP_HOME_DIR, and ANDROID_AVD_HOME via mount-aware shell env (keeping ~/.gradle coherent with gradle.properties) and excludes bulky Android AVD/Gradle caches from Time Machine.",
        module: .jvmMobile,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    /// Note: intentionally leaves `GRADLE_USER_HOME` at `~/.gradle` so `JVMGradleTuningRule`'s `~/.gradle/gradle.properties`
    /// and any user init scripts stay coherent, while excluding `~/.gradle` from Time Machine snapshots.
    private static let exports: [(key: String, subpath: String?)] = [
        ("PUB_CACHE", "pub-cache"),
        ("CP_HOME_DIR", "cocoapods"),
        ("ANDROID_AVD_HOME", "android-avd"),
    ]

    private func existingMobileTMCaches(fs: FileSystemProviding) -> [String] {
        // Exclude disposable Gradle cache/wrapper subdirectories rather than all of ~/.gradle
        // so user gradle.properties and init scripts remain backed up by Time Machine.
        [
            "~/.android/avd",
            "~/.gradle/caches",
            "~/.gradle/wrapper",
            "~/.pub-cache",
            "~/.cocoapods",
        ].map { fs.expandTilde($0) }.filter { fs.isDirectory(atPath: $0) }
    }

    private func renderBody(context: SettingContext) -> (body: String, activeRoot: String) {
        let extCache = context.externalVolumePath.map { "\($0)/devmac-cache.noindex" }
        let localCache = "\(context.localBuildRoot)/cache"
        let activeRoot = extCache ?? localCache
        let body = RuleHelpers.renderMountAwareEnv(
            rootVarName: "_DEVMAC_JVM_CACHE",
            externalRoot: extCache,
            localFallbackRoot: localCache,
            exports: Self.exports,
            for: context.detectedShell
        )
        return (body, activeRoot)
    }

    private func probeMobileTMCaches(context: SettingContext) -> (included: [String], unknown: [(path: String, reason: String)]) {
        var included: [String] = []
        var unknown: [(String, String)] = []
        for path in existingMobileTMCaches(fs: context.fs) {
            switch RuleHelpers.probeTimeMachineExclusion(path, runner: context.runner) {
            case .excluded: break
            case .included: included.append(path)
            case .unknown(let err): unknown.append((path, err))
            }
        }
        return (included, unknown)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let (expectedBody, activeRoot) = renderBody(context: context)
        let envOK = RuleHelpers.shellEnvSectionMatches(section: "jvm-mobile", expectedBody: expectedBody, preFormatted: true, context: context)
        let (missingTM, unknownTM) = probeMobileTMCaches(context: context)
        if envOK && missingTM.isEmpty && unknownTM.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Mount-aware Flutter/CocoaPods/AVD caches configured at \(activeRoot) (Gradle home kept coherent at ~/.gradle) and local AVD/Gradle cache dirs excluded from Time Machine."
            )
        }
        if envOK && missingTM.isEmpty && !unknownTM.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "JVM/mobile cache env configured, but Time Machine status unknown for \(unknownTM.count) dir(s).",
                remediation: "Inspect `tmutil isexcluded` on the affected directories.",
                suggestedItems: unknownTM.map(\.path)
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "JVM/mobile cache offload pending (env=\(envOK ? "ok" : "needs-update"), unexcluded TM dirs=\(missingTM.count)).",
            remediation: "Run `devmac apply --jvm-mobile`.",
            suggestedItems: missingTM
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        if let ext = context.externalVolumePath {
            if case .rejected(let reason, _) = VolumeInspector.validateForRustBuilds(atPath: ext, runner: context.runner, fs: context.fs) {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: reason)
            }
        }
        let (body, activeRoot) = renderBody(context: context)
        let (missingTM, unknownTM) = probeMobileTMCaches(context: context)
        var cmds = ["Write mount-aware Pub/CocoaPods/AVD env block to \(context.shellEnvFile) (\(activeRoot))"]
        for p in missingTM { cmds.append("tmutil addexclusion \"\(p)\"") }

        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would offload Flutter pub, CocoaPods & Android AVD caches to \(activeRoot) and exclude \(missingTM.count) local cache dir(s) from Time Machine.",
                commands: cmds
            )
        }
        do {
            for item in Self.exports {
                if let sub = item.subpath {
                    let dir = "\(activeRoot)/\(sub)"
                    if !context.fs.isDirectory(atPath: dir) {
                        try context.fs.createDirectory(atPath: dir)
                        records.append(RevertRecord(
                            ruleID: metadata.id,
                            kind: .removeDirectoryIfEmpty,
                            summary: "Remove \(dir) if empty",
                            payload: ["path": dir]
                        ))
                    }
                }
            }
            if !RuleHelpers.shellEnvSectionMatches(section: "jvm-mobile", expectedBody: body, preFormatted: true, context: context) {
                _ = try RuleHelpers.upsertShellEnvSection(
                    ruleID: metadata.id,
                    section: "jvm-mobile",
                    body: body,
                    preFormatted: true,
                    context: context,
                    dryRun: false,
                    records: &records
                )
            }
            var excluded: [String] = []
            var tmFailures: [String] = unknownTM.map { "\($0.path): prior TM state unknown (\($0.reason))" }
            for p in missingTM {
                let res = context.runner.run("/usr/bin/tmutil", ["addexclusion", p])
                if res.succeeded {
                    excluded.append(p)
                } else {
                    tmFailures.append("\(p): \(res.stderr.isEmpty ? res.stdout : res.stderr)")
                }
            }
            if !excluded.isEmpty {
                records.append(RevertRecord(
                    ruleID: metadata.id,
                    kind: .tmutilRemoveExclusions,
                    summary: "Remove Time Machine exclusions from JVM/mobile caches",
                    payload: ["paths": excluded.joined(separator: "\n")]
                ))
            }
            if !tmFailures.isEmpty {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .failed,
                    detail: "Failed excluding \(tmFailures.count) JVM/mobile cache dir(s) from Time Machine: \(tmFailures.joined(separator: "; "))",
                    commands: cmds
                )
            }
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured mount-aware Flutter/CocoaPods/AVD cache offload at \(activeRoot) (preserving coherent ~/.gradle).",
                commands: cmds
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct JVMGradleTuningRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "jvm.gradle-tuning",
        category: .jvmMobile,
        title: "Configure hardware-sized Gradle daemon RAM & worker caps",
        summary: "Writes a managed block in ~/.gradle/gradle.properties (or live GRADLE_USER_HOME) capping Gradle JVM heap & workers and enabling parallel builds + build cache.",
        module: .jvmMobile,
        automation: .autoUser,
        reversible: true
    )

    public init() {}

    private func gradlePropertiesPath(context: SettingContext) -> String {
        if let customHome = context.fs.environmentVariable("GRADLE_USER_HOME"), !customHome.isEmpty {
            return "\(customHome)/gradle.properties"
        }
        return context.fs.expandTilde("~/.gradle/gradle.properties")
    }

    private static let managedGradleKeys: Set<String> = [
        "org.gradle.jvmargs",
        "org.gradle.workers.max",
        "org.gradle.parallel",
        "org.gradle.caching",
    ]

    public static func externalConflictingGradleKeys(in content: String) -> [String] {
        let stripped = ManagedBlock.remove(section: "gradle", from: content)
        var conflicts = Set<String>()
        for rawLine in stripped.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("!") { continue }
            let key = trimmed.prefix { $0 != "=" && $0 != ":" && !$0.isWhitespace }
            let keyStr = String(key)
            if managedGradleKeys.contains(keyStr) {
                conflicts.insert(keyStr)
            }
        }
        return conflicts.sorted()
    }

    private func renderBlockBody(context: SettingContext) -> (body: String, heap: Int, workers: Int) {
        let agentic = context.profile.includes(.agentic)
        let heap = context.hardware.gradleHeapMiB(agentic: agentic)
        let workers = context.hardware.gradleWorkers(agentic: agentic)
        let body = """
        org.gradle.jvmargs=-Xmx\(heap)m -XX:MaxMetaspaceSize=768m -Dfile.encoding=UTF-8
        org.gradle.workers.max=\(workers)
        org.gradle.parallel=true
        org.gradle.caching=true
        """
        return (body, heap, workers)
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let path = gradlePropertiesPath(context: context)
        let existing: String
        switch RuleHelpers.inspectExistingUTF8(atPath: path, fs: context.fs) {
        case .absent: existing = ""
        case .content(let text): existing = text
        case .unreadable(let err):
            return AuditReportItem(metadata: metadata, status: .error, detail: err)
        }
        do {
            try ManagedBlock.validate(section: "gradle", in: existing)
        } catch {
            return AuditReportItem(metadata: metadata, status: .error, detail: "\(path): \(error.localizedDescription)")
        }
        let (expectedBody, heap, workers) = renderBlockBody(context: context)
        let conflicts = Self.externalConflictingGradleKeys(in: existing)
        if !conflicts.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .warning,
                detail: "Existing \(path) already defines custom Gradle keys (\(conflicts.joined(separator: ", "))); devmac will preserve your file and write a recommended snippet to ~/.config/devmac/gradle-recommended.properties.",
                remediation: "Review and merge ~/.config/devmac/gradle-recommended.properties manually into \(path)."
            )
        }
        if ManagedBlock.extract(section: "gradle", from: existing) == expectedBody {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Managed devmac Gradle tuning block active and up to date in \(path).")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Gradle properties not yet hardware-sized (planned: -Xmx\(heap)m, workers=\(workers), parallel=true, caching=true at \(path)).",
            remediation: "Run `devmac apply --jvm-mobile`."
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
        let path = gradlePropertiesPath(context: context)
        let existing: String
        switch RuleHelpers.inspectExistingUTF8(atPath: path, fs: context.fs) {
        case .absent: existing = ""
        case .content(let text): existing = text
        case .unreadable(let err):
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: err)
        }

        let (blockBody, heap, workers) = renderBlockBody(context: context)
        let conflicts = Self.externalConflictingGradleKeys(in: existing)
        if !conflicts.isEmpty {
            let recommendedPath = "\(context.devmacConfigDir)/gradle-recommended.properties"
            let snippet = ManagedBlock.upsert(section: "gradle", body: blockBody, in: "")
            let cmd = "Write recommended Gradle snippet to \(recommendedPath)"
            if dryRun {
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .warning,
                    detail: "Existing \(path) already defines custom Gradle keys (\(conflicts.joined(separator: ", "))). Would write non-destructive snippet to \(recommendedPath) instead of overriding your settings.",
                    commands: [cmd]
                )
            }
            do {
                if (try? context.fs.readString(atPath: recommendedPath)) != snippet {
                    try RuleHelpers.writeManagedFile(
                        ruleID: metadata.id,
                        path: recommendedPath,
                        content: snippet,
                        summary: "Restore or remove recommended Gradle snippet",
                        context: context,
                        records: &records
                    )
                }
                return ActionOutcome(
                    ruleID: metadata.id,
                    title: metadata.title,
                    status: .warning,
                    detail: "Preserved your existing \(path) (conflicting keys: \(conflicts.joined(separator: ", "))). Wrote ready-to-merge config to \(recommendedPath).",
                    commands: [cmd]
                )
            } catch {
                return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
            }
        }

        let cmd = "Update managed block in \(path) (-Xmx\(heap)m, workers=\(workers))"
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would write hardware-sized Gradle properties to \(path).", commands: [cmd])
        }
        do {
            let updated = try ManagedBlock.safeUpsert(section: "gradle", body: blockBody, in: existing)
            try RuleHelpers.writeManagedFile(
                ruleID: metadata.id,
                path: path,
                content: updated,
                managedSection: "gradle",
                summary: "Restore \(path)",
                context: context,
                records: &records
            )
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .applied,
                detail: "Configured hardware-sized Gradle properties (-Xmx\(heap)m, workers=\(workers)) in \(path).",
                commands: [cmd]
            )
        } catch {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .failed, detail: error.localizedDescription)
        }
    }
}

public struct JVMMobileAuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "jvm.mobile-audit",
        category: .jvmMobile,
        title: "Audit Android SDK, AVDs, Gradle wrappers & Flutter toolchain hygiene",
        summary: "Surfaces stale Gradle wrapper distributions, large Android AVD images, and missing ANDROID_HOME / Flutter / Java paths.",
        module: .jvmMobile,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        var found: [String] = []
        var warnings: [String] = []

        if let java = context.runner.which("java") { found.append("java: \(java)") }
        if let gradle = context.runner.which("gradle") { found.append("gradle: \(gradle)") }
        if let flutter = context.runner.which("flutter") { found.append("flutter: \(flutter)") }
        if let adb = context.runner.which("adb") { found.append("adb: \(adb)") }

        let wrapperDists = context.fs.expandTilde("~/.gradle/wrapper/dists")
        let dists = context.fs.listDirectory(atPath: wrapperDists)
        if dists.count > 4 {
            warnings.append("\(dists.count) cached Gradle wrapper distributions in \(wrapperDists)")
        }

        let avdDir = context.fs.expandTilde("~/.android/avd")
        let avds = context.fs.listDirectory(atPath: avdDir).filter { $0.hasSuffix(".avd") }
        if avds.count > 2 {
            warnings.append("\(avds.count) Android AVD image(s) in \(avdDir) (each image is typically 4-12 GB)")
        }

        let androidSDK = context.fs.expandTilde("~/Library/Android/sdk")
        if context.fs.isDirectory(atPath: androidSDK) && context.fs.environmentVariable("ANDROID_HOME") == nil {
            warnings.append("Android SDK exists at \(androidSDK) but ANDROID_HOME is not exported in live environment")
        }

        if found.isEmpty && warnings.isEmpty {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "No JVM, Android, or Flutter toolchains detected.")
        }
        if warnings.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: found.joined(separator: " | "))
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: (found.isEmpty ? "" : found.joined(separator: " | ") + " | ") + "\(warnings.count) mobile/JVM hygiene note(s).",
            remediation: "Run `devmac disk-audit` to inspect AVD and Gradle wrapper sizes.",
            suggestedItems: warnings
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
