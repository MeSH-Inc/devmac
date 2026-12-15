import Foundation
import Darwin

public enum ProcessLockError: Error, LocalizedError, Equatable {
    case alreadyLocked(holder: String?, lockPath: String)
    case openFailed(path: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .alreadyLocked(let holder, let lockPath):
            let who = holder.map { " (\($0))" } ?? ""
            return "Another devmac process\(who) is currently mutating host state (lock: \(lockPath)). Wait for it to finish before retrying."
        case .openFailed(let path, let detail):
            return "Could not acquire devmac process lock at '\(path)': \(detail)"
        }
    }
}

/// Advisory `flock(2)` mutual-exclusion lock protecting live mutating `devmac` operations
/// (`apply`, `revert`, `ext pause/resume`, `gc --apply`, `ack`) against concurrent agent races.
/// Never unlinks the lock file on release so the inode remains stable across waiters.
public final class DevMacProcessLock: @unchecked Sendable {
    public let path: String
    private let stateLock = NSLock()
    private var fd: Int32

    private init(path: String, fd: Int32) {
        self.path = path
        self.fd = fd
    }

    deinit {
        release()
    }

    public static func defaultLockPath(fs: FileSystemProviding) -> String {
        fs.expandTilde("~/.config/devmac/.devmac.lock")
    }

    public static func acquire(
        atPath path: String,
        command: String,
        timeoutSeconds: Double = 2.0
    ) throws -> DevMacProcessLock {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        if !FileManager.default.fileExists(atPath: parent) {
            do {
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
            } catch {
                throw ProcessLockError.openFailed(path: path, detail: error.localizedDescription)
            }
        }

        let deadline = Date().addingTimeInterval(max(0.0, timeoutSeconds))
        var fd: Int32 = -1
        while true {
            // On macOS/BSD, `O_EXLOCK | O_NONBLOCK` acquires an advisory `flock(2)` exclusive lock
            // atomically during `open(2)` (avoiding Swift's `struct flock` name shadow on `flock(2)`).
            fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
            if fd >= 0 {
                break
            }
            if errno == EINTR {
                continue
            }
            if errno == EWOULDBLOCK || errno == EAGAIN {
                if Date() >= deadline {
                    let holder = readHolderInfo(atPath: path)
                    throw ProcessLockError.alreadyLocked(holder: holder, lockPath: path)
                }
                usleep(50_000) // 50ms backoff
                continue
            }
            let errStr = String(cString: strerror(errno))
            throw ProcessLockError.openFailed(path: path, detail: errStr)
        }

        // Write active owner metadata into the locked file for diagnostics on contention.
        _ = Darwin.ftruncate(fd, 0)
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        let meta = "pid=\(getpid()) command=\(command)\n"
        meta.utf8CString.withUnsafeBufferPointer { buf in
            let len = max(0, buf.count - 1) // exclude NUL terminator
            if len > 0, let base = buf.baseAddress {
                _ = Darwin.write(fd, base, len)
            }
        }

        return DevMacProcessLock(path: path, fd: fd)
    }

    public func release() {
        stateLock.lock()
        let currentFD = fd
        fd = -1
        stateLock.unlock()

        guard currentFD >= 0 else { return }
        // Closing the file descriptor releases the BSD `O_EXLOCK` / `flock(2)` lock automatically.
        _ = Darwin.close(currentFD)
    }

    public static func withLock<T>(
        atPath path: String,
        command: String,
        timeoutSeconds: Double = 2.0,
        _ body: () throws -> T
    ) throws -> T {
        let lock = try acquire(atPath: path, command: command, timeoutSeconds: timeoutSeconds)
        defer { lock.release() }
        return try body()
    }

    private static func readHolderInfo(atPath path: String) -> String? {
        let rfd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard rfd >= 0 else { return nil }
        defer { _ = Darwin.close(rfd) }
        var buffer = [UInt8](repeating: 0, count: 256)
        let n = Darwin.read(rfd, &buffer, buffer.count)
        guard n > 0 else { return nil }
        let raw = String(decoding: buffer.prefix(Int(n)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }
}
