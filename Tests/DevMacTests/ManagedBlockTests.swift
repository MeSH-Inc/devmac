import XCTest
@testable import DevMacCore

final class ManagedBlockTests: XCTestCase {
    func testInsertUpdateRemovePreservesSurroundingContent() {
        let original = """
        export PATH="/opt/homebrew/bin:$PATH"
        alias ll="ls -la"
        """

        let inserted = ManagedBlock.upsert(section: "shell", body: "source ~/.config/devmac/env.zsh", in: original)
        XCTAssertTrue(ManagedBlock.contains(section: "shell", in: inserted))
        XCTAssertTrue(inserted.contains("alias ll=\"ls -la\""))

        // Idempotent update replaces only inside the fenced block
        let updated = ManagedBlock.upsert(section: "shell", body: "source ~/.config/devmac/env.zsh # v2", in: inserted)
        XCTAssertEqual(updated.components(separatedBy: "# >>> devmac:shell >>>").count - 1, 1)
        XCTAssertTrue(updated.contains("# v2"))
        XCTAssertTrue(updated.contains("export PATH=\"/opt/homebrew/bin:$PATH\""))

        // Removal restores surrounding content cleanly
        let removed = ManagedBlock.remove(section: "shell", from: updated)
        XCTAssertFalse(ManagedBlock.contains(section: "shell", in: removed))
        XCTAssertEqual(removed.trimmingCharacters(in: .whitespacesAndNewlines), original)
    }

    func testExternalTOMLTablesIgnoresManagedBlockAndDetectsUserTables() {
        let content = """
        # User custom cargo config
        [build]
        jobs = 4

        [env]
        FOO = "bar"

        # >>> devmac:rust >>>
        [cache]
        auto-clean-frequency = "1 day"
        [profile.dev]
        split-debuginfo = "unpacked"
        # <<< devmac:rust <<<
        """

        let tables = ManagedBlock.externalTOMLTables(in: content, ignoringSection: "rust")
        XCTAssertEqual(tables, ["build", "env"])
        XCTAssertFalse(tables.contains("cache"))
        XCTAssertFalse(tables.contains("profile.dev"))
    }

    func testTOMLConflictDetectionHandlesCommentsQuotedHeadersAndDottedRootKeys() {
        let content = """
        build.jobs = 2 # root-level dotted key
        env.FOO = "bar"
        ["cache"] # [not-a-header]
        auto-clean-frequency = "never"
        [profile.dev] # comment with [bracket]
        debug = 0
        """

        let tables = ManagedBlock.externalTOMLTables(in: content, ignoringSection: "rust")
        XCTAssertTrue(tables.contains("build"))
        XCTAssertTrue(tables.contains("env"))
        XCTAssertTrue(tables.contains("cache"))
        XCTAssertTrue(tables.contains("profile.dev"))

        let stripped = ManagedBlock.removeConflictingTOMLTables(["build", "cache"], ignoringSection: "rust", from: content)
        XCTAssertFalse(stripped.contains("build.jobs"))
        XCTAssertFalse(stripped.contains("auto-clean-frequency"))
        XCTAssertTrue(stripped.contains("env.FOO"))
        XCTAssertTrue(stripped.contains("[profile.dev]"))
    }

    func testCargoBuildStringExtractAndReplaceAreSectionAwareAndEscapeSafe() {
        let toml = """
        [alias]
        build-dir = "should-never-be-touched"

        [build]
        jobs = 4
        build-dir = "/Volumes/Dev \\"SSD\\"/devmac-build.noindex/cargo/{workspace-path-hash}" # inline comment
        """

        XCTAssertEqual(
            ManagedBlock.extractCargoBuildString(key: "build-dir", from: toml),
            "/Volumes/Dev \"SSD\"/devmac-build.noindex/cargo/{workspace-path-hash}"
        )

        let replaced = ManagedBlock.replaceCargoBuildString(key: "build-dir", newValue: "/Users/dev/DevBuild.noindex/cargo/{workspace-path-hash}", in: toml)
        XCTAssertEqual(replaced.status, .replaced)
        XCTAssertTrue(replaced.updated.contains("build-dir = \"should-never-be-touched\""), "[alias] table must remain untouched")
        XCTAssertEqual(
            ManagedBlock.extractCargoBuildString(key: "build-dir", from: replaced.updated),
            "/Users/dev/DevBuild.noindex/cargo/{workspace-path-hash}"
        )

        let idempotent = ManagedBlock.replaceCargoBuildString(key: "build-dir", newValue: "/Users/dev/DevBuild.noindex/cargo/{workspace-path-hash}", in: replaced.updated)
        XCTAssertEqual(idempotent.status, .alreadyMatches)

        let missing = ManagedBlock.replaceCargoBuildString(key: "target-dir", newValue: "/tmp/x", in: toml)
        XCTAssertEqual(missing.status, .notFound)
    }
}
