import XCTest
import Foundation
@testable import DevMacCore

final class CLIIntegrationTests: XCTestCase {
    private func binaryURL() -> URL {
        let productsDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        return productsDir.appendingPathComponent("devmac")
    }

    private func runCLI(_ args: [String], stdinNull: Bool = true) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let bin = binaryURL()
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("Compiled devmac executable not found at \(bin.path)")
        }
        let process = Process()
        process.executableURL = bin
        process.arguments = args
        if stdinNull {
            process.standardInput = FileHandle.nullDevice
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return (
            process.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }

    func testVersionHelpListJSONAndCompletions() throws {
        let ver = try runCLI(["--version"])
        XCTAssertEqual(ver.exitCode, 0)
        XCTAssertTrue(ver.stdout.contains("devmac \(CLIParser.versionString)"))

        let help = try runCLI(["--help"])
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertTrue(help.stdout.contains("SUBCOMMANDS:"))

        let list = try runCLI(["list", "--all", "--json"])
        XCTAssertEqual(list.exitCode, 0)
        let decoded = try JSONSerialization.jsonObject(with: Data(list.stdout.utf8)) as? [[String: Any]]
        XCTAssertEqual(decoded?.count, RuleRegistry.allRules().count)
        XCTAssertGreaterThanOrEqual(decoded?.count ?? 0, 50)

        let comp = try runCLI(["completions", "zsh"])
        XCTAssertEqual(comp.exitCode, 0)
        XCTAssertTrue(comp.stdout.contains("#compdef devmac"))
        XCTAssertTrue(comp.stdout.contains("--role"))
        XCTAssertTrue(comp.stdout.contains("--preset"))
        XCTAssertTrue(comp.stdout.contains("--desktop-qol"))
        XCTAssertTrue(comp.stdout.contains("--local-ai"))

        let gcDry = try runCLI(["gc", "--json"])
        XCTAssertEqual(gcDry.exitCode, 0)
        let gcObj = try JSONSerialization.jsonObject(with: Data(gcDry.stdout.utf8)) as? [String: Any]
        XCTAssertEqual(gcObj?["dryRun"] as? Bool, true)

        let extStatus = try runCLI(["ext", "status", "--json"])
        XCTAssertEqual(extStatus.exitCode, 0)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(extStatus.stdout.utf8)) as? [String: Any])

        let status = try runCLI(["status", "--no-manifest", "--json"])
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(status.stdout.utf8)) as? [String: Any])
    }

    func testInvalidArgsAndNonTTYGuardsExitWithCode2() throws {
        let badFlag = try runCLI(["audit", "--totally-invalid"])
        XCTAssertEqual(badFlag.exitCode, 2)
        XCTAssertTrue(badFlag.stderr.contains("Unknown option"))

        let badProfile = try runCLI(["apply", "--profile=extreme"])
        XCTAssertEqual(badProfile.exitCode, 2)
        XCTAssertTrue(badProfile.stderr.contains("Invalid value 'extreme'"))

        let badRule = try runCLI(["apply", "--only=limits.maxfilez"])
        XCTAssertEqual(badRule.exitCode, 2)
        XCTAssertTrue(badRule.stderr.contains("Unknown rule ID"))
        XCTAssertTrue(badRule.stderr.contains("limits.maxfiles"))

        let wizardNoTTY = try runCLI(["wizard"], stdinNull: true)
        XCTAssertEqual(wizardNoTTY.exitCode, 2)
        XCTAssertTrue(wizardNoTTY.stderr.contains("interactive terminal"))

        let applyNoTTY = try runCLI(["apply"], stdinNull: true)
        XCTAssertEqual(applyNoTTY.exitCode, 2)
        XCTAssertTrue(applyNoTTY.stderr.contains("--yes"))

        // `--json` must NEVER bypass live-apply confirmation without `--yes`!
        let applyJSONNoYes = try runCLI(["apply", "--json"], stdinNull: true)
        XCTAssertEqual(applyJSONNoYes.exitCode, 2)
        XCTAssertTrue(applyJSONNoYes.stderr.contains("--yes"))

        // Boolean switch with `=value` must be rejected loudly
        let badBoolSwitch = try runCLI(["gc", "--apply=false"])
        XCTAssertEqual(badBoolSwitch.exitCode, 2)
        XCTAssertTrue(badBoolSwitch.stderr.contains("boolean switch"))

        // Role override after preset must strip headless/workstation rules
        let laptopOverride = try runCLI(["list", "--preset", "ci-mini", "--role", "laptop", "--json"])
        XCTAssertEqual(laptopOverride.exitCode, 0)
        XCTAssertFalse(laptopOverride.stdout.contains("headless.ssh-hardening"))
        XCTAssertFalse(laptopOverride.stdout.contains("power.ac-awake"))

        // P0: value-taking flags must NEVER swallow a following flag token like `--dry-run`!
        let swallowedDryRun = try runCLI(["apply", "--yes", "--ext-volume", "--dry-run"])
        XCTAssertEqual(swallowedDryRun.exitCode, 2)
        XCTAssertTrue(swallowedDryRun.stderr.contains("requires a value"))

        let swallowedConfig = try runCLI(["audit", "--config", "--help"])
        XCTAssertEqual(swallowedConfig.exitCode, 2)
        XCTAssertTrue(swallowedConfig.stderr.contains("requires a value"))

        let swallowedReceipt = try runCLI(["revert", "--receipt", "--yes"])
        XCTAssertEqual(swallowedReceipt.exitCode, 2)
        XCTAssertTrue(swallowedReceipt.stderr.contains("requires a value"))

        // Repeated --preset must replace prior preset modules cleanly
        let presetFlip = try runCLI(["list", "--preset", "ci-mini", "--preset", "laptop", "--json"])
        XCTAssertEqual(presetFlip.exitCode, 0)
        XCTAssertFalse(presetFlip.stdout.contains("headless.ssh-hardening"))
        XCTAssertFalse(presetFlip.stdout.contains("power.ac-awake"))
    }
}
