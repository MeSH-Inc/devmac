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

    func testInvalidFlagsAndRetiredProfileThrowHelpfulErrors() {
        XCTAssertThrowsError(try CLIParser.parse(["bogus"]))
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--profile", "extreme"]))
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--rust-cache", "unknown"]))
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--ext-volume"]))

        // Retired `--profile yolo` must emit a clear migration message pointing to explicit opt-in flags.
        do {
            _ = try CLIParser.parse(["apply", "--profile", "yolo"])
            XCTFail("Expected removedProfile error for --profile yolo")
        } catch let err as CLIParseError {
            guard case .removedProfile(let msg) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertTrue(msg.contains("--always-on"))
            XCTAssertTrue(msg.contains("--desktop-qol"))
            XCTAssertTrue(msg.contains("--disable-boot-spotlight"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testOrthogonalOptInModuleFlags() throws {
        let inv = try CLIParser.parse([
            "apply",
            "--profile", "agentic",
            "--always-on",
            "--desktop-qol",
            "--disable-boot-spotlight",
            "--skip", "desktop.key-repeat",
            "--dry-run",
        ])
        XCTAssertEqual(inv.profile, .agentic)
        XCTAssertEqual(inv.enabledModules, [.alwaysOn, .desktopQoL, .disableBootSpotlight])
        XCTAssertEqual(inv.skipIDs, ["desktop.key-repeat"])
        XCTAssertTrue(inv.dryRun)

        let listAll = try CLIParser.parse(["list", "--all", "--json"])
        XCTAssertTrue(listAll.listAll)
        XCTAssertTrue(listAll.jsonOutput)
    }

    func testEqualsSyntaxNormalizationAndStrictRuleIDValidation() throws {
        let inv = try CLIParser.parse([
            "apply",
            "--profile=agentic",
            "--only=limits.crash-reporter,storage.dsstore-off",
            "--no-shell-rc",
            "--strict",
            "--dry-run",
        ])
        XCTAssertEqual(inv.profile, .agentic)
        XCTAssertTrue(inv.profileExplicitlySet)
        XCTAssertEqual(inv.onlyIDs, ["limits.crash-reporter", "storage.dsstore-off"])
        XCTAssertTrue(inv.noShellRC)
        XCTAssertTrue(inv.strictExit)

        // Unknown rule ID must fail loudly with a suggestion
        do {
            _ = try CLIParser.parse(["apply", "--only=limits.crash-reportr"])
            XCTFail("Expected unknownRuleID error")
        } catch let err as CLIParseError {
            guard case .unknownRuleID(let flag, let id, let suggestion, _) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertEqual(flag, "--only")
            XCTAssertEqual(id, "limits.crash-reportr")
            XCTAssertEqual(suggestion, "limits.crash-reporter")
        }

        // Retired quarantine rule ID must explain removal and point to `yolomac unquarantine`
        do {
            _ = try CLIParser.parse(["apply", "--skip=security.brew-no-quarantine"])
            XCTFail("Expected unknownRuleID error for retired rule")
        } catch let err as CLIParseError {
            guard case .unknownRuleID(_, let id, _, let retiredNote) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertEqual(id, "security.brew-no-quarantine")
            XCTAssertTrue(retiredNote?.contains("unquarantine") == true)
        }
    }

    func testNewSubcommandsAndShellCompletions() throws {
        XCTAssertEqual(try CLIParser.parse(["receipts", "--json"]).subcommand, .receipts)
        XCTAssertEqual(try CLIParser.parse(["revert", "--all", "--dry-run"]).revertAll, true)
        XCTAssertEqual(try CLIParser.parse(["rust", "pause"]).positionalArgs, ["pause"])
        XCTAssertEqual(try CLIParser.parse(["ack", "--clear"]).clearState, true)
        XCTAssertEqual(try CLIParser.parse(["open-panes", "spotlight", "--copy", "--reveal"]).copyToClipboard, true)

        XCTAssertTrue(ShellCompletions.generate(for: .zsh).contains("#compdef yolomac"))
        XCTAssertTrue(ShellCompletions.generate(for: .bash).contains("complete -F _yolomac_completions yolomac"))
        XCTAssertTrue(ShellCompletions.generate(for: .fish).contains("complete -c yolomac"))
    }
}
