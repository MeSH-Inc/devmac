import Foundation

public enum RustRoutingMode: String, CaseIterable, Codable, Sendable {
    /// Uses native Cargo `build.build-dir` with `{workspace-path-hash}` on Rust >= 1.91,
    /// falling back to per-workspace external target wrapper on older Cargo.
    case auto
    /// Explicitly writes Cargo 1.91+ `build.build-dir = "<ext>/devmac-build.noindex/cargo/{workspace-path-hash}"`.
    case nativeBuildDir = "build-dir"
    /// Installs `~/.local/bin/devmac-cargo` per-workspace target routing wrapper.
    case workspaceWrapper = "wrapper"
    /// Single shared `build.target-dir` (simple, single-agent friendly, serializes parallel builds).
    case globalTargetDir = "global-target"
    /// Do not alter target/build directory routing.
    case none
}

public enum RustCacheBackend: String, CaseIterable, Codable, Sendable {
    /// Mozilla sccache (mature, Homebrew-bottled, paired with stable-TMPDIR LaunchAgent).
    case sccache
    /// kunobi-ninja/kache (blake3 + SQLite + zero-copy APFS reflinks/hardlinks).
    case kache
    /// zackees/zccache (persistent daemon + redb + APFS reflinks/hardlinks).
    case zccache
    /// No RUSTC_WRAPPER compiler cache.
    case none

    public var binaryName: String? {
        switch self {
        case .sccache: return "sccache"
        case .kache: return "kache"
        case .zccache: return "zccache"
        case .none: return nil
        }
    }

    public var installHint: String {
        switch self {
        case .sccache:
            return "brew install sccache"
        case .kache:
            return "Install kache from https://github.com/kunobi-ninja/kache (or `cargo install kache`)"
        case .zccache:
            return "Install zccache from https://github.com/zackees/zccache (or `cargo install zccache`)"
        case .none:
            return ""
        }
    }
}

public struct RustOptions: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var externalVolumePath: String?
    public var routingMode: RustRoutingMode
    public var cacheBackend: RustCacheBackend
    public var cacheSizeGiB: Int?
    public var ssdFriendlyDebugProfile: Bool
    public var ephemeralNonIncremental: Bool
    public var agenticConcurrency: Bool
    public var forceCargoConfigMerge: Bool

    public init(
        enabled: Bool = false,
        externalVolumePath: String? = nil,
        routingMode: RustRoutingMode = .auto,
        cacheBackend: RustCacheBackend = .sccache,
        cacheSizeGiB: Int? = nil,
        ssdFriendlyDebugProfile: Bool = true,
        ephemeralNonIncremental: Bool = false,
        agenticConcurrency: Bool = true,
        forceCargoConfigMerge: Bool = false
    ) {
        self.enabled = enabled
        self.externalVolumePath = externalVolumePath
        self.routingMode = routingMode
        self.cacheBackend = cacheBackend
        self.cacheSizeGiB = cacheSizeGiB
        self.ssdFriendlyDebugProfile = ssdFriendlyDebugProfile
        self.ephemeralNonIncremental = ephemeralNonIncremental
        self.agenticConcurrency = agenticConcurrency
        self.forceCargoConfigMerge = forceCargoConfigMerge
    }
}

public struct HardwareProfile: Codable, Sendable, Equatable {
    public let performanceCores: Int
    public let efficiencyCores: Int
    public let totalCores: Int
    public let memoryGiB: Int
    public let architecture: String
    public let macOSVersion: String
    public let hasBattery: Bool
    public let supportsHighPowerMode: Bool

    public init(
        performanceCores: Int,
        efficiencyCores: Int,
        totalCores: Int,
        memoryGiB: Int,
        architecture: String,
        macOSVersion: String,
        hasBattery: Bool = false,
        supportsHighPowerMode: Bool = false
    ) {
        self.performanceCores = max(1, performanceCores)
        self.efficiencyCores = max(0, efficiencyCores)
        self.totalCores = max(1, totalCores)
        self.memoryGiB = max(4, memoryGiB)
        self.architecture = architecture
        self.macOSVersion = macOSVersion
        self.hasBattery = hasBattery
        self.supportsHighPowerMode = supportsHighPowerMode
    }

    public var isAppleSilicon: Bool {
        architecture.lowercased().hasPrefix("arm64")
    }

    public func rustConcurrencyPlan(agentic: Bool) -> RustConcurrencyPlan {
        // Reserve headroom for parallel coding agents, LSPs, browsers, and macOS UI.
        let pCores = performanceCores
        let memCapJobs: Int
        switch memoryGiB {
        case ..<17: memCapJobs = 3
        case 17..<33: memCapJobs = 5
        case 33..<65: memCapJobs = 8
        default: memCapJobs = 10
        }

        let rawJobs: Int
        if agentic {
            // Roughly half of P-cores (clamped 2..6 for typical M-series, up to memCapJobs on Studio/Ultra).
            rawJobs = max(2, min(memCapJobs, max(2, pCores / 2)))
        } else {
            rawJobs = max(2, min(memCapJobs, max(2, pCores - 1)))
        }

        let testThreads: Int
        if agentic {
            testThreads = memoryGiB >= 48 && pCores >= 10 ? 3 : 2
        } else {
            testThreads = max(2, min(4, pCores / 2))
        }

        let cmakeParallel = agentic ? max(2, min(4, rawJobs)) : rawJobs

        return RustConcurrencyPlan(
            cargoJobs: rawJobs,
            testThreads: testThreads,
            rayonThreads: testThreads,
            cmakeParallel: cmakeParallel
        )
    }

    public func agentConcurrencyPlan(agentic: Bool) -> AgentConcurrencyPlan {
        let rust = rustConcurrencyPlan(agentic: agentic)
        let gomaxprocs = agentic ? max(2, min(8, performanceCores / 2)) : max(2, performanceCores)
        let ompThreads = agentic ? max(2, min(4, performanceCores / 2)) : max(2, min(8, performanceCores))
        let uvBuilds = agentic ? (memoryGiB >= 48 ? 3 : 2) : max(2, min(4, performanceCores / 2))
        return AgentConcurrencyPlan(
            gomaxprocs: gomaxprocs,
            ompThreads: ompThreads,
            openblasThreads: ompThreads,
            makeJobs: rust.cargoJobs,
            cmakeParallel: rust.cmakeParallel,
            uvConcurrentBuilds: uvBuilds
        )
    }

    public func xcodeCompileTasks(agentic: Bool) -> Int {
        let ramBound = max(2, memoryGiB / (agentic ? 5 : 3))
        let coreBound = agentic ? max(2, performanceCores / 2) : performanceCores
        return max(2, min(coreBound, ramBound))
    }

    public var maxSafeGPUWiredLimitGiB: Int {
        guard isAppleSilicon, memoryGiB >= 16 else { return 0 }
        return max(0, min(memoryGiB - 6, Int(Double(memoryGiB) * 0.85)))
    }

    /// Computes a safe wired GPU memory ceiling (in MiB) for Apple Silicon local-AI workloads.
    /// Defaults to `min(75% RAM, RAM - 8 GiB)` on >=24 GiB Apple Silicon Macs so macOS WindowServer never starves.
    public func recommendedGPUWiredLimitMiB(overrideGiB: Int? = nil) -> Int? {
        guard isAppleSilicon else { return nil }
        if let overrideGiB {
            guard memoryGiB >= 16, overrideGiB >= 8 else { return nil }
            let clamped = min(overrideGiB, maxSafeGPUWiredLimitGiB)
            return clamped >= 8 ? clamped * 1024 : nil
        }
        guard memoryGiB >= 24 else { return nil }
        let targetGiB = min(Int(Double(memoryGiB) * 0.75), memoryGiB - 8)
        return targetGiB >= 12 ? targetGiB * 1024 : nil
    }

    public func gradleHeapMiB(agentic: Bool) -> Int {
        switch memoryGiB {
        case ..<20: return agentic ? 2048 : 3072
        case 20..<48: return agentic ? 3072 : 4096
        default: return agentic ? 4096 : 6144
        }
    }

    public func gradleWorkers(agentic: Bool) -> Int {
        let base = agentic ? performanceCores / 2 : performanceCores
        return max(2, min(6, base))
    }
}

public struct RustConcurrencyPlan: Codable, Sendable, Equatable {
    public let cargoJobs: Int
    public let testThreads: Int
    public let rayonThreads: Int
    public let cmakeParallel: Int

    public init(cargoJobs: Int, testThreads: Int, rayonThreads: Int, cmakeParallel: Int) {
        self.cargoJobs = cargoJobs
        self.testThreads = testThreads
        self.rayonThreads = rayonThreads
        self.cmakeParallel = cmakeParallel
    }
}

public struct AgentConcurrencyPlan: Codable, Sendable, Equatable {
    public let gomaxprocs: Int
    public let ompThreads: Int
    public let openblasThreads: Int
    public let makeJobs: Int
    public let cmakeParallel: Int
    public let uvConcurrentBuilds: Int

    public init(
        gomaxprocs: Int,
        ompThreads: Int,
        openblasThreads: Int,
        makeJobs: Int,
        cmakeParallel: Int,
        uvConcurrentBuilds: Int
    ) {
        self.gomaxprocs = gomaxprocs
        self.ompThreads = ompThreads
        self.openblasThreads = openblasThreads
        self.makeJobs = makeJobs
        self.cmakeParallel = cmakeParallel
        self.uvConcurrentBuilds = uvConcurrentBuilds
    }
}

public struct VolumeInfo: Codable, Sendable, Equatable {
    public let mountPoint: String
    public let volumeName: String
    public let volumeUUID: String?
    public let fileSystemPersonality: String
    public let isExternal: Bool
    public let isWritable: Bool
    public let freeBytes: Int64
    public let totalBytes: Int64

    public init(
        mountPoint: String,
        volumeName: String,
        volumeUUID: String? = nil,
        fileSystemPersonality: String,
        isExternal: Bool,
        isWritable: Bool,
        freeBytes: Int64,
        totalBytes: Int64
    ) {
        self.mountPoint = mountPoint
        self.volumeName = volumeName
        self.volumeUUID = volumeUUID
        self.fileSystemPersonality = fileSystemPersonality
        self.isExternal = isExternal
        self.isWritable = isWritable
        self.freeBytes = freeBytes
        self.totalBytes = totalBytes
    }

    public var isAPFS: Bool {
        fileSystemPersonality.localizedCaseInsensitiveContains("APFS")
    }

    public var freeGiB: Int {
        Int(freeBytes / (1024 * 1024 * 1024))
    }

    public var totalGiB: Int {
        Int(totalBytes / (1024 * 1024 * 1024))
    }

    public var freePercent: Double {
        guard totalBytes > 0 else { return 0 }
        return (Double(freeBytes) / Double(totalBytes)) * 100.0
    }

    public var recommendedCacheGiB: Int {
        // 10% of free space, clamped to [10, 64] GiB
        max(10, min(64, freeGiB / 10))
    }
}

public struct SemanticVersion: Comparable, Sendable, Equatable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(_ major: Int, _ minor: Int, _ patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public static func parse(from text: String) -> SemanticVersion? {
        // Match first X.Y(.Z) token, e.g. "cargo 1.99.1 (...)" or "26.7.4"
        let pattern = #"(\d+)\.(\d+)(?:\.(\d+))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let majorRange = Range(match.range(at: 1), in: text),
              let minorRange = Range(match.range(at: 2), in: text),
              let major = Int(text[majorRange]),
              let minor = Int(text[minorRange]) else {
            return nil
        }
        let patch: Int
        if match.range(at: 3).location != NSNotFound,
           let patchRange = Range(match.range(at: 3), in: text),
           let parsed = Int(text[patchRange]) {
            patch = parsed
        } else {
            patch = 0
        }
        return SemanticVersion(major, minor, patch)
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}
