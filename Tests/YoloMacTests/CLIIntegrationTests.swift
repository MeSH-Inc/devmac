import XCTest
import Foundation
@testable import YoloMacCore

final class CLIIntegrationTests: XCTestCase {
    private func binaryURL() -> URL {
        let productsDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        return productsDir.appendingPathComponent("yolomac")
    }

    private func runCLI(_ args: [String], stdinNull: Bool = true) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let bin = binaryURL()
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("Compiled yolomac executable not found at \(bin.path)")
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
        XCTAssertTrue(ver.stdout.contains("yolomac \(CLIParser.versionString)"))

        let help = try runCLI(["--help"])
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertTrue(help.stdout.contains("SUBCOMMANDS:"))

        let list = try runCLI(["list", "--all", "--json"])
        XCTAssertEqual(list.exitCode, 0)
        let decoded = try JSONSerialization.jsonObject(with: Data(list.stdout.utf8)) as? [[String: Any]]
        XCTAssertEqual(decoded?.count, RuleRegistry.allRules().count)
        XCTAssertGreaterThanOrEqual(decoded?.count ?? 0, 24)

        let comp = try runCLI(["completions", "zsh"])
        XCTAssertEqual(comp.exitCode, 0)
        XCTAssertTrue(comp.stdout.contains("#compdef yolomac"))
        XCTAssertTrue(comp.stdout.contains("--always-on"))
        XCTAssertTrue(comp.stdout.contains("--desktop-qol"))
    }

    func testInvalidArgsAndNonTTYGuardsExitWithCode2() throws {
        let badFlag = try runCLI(["audit", "--totally-invalid"])
        XCTAssertEqual(badFlag.exitCode, 2)
        XCTAssertTrue(badFlag.stderr.contains("Unknown option"))

        let retiredProfile = try runCLI(["apply", "--profile=yolo"])
        XCTAssertEqual(retiredProfile.exitCode, 2)
        XCTAssertTrue(retiredProfile.stderr.contains("--always-on"))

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
    }
}
