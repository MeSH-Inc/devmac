import Foundation

public enum ReceiptStoreError: Error, LocalizedError {
    case noReceiptFound(String)
    case allReceiptsReverted
    case alreadyReverted(String)
    case corruptReceipt(String)
    case blockedByUnreadableReceipt(String)

    public var errorDescription: String? {
        switch self {
        case .noReceiptFound(let path):
            return "No devmac state receipt found at \(path). Nothing to revert."
        case .allReceiptsReverted:
            return "All recorded devmac receipts have already been reverted. Run `devmac receipts` to inspect history."
        case .alreadyReverted(let id):
            return "Receipt '\(id)' was already reverted. Run `devmac receipts` to see remaining active receipts."
        case .corruptReceipt(let msg):
            return "Could not decode devmac state receipt: \(msg)"
        case .blockedByUnreadableReceipt(let detail):
            return "Refusing automatic rollback past unreadable receipt history: \(detail). Inspect via `devmac receipts` or pass `--receipt <path>` explicitly."
        }
    }
}

public struct StoredReceipt: Codable, Sendable, Equatable {
    public let path: String
    public let receipt: StateReceipt

    public init(path: String, receipt: StateReceipt) {
        self.path = path
        self.receipt = receipt
    }
}

public struct ReceiptStore: Sendable {
    public let fs: FileSystemProviding

    public init(fs: FileSystemProviding) {
        self.fs = fs
    }

    public var receiptsDirectory: String {
        fs.expandTilde("~/.config/devmac/receipts")
    }

    public var latestReceiptPath: String {
        fs.expandTilde("~/.config/devmac/latest-receipt.json")
    }

    public func backupDirectory(forReceiptID id: String) -> String {
        fs.expandTilde("~/.config/devmac/backups/\(id)")
    }

    public func receiptPath(forID id: String) -> String {
        "\(receiptsDirectory)/\(id).json"
    }

    public func canonicalPath(for receipt: StateReceipt, fallbackPath: String) -> String {
        let dated = receiptPath(forID: receipt.id)
        if fs.fileExists(atPath: dated) {
            return dated
        }
        return fallbackPath
    }

    /// Loads an explicit receipt path, preferring the canonical dated receipt in `receipts/<id>.json`
    /// when it exists so a stale `latest-receipt.json` copy can never replay already-completed records!
    public func loadCanonical(fromPath path: String) throws -> StoredReceipt {
        let initial = try load(fromPath: path)
        let dated = receiptPath(forID: initial.id)
        if dated != path && fs.fileExists(atPath: dated) {
            let canonical = try load(fromPath: dated)
            return StoredReceipt(path: dated, receipt: canonical)
        }
        return StoredReceipt(path: path, receipt: initial)
    }

    public func save(_ receipt: StateReceipt) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(receipt)

        try fs.createDirectory(atPath: receiptsDirectory)

        // R6-04: Before overwriting latest-receipt.json, preserve any legacy sole latest-receipt
        // that does not yet have its own canonical dated copy under receipts/<id>.json!
        if fs.fileExists(atPath: latestReceiptPath),
           let priorLatestData = try? fs.readData(atPath: latestReceiptPath),
           let priorLatest = try? JSONDecoder().decode(StateReceipt.self, from: priorLatestData),
           priorLatest.id != receipt.id {
            let priorDated = receiptPath(forID: priorLatest.id)
            if !fs.fileExists(atPath: priorDated) {
                try fs.writeData(priorLatestData, toPath: priorDated)
            }
        }

        let datedPath = receiptPath(forID: receipt.id)
        try fs.writeData(data, toPath: datedPath)
        try fs.writeData(data, toPath: latestReceiptPath)
        return datedPath
    }

    /// R6-03 + Opus P2-2: Cancels a pending receipt whose first/only write failed before any disk mutation occurred,
    /// removing the empty dated file & empty backup directory and restoring exact prior `latest-receipt.json` bytes.
    public func cancelPendingReceipt(id: String, priorLatestData: Data? = nil) throws {
        let dated = receiptPath(forID: id)
        if fs.fileExists(atPath: dated) {
            try fs.removeRegularFile(atPath: dated)
        }
        let bakDir = backupDirectory(forReceiptID: id)
        if fs.isDirectory(atPath: bakDir) {
            _ = try? fs.removeEmptyDirectory(atPath: bakDir)
        }
        if fs.fileExists(atPath: latestReceiptPath),
           let currentLatest = try? load(fromPath: latestReceiptPath),
           currentLatest.id == id {
            if let priorLatestData {
                try fs.writeData(priorLatestData, toPath: latestReceiptPath)
            } else {
                let remaining = listReceipts().filter { !$0.receipt.isReverted && $0.receipt.id != id }
                if let prev = remaining.first {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let prevData = try encoder.encode(prev.receipt)
                    try fs.writeData(prevData, toPath: latestReceiptPath)
                } else {
                    try fs.removeRegularFile(atPath: latestReceiptPath)
                }
            }
        }
    }

    public func saveCheckpoint(_ receipt: StateReceipt, toPath path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(receipt)
        let target = canonicalPath(for: receipt, fallbackPath: path)
        try fs.writeData(data, toPath: target)
        if target != latestReceiptPath,
           let latest = try? load(fromPath: latestReceiptPath),
           latest.id == receipt.id {
            try fs.writeData(data, toPath: latestReceiptPath)
        }
    }

    public func loadLatest() throws -> StateReceipt {
        try loadLatestUnreverted().receipt
    }

    /// Loads the newest unreverted receipt, refusing to skip past any newer unreadable/corrupt receipt!
    public func loadLatestUnreverted() throws -> StoredReceipt {
        let paths = listReceiptPaths()
        if !paths.isEmpty {
            var sawAnyValid = false
            for path in paths {
                let receipt: StateReceipt
                do {
                    receipt = try load(fromPath: path)
                } catch {
                    throw ReceiptStoreError.blockedByUnreadableReceipt("\(path): \(error.localizedDescription)")
                }
                sawAnyValid = true
                if !receipt.isReverted {
                    return StoredReceipt(path: path, receipt: receipt)
                }
            }
            if sawAnyValid {
                throw ReceiptStoreError.allReceiptsReverted
            }
        }
        // Fallback if only latest-receipt.json exists
        if fs.fileExists(atPath: latestReceiptPath) {
            let receipt = try load(fromPath: latestReceiptPath)
            if receipt.isReverted {
                throw ReceiptStoreError.alreadyReverted(receipt.id)
            }
            return StoredReceipt(path: latestReceiptPath, receipt: receipt)
        }
        throw ReceiptStoreError.noReceiptFound(latestReceiptPath)
    }

    public func load(fromPath path: String) throws -> StateReceipt {
        guard fs.fileExists(atPath: path) else {
            throw ReceiptStoreError.noReceiptFound(path)
        }
        let data = try fs.readData(atPath: path)
        do {
            return try JSONDecoder().decode(StateReceipt.self, from: data)
        } catch {
            throw ReceiptStoreError.corruptReceipt(error.localizedDescription)
        }
    }

    public func markReverted(receiptPath: String, completedIndices: [Int]? = nil, atISO8601 iso: String = ISO8601DateFormatter().string(from: Date())) throws {
        var receipt = try load(fromPath: receiptPath)
        if let completedIndices {
            receipt.completedRecordIndices = Array(Set(completedIndices)).sorted()
        }
        receipt.revertedAtISO8601 = iso

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let updatedData = try encoder.encode(receipt)

        // Resolve canonical dated receipt so reverting via `--receipt latest-receipt.json` updates the dated source of truth too.
        let target = canonicalPath(for: receipt, fallbackPath: receiptPath)
        try fs.writeData(updatedData, toPath: target)
        if receiptPath != target && receiptPath != latestReceiptPath {
            try fs.writeData(updatedData, toPath: receiptPath)
        }

        // Advance latest-receipt.json to the next most-recent unreverted receipt.
        // Only remove latest-receipt.json when the reverted receipt has a canonical dated copy (never delete the sole copy of a legacy latest-only receipt!).
        let remaining = listReceipts().filter { !$0.receipt.isReverted }
        if let nextActive = remaining.first {
            let nextData = try encoder.encode(nextActive.receipt)
            try fs.writeData(nextData, toPath: latestReceiptPath)
        } else if target != latestReceiptPath {
            try fs.removeRegularFile(atPath: latestReceiptPath)
        }
    }

    public func listReceiptPaths() -> [String] {
        fs.listDirectory(atPath: receiptsDirectory)
            .filter { $0.hasSuffix(".json") }
            .sorted()
            .reversed()
            .map { "\(receiptsDirectory)/\($0)" }
    }

    public func listReceiptsWithErrors() -> (receipts: [StoredReceipt], errors: [(path: String, message: String)]) {
        var loaded: [StoredReceipt] = []
        var errors: [(path: String, message: String)] = []
        var seenIDs = Set<String>()
        for path in listReceiptPaths() {
            do {
                let receipt = try load(fromPath: path)
                seenIDs.insert(receipt.id)
                loaded.append(StoredReceipt(path: path, receipt: receipt))
            } catch {
                errors.append((path: path, message: error.localizedDescription))
            }
        }
        // Include latest-receipt.json fallback if no dated receipt matches it (keeps `receipts` & `revert --all` consistent with `loadLatestUnreverted`).
        if fs.fileExists(atPath: latestReceiptPath) {
            do {
                let latest = try load(fromPath: latestReceiptPath)
                if !seenIDs.contains(latest.id) {
                    loaded.insert(StoredReceipt(path: latestReceiptPath, receipt: latest), at: 0)
                }
            } catch {
                if loaded.isEmpty && errors.isEmpty {
                    errors.append((path: latestReceiptPath, message: error.localizedDescription))
                }
            }
        }
        return (loaded, errors)
    }

    public func listReceipts() -> [StoredReceipt] {
        listReceiptsWithErrors().receipts
    }
}

/// Tracks user-acknowledged manual GUI checks (`devmac ack <rule-id>`).
public struct AckStore: Sendable {
    public let fs: FileSystemProviding

    public init(fs: FileSystemProviding) {
        self.fs = fs
    }

    public var ackFilePath: String {
        fs.expandTilde("~/.config/devmac/acked.json")
    }

    public func loadAcknowledgedIDs() -> Set<String> {
        guard let data = try? fs.readData(atPath: ackFilePath),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(ids)
    }

    public func acknowledge(_ ids: [String]) throws -> Set<String> {
        var current = loadAcknowledgedIDs()
        current.formUnion(ids)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(current.sorted())
        try fs.writeData(data, toPath: ackFilePath)
        return current
    }

    public func clear() throws {
        try fs.removeRegularFile(atPath: ackFilePath)
    }
}
