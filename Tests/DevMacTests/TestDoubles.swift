import Darwin
import Foundation
@testable import DevMacCore

final class MockCommandRunner: CommandRunner, @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]?
        let timeoutSeconds: Double?

        init(executable: String, arguments: [String], environment: [String: String]? = nil, timeoutSeconds: Double? = nil) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.timeoutSeconds = timeoutSeconds
        }
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _sudoAuthCalls: Int = 0
    private var handler: (String, [String]) -> CommandResult
    var isRoot: Bool = false
    var sudoAuthSucceeds: Bool = true
    /// Entries formatted as `"<normalizedDomain>::<key>"` (e.g. `"NSGlobalDomain::KeyRepeat"` or `"com.apple.SoftwareUpdate::AutomaticallyInstallMacOSUpdates"`).
    var forcedPreferences: Set<String> = []

    func isPreferenceForced(domain: String, key: String) -> Bool {
        let norm = Self.normalizePreferenceDomain(domain)
        return forcedPreferences.contains("\(norm)::\(key)") || forcedPreferences.contains("\(domain)::\(key)")
    }

    init(handler: @escaping (String, [String]) -> CommandResult = { _, _ in CommandResult(exitCode: 0, stdout: "", stderr: "") }) {
        self.handler = handler
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    var sudoAuthCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _sudoAuthCalls
    }

    func authenticateSudoInteractively() -> Bool {
        lock.lock()
        _sudoAuthCalls += 1
        let ok = sudoAuthSucceeds
        lock.unlock()
        return ok
    }

    func setHandler(_ newHandler: @escaping (String, [String]) -> CommandResult) {
        lock.lock()
        self.handler = newHandler
        lock.unlock()
    }

    func run(
        _ executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeoutSeconds: Double?
    ) -> CommandResult {
        lock.lock()
        _calls.append(Call(executable: executable, arguments: arguments, environment: environment, timeoutSeconds: timeoutSeconds))
        let h = handler
        lock.unlock()
        return h(executable, arguments)
    }
}

final class SandboxFileSystem: FileSystemProviding, @unchecked Sendable {
    let rootDir: String
    let homeDirectory: String
    let currentUser: String = "testdev"
    var loginShellPath: String = "/bin/zsh"
    var envVars: [String: String] = [:]
    var failWritesAtPaths: Set<String> = []
    /// Explicit per-path stat overrides for deterministic POSIX ownership/mode testing.
    var statOverrides: [String: PosixPathStat] = [:]
    /// Logical paths (or prefixes like `"/Library/Application Support/pam-reattach"`) whose stat/lstat
    /// calls should report root ownership (`uid = 0, gid = 0`) and `0755`/`0444` non-group-writable modes.
    var rootOwnedPaths: Set<String> = []
    private let fm = FileManager.default

    init(homeSubpath: String = "home") throws {
        // Keep default test sandbox home paths short (<=30 bytes) so macOS Unix domain socket
        // (`sun_path` 104-byte) tests mirror realistic `/Users/<name>` paths unless a test opts into a long home.
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let base = "/tmp/dmt-\(shortID)"
        self.rootDir = base
        self.homeDirectory = base + "/" + homeSubpath
        try fm.createDirectory(atPath: homeDirectory, withIntermediateDirectories: true)
    }

    func environmentVariable(_ name: String) -> String? {
        envVars[name]
    }

    func cleanup() {
        try? fm.removeItem(atPath: rootDir)
    }

    private func mapPath(_ path: String) -> String {
        // Redirect absolute system paths (/etc, /Library, /Volumes, /tmp) inside sandbox root unless already inside rootDir.
        if path.hasPrefix(rootDir) {
            return path
        }
        return rootDir + "/sys" + path
    }

    func fileExists(atPath path: String) -> Bool {
        fm.fileExists(atPath: resolveWriteTarget(path).path)
    }

    func isDirectory(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: resolveWriteTarget(path).path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    func isSymlink(atPath path: String) -> Bool {
        (try? fm.destinationOfSymbolicLink(atPath: mapPath(path))) != nil
    }

    func symlinkDestination(atPath path: String) -> String? {
        try? fm.destinationOfSymbolicLink(atPath: mapPath(path))
    }

    func posixPermissions(atPath path: String) -> Int? {
        if let ov = statOverrides[path] { return ov.mode & 0o777 }
        var st = stat()
        guard stat(resolveWriteTarget(path).path, &st) == 0 else { return nil }
        return Int(st.st_mode) & 0o777
    }

    private func makeSandboxStat(_ st: stat, logicalPath: String) -> PosixPathStat {
        let fmt = st.st_mode & S_IFMT
        let isDir = fmt == S_IFDIR
        let isLink = fmt == S_IFLNK
        let isReg = fmt == S_IFREG
        let simulatedRoot = rootOwnedPaths.contains(logicalPath)
            || logicalPath == "/"
            || rootOwnedPaths.contains(where: { p in
                let normP = p.hasSuffix("/") ? String(p.dropLast()) : p
                return normP.hasPrefix(logicalPath.hasSuffix("/") ? logicalPath : logicalPath + "/")
            })
        let uid: UInt32 = simulatedRoot ? 0 : st.st_uid
        let gid: UInt32 = simulatedRoot ? 0 : st.st_gid
        let mode: Int = simulatedRoot ? (Int(st.st_mode) & ~0o022 & 0o7777) : (Int(st.st_mode) & 0o7777)
        return PosixPathStat(uid: uid, gid: gid, mode: mode, isDirectory: isDir, isSymlink: isLink, isRegularFile: isReg)
    }

    func lstatInfo(atPath path: String) -> PosixPathStat? {
        let norm = URL(fileURLWithPath: path).standardizedFileURL.path
        if let ov = statOverrides[path] ?? statOverrides[norm] { return ov }
        if norm == "/" {
            return PosixPathStat(uid: 0, gid: 0, mode: 0o755, isDirectory: true, isSymlink: false, isRegularFile: false)
        }
        var st = stat()
        guard lstat(mapPath(norm), &st) == 0 else { return nil }
        return makeSandboxStat(st, logicalPath: norm)
    }

    func statInfo(atPath path: String) -> PosixPathStat? {
        let norm = URL(fileURLWithPath: path).standardizedFileURL.path
        if let ov = statOverrides[path] ?? statOverrides[norm] { return ov }
        if norm == "/" {
            return PosixPathStat(uid: 0, gid: 0, mode: 0o755, isDirectory: true, isSymlink: false, isRegularFile: false)
        }
        var st = stat()
        guard stat(resolveWriteTarget(norm).path, &st) == 0 else { return nil }
        return makeSandboxStat(st, logicalPath: norm)
    }

    func fileIdentity(atPath path: String) -> String? {
        var st = stat()
        guard stat(resolveWriteTarget(path).path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino)"
    }

    func isWritable(atPath path: String) -> Bool {
        fm.isWritableFile(atPath: resolveWriteTarget(path).path)
    }

    func readString(atPath path: String) throws -> String {
        try String(contentsOfFile: resolveWriteTarget(path).path, encoding: .utf8)
    }

    func readData(atPath path: String) throws -> Data {
        try Data(contentsOf: resolveWriteTarget(path))
    }

    private func resolveWriteTarget(_ path: String) -> URL {
        let initial = URL(fileURLWithPath: mapPath(path)).standardizedFileURL.path
        let components = initial.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var current = ""
        for comp in components {
            current = current.isEmpty ? "/\(comp)" : "\(current)/\(comp)"
            var hops = 0
            while hops < 16, let dest = try? fm.destinationOfSymbolicLink(atPath: current) {
                hops += 1
                if dest.hasPrefix("/") {
                    current = URL(fileURLWithPath: mapPath(dest)).standardizedFileURL.path
                } else {
                    current = URL(fileURLWithPath: current).deletingLastPathComponent().appendingPathComponent(dest).standardizedFileURL.path
                }
            }
        }
        return URL(fileURLWithPath: current.isEmpty ? initial : current)
    }

    func writeString(_ content: String, toPath path: String, posixPermissions: Int?) throws {
        if failWritesAtPaths.contains(path) {
            throw NSError(domain: "DevMacTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Simulated write failure at \(path)"])
        }
        let url = resolveWriteTarget(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        if let perms = posixPermissions {
            try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
        }
    }

    func writeData(_ data: Data, toPath path: String, posixPermissions: Int?) throws {
        if failWritesAtPaths.contains(path) {
            throw NSError(domain: "DevMacTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Simulated write failure at \(path)"])
        }
        let url = resolveWriteTarget(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        if let perms = posixPermissions {
            try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
        }
    }

    func createDirectory(atPath path: String, posixPermissions: Int?) throws {
        let mapped = mapPath(path)
        try fm.createDirectory(atPath: mapped, withIntermediateDirectories: true)
        if let perms = posixPermissions {
            try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: mapped)
        }
    }

    func removeItem(atPath path: String) throws {
        let mapped = mapPath(path)
        if fm.fileExists(atPath: mapped) {
            try fm.removeItem(atPath: mapped)
        }
    }

    func removeRegularFile(atPath path: String) throws {
        let mapped = mapPath(path)
        var st = stat()
        guard lstat(mapped, &st) == 0 else {
            if errno == ENOENT { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            throw NSError(domain: "DevMacCore", code: 21, userInfo: [NSLocalizedDescriptionKey: "Refusing to delete directory '\(path)' where a regular file was expected."])
        }
        if unlink(mapped) != 0 && errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    func removeEmptyDirectory(atPath path: String) throws -> Bool {
        let mapped = mapPath(path)
        if rmdir(mapped) == 0 {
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

    func listDirectory(atPath path: String) -> [String] {
        (try? fm.contentsOfDirectory(atPath: mapPath(path))) ?? []
    }
}
