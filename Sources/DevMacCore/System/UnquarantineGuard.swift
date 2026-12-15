import Foundation

public enum UnquarantinePathValidation: Sendable, Equatable {
    case allowed(canonicalPath: String)
    case notFound(path: String)
    case rejectedBroadPath(path: String, reason: String)
}

public enum CodeSignatureStatus: Sendable, Equatable {
    case validSigned(authority: String?)
    case adhocSigned
    case unsigned
    case invalidSignature(detail: String)
    case notCodeObject

    public var summary: String {
        switch self {
        case .validSigned(let auth):
            return auth.map { "signed (verified: \($0))" } ?? "signed (verified)"
        case .adhocSigned:
            return "ad-hoc signed (no Apple/Developer ID identity)"
        case .unsigned:
            return "unsigned binary/bundle"
        case .invalidSignature(let detail):
            return "INVALID/TAMPERED signature (\(detail))"
        case .notCodeObject:
            return "non-executable data/directory"
        }
    }

    public var requiresExplicitConfirmation: Bool {
        switch self {
        case .unsigned, .adhocSigned, .invalidSignature:
            return true
        case .validSigned, .notCodeObject:
            return false
        }
    }
}

public struct UnquarantineInspection: Sendable, Equatable {
    public let inputPath: String
    public let canonicalPath: String
    public let hasQuarantineAttribute: Bool
    public let signature: CodeSignatureStatus

    public init(
        inputPath: String,
        canonicalPath: String,
        hasQuarantineAttribute: Bool,
        signature: CodeSignatureStatus
    ) {
        self.inputPath = inputPath
        self.canonicalPath = canonicalPath
        self.hasQuarantineAttribute = hasQuarantineAttribute
        self.signature = signature
    }
}

/// Safety guard for `devmac unquarantine`: refuses recursive quarantine removal on broad system
/// or user directories and inspects macOS code signatures (`codesign`) before stripping `com.apple.quarantine`.
public enum UnquarantineGuard {
    private static let broadSystemPaths: Set<String> = [
        "/",
        "/System",
        "/System/Applications",
        "/Library",
        "/Applications",
        "/Users",
        "/Volumes",
        "/usr",
        "/usr/local",
        "/opt",
        "/opt/homebrew",
        "/bin",
        "/sbin",
        "/etc",
        "/var",
        "/private",
        "/private/etc",
        "/private/var",
        "/private/tmp",
        "/tmp",
    ]

    private static let broadUserSubdirs: [String] = [
        "",
        "Desktop",
        "Documents",
        "Downloads",
        "Library",
        "Applications",
        "Movies",
        "Music",
        "Pictures",
    ]

    private static let codeBundleExtensions: Set<String> = [
        "app", "pkg", "framework", "bundle", "kext", "dylib", "so", "xpc", "appex", "plugin",
    ]

    public static func validatePath(_ rawPath: String, fs: FileSystemProviding) -> UnquarantinePathValidation {
        let expanded = fs.expandTilde(rawPath)
        let standardized = RuleHelpers.normalizeMountPath(URL(fileURLWithPath: expanded).standardizedFileURL.path)
        let resolved = RuleHelpers.normalizeMountPath(RuleHelpers.resolveDestinationPath(atPath: standardized, fs: fs))

        if let reason = broadPathRejectionReason(for: standardized, fs: fs) {
            return .rejectedBroadPath(path: standardized, reason: reason)
        }
        if resolved != standardized, let reason = broadPathRejectionReason(for: resolved, fs: fs) {
            return .rejectedBroadPath(path: resolved, reason: reason)
        }
        guard fs.fileExists(atPath: standardized) else {
            return .notFound(path: standardized)
        }
        return .allowed(canonicalPath: resolved)
    }

    private static func broadPathRejectionReason(for path: String, fs: FileSystemProviding) -> String? {
        if broadSystemPaths.contains(path) {
            return "Refusing to strip com.apple.quarantine recursively from broad system directory '\(path)'; pass a specific app bundle, binary, or fixture path."
        }
        let home = RuleHelpers.normalizeMountPath(URL(fileURLWithPath: fs.homeDirectory).standardizedFileURL.path)
        for sub in broadUserSubdirs {
            let forbidden = sub.isEmpty ? home : "\(home)/\(sub)"
            if path == forbidden {
                return "Refusing to strip com.apple.quarantine recursively from broad user directory '\(path)'; pass a specific app bundle, binary, or fixture path."
            }
        }
        if path.hasPrefix("/Volumes/") {
            let comps = path.split(separator: "/", omittingEmptySubsequences: true)
            if comps.count == 2 && comps[0] == "Volumes" {
                return "Refusing to strip com.apple.quarantine recursively from entire volume root '\(path)'; pass a specific app bundle or tool inside the volume."
            }
        }
        return nil
    }

    public static func inspect(
        inputPath: String,
        canonicalPath: String,
        fs: FileSystemProviding,
        runner: CommandRunner
    ) -> UnquarantineInspection {
        let isDir = fs.isDirectory(atPath: canonicalPath)
        let hasQuarantine = probeQuarantine(atPath: canonicalPath, isDirectory: isDir, runner: runner)
        let signature = inspectSignature(atPath: canonicalPath, isDirectory: isDir, fs: fs, runner: runner)
        return UnquarantineInspection(
            inputPath: inputPath,
            canonicalPath: canonicalPath,
            hasQuarantineAttribute: hasQuarantine,
            signature: signature
        )
    }

    private static func probeQuarantine(atPath path: String, isDirectory: Bool, runner: CommandRunner) -> Bool {
        let direct = runner.run("/usr/bin/xattr", ["-p", "com.apple.quarantine", path])
        if direct.succeeded && !direct.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if isDirectory {
            let rec = runner.run("/usr/bin/xattr", ["-r", path])
            if rec.succeeded && rec.stdout.contains("com.apple.quarantine") {
                return true
            }
        }
        return false
    }

    private static func inspectSignature(
        atPath path: String,
        isDirectory: Bool,
        fs: FileSystemProviding,
        runner: CommandRunner
    ) -> CodeSignatureStatus {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let isCodeExt = codeBundleExtensions.contains(ext)
        let isExecutableFile: Bool = {
            guard !isDirectory else { return false }
            if let st = fs.statInfo(atPath: path) {
                return st.isRegularFile && ((st.mode & 0o111) != 0)
            }
            if let perms = fs.posixPermissions(atPath: path) {
                return (perms & 0o111) != 0
            }
            return false
        }()
        guard isCodeExt || isExecutableFile else {
            return .notCodeObject
        }

        // `codesign -dv` prints signature metadata to stderr on macOS.
        let desc = runner.run("/usr/bin/codesign", ["-dv", "--verbose=2", path])
        let combined = desc.stdout + "\n" + desc.stderr
        let lower = combined.lowercased()

        if !desc.succeeded {
            if lower.contains("code object is not signed at all") || lower.contains("not signed") {
                return .unsigned
            }
            if lower.contains("not a valid") || lower.contains("unsupported format") {
                return .notCodeObject
            }
            let msg = desc.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .invalidSignature(detail: msg.isEmpty ? "codesign -dv exited \(desc.exitCode)" : msg)
        }

        if lower.contains("signature=adhoc") {
            let verify = runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", path])
            if !verify.succeeded {
                let err = verify.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .invalidSignature(detail: err.isEmpty ? "ad-hoc verification failed" : err)
            }
            return .adhocSigned
        }

        let verify = runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", path])
        guard verify.succeeded else {
            let err = verify.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .invalidSignature(detail: err.isEmpty ? "codesign --verify failed (exit \(verify.exitCode))" : err)
        }

        var authority: String? = nil
        for line in combined.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Authority=") {
                authority = String(trimmed.dropFirst("Authority=".count))
                break
            }
        }
        return .validSigned(authority: authority)
    }
}
