import XCTest
import Foundation
@testable import DevMacCore

final class CLIIntegrationTests: XCTestCase {
    private var sandboxHome: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = "/tmp/dmcli-\(UUID().uuidString.prefix(8).lowercased())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        sandboxHome = dir
    }

    override func tearDownWithError() throws {
        if let dir = sandboxHome {
            try? FileManager.default.removeItem(atPath: dir)
        }
        sandboxHome = nil
        try super.tearDownWithError()
    }

    private func binaryURL() -> URL {
        let productsDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        return productsDir.appendingPathComponent("devmac")
    }

    private func runCLI(
        _ args: [String],
        stdinNull: Bool = true,
        useLiveHome: Bool = false
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let bin = binaryURL()
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            if ProcessInfo.processInfo.environment["DEVMAC_REQUIRE_CLI_BINARY"] == "1" {
                XCTFail("DEVMAC_REQUIRE_CLI_BINARY=1 set, but compiled devmac executable was not found at \(bin.path)")
            }
            throw XCTSkip("Compiled devmac executable not found at \(bin.path)")
        }
        let process = Process()
        process.executableURL = bin
        process.arguments = args
        if !useLiveHome, let home = sandboxHome {
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home
            // Opus P2-6: Foundation's `NSHomeDirectory()` ignores `HOME` on macOS unless `CFFIXED_USER_HOME` is set!
            env["CFFIXED_USER_HOME"] = home
            env["ZDOTDIR"] = home
            env.removeValue(forKey: "CARGO_HOME")
            env.removeValue(forKey: "SUDO_USER")
            process.environment = env
        }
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

        // Opus P2-6 proof: verify CLI truly uses sandboxHome (zero receipts in empty sandbox even if host has receipts).
        let receipts = try runCLI(["receipts", "--json"])
        XCTAssertEqual(receipts.exitCode, 0)
        let decodedReceipts = try JSONSerialization.jsonObject(with: Data(receipts.stdout.utf8)) as? [[String: Any]]
        XCTAssertEqual(decodedReceipts?.count, 0, "Sandboxed CLI must read from CFFIXED_USER_HOME, not host's real home")

        // v0.6.1: `devmac guide`, `devmac help --agent`, and `devmac discover --json`
        let guide = try runCLI(["guide"])
        XCTAssertEqual(guide.exitCode, 0)
        XCTAssertTrue(guide.stdout.contains("devmac discover --json"))
        let helpAgent = try runCLI(["help", "--agent"])
        XCTAssertEqual(helpAgent.exitCode, 0)
        XCTAssertEqual(guide.stdout, helpAgent.stdout)

        let discover = try runCLI(["discover", "--json"])
        XCTAssertEqual(discover.exitCode, 0)
        let decodedDiscover = try JSONDecoder().decode(HostDiscoveryReport.self, from: Data(discover.stdout.utf8))
        XCTAssertEqual(decodedDiscover.version, CLIParser.versionString)
        XCTAssertGreaterThan(decodedDiscover.hardware.totalCores, 0)
        XCTAssertGreaterThan(decodedDiscover.bootVolumeTotalGiB, 0)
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

        // Removed flags & moved `devmac rust pause` must exit 2 cleanly with helpful diagnostics
        let oldSpot = try runCLI(["apply", "--disable-boot-spotlight", "--dry-run"])
        XCTAssertEqual(oldSpot.exitCode, 2)
        let oldMerge = try runCLI(["apply", "--force-cargo-merge", "--dry-run"])
        XCTAssertEqual(oldMerge.exitCode, 2)
        let movedRustPause = try runCLI(["rust", "pause"])
        XCTAssertEqual(movedRustPause.exitCode, 2)
        XCTAssertTrue(movedRustPause.stderr.contains("devmac ext pause"))

        // Broad-path refusal on `devmac unquarantine` must exit 2 before touching xattr
        let unqRoot = try runCLI(["unquarantine", "/"])
        XCTAssertEqual(unqRoot.exitCode, 2)
        XCTAssertTrue(unqRoot.stderr.contains("broad system directory"))

        let unqHome = try runCLI(["unquarantine", "~"])
        XCTAssertEqual(unqHome.exitCode, 2)
        XCTAssertTrue(unqHome.stderr.contains("broad user directory"))
    }

    func testLiveHostReadOnlyParsersAndUXFlags() throws {
        // 1. Default --help stays concise; `help --advanced` exposes Rust fine-tuning & manifest flags.
        let basicHelp = try runCLI(["--help"])
        XCTAssertEqual(basicHelp.exitCode, 0)
        XCTAssertTrue(basicHelp.stdout.contains("devmac help --advanced"))
        XCTAssertFalse(basicHelp.stdout.contains("--rust-routing"))

        let advHelp = try runCLI(["help", "--advanced"])
        XCTAssertEqual(advHelp.exitCode, 0)
        XCTAssertTrue(advHelp.stdout.contains("ADVANCED OPTIONS:"))
        XCTAssertTrue(advHelp.stdout.contains("--rust-routing"))

        // 2. Real-host `audit --no-manifest --json` parses live macOS launchctl / pmset / sysctl / git cleanly.
        let auditJSON = try runCLI(["audit", "--no-manifest", "--profile", "standard", "--json"])
        XCTAssertEqual(auditJSON.exitCode, 0)
        let auditSummary = try JSONDecoder().decode(AuditSummary.self, from: Data(auditJSON.stdout.utf8))
        XCTAssertEqual(auditSummary.profile, .standard)
        XCTAssertFalse(auditSummary.items.isEmpty)
        XCTAssertGreaterThan(auditSummary.hardware.totalCores, 0)
        XCTAssertGreaterThan(auditSummary.hardware.memoryGiB, 0)

        // 3. Actionable-first `audit` hides `[OK]` rules unless `--verbose` is passed.
        let auditDefault = try runCLI(["audit", "--no-manifest", "--profile", "standard"])
        XCTAssertEqual(auditDefault.exitCode, 0)
        if auditSummary.configuredCount > 0 {
            XCTAssertFalse(auditDefault.stdout.contains("[OK]"))
            XCTAssertTrue(auditDefault.stdout.contains("--verbose"))
            let auditVerbose = try runCLI(["audit", "--no-manifest", "--profile", "standard", "--verbose"])
            XCTAssertEqual(auditVerbose.exitCode, 0)
            XCTAssertTrue(auditVerbose.stdout.contains("[OK]"))
        }

        // 4. Real-host `status --no-manifest --json`, `volumes --json`, and `rust status --no-manifest --json`.
        // (Avoids invoking `disk-audit` in unit tests since recursive `du -sk` over large real dev caches can take >60s.)
        let statusJSON = try runCLI(["status", "--no-manifest", "--json"])
        XCTAssertEqual(statusJSON.exitCode, 0)
        let statusObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(statusJSON.stdout.utf8)) as? [String: Any])
        XCTAssertGreaterThan(statusObj["bootVolumeTotalGiB"] as? Int ?? 0, 0)

        let volJSON = try runCLI(["volumes", "--json"])
        XCTAssertEqual(volJSON.exitCode, 0)
        _ = try JSONDecoder().decode([VolumeInfo].self, from: Data(volJSON.stdout.utf8))

        let rustJSON = try runCLI(["rust", "status", "--no-manifest", "--json"])
        XCTAssertEqual(rustJSON.exitCode, 0)
        _ = try JSONDecoder().decode(RustExternalStatus.self, from: Data(rustJSON.stdout.utf8))
    }
}
