import Foundation

public enum ManagedBlockError: Error, LocalizedError, Equatable {
    case malformedMarkers(section: String, detail: String)
    case unsupportedMultilineTOML(detail: String)

    public var errorDescription: String? {
        switch self {
        case .malformedMarkers(let section, let detail):
            return "Malformed devmac:\(section) managed block markers: \(detail). Fix the markers manually before applying or reverting."
        case .unsupportedMultilineTOML(let detail):
            return "Unsupported or unclosed multiline TOML construct: \(detail)."
        }
    }
}

/// Idempotent fenced-block editor for shell profiles and TOML configs.
/// Uses a Unicode-scalar line scanner so CRLF (`\r\n`), LF (`\n`), and CR (`\r`) files are preserved byte-for-byte
/// (avoiding Swift's `\r\n` single-grapheme-cluster pitfall).
public enum ManagedBlock {
    private struct LineSpan {
        var text: String
        var ending: String // "\r\n", "\n", "\r", or ""
    }

    public static func startMarker(section: String) -> String {
        "# >>> devmac:\(section) >>>"
    }

    public static func endMarker(section: String) -> String {
        "# <<< devmac:\(section) <<<"
    }

    /// Scalar-level line splitter that preserves exact line endings (`\r\n`, `\n`, `\r`, or trailing empty).
    private static func splitLines(_ content: String) -> [LineSpan] {
        guard !content.isEmpty else { return [] }
        let scalars = content.unicodeScalars
        var result: [LineSpan] = []
        var lineStart = scalars.startIndex
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let sc = scalars[idx]
            if sc == "\r" {
                let next = scalars.index(after: idx)
                let text = String(scalars[lineStart..<idx])
                if next < scalars.endIndex && scalars[next] == "\n" {
                    result.append(LineSpan(text: text, ending: "\r\n"))
                    idx = scalars.index(after: next)
                } else {
                    result.append(LineSpan(text: text, ending: "\r"))
                    idx = next
                }
                lineStart = idx
            } else if sc == "\n" {
                let text = String(scalars[lineStart..<idx])
                result.append(LineSpan(text: text, ending: "\n"))
                idx = scalars.index(after: idx)
                lineStart = idx
            } else {
                idx = scalars.index(after: idx)
            }
        }
        if lineStart < scalars.endIndex {
            result.append(LineSpan(text: String(scalars[lineStart..<scalars.endIndex]), ending: ""))
        }
        return result
    }

    private static func joinLines(_ spans: [LineSpan]) -> String {
        var out = ""
        for span in spans {
            out.append(span.text)
            out.append(span.ending)
        }
        return out
    }

    private static func dominantEnding(in spans: [LineSpan]) -> String {
        for span in spans where !span.ending.isEmpty {
            return span.ending
        }
        return "\n"
    }

    /// Validates that markers for `section` are either cleanly absent or form a single standalone start/end pair.
    public static func validate(section: String, in content: String) throws {
        let start = startMarker(section: section)
        let end = endMarker(section: section)
        let spans = splitLines(content)

        var startLines: [Int] = []
        var endLines: [Int] = []
        for (i, span) in spans.enumerated() {
            let trimmed = span.text.trimmingCharacters(in: .whitespaces)
            if trimmed == start {
                startLines.append(i)
            } else if trimmed == end {
                endLines.append(i)
            } else if span.text.contains(start) || span.text.contains(end) {
                throw ManagedBlockError.malformedMarkers(
                    section: section,
                    detail: "marker appears inline with other text on line \(i + 1)"
                )
            }
        }
        if startLines.isEmpty && endLines.isEmpty {
            return
        }
        if startLines.count != 1 || endLines.count != 1 {
            throw ManagedBlockError.malformedMarkers(
                section: section,
                detail: "found \(startLines.count) start marker(s) and \(endLines.count) end marker(s)"
            )
        }
        if startLines[0] >= endLines[0] {
            throw ManagedBlockError.malformedMarkers(
                section: section,
                detail: "end marker on line \(endLines[0] + 1) precedes start marker on line \(startLines[0] + 1)"
            )
        }
    }

    private static func locateBlock(section: String, in spans: [LineSpan]) -> (startIdx: Int, endIdx: Int)? {
        let start = startMarker(section: section)
        let end = endMarker(section: section)
        var startLines: [Int] = []
        var endLines: [Int] = []
        for (i, span) in spans.enumerated() {
            let trimmed = span.text.trimmingCharacters(in: .whitespaces)
            if trimmed == start { startLines.append(i) }
            else if trimmed == end { endLines.append(i) }
            else if span.text.contains(start) || span.text.contains(end) { return nil }
        }
        guard startLines.count == 1, endLines.count == 1, startLines[0] < endLines[0] else {
            return nil
        }
        return (startLines[0], endLines[0])
    }

    public static func contains(section: String, in content: String) -> Bool {
        extract(section: section, from: content) != nil
    }

    /// Returns true if `section` is present and only blank/comment lines follow it (used for SSH bottom-Include verification).
    public static func isAtBottom(section: String, in content: String) -> Bool {
        let spans = splitLines(content)
        guard let loc = locateBlock(section: section, in: spans) else { return false }
        for i in (loc.endIdx + 1)..<spans.count {
            let trimmed = spans[i].text.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") {
                return false
            }
        }
        return true
    }

    /// Extracts the body inside a valid standalone fenced managed block, or nil if absent/malformed.
    public static func extract(section: String, from content: String) -> String? {
        let spans = splitLines(content)
        guard let loc = locateBlock(section: section, in: spans) else {
            return nil
        }
        guard loc.endIdx > loc.startIdx + 1 else { return "" }
        let bodyLines = spans[(loc.startIdx + 1)..<loc.endIdx].map(\.text)
        return bodyLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    /// Throwing upsert that refuses to touch files with malformed/orphaned markers for `section`.
    public static func safeUpsert(section: String, body: String, in existing: String, moveToBottom: Bool = false) throws -> String {
        try validate(section: section, in: existing)
        if moveToBottom && contains(section: section, in: existing) && !isAtBottom(section: section, in: existing) {
            let stripped = try safeRemove(section: section, from: existing)
            return upsert(section: section, body: body, in: stripped)
        }
        return upsert(section: section, body: body, in: existing)
    }

    /// Throwing remove that refuses to touch files with malformed/orphaned markers for `section`.
    public static func safeRemove(section: String, from existing: String) throws -> String {
        try validate(section: section, in: existing)
        return remove(section: section, from: existing)
    }

    /// Inserts or replaces a fenced managed block cleanly while preserving CRLF/LF line endings outside the block.
    public static func upsert(section: String, body: String, in existing: String) -> String {
        var spans = splitLines(existing)
        let nl = dominantEnding(in: spans)
        let normalizedBody = splitLines(body.trimmingCharacters(in: .newlines)).map(\.text)
        var blockSpans: [LineSpan] = [LineSpan(text: startMarker(section: section), ending: nl)]
        for line in normalizedBody {
            blockSpans.append(LineSpan(text: line, ending: nl))
        }
        blockSpans.append(LineSpan(text: endMarker(section: section), ending: nl))

        if let loc = locateBlock(section: section, in: spans) {
            spans.replaceSubrange(loc.startIdx...loc.endIdx, with: blockSpans)
            return joinLines(spans)
        }

        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return joinLines(blockSpans)
        }

        // Ensure trailing newline on the previous last line, plus one blank separator line
        if var last = spans.last {
            if last.ending.isEmpty {
                last.ending = nl
                spans[spans.count - 1] = last
            }
            if !last.text.trimmingCharacters(in: .whitespaces).isEmpty {
                spans.append(LineSpan(text: "", ending: nl))
            }
        }
        spans.append(contentsOf: blockSpans)
        return joinLines(spans)
    }

    /// Removes a fenced managed block while preserving surrounding user content and CRLF/LF endings.
    public static func remove(section: String, from existing: String) -> String {
        var spans = splitLines(existing)
        guard let loc = locateBlock(section: section, in: spans) else {
            return existing
        }

        var removeStart = loc.startIdx
        var removeEnd = loc.endIdx

        // Collapse one blank separator line adjacent to the removed block
        if removeStart > 0 && spans[removeStart - 1].text.trimmingCharacters(in: .whitespaces).isEmpty {
            removeStart -= 1
        } else if removeStart == 0 && removeEnd + 1 < spans.count && spans[removeEnd + 1].text.trimmingCharacters(in: .whitespaces).isEmpty {
            removeEnd += 1
        }

        spans.removeSubrange(removeStart...removeEnd)
        return joinLines(spans)
    }

    // MARK: - Conservative TOML-Aware Helpers (Zero External Dependencies)

    /// Strips `#` comments outside quoted strings on a single TOML line.
    public static func stripTOMLComment(_ line: String) -> String {
        var out = ""
        var inDouble = false
        var inSingle = false
        var escaped = false
        for ch in line {
            if inDouble {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
                continue
            }
            if inSingle {
                out.append(ch)
                if ch == "'" { inSingle = false }
                continue
            }
            if ch == "#" { break }
            if ch == "\"" { inDouble = true }
            else if ch == "'" { inSingle = true }
            out.append(ch)
        }
        return out
    }

    /// Normalizes a single TOML key segment (unquotes simple bare-key identifiers like `"build"` -> `build`,
    /// preserves quotes on special segments like `"*"` or segments containing dots/spaces).
    private static func normalizeTOMLSegment(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let unquoted: String?
        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2 {
            unquoted = decodeTOMLBasicString(String(trimmed.dropFirst().dropLast()))
        } else if trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2 {
            unquoted = String(trimmed.dropFirst().dropLast())
        } else {
            unquoted = nil
        }
        if let u = unquoted {
            let isSimpleBareKey = !u.isEmpty && u.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
            }
            return isSimpleBareKey ? u : RuleHelpers.tomlBasicString(u)
        }
        return trimmed
    }

    /// Normalizes a dotted TOML table path such as `[ profile . dev ]` -> `profile.dev`, `["build"]` -> `build`,
    /// `profile.dev.package."*"` -> `profile.dev.package."*"`.
    public static func normalizeTOMLTableName(_ raw: String) -> String {
        splitTOMLDottedKey(raw).joined(separator: ".")
    }

    public static func parseTOMLTableHeader(_ rawLine: String) -> String? {
        let line = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("["), !line.hasPrefix("[["), line.hasSuffix("]") else { return nil }
        let inner = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return nil }
        let normalized = normalizeTOMLTableName(inner)
        return normalized.isEmpty ? nil : normalized
    }

    private static func splitTOMLDottedKey(_ lhs: String) -> [String] {
        var parts: [String] = []
        var cur = ""
        var inDouble = false
        var inSingle = false
        var escaped = false
        for ch in lhs {
            if inDouble {
                cur.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle {
                cur.append(ch)
                if ch == "'" { inSingle = false }
                continue
            }
            if ch == "\"" { inDouble = true; cur.append(ch); continue }
            if ch == "'" { inSingle = true; cur.append(ch); continue }
            if ch == "." {
                let norm = normalizeTOMLSegment(cur)
                if !norm.isEmpty { parts.append(norm) }
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        let norm = normalizeTOMLSegment(cur)
        if !norm.isEmpty { parts.append(norm) }
        return parts
    }

    /// Tracks TOML multiline delimiter nesting across lines (arrays, inline tables, `"""` / `'''`).
    private struct TOMLScannerState {
        var bracketDepth = 0
        var braceDepth = 0
        var tripleDouble = false
        var tripleSingle = false

        var isContinuation: Bool {
            bracketDepth > 0 || braceDepth > 0 || tripleDouble || tripleSingle
        }

        mutating func feed(_ rawLine: String) {
            let chars = Array(rawLine)
            var i = 0
            var inDouble = false
            var inSingle = false
            while i < chars.count {
                if tripleDouble {
                    if chars[i] == "\\" && i + 1 < chars.count {
                        i += 2; continue
                    }
                    if i + 2 < chars.count && chars[i] == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                        tripleDouble = false
                        i += 3; continue
                    }
                    i += 1; continue
                }
                if tripleSingle {
                    if i + 2 < chars.count && chars[i] == "'" && chars[i + 1] == "'" && chars[i + 2] == "'" {
                        tripleSingle = false
                        i += 3; continue
                    }
                    i += 1; continue
                }
                if inDouble {
                    if chars[i] == "\\" && i + 1 < chars.count {
                        i += 2; continue
                    }
                    if chars[i] == "\"" { inDouble = false }
                    i += 1; continue
                }
                if inSingle {
                    if chars[i] == "'" { inSingle = false }
                    i += 1; continue
                }
                if chars[i] == "#" { break }
                if i + 2 < chars.count && chars[i] == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                    tripleDouble = true
                    i += 3; continue
                }
                if i + 2 < chars.count && chars[i] == "'" && chars[i + 1] == "'" && chars[i + 2] == "'" {
                    tripleSingle = true
                    i += 3; continue
                }
                switch chars[i] {
                case "\"": inDouble = true
                case "'": inSingle = true
                case "[": bracketDepth += 1
                case "]": bracketDepth = max(0, bracketDepth - 1)
                case "{": braceDepth += 1
                case "}": braceDepth = max(0, braceDepth - 1)
                default: break
                }
                i += 1
            }
        }
    }

    private static func findTopLevelEquals(in line: String) -> String.Index? {
        var inDouble = false
        var inSingle = false
        var escaped = false
        for idx in line.indices {
            let ch = line[idx]
            if inDouble {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle {
                if ch == "'" { inSingle = false }
                continue
            }
            if ch == "\"" { inDouble = true }
            else if ch == "'" { inSingle = true }
            else if ch == "=" { return idx }
        }
        return nil
    }

    /// Recursively parses a TOML inline table literal (`{ a = 1, dev = { debug = 1 } }`) and returns
    /// all nested subtable paths relative to `prefix`. Returns `complete: false` if unbalanced or multiline.
    private static func extractInlineTableSubtables(prefix: [String], rhs: String) -> (subtables: Set<String>, complete: Bool) {
        let chars = Array(rhs.trimmingCharacters(in: .whitespaces))
        guard chars.first == "{" else { return ([], false) }

        // Find matching closing '}' respecting quotes and nested brackets/braces.
        var depth = 0
        var bracketDepth = 0
        var inDouble = false
        var inSingle = false
        var endIdx: Int? = nil
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inDouble {
                if ch == "\\" && i + 1 < chars.count { i += 2; continue }
                if ch == "\"" { inDouble = false }
                i += 1; continue
            }
            if inSingle {
                if ch == "'" { inSingle = false }
                i += 1; continue
            }
            if ch == "\"" { inDouble = true }
            else if ch == "'" { inSingle = true }
            else if ch == "[" { bracketDepth += 1 }
            else if ch == "]" { bracketDepth = max(0, bracketDepth - 1) }
            else if ch == "{" && bracketDepth == 0 { depth += 1 }
            else if ch == "}" && bracketDepth == 0 {
                depth -= 1
                if depth == 0 { endIdx = i; break }
            }
            i += 1
        }
        guard let closeIdx = endIdx else { return ([], false) }
        let innerChars = Array(chars[1..<closeIdx])

        // Split top-level comma-separated entries inside `{ ... }`.
        var entries: [String] = []
        var cur: [Character] = []
        depth = 0; bracketDepth = 0; inDouble = false; inSingle = false
        var j = 0
        while j < innerChars.count {
            let ch = innerChars[j]
            if inDouble {
                cur.append(ch)
                if ch == "\\" && j + 1 < innerChars.count { cur.append(innerChars[j + 1]); j += 2; continue }
                if ch == "\"" { inDouble = false }
                j += 1; continue
            }
            if inSingle {
                cur.append(ch)
                if ch == "'" { inSingle = false }
                j += 1; continue
            }
            if ch == "\"" { inDouble = true; cur.append(ch) }
            else if ch == "'" { inSingle = true; cur.append(ch) }
            else if ch == "[" { bracketDepth += 1; cur.append(ch) }
            else if ch == "]" { bracketDepth = max(0, bracketDepth - 1); cur.append(ch) }
            else if ch == "{" { depth += 1; cur.append(ch) }
            else if ch == "}" { depth = max(0, depth - 1); cur.append(ch) }
            else if ch == "," && depth == 0 && bracketDepth == 0 {
                entries.append(String(cur))
                cur = []
            } else {
                cur.append(ch)
            }
            j += 1
        }
        if !cur.isEmpty { entries.append(String(cur)) }

        var subtables = Set<String>()
        var allComplete = true
        for rawEntry in entries {
            let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
            if entry.isEmpty { continue }
            guard let eq = findTopLevelEquals(in: entry) else {
                allComplete = false
                continue
            }
            let lhs = String(entry[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(entry[entry.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let keySegs = splitTOMLDottedKey(lhs)
            let full = prefix + keySegs
            if keySegs.count >= 2 {
                var p = ""
                for seg in full.dropLast() {
                    p = p.isEmpty ? seg : "\(p).\(seg)"
                    subtables.insert(p)
                }
            }
            if val.hasPrefix("{") && !full.isEmpty {
                var p = ""
                for seg in full {
                    p = p.isEmpty ? seg : "\(p).\(seg)"
                    subtables.insert(p)
                }
                let nested = extractInlineTableSubtables(prefix: full, rhs: val)
                subtables.formUnion(nested.subtables)
                if !nested.complete { allComplete = false }
            }
        }
        return (subtables, allComplete)
    }

    public struct ExternalTOMLScan: Sendable, Equatable {
        /// All defined standard tables, implicit dotted tables, and inline tables (including nested inline tables).
        public let tables: Set<String>
        /// Inline table roots (`foo = { ... }`): in TOML 1.0 inline tables are closed, so any descendant `[foo.*]` also conflicts!
        public let inlineTableRoots: Set<String>
        /// True when any multiline structure or inline table could not be closed cleanly by EOF.
        public let hasUnterminatedStructure: Bool

        public func conflicts(with targetTables: Set<String>) -> [String] {
            let normalizedTargets = targetTables.map { ManagedBlock.normalizeTOMLTableName($0) }
            var matched = Set<String>()
            for target in normalizedTargets {
                if tables.contains(target) {
                    matched.insert(target)
                }
                // Any closed inline table `root` makes defining `[root.*]` illegal in TOML 1.0!
                for root in inlineTableRoots {
                    if target == root || target.hasPrefix(root + ".") {
                        matched.insert(root)
                    }
                }
            }
            return matched.sorted()
        }

        /// R6-01: Full bidirectional TOML 1.0 conflict check comparing an existing config scan against the generated block scan.
        /// Catches both existing inline ancestors (`profile = { ... }` vs `[profile.dev]`) AND existing subtables
        /// colliding with generated inline tables (`[env.RUST_TEST_THREADS]` vs `[env]\nRUST_TEST_THREADS = { ... }`)!
        public func conflicts(withGenerated generated: ExternalTOMLScan) -> [String] {
            var matched = Set(conflicts(with: generated.tables))
            // Generated inline table roots (`env.RUST_TEST_THREADS = { ... }`) also collide with existing subtables `[env.RUST_TEST_THREADS.*]`!
            for genRoot in generated.inlineTableRoots {
                for existing in tables {
                    if existing == genRoot || existing.hasPrefix(genRoot + ".") {
                        matched.insert(existing)
                    }
                }
            }
            return matched.sorted()
        }
    }

    /// Scans TOML outside a given managed section for standard `[table]` headers, spaced headers (`[profile . dev]`),
    /// dotted-key implicit tables, and nested inline tables (`profile = { dev = { debug = 1 } }`).
    public static func scanExternalTOML(in content: String, ignoringSection section: String) -> ExternalTOMLScan {
        let stripped = remove(section: section, from: content)
        var tables = Set<String>()
        var inlineRoots = Set<String>()
        var currentTable: [String] = []
        var state = TOMLScannerState()
        var hadIncompleteInline = false

        for span in splitLines(stripped) {
            let rawLine = span.text
            if state.isContinuation {
                state.feed(rawLine)
                continue
            }
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            if let tableName = parseTOMLTableHeader(rawLine) {
                currentTable = splitTOMLDottedKey(tableName)
                tables.insert(tableName)
                continue
            }
            if clean.hasPrefix("[[") {
                if let end = clean.range(of: "]]") {
                    let inner = String(clean[clean.index(clean.startIndex, offsetBy: 2)..<end.lowerBound])
                    currentTable = splitTOMLDottedKey(inner)
                    if !currentTable.isEmpty {
                        tables.insert(currentTable.joined(separator: "."))
                    }
                } else {
                    currentTable = []
                }
                continue
            }
            if let eqIdx = findTopLevelEquals(in: clean) {
                let lhs = String(clean[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let rhs = String(clean[clean.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                let keySegs = splitTOMLDottedKey(lhs)
                let fullSegs = currentTable + keySegs
                if keySegs.count >= 2 {
                    var prefix = ""
                    for seg in fullSegs.dropLast() {
                        prefix = prefix.isEmpty ? seg : "\(prefix).\(seg)"
                        tables.insert(prefix)
                    }
                }
                // Inline table (`build = { jobs = 2 }` or `profile = { dev = { debug = 1 } }`) closes that table and all its descendants!
                if rhs.hasPrefix("{") && !fullSegs.isEmpty {
                    let fullPath = fullSegs.joined(separator: ".")
                    inlineRoots.insert(fullPath)
                    var prefix = ""
                    for seg in fullSegs {
                        prefix = prefix.isEmpty ? seg : "\(prefix).\(seg)"
                        tables.insert(prefix)
                    }
                    let nested = extractInlineTableSubtables(prefix: fullSegs, rhs: rhs)
                    tables.formUnion(nested.subtables)
                    if !nested.complete { hadIncompleteInline = true }
                }
                state.feed(rhs)
            }
        }
        return ExternalTOMLScan(
            tables: tables,
            inlineTableRoots: inlineRoots,
            hasUnterminatedStructure: state.isContinuation || hadIncompleteInline
        )
    }

    /// Extracts all TOML `[table]` headers, normalized spaced headers (`[profile . dev]`), inline tables
    /// (including nested inline tables like `profile = { dev = { debug = 1 } }`), and dotted-key implicit tables
    /// OUTSIDE a given managed section.
    public static func externalTOMLTables(in content: String, ignoringSection section: String) -> Set<String> {
        scanExternalTOML(in: content, ignoringSection: section).tables
    }

    /// Removes ONLY conflicting TOML `[table]` sections, inline table assignments (including ancestor inline tables),
    /// and dotted keys — advancing lexical state across multiline strings/arrays EVEN while skipping a conflicting table!
    public static func removeConflictingTOMLTablesChecked(
        _ tablesToRemove: Set<String>,
        ignoringSection section: String = "rust",
        from content: String
    ) throws -> String {
        let normalizedTargets = Set(tablesToRemove.map { normalizeTOMLTableName($0) })
        let withoutManaged = try safeRemove(section: section, from: content)
        let spans = splitLines(withoutManaged)
        var kept: [LineSpan] = []
        var currentTable: [String] = []
        var skippingTable = false
        var skippingMultilineAssign = false
        var state = TOMLScannerState()

        for span in spans {
            let rawLine = span.text
            if state.isContinuation {
                state.feed(rawLine)
                if !skippingTable && !skippingMultilineAssign {
                    kept.append(span)
                }
                if !state.isContinuation {
                    skippingMultilineAssign = false
                }
                continue
            }

            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            if let tableName = parseTOMLTableHeader(rawLine) {
                currentTable = splitTOMLDottedKey(tableName)
                skippingTable = normalizedTargets.contains(tableName)
                if !skippingTable { kept.append(span) }
                continue
            }
            if clean.hasPrefix("[[") {
                currentTable = []
                skippingTable = false
                kept.append(span)
                continue
            }
            if let eqIdx = findTopLevelEquals(in: clean) {
                let lhs = String(clean[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let rhs = String(clean[clean.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                // Always advance lexical state (even when `skippingTable == true`) so `[header]` inside a multiline string
                // inside a conflicting table is NEVER misinterpreted as a real TOML header!
                state.feed(rhs)
                if skippingTable {
                    continue
                }

                let keySegs = splitTOMLDottedKey(lhs)
                let fullSegs = currentTable + keySegs
                var prefixes = Set<String>()
                if keySegs.count >= 2 {
                    var p = ""
                    for seg in fullSegs.dropLast() {
                        p = p.isEmpty ? seg : "\(p).\(seg)"
                        prefixes.insert(p)
                    }
                }
                var inlineRoot: String? = nil
                if rhs.hasPrefix("{") && !fullSegs.isEmpty {
                    let fullPath = fullSegs.joined(separator: ".")
                    inlineRoot = fullPath
                    var p = ""
                    for seg in fullSegs {
                        p = p.isEmpty ? seg : "\(p).\(seg)"
                        prefixes.insert(p)
                    }
                    let nested = extractInlineTableSubtables(prefix: fullSegs, rhs: rhs)
                    prefixes.formUnion(nested.subtables)
                }
                let matchesInlineAncestor: Bool = {
                    guard let root = inlineRoot else { return false }
                    return normalizedTargets.contains { $0 == root || $0.hasPrefix(root + ".") }
                }()
                if !prefixes.isDisjoint(with: normalizedTargets) || matchesInlineAncestor {
                    if state.isContinuation {
                        skippingMultilineAssign = true
                    }
                    continue
                }
                kept.append(span)
                continue
            }
            if !skippingTable {
                kept.append(span)
            }
        }

        if state.isContinuation {
            throw ManagedBlockError.unsupportedMultilineTOML(detail: "unterminated multiline bracket, inline table, or string literal in TOML")
        }
        return joinLines(kept).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func removeConflictingTOMLTables(
        _ tablesToRemove: Set<String>,
        ignoringSection section: String = "rust",
        from content: String
    ) -> String {
        (try? removeConflictingTOMLTablesChecked(tablesToRemove, ignoringSection: section, from: content)) ?? content
    }

    // MARK: - Section-Aware Cargo `[build]` String Setting Reader / Editor

    public static func decodeTOMLBasicString(_ raw: String) -> String {
        var out = ""
        let scalars = Array(raw.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\\", i + 1 < scalars.count {
                let next = scalars[i + 1]
                switch next {
                case "\\": out.append("\\"); i += 2
                case "\"": out.append("\""); i += 2
                case "n": out.append("\n"); i += 2
                case "r": out.append("\r"); i += 2
                case "t": out.append("\t"); i += 2
                case "b": out.append("\u{0008}"); i += 2
                case "f": out.append("\u{000C}"); i += 2
                case "u":
                    if i + 6 <= scalars.count {
                        let hex = String(String.UnicodeScalarView(scalars[(i + 2)..<(i + 6)]))
                        if let code = UInt32(hex, radix: 16), let decoded = UnicodeScalar(code) {
                            out.unicodeScalars.append(decoded)
                            i += 6
                            continue
                        }
                    }
                    out.append("\\u"); i += 2
                case "U":
                    if i + 10 <= scalars.count {
                        let hex = String(String.UnicodeScalarView(scalars[(i + 2)..<(i + 10)]))
                        if let code = UInt32(hex, radix: 16), let decoded = UnicodeScalar(code) {
                            out.unicodeScalars.append(decoded)
                            i += 10
                            continue
                        }
                    }
                    out.append("\\U"); i += 2
                default:
                    out.append("\\")
                    out.unicodeScalars.append(next)
                    i += 2
                }
            } else {
                out.unicodeScalars.append(s)
                i += 1
            }
        }
        return out
    }

    /// Parses a string literal starting at `startIdx` inside `rawLine`, returning its inclusive range, decoded value,
    /// and the index immediately after the closing quote.
    private static func parseTOMLStringLiteralAt(in rawLine: String, startIndex: String.Index) -> (valueRange: Range<String.Index>, decoded: String, nextIndex: String.Index)? {
        var i = startIndex
        while i < rawLine.endIndex && (rawLine[i] == " " || rawLine[i] == "\t") {
            i = rawLine.index(after: i)
        }
        guard i < rawLine.endIndex else { return nil }
        let quote = rawLine[i]
        guard quote == "\"" || quote == "'" else { return nil }
        let contentStart = rawLine.index(after: i)
        var j = contentStart
        var escaped = false
        while j < rawLine.endIndex {
            let ch = rawLine[j]
            if quote == "\"" {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" {
                    let endInclusive = rawLine.index(after: j)
                    let rawInner = String(rawLine[contentStart..<j])
                    return (i..<endInclusive, decodeTOMLBasicString(rawInner), endInclusive)
                }
            } else {
                if ch == "'" {
                    let endInclusive = rawLine.index(after: j)
                    return (i..<endInclusive, String(rawLine[contentStart..<j]), endInclusive)
                }
            }
            j = rawLine.index(after: j)
        }
        return nil
    }

    /// Finds the string literal span (inclusive of quotes) and decoded value on the RHS of a TOML line.
    private static func parseTOMLStringRHS(in rawLine: String, afterEquals eqIdx: String.Index) -> (valueRange: Range<String.Index>, decoded: String)? {
        guard let parsed = parseTOMLStringLiteralAt(in: rawLine, startIndex: rawLine.index(after: eqIdx)) else { return nil }
        let trailing = stripTOMLComment(String(rawLine[parsed.nextIndex...])).trimmingCharacters(in: .whitespaces)
        guard trailing.isEmpty else { return nil }
        return (parsed.valueRange, parsed.decoded)
    }

    /// Finds a string value for `key` inside a single-line TOML inline table RHS (`build = { target-dir = "/Volumes/..." }`).
    private static func findStringInInlineTable(
        key: String,
        in rawLine: String,
        afterEquals eqIdx: String.Index
    ) -> (valueRange: Range<String.Index>, decoded: String)? {
        var i = rawLine.index(after: eqIdx)
        while i < rawLine.endIndex && (rawLine[i] == " " || rawLine[i] == "\t") {
            i = rawLine.index(after: i)
        }
        guard i < rawLine.endIndex, rawLine[i] == "{" else { return nil }
        let innerStart = rawLine.index(after: i)
        // Find matching closing '}' on this line
        var j = innerStart
        var depth = 1
        var inDouble = false
        var inSingle = false
        var escaped = false
        var closeIdx: String.Index? = nil
        while j < rawLine.endIndex {
            let ch = rawLine[j]
            if inDouble {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
            } else if inSingle {
                if ch == "'" { inSingle = false }
            } else {
                if ch == "\"" { inDouble = true }
                else if ch == "'" { inSingle = true }
                else if ch == "{" { depth += 1 }
                else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        closeIdx = j
                        break
                    }
                }
            }
            j = rawLine.index(after: j)
        }
        guard let endBrace = closeIdx else { return nil }

        // Split top-level comma-separated entries inside `{ ... }`
        var cursor = innerStart
        var entryStart = innerStart
        var braceDepth = 0
        var bracketDepth = 0
        inDouble = false
        inSingle = false
        escaped = false

        var entryRanges: [Range<String.Index>] = []
        while cursor < endBrace {
            let ch = rawLine[cursor]
            if inDouble {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
            } else if inSingle {
                if ch == "'" { inSingle = false }
            } else {
                if ch == "\"" { inDouble = true }
                else if ch == "'" { inSingle = true }
                else if ch == "{" { braceDepth += 1 }
                else if ch == "}" { braceDepth = max(0, braceDepth - 1) }
                else if ch == "[" { bracketDepth += 1 }
                else if ch == "]" { bracketDepth = max(0, bracketDepth - 1) }
                else if ch == "," && braceDepth == 0 && bracketDepth == 0 {
                    entryRanges.append(entryStart..<cursor)
                    entryStart = rawLine.index(after: cursor)
                }
            }
            cursor = rawLine.index(after: cursor)
        }
        entryRanges.append(entryStart..<endBrace)

        for range in entryRanges {
            let slice = String(rawLine[range])
            guard let localEq = findTopLevelEquals(in: slice) else { continue }
            let lhsRaw = String(slice[..<localEq]).trimmingCharacters(in: .whitespaces)
            let segs = splitTOMLDottedKey(lhsRaw)
            guard segs == [key] else { continue }
            let dist = slice.distance(from: slice.startIndex, to: localEq)
            let eqInLine = rawLine.index(range.lowerBound, offsetBy: dist)
            if let parsed = parseTOMLStringLiteralAt(in: rawLine, startIndex: rawLine.index(after: eqInLine)) {
                let trailing = String(rawLine[parsed.nextIndex..<range.upperBound]).trimmingCharacters(in: .whitespaces)
                if trailing.isEmpty {
                    return (parsed.valueRange, parsed.decoded)
                }
            }
        }
        return nil
    }

    public enum CargoBuildProbeResult: Equatable, Sendable {
        case absent
        case value(String)
        case unsupportedSyntax(String)
    }

    /// Probes `key` inside `[build]`, root `build.<key>`, or root inline `build = { ... }`,
    /// explicitly surfacing unsupported multiline inline tables or triple-quoted literals instead of returning `.absent`!
    public static func probeCargoBuildString(key: String, from toml: String) -> CargoBuildProbeResult {
        var currentTable: String? = nil
        var state = TOMLScannerState()
        for span in splitLines(toml) {
            let rawLine = span.text
            if state.isContinuation {
                state.feed(rawLine)
                continue
            }
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            if let header = parseTOMLTableHeader(rawLine) {
                currentTable = header
                continue
            }
            if clean.hasPrefix("[[") {
                currentTable = "__array_of_tables__"
                continue
            }
            guard let eqIdx = findTopLevelEquals(in: rawLine) else { continue }
            let lhsRaw = String(rawLine[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let rhsRaw = String(rawLine[rawLine.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            let segs = splitTOMLDottedKey(lhsRaw)
            let isMatch = (currentTable == "build" && segs == [key])
                || (currentTable == nil && segs == ["build", key])
            if isMatch {
                if rhsRaw.hasPrefix("\"\"\"") || rhsRaw.hasPrefix("'''") {
                    return .unsupportedSyntax("Cargo [build] \(key) uses a multiline triple-quoted TOML string literal; pause/resume cannot safely rewrite it automatically.")
                }
                if let parsed = parseTOMLStringRHS(in: rawLine, afterEquals: eqIdx) {
                    return .value(parsed.decoded)
                }
                return .unsupportedSyntax("Cargo [build] \(key) uses an unsupported TOML value expression; inspect Cargo config manually.")
            }
            if currentTable == nil && segs == ["build"] && rhsRaw.hasPrefix("{") {
                if let inlineParsed = findStringInInlineTable(key: key, in: rawLine, afterEquals: eqIdx) {
                    return .value(inlineParsed.decoded)
                }
                // Detect multiline or unclosed inline `build = { ...` table!
                var probeState = TOMLScannerState()
                probeState.feed(rhsRaw)
                if probeState.isContinuation {
                    return .unsupportedSyntax("Cargo root inline table `build = { ... }` spans multiple lines; convert to a standard `[build]` table before pausing.")
                }
                if rhsRaw.contains("\"\"\"") || rhsRaw.contains("'''") {
                    return .unsupportedSyntax("Cargo root inline table `build = { ... }` uses triple-quoted literals; convert to a standard `[build]` table before pausing.")
                }
            }
            state.feed(String(rawLine[rawLine.index(after: eqIdx)...]))
        }
        return .absent
    }

    /// Extracts a string value for `key` strictly inside the `[build]` TOML table, root-level `build.<key> = "..."`,
    /// OR root-level inline table `build = { <key> = "..." }` (never reads `[alias]` or `[env]`).
    public static func extractCargoBuildString(key: String, from toml: String) -> String? {
        if case .value(let v) = probeCargoBuildString(key: key, from: toml) {
            return v
        }
        return nil
    }

    public enum CargoBuildReplaceStatus: Equatable, Sendable {
        case replaced
        case alreadyMatches
        case notFound
    }

    /// Replaces `key` strictly inside `[build]`, root-level `build.<key>`, OR root-level inline `build = { <key> = "..." }`
    /// while preserving inline comments, indentation, key quoting, and CRLF/LF line endings!
    public static func replaceCargoBuildString(
        key: String,
        newValue: String,
        in toml: String
    ) -> (updated: String, status: CargoBuildReplaceStatus) {
        var currentTable: String? = nil
        var spans = splitLines(toml)
        var state = TOMLScannerState()

        for idx in spans.indices {
            let rawLine = spans[idx].text
            if state.isContinuation {
                state.feed(rawLine)
                continue
            }
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }
            if let header = parseTOMLTableHeader(rawLine) {
                currentTable = header
                continue
            }
            if clean.hasPrefix("[[") {
                currentTable = "__array_of_tables__"
                continue
            }
            guard let eqIdx = findTopLevelEquals(in: rawLine) else { continue }
            let lhsRaw = String(rawLine[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let segs = splitTOMLDottedKey(lhsRaw)
            let isMatch = (currentTable == "build" && segs == [key])
                || (currentTable == nil && segs == ["build", key])
            if isMatch, let parsed = parseTOMLStringRHS(in: rawLine, afterEquals: eqIdx) {
                if parsed.decoded == newValue {
                    return (toml, .alreadyMatches)
                }
                var updatedLine = rawLine
                updatedLine.replaceSubrange(parsed.valueRange, with: RuleHelpers.tomlBasicString(newValue))
                spans[idx].text = updatedLine
                return (joinLines(spans), .replaced)
            }
            if currentTable == nil && segs == ["build"],
               let inlineParsed = findStringInInlineTable(key: key, in: rawLine, afterEquals: eqIdx) {
                if inlineParsed.decoded == newValue {
                    return (toml, .alreadyMatches)
                }
                var updatedLine = rawLine
                updatedLine.replaceSubrange(inlineParsed.valueRange, with: RuleHelpers.tomlBasicString(newValue))
                spans[idx].text = updatedLine
                return (joinLines(spans), .replaced)
            }
            state.feed(String(rawLine[rawLine.index(after: eqIdx)...]))
        }
        return (toml, .notFound)
    }
}
