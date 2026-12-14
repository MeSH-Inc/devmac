import Foundation
import Darwin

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

    var isRoot: Bool { get }
}

public extension CommandRunner {
    func run(_ executable: String, _ arguments: [String] = []) -> CommandResult {
        run(executable, arguments: arguments, environment: nil, timeoutSeconds: 15.0)
    }

    func runSudo(_ executable: String, _ arguments: [String] = []) -> CommandResult {
        if isRoot {
            return run(executable, arguments: arguments, environment: nil, timeoutSeconds: 30.0)
        }
        return run("/usr/bin/sudo", arguments: [executable] + arguments, environment: nil, timeoutSeconds: 60.0)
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
