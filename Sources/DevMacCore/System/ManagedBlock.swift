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

    /// Extracts all top-level TOML `[table]` headers OUTSIDE a given managed section.
    /// Prevents emitting duplicate TOML headers that would invalidate Cargo config.
    public static func externalTOMLTables(in content: String, ignoringSection section: String) -> Set<String> {
        let stripped = remove(section: section, from: content)
        var tables = Set<String>()
        for rawLine in stripped.components(separatedBy: .newlines) {
            if let tableName = parseTOMLTableHeader(rawLine) {
                tables.insert(tableName)
            }
        }
        return tables
    }

    /// Removes ONLY conflicting TOML `[table]` sections while preserving all unrelated user tables (e.g., `[net]`, `[alias]`, `[target.*]`).
    public static func removeConflictingTOMLTables(_ tablesToRemove: Set<String>, from content: String) -> String {
        var keptLines: [String] = []
        var skipping = false
        for rawLine in content.components(separatedBy: .newlines) {
            if let tableName = parseTOMLTableHeader(rawLine) {
                skipping = tablesToRemove.contains(tableName)
            } else if rawLine.trimmingCharacters(in: .whitespaces).hasPrefix("[[") {
                skipping = false
            }
            if !skipping {
                keptLines.append(rawLine)
            }
        }
        return keptLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseTOMLTableHeader(_ rawLine: String) -> String? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("["), !line.hasPrefix("[[") else { return nil }
        guard let closeBracket = line.lastIndex(of: "]") else { return nil }
        let name = String(line[line.index(after: line.startIndex)..<closeBracket])
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}
