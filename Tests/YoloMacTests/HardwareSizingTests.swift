import XCTest
@testable import YoloMacCore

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
}
