import Foundation

public struct DetectedToolchain: Codable, Sendable, Equatable {
    public let module: OptInModule
    public let cliFlag: String
    public let evidence: String

    public init(module: OptInModule, cliFlag: String, evidence: String) {
        self.module = module
        self.cliFlag = cliFlag
        self.evidence = evidence
    }
}

public struct ShellDiscoveryInfo: Codable, Sendable, Equatable {
    public let detectedShell: String
    public let loginShellPath: String
    public let zdotdir: String?
    public let shellRCFile: String?
    public let shellEnvFile: String
    public let declarativeDotfileHints: [String]
    public let zshNonInteractiveStatus: String
    public let zshrcEarlyReturnLine: Int?

    public init(
        detectedShell: String,
        loginShellPath: String,
        zdotdir: String?,
        shellRCFile: String?,
        shellEnvFile: String,
        declarativeDotfileHints: [String],
        zshNonInteractiveStatus: String,
        zshrcEarlyReturnLine: Int?
    ) {
        self.detectedShell = detectedShell
        self.loginShellPath = loginShellPath
        self.zdotdir = zdotdir
        self.shellRCFile = shellRCFile
        self.shellEnvFile = shellEnvFile
        self.declarativeDotfileHints = declarativeDotfileHints
        self.zshNonInteractiveStatus = zshNonInteractiveStatus
        self.zshrcEarlyReturnLine = zshrcEarlyReturnLine
    }
}

public struct ExistingConfigFlags: Codable, Sendable, Equatable {
    public let hasProfileManifest: Bool
    public let hasCargoConfig: Bool
    public let cargoConfigPath: String
    public let hasSSHConfig: Bool
    public let hasSudoLocal: Bool
    public let hasPausedExternalOffload: Bool
    public let activeReceiptCount: Int

    public init(
        hasProfileManifest: Bool,
        hasCargoConfig: Bool,
        cargoConfigPath: String,
        hasSSHConfig: Bool,
        hasSudoLocal: Bool,
        hasPausedExternalOffload: Bool,
        activeReceiptCount: Int
    ) {
        self.hasProfileManifest = hasProfileManifest
        self.hasCargoConfig = hasCargoConfig
        self.cargoConfigPath = cargoConfigPath
        self.hasSSHConfig = hasSSHConfig
        self.hasSudoLocal = hasSudoLocal
        self.hasPausedExternalOffload = hasPausedExternalOffload
        self.activeReceiptCount = activeReceiptCount
    }
}

public struct HostDiscoveryReport: Codable, Sendable, Equatable {
    public let version: String
    public let hardware: HardwareProfile
    public let bootVolumeFreeGiB: Int
    public let bootVolumeTotalGiB: Int
    public let memoryBudget: HostMemoryBudgetReport
    public let detectedToolchains: [DetectedToolchain]
    public let qualifiedExternalVolumes: [VolumeInfo]
    public let otherExternalVolumes: [VolumeInfo]
    public let shell: ShellDiscoveryInfo
    public let sudoCached: Bool
    public let existingConfigs: ExistingConfigFlags
    public let savedManifest: HostManifest?
    public let actionableAuditItems: [AuditReportItem]

    public init(
        version: String,
        hardware: HardwareProfile,
        bootVolumeFreeGiB: Int,
        bootVolumeTotalGiB: Int,
        memoryBudget: HostMemoryBudgetReport,
        detectedToolchains: [DetectedToolchain],
        qualifiedExternalVolumes: [VolumeInfo],
        otherExternalVolumes: [VolumeInfo],
        shell: ShellDiscoveryInfo,
        sudoCached: Bool,
        existingConfigs: ExistingConfigFlags,
        savedManifest: HostManifest?,
        actionableAuditItems: [AuditReportItem]
    ) {
        self.version = version
        self.hardware = hardware
        self.bootVolumeFreeGiB = bootVolumeFreeGiB
        self.bootVolumeTotalGiB = bootVolumeTotalGiB
        self.memoryBudget = memoryBudget
        self.detectedToolchains = detectedToolchains
        self.qualifiedExternalVolumes = qualifiedExternalVolumes
        self.otherExternalVolumes = otherExternalVolumes
        self.shell = shell
        self.sudoCached = sudoCached
        self.existingConfigs = existingConfigs
        self.savedManifest = savedManifest
        self.actionableAuditItems = actionableAuditItems
    }
}

/// Fast (<1s), read-only single-shot discovery engine designed for coding agents (`devmac discover --json`).
/// Never runs slow recursive `du` scans (`disk-audit`) and never mutates host state.
public enum HostDiscoveryEngine {
    public static func detectDeclarativeDotfileHints(
        fs: FileSystemProviding,
        shellRCFile: String?
    ) -> [String] {
        var hints: [String] = []
        if fs.isDirectory(atPath: fs.expandTilde("~/.local/share/chezmoi"))
            || fs.isDirectory(atPath: fs.expandTilde("~/.config/chezmoi")) {
            hints.append("chezmoi")
        }
        if fs.isDirectory(atPath: fs.expandTilde("~/.config/home-manager"))
            || fs.isDirectory(atPath: fs.expandTilde("~/.config/nix-darwin")) {
            hints.append("nix/home-manager")
        }
        if let rc = shellRCFile, fs.isSymlink(atPath: rc) {
            let dest = fs.symlinkDestination(atPath: rc) ?? ""
            if dest.contains("/nix/store/") {
                if !hints.contains("nix/home-manager") { hints.append("nix/home-manager") }
            } else {
                hints.append("symlinked-rc (\(URL(fileURLWithPath: rc).lastPathComponent) -> \(dest))")
            }
        }
        if fs.isDirectory(atPath: fs.expandTilde("~/.config/zsh/conf.d")) {
            hints.append("modular ~/.config/zsh/conf.d")
        }
        return hints
    }

    public static func run(
        fs: FileSystemProviding,
        runner: CommandRunner,
        hardware: HardwareProfile
    ) -> HostDiscoveryReport {
        let manifestStore = HostManifestStore(fs: fs)
        let savedManifest = try? manifestStore.load()
        let bootVol = VolumeInspector.inspectVolume(atPath: "/", runner: runner, fs: fs)

        let allExtVolumes = VolumeInspector.listExternalVolumes(runner: runner, fs: fs)
        let qualifiedVolumes = allExtVolumes.filter { $0.isAPFS && $0.isWritable && $0.freeGiB >= 10 }
        let otherVolumes = allExtVolumes.filter { !($0.isAPFS && $0.isWritable && $0.freeGiB >= 10) }

        let detectedMap = AppDetector.detectToolchainModules(fs: fs, runner: runner)
        let detectedToolchains = detectedMap.keys.sorted().map { mod in
            DetectedToolchain(module: mod, cliFlag: mod.cliFlag, evidence: detectedMap[mod] ?? "")
        }

        let context: SettingContext
        if let m = savedManifest {
            context = SettingContext(
                fs: fs,
                runner: runner,
                hardware: hardware,
                profile: m.profile,
                role: m.role,
                preset: m.preset,
                externalVolumePath: m.externalVolumePath,
                expectedExternalVolumeUUID: m.externalVolumeUUID,
                gpuWiredLimitGiB: m.gpuWiredLimitGiB,
                rustOptions: m.rustOptions,
                noShellRC: m.noShellRC,
                enabledModules: Set(m.enabledModules)
            )
        } else {
            context = SettingContext(
                fs: fs,
                runner: runner,
                hardware: hardware,
                profile: .standard
            )
        }

        let auditSummary = DevMacEngine.audit(context: context)
        let actionable = auditSummary.items.filter {
            $0.status == .needsAction || $0.status == .warning || $0.status == .guidedRequired || $0.status == .error
        }

        let zdotdir: String?
        if context.detectedShell == .zsh {
            let resolved = RuleHelpers.resolveZshConfigDirectory(fs: fs)
            let normHome = RuleHelpers.normalizeMountPath(fs.homeDirectory)
            zdotdir = (resolved != normHome) ? resolved : nil
        } else {
            zdotdir = nil
        }

        let zshStatusStr: String
        let earlyReturnLine: Int?
        switch RuleHelpers.inspectZshNonInteractiveEnv(context: context) {
        case .notApplicable:
            zshStatusStr = "not-applicable"
            earlyReturnLine = nil
        case .coveredByZshenv:
            zshStatusStr = "covered-by-zshenv"
            earlyReturnLine = nil
        case .zshrcOnly:
            zshStatusStr = "zshrc-only"
            earlyReturnLine = nil
        case .earlyReturnInZshrc(let line):
            zshStatusStr = "early-return-in-zshrc"
            earlyReturnLine = line
        }

        let shellInfo = ShellDiscoveryInfo(
            detectedShell: context.detectedShell.rawValue,
            loginShellPath: fs.loginShellPath,
            zdotdir: zdotdir,
            shellRCFile: context.shellRCFile,
            shellEnvFile: context.shellEnvFile,
            declarativeDotfileHints: detectDeclarativeDotfileHints(fs: fs, shellRCFile: context.shellRCFile),
            zshNonInteractiveStatus: zshStatusStr,
            zshrcEarlyReturnLine: earlyReturnLine
        )

        let sudoCached = runner.isRoot || runner.run("/usr/bin/sudo", ["-n", "true"]).succeeded
        let cargoPath = RuleHelpers.resolveCargoConfigPath(fs: fs)
        let activeReceipts = ReceiptStore(fs: fs).listReceipts().filter { !$0.receipt.isReverted }.count
        let pausedExists = ExternalOffloadManager.loadPausedState(fs: fs)?.isEmpty == false

        let existing = ExistingConfigFlags(
            hasProfileManifest: savedManifest != nil,
            hasCargoConfig: fs.fileExists(atPath: cargoPath),
            cargoConfigPath: cargoPath,
            hasSSHConfig: fs.fileExists(atPath: fs.expandTilde("~/.ssh/config")),
            hasSudoLocal: fs.fileExists(atPath: TouchIDSudoRule.sudoLocalPath),
            hasPausedExternalOffload: pausedExists,
            activeReceiptCount: activeReceipts
        )

        let memBudget = HostMemoryBudget.inspect(hardware: hardware, fs: fs, runner: runner)

        return HostDiscoveryReport(
            version: CLIParser.versionString,
            hardware: hardware,
            bootVolumeFreeGiB: bootVol?.freeGiB ?? 0,
            bootVolumeTotalGiB: bootVol?.totalGiB ?? 0,
            memoryBudget: memBudget,
            detectedToolchains: detectedToolchains,
            qualifiedExternalVolumes: qualifiedVolumes,
            otherExternalVolumes: otherVolumes,
            shell: shellInfo,
            sudoCached: sudoCached,
            existingConfigs: existing,
            savedManifest: savedManifest,
            actionableAuditItems: actionable
        )
    }
}
