import Foundation

public enum ReceiptStoreError: Error, LocalizedError {
    case noReceiptFound(String)
    case corruptReceipt(String)

    public var errorDescription: String? {
        switch self {
        case .noReceiptFound(let path):
            return "No yolomac state receipt found at \(path). Nothing to revert."
        case .corruptReceipt(let msg):
            return "Could not decode yolomac state receipt: \(msg)"
        }
    }
}

public struct ReceiptStore: Sendable {
    public let fs: FileSystemProviding

    public init(fs: FileSystemProviding) {
        self.fs = fs
    }

    public var receiptsDirectory: String {
        fs.expandTilde("~/.config/yolomac/receipts")
    }

    public var latestReceiptPath: String {
        fs.expandTilde("~/.config/yolomac/latest-receipt.json")
    }

    public func backupDirectory(forReceiptID id: String) -> String {
        fs.expandTilde("~/.config/yolomac/backups/\(id)")
    }

    public func save(_ receipt: StateReceipt) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(receipt)

        try fs.createDirectory(atPath: receiptsDirectory)
        let datedPath = "\(receiptsDirectory)/\(receipt.id).json"
        try fs.writeData(data, toPath: datedPath)
        try fs.writeData(data, toPath: latestReceiptPath)
        return datedPath
    }

    public func loadLatest() throws -> StateReceipt {
        try load(fromPath: latestReceiptPath)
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

    public func listReceiptPaths() -> [String] {
        fs.listDirectory(atPath: receiptsDirectory)
            .filter { $0.hasSuffix(".json") }
            .sorted()
            .reversed()
            .map { "\(receiptsDirectory)/\($0)" }
    }
}
