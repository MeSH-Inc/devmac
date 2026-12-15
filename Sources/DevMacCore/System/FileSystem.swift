import Foundation
import Darwin

public struct PosixPathStat: Sendable, Equatable {
    public let uid: UInt32
    public let gid: UInt32
    public let mode: Int
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let isRegularFile: Bool

    public init(uid: UInt32, gid: UInt32, mode: Int, isDirectory: Bool, isSymlink: Bool, isRegularFile: Bool) {
        self.uid = uid
        self.gid = gid
        self.mode = mode
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.isRegularFile = isRegularFile
    }

    public var isRootOwned: Bool { uid == 0 }
    public var isGroupOrWorldWritable: Bool { (mode & 0o022) != 0 }
}

public protocol FileSystemProviding: Sendable {
    var homeDirectory: String { get }
    var currentUser: String { get }
    var loginShellPath: String { get }
    func environmentVariable(_ name: String) -> String?
    func fileExists(atPath path: String) -> Bool
    func isDirectory(atPath path: String) -> Bool
    func isSymlink(atPath path: String) -> Bool
    func symlinkDestination(atPath path: String) -> String?
    func posixPermissions(atPath path: String) -> Int?
    func lstatInfo(atPath path: String) -> PosixPathStat?
    func statInfo(atPath path: String) -> PosixPathStat?
    func fileIdentity(atPath path: String) -> String?
    func isWritable(atPath path: String) -> Bool
    func readString(atPath path: String) throws -> String
    func readData(atPath path: String) throws -> Data
    func writeString(_ content: String, toPath path: String, posixPermissions: Int?) throws
    func writeData(_ data: Data, toPath path: String, posixPermissions: Int?) throws
    func createDirectory(atPath path: String, posixPermissions: Int?) throws
    func removeItem(atPath path: String) throws
    /// Removes a regular file or symlink non-recursively via `unlink(2)`. Refuses to remove directories.
    func removeRegularFile(atPath path: String) throws
    /// Atomically removes a directory ONLY if empty via `rmdir(2)`. Returns `true` if removed, `false` if non-empty.
    func removeEmptyDirectory(atPath path: String) throws -> Bool
    func listDirectory(atPath path: String) -> [String]
}

public extension FileSystemProviding {
    var loginShellPath: String { "/bin/zsh" }

    func environmentVariable(_ name: String) -> String? { nil }

    func isSymlink(atPath path: String) -> Bool { false }
    func symlinkDestination(atPath path: String) -> String? { nil }
    func posixPermissions(atPath path: String) -> Int? { nil }
    func lstatInfo(atPath path: String) -> PosixPathStat? { nil }
    func statInfo(atPath path: String) -> PosixPathStat? { nil }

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

    func writeData(_ data: Data, toPath path: String) throws {
        try writeData(data, toPath: path, posixPermissions: nil)
    }

    func createDirectory(atPath path: String) throws {
        try createDirectory(atPath: path, posixPermissions: nil)
    }

    /// Walks up to 16 symlink hops (including dangling symlinks) to return the effective target path.
    func resolveSymlinkTarget(atPath path: String) -> String {
        var current = URL(fileURLWithPath: path)
        for _ in 0..<16 {
            guard let dest = symlinkDestination(atPath: current.path) else {
                break
            }
            if dest.hasPrefix("/") {
                current = URL(fileURLWithPath: dest).standardizedFileURL
            } else {
                current = current.deletingLastPathComponent().appendingPathComponent(dest).standardizedFileURL
            }
        }
        return current.path
    }
}

public final class LiveFileSystem: FileSystemProviding, @unchecked Sendable {
    public let homeDirectory: String
    public let currentUser: String
    public let loginShellPath: String

    public init(
        homeDirectory: String = NSHomeDirectory(),
        currentUser: String = NSUserName(),
        loginShellPath: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    ) {
        self.homeDirectory = homeDirectory
        self.currentUser = currentUser
        self.loginShellPath = loginShellPath
    }

    public func environmentVariable(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name]
    }

    public func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func isDirectory(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    public func isSymlink(atPath path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    public func symlinkDestination(atPath path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    public func posixPermissions(atPath path: String) -> Int? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Int(st.st_mode) & 0o777
    }

    private static func makePosixStat(_ st: stat) -> PosixPathStat {
        let fmt = st.st_mode & S_IFMT
        return PosixPathStat(
            uid: st.st_uid,
            gid: st.st_gid,
            mode: Int(st.st_mode) & 0o7777,
            isDirectory: fmt == S_IFDIR,
            isSymlink: fmt == S_IFLNK,
            isRegularFile: fmt == S_IFREG
        )
    }

    public func lstatInfo(atPath path: String) -> PosixPathStat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Self.makePosixStat(st)
    }

    public func statInfo(atPath path: String) -> PosixPathStat? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Self.makePosixStat(st)
    }

    public func fileIdentity(atPath path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino)"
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

    /// Resolves symlinks (including dangling symlink chains!) before writing so atomic writes update
    /// symlinked dotfiles (Stow/Chezmoi/Nix) in place instead of replacing the symlink with a regular file.
    private func resolveWriteTarget(_ path: String) -> URL {
        var current = URL(fileURLWithPath: path)
        for _ in 0..<16 {
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else {
                break
            }
            if dest.hasPrefix("/") {
                current = URL(fileURLWithPath: dest).standardizedFileURL
            } else {
                current = current.deletingLastPathComponent().appendingPathComponent(dest).standardizedFileURL
            }
        }
        return current
    }

    private func atomicWriteData(_ data: Data, to url: URL, posixPermissions: Int?) throws {
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        guard let perms = posixPermissions else {
            try data.write(to: url, options: .atomic)
            return
        }
        // Stage content + POSIX mode on a sibling temp file BEFORE atomic rename(2) so partial failure never leaves half-mutated state.
        let tmp = parent.appendingPathComponent(".devmac-tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tmp, options: [])
            try FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp.path)
            if rename(tmp.path, url.path) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            _ = unlink(tmp.path)
            throw error
        }
    }

    public func writeString(_ content: String, toPath path: String, posixPermissions: Int?) throws {
        let url = resolveWriteTarget(path)
        try atomicWriteData(Data(content.utf8), to: url, posixPermissions: posixPermissions)
    }

    public func writeData(_ data: Data, toPath path: String, posixPermissions: Int?) throws {
        let url = resolveWriteTarget(path)
        try atomicWriteData(data, to: url, posixPermissions: posixPermissions)
    }

    public func createDirectory(atPath path: String, posixPermissions: Int?) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        if let perms = posixPermissions {
            try FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: path)
        }
    }

    public func removeItem(atPath path: String) throws {
        if FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    public func removeRegularFile(atPath path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if errno == ENOENT { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            throw NSError(domain: "DevMacCore", code: 21, userInfo: [NSLocalizedDescriptionKey: "Refusing to delete directory '\(path)' where a regular file was expected."])
        }
        if unlink(path) != 0 && errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    public func removeEmptyDirectory(atPath path: String) throws -> Bool {
        if rmdir(path) == 0 {
            return true
        }
        if errno == ENOTEMPTY || errno == EEXIST {
            return false
        }
        if errno == ENOENT {
            return true
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    public func listDirectory(atPath path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }
}
