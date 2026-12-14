import XCTest
@testable import YoloMacCore

final class ManagedBlockTests: XCTestCase {
    func testInsertUpdateRemovePreservesSurroundingContent() {
        let original = """
        export PATH="/opt/homebrew/bin:$PATH"
        alias ll="ls -la"
        """

        let inserted = ManagedBlock.upsert(section: "shell", body: "source ~/.config/yolomac/env.zsh", in: original)
        XCTAssertTrue(ManagedBlock.contains(section: "shell", in: inserted))
        XCTAssertTrue(inserted.contains("alias ll=\"ls -la\""))

        // Idempotent update replaces only inside the fenced block
        let updated = ManagedBlock.upsert(section: "shell", body: "source ~/.config/yolomac/env.zsh # v2", in: inserted)
        XCTAssertEqual(updated.components(separatedBy: "# >>> yolomac:shell >>>").count - 1, 1)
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

        # >>> yolomac:rust >>>
        [cache]
        auto-clean-frequency = "1 day"
        [profile.dev]
        split-debuginfo = "unpacked"
        # <<< yolomac:rust <<<
        """

        let tables = ManagedBlock.externalTOMLTables(in: content, ignoringSection: "rust")
        XCTAssertEqual(tables, ["build", "env"])
        XCTAssertFalse(tables.contains("cache"))
        XCTAssertFalse(tables.contains("profile.dev"))
    }
}
