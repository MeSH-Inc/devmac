import Foundation

public protocol FileSystemProviding: Sendable {
    var homeDirectory: String { get }
    var currentUser: String { get }
    func fileExists(atPath path: String) -> Bool
    func isDirectory(atPath path: String) -> Bool
    func isWritable(atPath path: String) -> Bool
    func readString(atPath path: String) throws -> String
    func readData(atPath path: String) throws -> Data
    func writeString(_ content: String, toPath path: String, posixPermissions: Int?) throws
    func writeData(_ data: Data, toPath path: String) throws
    func createDirectory(atPath path: String) throws
    func removeItem(atPath path: String) throws
    func listDirectory(atPath path: String) -> [String]
}

public extension FileSystemProviding {
    func expandTilde(_ path: String) -> String {
        if path == "~" { return homeDirectory }
        if path.hasPrefix("~/") {
            return homeDirectory + String(path.dropFirst())
        }
        return path
    }

    func writeString(_ content: String, toPath path: String) throws {
        try writeString(content, toPath: path, posixPermissions: nil)
    }
}

public final class LiveFileSystem: FileSystemProviding, @unchecked Sendable {
    public let homeDirectory: String
    public let currentUser: String

    public init(
        homeDirectory: String = NSHomeDirectory(),
        currentUser: String = NSUserName()
    ) {
        self.homeDirectory = homeDirectory
        self.currentUser = currentUser
    }

    public func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func isDirectory(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    public func isWritable(atPath path: String) -> Bool {
        FileManager.default.isWritableFile(atPath: path)
    }

    public func readString(atPath path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    public func readData(atPath path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path))
    }

    public func writeString(_ content: String, toPath path: String, posixPermissions: Int?) throws {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        try content.write(to: url, atomically: true, encoding: .utf8)
        if let perms = posixPermissions {
            try FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: path)
        }
    }

    public func writeData(_ data: Data, toPath path: String) throws {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        try data.write(to: url, options: .atomic)
    }

    public func createDirectory(atPath path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    public func removeItem(atPath path: String) throws {
        if FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    public func listDirectory(atPath path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }
}
