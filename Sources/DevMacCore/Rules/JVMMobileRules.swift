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
        [
            "~/.android/avd",
            "~/.gradle",
            "~/.pub-cache",
            "~/.cocoapods",
        ].map { fs.expandTilde($0) }.filter { fs.isDirectory(atPath: $0) }
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let targetRoot = context.preferredCacheRoot
        let envOK = RuleHelpers.shellEnvContains(section: "jvm-mobile", expectedSubstring: targetRoot, context: context)
            && RuleHelpers.shellEnvContains(section: "jvm-mobile", expectedSubstring: "PUB_CACHE", context: context)
            && RuleHelpers.shellEnvContains(section: "jvm-mobile", expectedSubstring: "ANDROID_AVD_HOME", context: context)
        let missingTM = existingMobileTMCaches(fs: context.fs).filter {
            !context.runner.run("/usr/bin/tmutil", ["isexcluded", $0]).stdout.contains("[Excluded]")
        }
        if envOK && missingTM.isEmpty {
            return AuditReportItem(
                metadata: metadata,
                status: .configured,
                detail: "Mount-aware Flutter/CocoaPods/AVD caches configured at \(targetRoot) (Gradle home kept coherent at ~/.gradle) and local AVD/Gradle dirs excluded from Time Machine."
            )
        }
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "JVM/mobile cache offload pending (env=\(envOK ? "ok" : "missing"), unexcluded TM dirs=\(missingTM.count)).",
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
        let missingTM = existingMobileTMCaches(fs: context.fs).filter {
            !context.runner.run("/usr/bin/tmutil", ["isexcluded", $0]).stdout.contains("[Excluded]")
        }
        var cmds = ["Write mount-aware Pub/CocoaPods/AVD env block to \(context.shellEnvFile) (\(activeRoot))"]
        for p in missingTM { cmds.append("tmutil addexclusion \"\(p)\"") }

        if dryRun {
            return ActionOutcome(
                ruleID: metadata.id,
                title: metadata.title,
                status: .wouldApply,
                detail: "Would offload Flutter pub, CocoaPods & Android AVD caches to \(activeRoot) and exclude \(missingTM.count) local dir(s) from Time Machine.",
                commands: cmds
            )
        }
        do {
            for item in Self.exports {
                if let sub = item.subpath {
                    try context.fs.createDirectory(atPath: "\(activeRoot)/\(sub)")
                }
            }
            _ = try RuleHelpers.upsertShellEnvSection(
                ruleID: metadata.id,
                section: "jvm-mobile",
                body: body,
                preFormatted: true,
                context: context,
                dryRun: false,
                records: &records
            )
            var excluded: [String] = []
            for p in missingTM {
                if context.runner.run("/usr/bin/tmutil", ["addexclusion", p]).succeeded {
                    excluded.append(p)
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

    public func audit(context: SettingContext) -> AuditReportItem {
        let path = gradlePropertiesPath(context: context)
        if let existing = try? context.fs.readString(atPath: path),
           ManagedBlock.contains(section: "gradle", in: existing) {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Managed devmac Gradle tuning block active in \(path).")
        }
        let agentic = context.profile.includes(.agentic)
        let heap = context.hardware.gradleHeapMiB(agentic: agentic)
        let workers = context.hardware.gradleWorkers(agentic: agentic)
        return AuditReportItem(
            metadata: metadata,
            status: .needsAction,
            detail: "Gradle properties not yet hardware-sized (planned: -Xmx\(heap)m, workers=\(workers), parallel=true, caching=true at \(path)).",
            remediation: "Run `devmac apply --jvm-mobile`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        if audit(context: context).status == .configured {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .alreadyConfigured, detail: "Already configured.")
        }
        let path = gradlePropertiesPath(context: context)
        let agentic = context.profile.includes(.agentic)
        let heap = context.hardware.gradleHeapMiB(agentic: agentic)
        let workers = context.hardware.gradleWorkers(agentic: agentic)
        let blockBody = """
        org.gradle.jvmargs=-Xmx\(heap)m -XX:MaxMetaspaceSize=768m -Dfile.encoding=UTF-8
        org.gradle.workers.max=\(workers)
        org.gradle.parallel=true
        org.gradle.caching=true
        """
        let cmd = "Update managed block in \(path) (-Xmx\(heap)m, workers=\(workers))"
        if dryRun {
            return ActionOutcome(ruleID: metadata.id, title: metadata.title, status: .wouldApply, detail: "Would write hardware-sized Gradle properties to \(path).", commands: [cmd])
        }
        do {
            let existing = (try? context.fs.readString(atPath: path)) ?? ""
            let updated = ManagedBlock.upsert(section: "gradle", body: blockBody, in: existing)
            try RuleHelpers.snapshotFileForRevert(
                ruleID: metadata.id,
                path: path,
                context: context,
                records: &records,
                summary: "Restore \(path)"
            )
            try context.fs.writeString(updated, toPath: path)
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
