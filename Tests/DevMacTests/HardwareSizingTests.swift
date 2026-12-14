import XCTest
@testable import DevMacCore

final class HardwareSizingTests: XCTestCase {
    func testAgenticConcurrencyCapsScaleSafelyAcrossMacTiers() {
        let m1Base = HardwareProfile(performanceCores: 4, efficiencyCores: 4, totalCores: 8, memoryGiB: 16, architecture: "arm64", macOSVersion: "26.7.4")
        let m1Plan = m1Base.rustConcurrencyPlan(agentic: true)
        XCTAssertEqual(m1Plan.cargoJobs, 2)
        XCTAssertEqual(m1Plan.testThreads, 2)

        let m3Pro = HardwareProfile(performanceCores: 6, efficiencyCores: 6, totalCores: 12, memoryGiB: 36, architecture: "arm64", macOSVersion: "26.7.4")
        let m3Plan = m3Pro.rustConcurrencyPlan(agentic: true)
        XCTAssertEqual(m3Plan.cargoJobs, 3)
        XCTAssertEqual(m3Plan.testThreads, 2)

        let m4Max = HardwareProfile(performanceCores: 12, efficiencyCores: 4, totalCores: 16, memoryGiB: 64, architecture: "arm64", macOSVersion: "26.7.4")
        let m4Agentic = m4Max.rustConcurrencyPlan(agentic: true)
        let m4Single = m4Max.rustConcurrencyPlan(agentic: false)
        XCTAssertEqual(m4Agentic.cargoJobs, 6)
        XCTAssertEqual(m4Agentic.testThreads, 3)
        XCTAssertGreaterThan(m4Single.cargoJobs, m4Agentic.cargoJobs)
    }

    func testSemanticVersionParsingAndCargoRoutingSelection() {
        let v199 = SemanticVersion.parse(from: "cargo 1.99.1 (5f94df478 2026-08-27)")
        XCTAssertEqual(v199, SemanticVersion(1, 99, 1))

        let v187 = SemanticVersion.parse(from: "cargo 1.87.0 (abc 2025-05-01)")
        XCTAssertEqual(v187, SemanticVersion(1, 87, 0))

        XCTAssertEqual(
            RustCargoConfigRule.resolveRoutingMode(requested: .auto, cargoVersion: v199, hasExternalVolume: true),
            .nativeBuildDir
        )
        XCTAssertEqual(
            RustCargoConfigRule.resolveRoutingMode(requested: .auto, cargoVersion: v187, hasExternalVolume: true),
            .workspaceWrapper
        )
        XCTAssertEqual(
            RustCargoConfigRule.resolveRoutingMode(requested: .auto, cargoVersion: v199, hasExternalVolume: false),
            .none
        )
    }

    func testGPUWiredMemoryAndXcodeGradleSizingInvariants() {
        let m1_16 = HardwareProfile(performanceCores: 4, efficiencyCores: 4, totalCores: 8, memoryGiB: 16, architecture: "arm64", macOSVersion: "26.7.4")
        XCTAssertNil(m1_16.recommendedGPUWiredLimitMiB(), "16 GiB Macs must skip default GPU wired bump")
        XCTAssertEqual(m1_16.recommendedGPUWiredLimitMiB(overrideGiB: 14), 10 * 1024, "Override clamped to RAM - 6 GiB OS floor")
        XCTAssertEqual(m1_16.xcodeCompileTasks(agentic: true), 2)

        let m4_24 = HardwareProfile(performanceCores: 8, efficiencyCores: 4, totalCores: 12, memoryGiB: 24, architecture: "arm64", macOSVersion: "26.7.4")
        XCTAssertEqual(m4_24.recommendedGPUWiredLimitMiB(), 16 * 1024) // min(18, 16) = 16 GiB

        let m4Max_64 = HardwareProfile(performanceCores: 12, efficiencyCores: 4, totalCores: 16, memoryGiB: 64, architecture: "arm64", macOSVersion: "26.7.4")
        XCTAssertEqual(m4Max_64.recommendedGPUWiredLimitMiB(), 48 * 1024) // 75% of 64 GiB
        XCTAssertEqual(m4Max_64.xcodeCompileTasks(agentic: true), 6)
        XCTAssertEqual(m4Max_64.gradleHeapMiB(agentic: true), 4096)
        XCTAssertEqual(m4Max_64.agentConcurrencyPlan(agentic: true).gomaxprocs, 6)

        let intel64 = HardwareProfile(performanceCores: 8, efficiencyCores: 0, totalCores: 8, memoryGiB: 64, architecture: "x86_64", macOSVersion: "15.5")
        XCTAssertNil(intel64.recommendedGPUWiredLimitMiB(), "Intel Macs do not support Apple Silicon iogpu.wired_limit_mb")
    }
}
