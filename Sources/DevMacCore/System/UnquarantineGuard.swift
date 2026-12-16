import Foundation

public enum UnquarantinePathValidation: Sendable, Equatable {
    case allowed(canonicalPath: String)
    case notFound(path: String)
    case rejectedBroadPath(path: String, reason: String)
}

public enum QuarantineProbeStatus: Sendable, Equatable {
    case present
    case absent
    case unknown(detail: String)
}

public enum CodeSignatureStatus: Sendable, Equatable {
    case validSigned(authority: String?)
    case untrustedSigned(authority: String?)
    case adhocSigned
    case unsigned
    case invalidSignature(detail: String)
    case archiveContainer(kind: String)
    case unverifiedDirectory(scannedEntries: Int)
    case notCodeObject

    public var summary: String {
        switch self {
        case .validSigned(let auth):
            return auth.map { "signed (Apple/Developer ID verified: \($0))" } ?? "signed (Apple/Developer ID verified)"
        case .untrustedSigned(let auth):
            return auth.map { "signed by non-distribution/untrusted certificate (\($0))" } ?? "signed by untrusted certificate"
        case .adhocSigned:
            return "ad-hoc signed (no Apple/Developer ID identity)"
        case .unsigned:
            return "unsigned binary/bundle"
        case .invalidSignature(let detail):
            return "INVALID/TAMPERED signature (\(detail))"
        case .archiveContainer(let kind):
            return "\(kind.uppercased()) archive/disk image (contents not Gatekeeper-verified)"
        case .unverifiedDirectory(let count):
            return "large directory (exceeded \(count)-entry signature scan cap)"
        case .notCodeObject:
            return "non-executable data/directory"
        }
    }

    public var requiresExplicitConfirmation: Bool {
        switch self {
        case .unsigned, .adhocSigned, .untrustedSigned, .invalidSignature, .archiveContainer, .unverifiedDirectory:
            return true
        case .validSigned, .notCodeObject:
            return false
        }
    }

    /// Higher rank = more concerning signature finding when aggregating nested binaries inside a directory.
    fileprivate var severityRank: Int {
        switch self {
        case .notCodeObject: return 0
        case .validSigned: return 1
        case .unverifiedDirectory: return 2
        case .archiveContainer: return 3
        case .untrustedSigned: return 4
        case .adhocSigned: return 5
        case .unsigned: return 6
        case .invalidSignature: return 7
        }
    }
}

public struct UnquarantineInspection: Sendable, Equatable {
    public let inputPath: String
    public let canonicalPath: String
    public let quarantineStatus: QuarantineProbeStatus
    public let signature: CodeSignatureStatus

    public var hasQuarantineAttribute: Bool {
        quarantineStatus == .present
    }

    public init(
        inputPath: String,
        canonicalPath: String,
        quarantineStatus: QuarantineProbeStatus,
        signature: CodeSignatureStatus
    ) {
        self.inputPath = inputPath
        self.canonicalPath = canonicalPath
        self.quarantineStatus = quarantineStatus
        self.signature = signature
    }
}

/// Safety guard for `devmac unquarantine`: refuses recursive quarantine removal on broad system,
/// user, or volume directories (case-insensitively for macOS APFS) and inspects macOS code signatures
/// (`codesign` / `pkgutil`, including nested executables inside plain directories) before stripping `com.apple.quarantine`.
public enum UnquarantineGuard {
    public static let maxDirectoryScanEntries = 500
    public static let maxDirectoryScanDepth = 6

    private static let broadSystemPathsLower: Set<String> = [
        "/",
        "/system",
        "/system/applications",
        "/system/library",
        "/library",
        "/applications",
        "/users",
        "/volumes",
        "/usr",
        "/usr/local",
        "/usr/local/bin",
        "/opt",
        "/opt/homebrew",
        "/opt/homebrew/bin",
        "/opt/homebrew/cellar",
        "/opt/homebrew/caskroom",
        "/bin",
        "/sbin",
        "/etc",
        "/var",
        "/var/tmp",
        "/private",
        "/private/etc",
        "/private/var",
        "/private/var/tmp",
        "/private/tmp",
        "/tmp",
    ]

    private static let broadUserSubdirsLower: [String] = [
        "",
        "desktop",
        "documents",
        "downloads",
        "library",
        "applications",
        "movies",
        "music",
        "pictures",
        ".local",
        ".cargo",
    ]

    private static let codeBundleExtensions: Set<String> = [
        "app", "framework", "bundle", "kext", "xpc", "appex", "plugin",
    ]

    private static let singleFileCodeExtensions: Set<String> = [
        "dylib", "so",
    ]

    /// Disk images and archive containers whose extracted contents inherit quarantine when unpacked.
    private static let archiveContainerExtensions: Set<String> = [
        "dmg", "zip", "xip", "tar", "tgz", "tbz", "tbz2", "txz", "gz", "bz2", "xz", "7z", "rar",
        "iso", "img", "sparseimage", "sparsebundle", "cdr",
    ]

    private static let trustedDistributionAuthorityPrefixes: [String] = [
        "developer id application:",
        "apple mac os application signing",
        "software signing",
        "macos software signing",
        "apple distribution:",
        "3rd party mac developer application:",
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
        var lower = path.lowercased()
        // Opus P2-2: Normalize APFS Data-volume firmlink prefix so `/System/Volumes/Data/Users/...` cannot bypass guards.
        let dataPrefix = "/system/volumes/data"
        if lower == dataPrefix {
            lower = "/"
        } else if lower.hasPrefix(dataPrefix + "/") {
            lower = String(lower.dropFirst(dataPrefix.count))
        }

        if broadSystemPathsLower.contains(lower) {
            return "Refusing to strip com.apple.quarantine recursively from broad system directory '\(path)'; pass a specific app bundle, binary, or fixture path."
        }
        let homeLower = RuleHelpers.normalizeMountPath(URL(fileURLWithPath: fs.homeDirectory).standardizedFileURL.path).lowercased()
        for sub in broadUserSubdirsLower {
            let forbidden = sub.isEmpty ? homeLower : "\(homeLower)/\(sub)"
            if lower == forbidden {
                return "Refusing to strip com.apple.quarantine recursively from broad user directory '\(path)'; pass a specific app bundle, binary, or fixture path."
            }
        }
        let compsLower = lower.split(separator: "/", omittingEmptySubsequences: true)
        if compsLower.count == 2 && compsLower[0] == "users" {
            return "Refusing to strip com.apple.quarantine recursively from broad user home directory '\(path)'; pass a specific app bundle, binary, or fixture path."
        }
        if compsLower.count == 3 && compsLower[0] == "users" && broadUserSubdirsLower.contains(String(compsLower[2])) {
            return "Refusing to strip com.apple.quarantine recursively from broad user directory '\(path)'; pass a specific app bundle, binary, or fixture path."
        }
        if compsLower.count == 2 && compsLower[0] == "volumes" {
            return "Refusing to strip com.apple.quarantine recursively from entire volume root '\(path)'; pass a specific app bundle or tool inside the volume."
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
        let quarantineStatus = probeQuarantine(atPath: canonicalPath, isDirectory: isDir, runner: runner)
        let signature = inspectSignature(atPath: canonicalPath, isDirectory: isDir, fs: fs, runner: runner)
        return UnquarantineInspection(
            inputPath: inputPath,
            canonicalPath: canonicalPath,
            quarantineStatus: quarantineStatus,
            signature: signature
        )
    }

    /// DM-14: Three-state quarantine probe distinguishing present, confirmed absent, and inspection failure.
    /// Uses `-s` so symbolic links themselves are inspected rather than dereferencing targets outside the tree.
    private static func probeQuarantine(atPath path: String, isDirectory: Bool, runner: CommandRunner) -> QuarantineProbeStatus {
        let direct = runner.run("/usr/bin/xattr", arguments: ["-p", "-s", "com.apple.quarantine", path], environment: nil, timeoutSeconds: 15.0)
        if direct.succeeded {
            if !direct.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .present
            }
        } else {
            let errLower = direct.stderr.lowercased()
            let confirmedMissing = errLower.contains("no such xattr") || errLower.contains("attribute not found")
            if !confirmedMissing && !isDirectory {
                let err = direct.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .unknown(detail: err.isEmpty ? "xattr -p exited \(direct.exitCode)" : err)
            }
        }
        if isDirectory {
            // Recursive xattr on large app bundles/folders can exceed 15s; do not artificially time out.
            let rec = runner.run("/usr/bin/xattr", arguments: ["-r", "-s", path], environment: nil, timeoutSeconds: nil)
            if rec.stdout.contains("com.apple.quarantine") {
                return .present
            }
            if !rec.succeeded {
                let err = rec.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .unknown(detail: err.isEmpty ? "xattr -r exited \(rec.exitCode)" : err)
            }
        }
        return .absent
    }

    private static func isExecutableRegularFile(atPath path: String, fs: FileSystemProviding) -> Bool {
        if let st = fs.statInfo(atPath: path) {
            return st.isRegularFile && ((st.mode & 0o111) != 0)
        }
        if let perms = fs.posixPermissions(atPath: path) {
            return (perms & 0o111) != 0
        }
        return false
    }

    private static func inspectPackageSignature(atPath path: String, runner: CommandRunner) -> CodeSignatureStatus {
        let res = runner.run("/usr/sbin/pkgutil", arguments: ["--check-signature", path], environment: nil, timeoutSeconds: 30.0)
        let combined = res.stdout + "\n" + res.stderr
        let lower = combined.lowercased()
        if lower.contains("package is not signed")
            || lower.contains("status: package is unsigned")
            || lower.contains("status: no signature") {
            return .unsigned
        }
        var authority: String? = nil
        for line in combined.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("1. ") {
                authority = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if res.succeeded && lower.contains("status: signed by") {
            let isUntrusted = lower.contains("untrusted") || lower.contains("expired") || lower.contains("revoked")
            let isAppleDistribution = lower.contains("issued by apple for distribution")
                || lower.contains("signed by a certificate trusted by mac os x")
                || (authority?.lowercased().hasPrefix("developer id installer:") == true)
                || (authority?.lowercased().contains("apple software update") == true)
            if !isUntrusted && isAppleDistribution {
                return .validSigned(authority: authority)
            }
            return .untrustedSigned(authority: authority)
        }
        let msg = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        return .invalidSignature(detail: msg.isEmpty ? "pkgutil --check-signature exited \(res.exitCode)" : msg)
    }

    private static func hasTrustedDistributionAuthority(_ authorities: [String]) -> Bool {
        guard let leaf = authorities.first?.lowercased() else { return false }
        return trustedDistributionAuthorityPrefixes.contains(where: { leaf.hasPrefix($0) })
    }

    private static func verifyAppleTrustRequirement(atPath path: String, runner: CommandRunner) -> Bool {
        let devID = runner.run(
            "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "-R=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13]", path],
            environment: nil,
            timeoutSeconds: nil
        )
        if devID.succeeded { return true }
        let appleSigned = runner.run(
            "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "-R=anchor apple", path],
            environment: nil,
            timeoutSeconds: nil
        )
        return appleSigned.succeeded
    }

    private static func inspectSingleCodeObject(atPath path: String, runner: CommandRunner) -> CodeSignatureStatus {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "pkg" {
            return inspectPackageSignature(atPath: path, runner: runner)
        }

        // `codesign -dv` prints signature metadata to stderr on macOS.
        let desc = runner.run("/usr/bin/codesign", arguments: ["-dv", "--verbose=2", path], environment: nil, timeoutSeconds: 30.0)
        let combined = desc.stdout + "\n" + desc.stderr
        let lower = combined.lowercased()

        if !desc.succeeded {
            if lower.contains("code object is not signed at all") || lower.contains("not signed") {
                return ext == "dmg" ? .archiveContainer(kind: "dmg") : .unsigned
            }
            if lower.contains("not a valid") || lower.contains("unsupported format") {
                return ext == "dmg" ? .archiveContainer(kind: "dmg") : .notCodeObject
            }
            let msg = desc.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .invalidSignature(detail: msg.isEmpty ? "codesign -dv exited \(desc.exitCode)" : msg)
        }

        if lower.contains("signature=adhoc") {
            let verify = runner.run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", path], environment: nil, timeoutSeconds: nil)
            if !verify.succeeded {
                let err = verify.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .invalidSignature(detail: err.isEmpty ? "ad-hoc verification failed" : err)
            }
            return .adhocSigned
        }

        let verify = runner.run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", path], environment: nil, timeoutSeconds: nil)
        guard verify.succeeded else {
            let err = verify.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .invalidSignature(detail: err.isEmpty ? "codesign --verify failed (exit \(verify.exitCode))" : err)
        }

        var authorities: [String] = []
        for line in combined.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Authority=") {
                authorities.append(String(trimmed.dropFirst("Authority=".count)))
            }
        }
        // Opus P1-2: Require BOTH Apple/Developer-ID trust-chain verification AND a trusted distribution authority
        // so self-signed or free Apple Development certificates cannot silently bypass confirmation.
        if hasTrustedDistributionAuthority(authorities) && verifyAppleTrustRequirement(atPath: path, runner: runner) {
            return .validSigned(authority: authorities.first)
        }
        return .untrustedSigned(authority: authorities.first)
    }

    private static func inspectSignature(
        atPath path: String,
        isDirectory: Bool,
        fs: FileSystemProviding,
        runner: CommandRunner
    ) -> CodeSignatureStatus {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "pkg" || ext == "dmg" || codeBundleExtensions.contains(ext) {
            return inspectSingleCodeObject(atPath: path, runner: runner)
        }
        if !isDirectory {
            if archiveContainerExtensions.contains(ext) {
                return .archiveContainer(kind: ext)
            }
            if singleFileCodeExtensions.contains(ext) || isExecutableRegularFile(atPath: path, fs: fs) {
                return inspectSingleCodeObject(atPath: path, runner: runner)
            }
            return .notCodeObject
        }

        // Plain directory: bounded recursive scan for nested bundles, packages, archives, dylibs, or executables
        // so `devmac unquarantine <extracted-folder>` never silently strips quarantine from unsigned binaries inside.
        var worst: CodeSignatureStatus = .notCodeObject
        var visitedCount = 0
        var truncated = false

        func walk(dir: String, depth: Int) {
            if depth > maxDirectoryScanDepth {
                truncated = true
                return
            }
            for entry in fs.listDirectory(atPath: dir).sorted() {
                visitedCount += 1
                if visitedCount > maxDirectoryScanEntries {
                    truncated = true
                    return
                }
                let child = "\(dir)/\(entry)"
                if fs.isSymlink(atPath: child) { continue }
                let childExt = URL(fileURLWithPath: child).pathExtension.lowercased()
                let childIsDir = fs.isDirectory(atPath: child)

                if childExt == "pkg" || childExt == "dmg" || codeBundleExtensions.contains(childExt) {
                    let status = inspectSingleCodeObject(atPath: child, runner: runner)
                    if status.severityRank > worst.severityRank { worst = status }
                    if case .invalidSignature = worst { return }
                    continue
                }
                if childIsDir {
                    walk(dir: child, depth: depth + 1)
                    if case .invalidSignature = worst { return }
                } else if archiveContainerExtensions.contains(childExt) {
                    let status = CodeSignatureStatus.archiveContainer(kind: childExt)
                    if status.severityRank > worst.severityRank { worst = status }
                } else if singleFileCodeExtensions.contains(childExt) || isExecutableRegularFile(atPath: child, fs: fs) {
                    let status = inspectSingleCodeObject(atPath: child, runner: runner)
                    if status.severityRank > worst.severityRank { worst = status }
                    if case .invalidSignature = worst { return }
                }
            }
        }

        walk(dir: path, depth: 0)
        if truncated && worst.severityRank < CodeSignatureStatus.unverifiedDirectory(scannedEntries: maxDirectoryScanEntries).severityRank {
            return .unverifiedDirectory(scannedEntries: maxDirectoryScanEntries)
        }
        return worst
    }
}
