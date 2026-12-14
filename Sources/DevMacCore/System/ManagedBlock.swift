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

    /// Extracts all TOML `[table]` headers, normalized spaced headers (`[profile . dev]`), inline tables
    /// (`build = { jobs = 2 }`), and dotted-key implicit tables (`build.jobs = 2`, `profile.dev.debug = 1`)
    /// OUTSIDE a given managed section.
    public static func externalTOMLTables(in content: String, ignoringSection section: String) -> Set<String> {
        let stripped = remove(section: section, from: content)
        var tables = Set<String>()
        var currentTable: [String] = []
        var state = TOMLScannerState()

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
                // Inline table (`build = { jobs = 2 }` or `profile.dev = { debug = 0 }`) defines that table itself!
                if rhs.hasPrefix("{") && !fullSegs.isEmpty {
                    var prefix = ""
                    for seg in fullSegs {
                        prefix = prefix.isEmpty ? seg : "\(prefix).\(seg)"
                        tables.insert(prefix)
                    }
                }
                state.feed(rhs)
            }
        }
        return tables
    }

    /// Removes ONLY conflicting TOML `[table]` sections, inline table assignments, and dotted keys
    /// (including multiline array/table/string values!) after stripping any prior managed section first.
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
            if !skippingTable, let eqIdx = findTopLevelEquals(in: clean) {
                let lhs = String(clean[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let rhs = String(clean[clean.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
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
                if rhs.hasPrefix("{") {
                    var p = ""
                    for seg in fullSegs {
                        p = p.isEmpty ? seg : "\(p).\(seg)"
                        prefixes.insert(p)
                    }
                }
                state.feed(rhs)
                if !prefixes.isDisjoint(with: normalizedTargets) {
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
        var iter = raw.makeIterator()
        while let ch = iter.next() {
            if ch == "\\", let next = iter.next() {
                switch next {
                case "\\": out.append("\\")
                case "\"": out.append("\"")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                default:
                    out.append("\\")
                    out.append(next)
                }
            } else {
                out.append(ch)
            }
        }
        return out
    }

    /// Finds the string literal span (inclusive of quotes) and decoded value on the RHS of a TOML line.
    private static func parseTOMLStringRHS(in rawLine: String, afterEquals eqIdx: String.Index) -> (valueRange: Range<String.Index>, decoded: String)? {
        var i = rawLine.index(after: eqIdx)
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
                    let trailing = stripTOMLComment(String(rawLine[endInclusive...])).trimmingCharacters(in: .whitespaces)
                    guard trailing.isEmpty else { return nil }
                    let rawInner = String(rawLine[contentStart..<j])
                    return (i..<endInclusive, decodeTOMLBasicString(rawInner))
                }
            } else {
                if ch == "'" {
                    let endInclusive = rawLine.index(after: j)
                    let trailing = stripTOMLComment(String(rawLine[endInclusive...])).trimmingCharacters(in: .whitespaces)
                    guard trailing.isEmpty else { return nil }
                    return (i..<endInclusive, String(rawLine[contentStart..<j]))
                }
            }
            j = rawLine.index(after: j)
        }
        return nil
    }

    /// Extracts a string value for `key` strictly inside the `[build]` TOML table OR root-level `build.<key> = "..."`
    /// (never reads `[alias]` or `[env]`).
    public static func extractCargoBuildString(key: String, from toml: String) -> String? {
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
            let segs = splitTOMLDottedKey(lhsRaw)
            let isMatch = (currentTable == "build" && segs == [key])
                || (currentTable == nil && segs == ["build", key])
            if isMatch, let parsed = parseTOMLStringRHS(in: rawLine, afterEquals: eqIdx) {
                return parsed.decoded
            }
            state.feed(String(rawLine[rawLine.index(after: eqIdx)...]))
        }
        return nil
    }

    public enum CargoBuildReplaceStatus: Equatable, Sendable {
        case replaced
        case alreadyMatches
        case notFound
    }

    /// Replaces `key` strictly inside `[build]` (or root-level `build.<key>`) while preserving inline comments,
    /// indentation, key quoting, and CRLF/LF line endings!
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
            state.feed(String(rawLine[rawLine.index(after: eqIdx)...]))
        }
        return (toml, .notFound)
    }
}
