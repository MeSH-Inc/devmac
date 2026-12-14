import Foundation

/// Idempotent fenced-block editor for shell profiles and TOML configs.
/// Preserves every byte outside the managed block untouched.
public enum ManagedBlock {
    public static func startMarker(section: String) -> String {
        "# >>> devmac:\(section) >>>"
    }

    public static func endMarker(section: String) -> String {
        "# <<< devmac:\(section) <<<"
    }

    public static func contains(section: String, in content: String) -> Bool {
        extract(section: section, from: content) != nil
    }

    /// Extracts the body inside a named fenced managed block, or nil if absent.
    public static func extract(section: String, from content: String) -> String? {
        let start = startMarker(section: section)
        let end = endMarker(section: section)
        guard let startRange = content.range(of: start),
              let endRange = content.range(of: end, range: startRange.upperBound..<content.endIndex),
              startRange.lowerBound < endRange.lowerBound else {
            return nil
        }
        return String(content[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .newlines)
    }

    /// Inserts or replaces a fenced managed block cleanly.
    public static func upsert(section: String, body: String, in existing: String) -> String {
        let trimmedBody = body.trimmingCharacters(in: .newlines)
        let block = """
        \(startMarker(section: section))
        \(trimmedBody)
        \(endMarker(section: section))
        """

        let start = startMarker(section: section)
        let end = endMarker(section: section)

        if let startRange = existing.range(of: start),
           let endRange = existing.range(of: end, range: startRange.upperBound..<existing.endIndex) {
            let lineStart = existing[..<startRange.lowerBound].lastIndex(of: "\n").map { existing.index(after: $0) } ?? existing.startIndex
            let lineEnd = existing[endRange.upperBound...].firstIndex(of: "\n") ?? existing.endIndex
            var updated = existing
            updated.replaceSubrange(lineStart..<lineEnd, with: block)
            if !updated.hasSuffix("\n") {
                updated.append("\n")
            }
            return updated
        }

        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return block + "\n"
        }

        var result = existing
        if !result.hasSuffix("\n") {
            result.append("\n")
        }
        if !result.hasSuffix("\n\n") {
            result.append("\n")
        }
        result.append(block)
        result.append("\n")
        return result
    }

    /// Removes a fenced managed block while preserving surrounding user content.
    public static func remove(section: String, from existing: String) -> String {
        let start = startMarker(section: section)
        let end = endMarker(section: section)
        guard let startRange = existing.range(of: start),
              let endRange = existing.range(of: end, range: startRange.upperBound..<existing.endIndex) else {
            return existing
        }

        let lineStart = existing[..<startRange.lowerBound].lastIndex(of: "\n").map { existing.index(after: $0) } ?? existing.startIndex
        var lineEnd = existing[endRange.upperBound...].firstIndex(of: "\n").map { existing.index(after: $0) } ?? existing.endIndex
        var removalStart = lineStart
        if removalStart > existing.startIndex {
            let prevCharIdx = existing.index(before: removalStart)
            if existing[prevCharIdx] == "\n",
               prevCharIdx > existing.startIndex,
               existing[existing.index(before: prevCharIdx)] == "\n" {
                removalStart = prevCharIdx
            }
        }
        if removalStart == existing.startIndex && lineEnd < existing.endIndex && existing[lineEnd] == "\n" {
            lineEnd = existing.index(after: lineEnd)
        }

        var updated = existing
        updated.removeSubrange(removalStart..<lineEnd)
        return updated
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

    /// Normalizes a TOML table path such as `["build"]` -> `build`, `profile.dev.package."*"` -> `profile.dev.package."*"`.
    public static func normalizeTOMLTableName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        // Unquote simple single-segment quoted headers like `"build"` or `'build'`
        if !trimmed.contains(".") {
            if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2)
                || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2) {
                return String(trimmed.dropFirst().dropLast())
            }
        }
        return trimmed
    }

    public static func parseTOMLTableHeader(_ rawLine: String) -> String? {
        let line = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("["), !line.hasPrefix("[["), line.hasSuffix("]") else { return nil }
        let inner = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return nil }
        return normalizeTOMLTableName(inner)
    }

    /// Extracts all top-level TOML `[table]` headers AND implicit tables defined via root-level dotted keys
    /// (e.g. `build.jobs = 2`, `["build"]`, `[build] # comment`) OUTSIDE a given managed section.
    public static func externalTOMLTables(in content: String, ignoringSection section: String) -> Set<String> {
        let stripped = remove(section: section, from: content)
        var tables = Set<String>()
        var inRoot = true

        for rawLine in stripped.components(separatedBy: .newlines) {
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            if let tableName = parseTOMLTableHeader(rawLine) {
                inRoot = false
                tables.insert(tableName)
                continue
            }
            if clean.hasPrefix("[[") {
                inRoot = false
                continue
            }
            // Root-level dotted key (e.g., `build.jobs = 2` or `profile.dev.debug = 1`) implicitly defines those tables!
            if inRoot, let eqIdx = clean.firstIndex(of: "=") {
                let lhs = String(clean[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let segments = splitTOMLDottedKey(lhs)
                if segments.count >= 2 {
                    var prefix = ""
                    for seg in segments.dropLast() {
                        prefix = prefix.isEmpty ? seg : "\(prefix).\(seg)"
                        tables.insert(prefix)
                    }
                }
            }
        }
        return tables
    }

    private static func splitTOMLDottedKey(_ lhs: String) -> [String] {
        var parts: [String] = []
        var cur = ""
        var inDouble = false
        var inSingle = false
        for ch in lhs {
            if ch == "\"" && !inSingle { inDouble.toggle(); cur.append(ch); continue }
            if ch == "'" && !inDouble { inSingle.toggle(); cur.append(ch); continue }
            if ch == "." && !inDouble && !inSingle {
                let norm = normalizeTOMLTableName(cur)
                if !norm.isEmpty { parts.append(norm) }
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        let norm = normalizeTOMLTableName(cur)
        if !norm.isEmpty { parts.append(norm) }
        return parts
    }

    /// Removes ONLY conflicting TOML `[table]` sections (and conflicting root dotted keys) after stripping
    /// any prior managed section first, preserving unrelated user tables (`[net]`, `[alias]`, `[target.*]`).
    public static func removeConflictingTOMLTables(
        _ tablesToRemove: Set<String>,
        ignoringSection section: String = "rust",
        from content: String
    ) -> String {
        let withoutManaged = remove(section: section, from: content)
        var keptLines: [String] = []
        var skipping = false
        var inRoot = true

        for rawLine in withoutManaged.components(separatedBy: .newlines) {
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            if let tableName = parseTOMLTableHeader(rawLine) {
                inRoot = false
                skipping = tablesToRemove.contains(tableName)
            } else if clean.hasPrefix("[[") {
                inRoot = false
                skipping = false
            } else if inRoot, let eqIdx = clean.firstIndex(of: "=") {
                let lhs = String(clean[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let segs = splitTOMLDottedKey(lhs)
                if segs.count >= 2, let first = segs.first, tablesToRemove.contains(first) {
                    continue
                }
            }
            if !skipping {
                keptLines.append(rawLine)
            }
        }
        return keptLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// Extracts a string value for `key` strictly inside the `[build]` TOML table (never reads `[alias]` or `[env]`).
    public static func extractCargoBuildString(key: String, from toml: String) -> String? {
        var currentTable: String? = nil
        for rawLine in toml.components(separatedBy: .newlines) {
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            if let header = parseTOMLTableHeader(rawLine) {
                currentTable = header
                continue
            }
            if clean.hasPrefix("[[") {
                currentTable = nil
                continue
            }
            guard currentTable == "build" else { continue }
            guard let eqIdx = clean.firstIndex(of: "=") else { continue }
            let lhs = normalizeTOMLTableName(String(clean[..<eqIdx]))
            guard lhs == key else { continue }
            let rhs = String(clean[clean.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if rhs.hasPrefix("\"") && rhs.hasSuffix("\"") && rhs.count >= 2 {
                return decodeTOMLBasicString(String(rhs.dropFirst().dropLast()))
            }
            if rhs.hasPrefix("'") && rhs.hasSuffix("'") && rhs.count >= 2 {
                return String(rhs.dropFirst().dropLast())
            }
        }
        return nil
    }

    public enum CargoBuildReplaceStatus: Equatable, Sendable {
        case replaced
        case alreadyMatches
        case notFound
    }

    /// Replaces `key` strictly inside the `[build]` TOML table with properly encoded TOML basic string `newValue`.
    public static func replaceCargoBuildString(
        key: String,
        newValue: String,
        in toml: String
    ) -> (updated: String, status: CargoBuildReplaceStatus) {
        var currentTable: String? = nil
        var lines = toml.components(separatedBy: .newlines)
        for idx in lines.indices {
            let rawLine = lines[idx]
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }
            if let header = parseTOMLTableHeader(rawLine) {
                currentTable = header
                continue
            }
            if clean.hasPrefix("[[") {
                currentTable = nil
                continue
            }
            guard currentTable == "build", let eqIdx = clean.firstIndex(of: "=") else { continue }
            let lhs = normalizeTOMLTableName(String(clean[..<eqIdx]))
            guard lhs == key else { continue }

            let rhs = String(clean[clean.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            let existingDecoded: String?
            if rhs.hasPrefix("\"") && rhs.hasSuffix("\"") && rhs.count >= 2 {
                existingDecoded = decodeTOMLBasicString(String(rhs.dropFirst().dropLast()))
            } else if rhs.hasPrefix("'") && rhs.hasSuffix("'") && rhs.count >= 2 {
                existingDecoded = String(rhs.dropFirst().dropLast())
            } else {
                existingDecoded = nil
            }
            if existingDecoded == newValue {
                return (toml, .alreadyMatches)
            }
            let leadingWS = String(rawLine.prefix(while: { $0 == " " || $0 == "\t" }))
            lines[idx] = "\(leadingWS)\(key) = \(RuleHelpers.tomlBasicString(newValue))"
            return (lines.joined(separator: "\n"), .replaced)
        }
        return (toml, .notFound)
    }
}
