import XCTest
@testable import DevMacCore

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
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--disable-boot-spotlight"]))
        XCTAssertThrowsError(try CLIParser.parse(["apply", "--force-cargo-merge"]))
    }

    func testOrthogonalOptInModuleFlags() throws {
        let inv = try CLIParser.parse([
            "apply",
            "--profile", "agentic",
            "--always-on",
            "--desktop-qol",
            "--skip", "desktop.key-repeat",
            "--dry-run",
        ])
        XCTAssertEqual(inv.profile, .agentic)
        XCTAssertEqual(inv.enabledModules, [.workstation, .desktopQoL])
        XCTAssertEqual(inv.role, .workstation)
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
            guard case .unknownRuleID(let flag, let id, let suggestion) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertEqual(flag, "--only")
            XCTAssertEqual(id, "limits.crash-reportr")
            XCTAssertEqual(suggestion, "limits.crash-reporter")
        }
    }

    func testNewSubcommandsAndShellCompletions() throws {
        XCTAssertEqual(try CLIParser.parse(["receipts", "--json"]).subcommand, .receipts)
        XCTAssertEqual(try CLIParser.parse(["revert", "--all", "--dry-run"]).revertAll, true)
        XCTAssertEqual(try CLIParser.parse(["rust", "pause"]).positionalArgs, ["pause"])
        XCTAssertEqual(try CLIParser.parse(["ack", "--clear"]).clearState, true)
        XCTAssertEqual(try CLIParser.parse(["open-panes", "spotlight", "--copy", "--reveal"]).copyToClipboard, true)

        XCTAssertTrue(ShellCompletions.generate(for: .zsh).contains("#compdef devmac"))
        XCTAssertTrue(ShellCompletions.generate(for: .bash).contains("complete -F _devmac_completions devmac"))
        let fish = ShellCompletions.generate(for: .fish)
        XCTAssertTrue(fish.contains("complete -c devmac"))
        XCTAssertTrue(fish.contains("-l only -xa"))
        XCTAssertTrue(fish.contains("-l skip -xa"))
        XCTAssertTrue(fish.contains("-l shell-rc"))
        XCTAssertTrue(fish.contains("__fish_seen_subcommand_from ack"))
    }

    func testV04ThreeLayerFlagsPresetsAndDecoupledExtVolume() throws {
        // Decoupled --ext-volume enables .extVolume WITHOUT forcing --rust
        let extOnly = try CLIParser.parse(["apply", "--ext-volume", "/Volumes/DevSSD", "--xcode", "--caches", "--dry-run"])
        XCTAssertEqual(extOnly.externalVolumePath, "/Volumes/DevSSD")
        XCTAssertTrue(extOnly.enabledModules.contains(.extVolume))
        XCTAssertTrue(extOnly.enabledModules.contains(.xcode))
        XCTAssertTrue(extOnly.enabledModules.contains(.caches))
        XCTAssertFalse(extOnly.enabledModules.contains(.rust))
        XCTAssertFalse(extOnly.rustOptions.enabled)

        // Composable preset expands cleanly and never auto-enables boot Spotlight disable
        let ci = try CLIParser.parse(["apply", "--preset", "ci-mini", "--dry-run"])
        XCTAssertEqual(ci.preset, .ciMini)
        XCTAssertEqual(ci.profile, .agentic)
        XCTAssertEqual(ci.role, .headless)
        XCTAssertTrue(ci.enabledModules.contains(.workstation))
        XCTAssertTrue(ci.enabledModules.contains(.headless))
        XCTAssertTrue(ci.enabledModules.contains(.highPower))
        XCTAssertTrue(ci.enabledModules.contains(.agentBudget))
        XCTAssertTrue(ci.enabledModules.contains(.netDev))
        XCTAssertTrue(ci.enabledModules.contains(.storageGC))

        // GPU wired override implies --local-ai
        let ai = try CLIParser.parse(["apply", "--gpu-wired-gb", "48", "--dry-run"])
        XCTAssertEqual(ai.gpuWiredLimitGiB, 48)
        XCTAssertTrue(ai.enabledModules.contains(.localAI))

        // New subcommands
        XCTAssertEqual(try CLIParser.parse(["status", "--json"]).subcommand, .status)
        XCTAssertEqual(try CLIParser.parse(["ext", "pause", "--dry-run"]).subcommand, .ext)
        XCTAssertEqual(try CLIParser.parse(["disk-audit", "--json"]).subcommand, .diskAudit)
        let gcDefault = try CLIParser.parse(["gc"])
        XCTAssertEqual(gcDefault.subcommand, .gc)
        XCTAssertFalse(gcDefault.explicitApply)
        let gcApply = try CLIParser.parse(["gc", "--apply"])
        XCTAssertTrue(gcApply.explicitApply)
    }
}
