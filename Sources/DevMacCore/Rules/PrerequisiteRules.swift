import Foundation

public struct XcodeCLTRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "prereq.xcode-clt",
        category: .prerequisites,
        title: "Verify Xcode Command Line Tools (git, clang, make, swift)",
        summary: "Required on fresh Macs before invoking /usr/bin/git or compiling native extensions (avoids unexpected CLT GUI install popups).",
        profile: .standard,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public static func isInstalled(runner: CommandRunner) -> Bool {
        let res = runner.run("/usr/bin/xcode-select", ["-p"])
        return res.succeeded && !res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func audit(context: SettingContext) -> AuditReportItem {
        let res = context.runner.run("/usr/bin/xcode-select", ["-p"])
        let path = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if res.succeeded && !path.isEmpty {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Xcode Command Line Tools active at \(path).")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Xcode Command Line Tools are not installed yet (/usr/bin/git is only an Apple stub).",
            remediation: "Run `xcode-select --install` to install Apple's Command Line Tools."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let item = audit(context: context)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: item.status == .configured ? .alreadyConfigured : .warning,
            detail: item.detail
        )
    }
}

public struct Rosetta2AuditRule: SettingRule {
    public let metadata = SettingMetadata(
        id: "prereq.rosetta",
        category: .prerequisites,
        title: "Verify Rosetta 2 availability on Apple Silicon",
        summary: "Read-only check on arm64 Macs so x86_64 dev CLIs, legacy Docker images, and prebuilt native addons don't fail unexpectedly.",
        profile: .standard,
        automation: .auditOnly,
        reversible: true
    )

    public init() {}

    public func audit(context: SettingContext) -> AuditReportItem {
        guard context.hardware.architecture == "arm64" else {
            return AuditReportItem(metadata: metadata, status: .notApplicable, detail: "Rosetta 2 is only applicable on Apple Silicon (arm64).")
        }
        if context.fs.fileExists(atPath: "/Library/Apple/usr/share/rosetta/rosetta") {
            return AuditReportItem(metadata: metadata, status: .configured, detail: "Rosetta 2 is installed on Apple Silicon.")
        }
        return AuditReportItem(
            metadata: metadata,
            status: .warning,
            detail: "Rosetta 2 is not installed (optional, but needed by some x86_64 CLIs and container images).",
            remediation: "Install via `softwareupdate --install-rosetta --agree-to-license`."
        )
    }

    public func apply(context: SettingContext, dryRun: Bool, records: inout [RevertRecord]) -> ActionOutcome {
        let item = audit(context: context)
        return ActionOutcome(
            ruleID: metadata.id,
            title: metadata.title,
            status: item.status == .configured ? .alreadyConfigured : .warning,
            detail: item.detail
        )
    }
}
