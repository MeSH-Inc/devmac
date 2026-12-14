import XCTest
@testable import YoloMacCore

final class CLIParserTests: XCTestCase {
    func testNoArgsDefaultsToWizard() throws {
        let inv = try CLIParser.parse([])
        XCTAssertEqual(inv.subcommand, .wizard)
        XCTAssertEqual(inv.profile, .standard)
    }

    func testFullAgenticRustApplyFlags() throws {
        let inv = try CLIParser.parse([
            "apply",
            "--profile", "agentic",
            "--dry-run",
            "--yes",
            "--no-sudo",
            "--rust",
            "--ext-volume", "/Volumes/DevSSD",
            "--rust-cache", "kache",
            "--rust-routing", "build-dir",
            "--rust-cache-gb", "48",
            "--rust-no-incremental",
            "--json",
        ])
        XCTAssertEqual(inv.subcommand, .apply)
        XCTAssertEqual(inv.profile, .agentic)
        XCTAssertTrue(inv.dryRun)
        XCTAssertTrue(inv.assumeYes)
        XCTAssertFalse(inv.allowSudo)
        XCTAssertTrue(inv.jsonOutput)
        XCTAssertTrue(inv.rustOptions.enabled)
        XCTAssertEqual(inv.rustOptions.externalVolumePath, "/Volumes/DevSSD")
        XCTAssertEqual(inv.rustOptions.cacheBackend, .kache)
        XCTAssertEqual(inv.rustOptions.routingMode, .nativeBuildDir)
        XCTAssertEqual(inv.rustOptions.cacheSizeGiB, 48)
        XCTAssertTrue(inv.rustOptions.ephemeralNonIncremental)
    }

    func testAwakePassesThroughDoubleDashArguments() throws {
        let inv = try CLIParser.parse(["awake", "--", "cargo", "nextest", "run", "--all-targets"])
        XCTAssertEqual(inv.subcommand, .awake)
        XCTAssertEqual(inv.positionalArgs, ["cargo", "nextest", "run", "--all-targets"])
    }

    func testInvalidFlagsThrowErrors() {
        XCTAssertThrowsError(try CLIParser.parse(["bogus"]))
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--profile", "extreme"]))
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--rust-cache", "unknown"]))
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--ext-volume"]))
    }
}
