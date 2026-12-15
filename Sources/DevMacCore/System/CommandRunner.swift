import Foundation
import Darwin
import CoreFoundation

public struct CommandResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool { exitCode == 0 }
}

public protocol CommandRunner: Sendable {
    func run(
        _ executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeoutSeconds: Double?
    ) -> CommandResult

    /// Authenticates sudo interactively on the real terminal TTY (`sudo -v`)
    /// so password / Touch ID prompts are never swallowed behind captured pipes.
    func authenticateSudoInteractively() -> Bool

    /// Returns true when macOS MDM / Managed Preferences forces `key` in `domain`
    /// (`CFPreferencesAppValueIsForced`), preventing local `defaults write` overrides.
    func isPreferenceForced(domain: String, key: String) -> Bool

    var isRoot: Bool { get }
}

public extension CommandRunner {
    func run(_ executable: String, _ arguments: [String] = []) -> CommandResult {
        run(executable, arguments: arguments, environment: nil, timeoutSeconds: 15.0)
    }

    func authenticateSudoInteractively() -> Bool {
        true
    }

    func isPreferenceForced(domain: String, key: String) -> Bool {
        false
    }

    static func normalizePreferenceDomain(_ domain: String) -> String {
        let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "-g" || trimmed == "Apple Global Domain" || trimmed == "NSGlobalDomain" {
            return "NSGlobalDomain"
        }
        var normalized = trimmed
        for prefix in ["/Library/Preferences/", "~/Library/Preferences/"] {
            if normalized.hasPrefix(prefix) {
                normalized = String(normalized.dropFirst(prefix.count))
            }
        }
        if normalized.hasSuffix(".plist") {
            normalized = String(normalized.dropLast(".plist".count))
        }
        return normalized
    }

    func runSudo(_ executable: String, _ arguments: [String] = []) -> CommandResult {
        if isRoot {
            return run(executable, arguments: arguments, environment: nil, timeoutSeconds: 30.0)
        }
        return run("/usr/bin/sudo", arguments: ["-n", executable] + arguments, environment: nil, timeoutSeconds: 60.0)
    }

    func which(_ binary: String) -> String? {
        let res = run("/usr/bin/which", [binary])
        guard res.succeeded else { return nil }
        let path = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}

public final class LiveCommandRunner: CommandRunner, @unchecked Sendable {
    public init() {}

    public var isRoot: Bool {
        geteuid() == 0
    }

    public func isPreferenceForced(domain: String, key: String) -> Bool {
        let normalized = Self.normalizePreferenceDomain(domain)
        let appID: CFString = (normalized == "NSGlobalDomain")
            ? kCFPreferencesAnyApplication
            : (normalized as CFString)
        return CFPreferencesAppValueIsForced(key as CFString, appID)
    }

    public func authenticateSudoInteractively() -> Bool {
        if isRoot { return true }
        // Fast path: already have a warm sudo credential timestamp.
        if run("/usr/bin/sudo", arguments: ["-n", "true"], environment: nil, timeoutSeconds: 5.0).succeeded {
            return true
        }
        // IMPORTANT: Foundation.Process on macOS unconditionally sets POSIX_SPAWN_SETPGROUP,
        // moving the child into a background process group where sudo's tcsetattr(/dev/tty, ~ECHO)
        // triggers SIGTTOU and stops sudo with visible echoed input.
        // Using Darwin.posix_spawn without POSIX_SPAWN_SETPGROUP preserves our foreground pgid
        // so sudo can toggle terminal echo and read the password / Touch ID cleanly.
        return Self.runForeground("/usr/bin/sudo", arguments: ["-v"]) == 0
    }

    /// Spawns an interactive command in the caller's own foreground process group
    /// (preserving controlling TTY ownership for sudo password prompts and interactive tools).
    public static func runForeground(_ executable: String, arguments: [String]) -> Int32 {
        let argv = [executable] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgs where ptr != nil {
                free(ptr)
            }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, executable, nil, nil, &cArgs, environ)
        guard spawnStatus == 0 else {
            return 127
        }

        var waitStatus: Int32 = 0
        while true {
            let waited = waitpid(pid, &waitStatus, 0)
            if waited == -1 && errno == EINTR {
                continue
            }
            break
        }

        let signalNum = waitStatus & 0x7f
        if signalNum == 0 {
            return (waitStatus >> 8) & 0xff
        }
        return 128 + signalNum
    }

    public func run(
        _ executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeoutSeconds: Double?
    ) -> CommandResult {
        let process = Process()
        if executable.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }

        if let env = environment {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in env {
                merged[k] = v
            }
            process.environment = merged
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let outBox = LockedData()
        let errBox = LockedData()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            outBox.set(data)
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            errBox.set(data)
            group.leave()
        }

        let doneSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            group.wait()
            return CommandResult(exitCode: 127, stdout: "", stderr: error.localizedDescription)
        }

        if let timeout = timeoutSeconds {
            let result = doneSemaphore.wait(timeout: .now() + timeout)
            if result == .timedOut && process.isRunning {
                process.terminate()
                if doneSemaphore.wait(timeout: .now() + 0.2) == .timedOut && process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        } else {
            doneSemaphore.wait()
        }

        process.waitUntilExit()
        group.wait()

        let stdout = String(data: outBox.get(), encoding: .utf8) ?? ""
        let stderr = String(data: errBox.get(), encoding: .utf8) ?? ""
        return CommandResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newValue: Data) {
        lock.lock()
        data = newValue
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
