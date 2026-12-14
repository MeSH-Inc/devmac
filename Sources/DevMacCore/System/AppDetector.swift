import Darwin
import Foundation

public struct DetectedApp: Codable, Sendable, Equatable {
    public let name: String
    public let bundleID: String
    public let appPath: String
    public let kind: Kind

    public enum Kind: String, Codable, Sendable {
        case terminal
        case ide
        case multiplexer
    }

    public init(name: String, bundleID: String, appPath: String, kind: Kind) {
        self.name = name
        self.bundleID = bundleID
        self.appPath = appPath
        self.kind = kind
    }
}

public enum AppDetector {
    private static let knownGUIApps: [(name: String, bundleID: String, paths: [String], kind: DetectedApp.Kind)] = [
        ("Terminal", "com.apple.Terminal", ["/System/Applications/Utilities/Terminal.app"], .terminal),
        ("iTerm2", "com.googlecode.iterm2", ["/Applications/iTerm.app", "~/Applications/iTerm.app"], .terminal),
        ("Ghostty", "com.mitchellh.ghostty", ["/Applications/Ghostty.app", "~/Applications/Ghostty.app"], .terminal),
        ("WezTerm", "com.github.wez.wezterm", ["/Applications/WezTerm.app", "~/Applications/WezTerm.app"], .terminal),
        ("Alacritty", "org.alacritty", ["/Applications/Alacritty.app", "~/Applications/Alacritty.app"], .terminal),
        ("Kitty", "net.kovidgoyal.kitty", ["/Applications/kitty.app", "~/Applications/kitty.app"], .terminal),
        ("Warp", "dev.warp.Warp-Stable", ["/Applications/Warp.app", "~/Applications/Warp.app"], .terminal),
        ("Tabby", "org.tabby", ["/Applications/Tabby.app", "~/Applications/Tabby.app"], .terminal),
        ("VS Code", "com.microsoft.VSCode", ["/Applications/Visual Studio Code.app", "~/Applications/Visual Studio Code.app"], .ide),
        ("Cursor", "com.todesktop.230313mzl4w4u92", ["/Applications/Cursor.app", "~/Applications/Cursor.app"], .ide),
        ("Windsurf", "com.exafunction.windsurf", ["/Applications/Windsurf.app", "~/Applications/Windsurf.app"], .ide),
        ("Zed", "dev.zed.Zed", ["/Applications/Zed.app", "~/Applications/Zed.app"], .ide),
        ("Xcode", "com.apple.dt.Xcode", ["/Applications/Xcode.app"], .ide),
        ("RustRover", "com.jetbrains.rustrover", ["/Applications/RustRover.app", "~/Applications/RustRover.app"], .ide),
        ("IntelliJ IDEA", "com.jetbrains.intellij", ["/Applications/IntelliJ IDEA.app", "~/Applications/IntelliJ IDEA.app"], .ide),
        ("WebStorm", "com.jetbrains.WebStorm", ["/Applications/WebStorm.app", "~/Applications/WebStorm.app"], .ide),
        ("PyCharm", "com.jetbrains.pycharm", ["/Applications/PyCharm.app", "~/Applications/PyCharm.app"], .ide),
        ("GoLand", "com.jetbrains.goland", ["/Applications/GoLand.app", "~/Applications/GoLand.app"], .ide),
        ("Sublime Text", "com.sublimetext.4", ["/Applications/Sublime Text.app", "~/Applications/Sublime Text.app"], .ide),
        ("Antigravity", "com.google.antigravity", ["/Applications/Antigravity.app", "~/Applications/Antigravity.app"], .ide),
        ("Claude", "com.anthropic.claudefordesktop", ["/Applications/Claude.app", "~/Applications/Claude.app"], .ide),
        ("Codex", "com.openai.codex", ["/Applications/Codex.app", "~/Applications/Codex.app"], .ide),
    ]

    public static func detectInstalledApps(fs: FileSystemProviding, runner: CommandRunner) -> [DetectedApp] {
        var found: [DetectedApp] = []
        for entry in knownGUIApps {
            for rawPath in entry.paths {
                let path = fs.expandTilde(rawPath)
                if fs.isDirectory(atPath: path) {
                    let resolvedBundleID = readBundleIdentifier(appPath: path, fs: fs) ?? entry.bundleID
                    found.append(DetectedApp(name: entry.name, bundleID: resolvedBundleID, appPath: path, kind: entry.kind))
                    break
                }
            }
        }
        // Detect terminal multiplexers (crucial for macOS Developer Tools inheritance!)
        for mux in ["tmux", "zellij"] {
            if let binPath = runner.which(mux) {
                found.append(DetectedApp(name: mux, bundleID: "cli.\(mux)", appPath: binPath, kind: .multiplexer))
            }
        }
        return found
    }

    public static func readBundleIdentifier(appPath: String, fs: FileSystemProviding) -> String? {
        let infoPath = "\(appPath)/Contents/Info.plist"
        guard let data = try? fs.readData(atPath: infoPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            return nil
        }
        return bundleID
    }

    public static func detectDevAndCacheDirectories(fs: FileSystemProviding) -> [String] {
        let candidates = [
            "~/Developer",
            "~/apps",
            "~/src",
            "~/code",
            "~/projects",
            "~/Projects",
            "~/workspace",
            "~/work",
            "~/DevBuild.noindex",
            "~/Library/Developer/Xcode/DerivedData",
            "~/.cargo",
            "~/.rustup",
            "~/.npm",
            "~/.pnpm-store",
            "~/.yarn",
            "~/.cache",
            "~/.gradle",
            "~/go/pkg",
            "~/.nvm",
            "~/Library/Caches/ms-playwright",
        ]
        var existing: [String] = []
        var seen = Set<String>()
        for raw in candidates {
            let expanded = fs.expandTilde(raw)
            if fs.isDirectory(atPath: expanded) && !seen.contains(expanded) {
                seen.insert(expanded)
                existing.append(expanded)
            }
        }
        return existing
    }

    /// Cache & build roots safe to exclude from Time Machine (excludes user source code repos
    /// and preserves ~/.cargo/config.toml, ~/.cargo/credentials.toml, and ~/.gradle/gradle.properties).
    public static func detectTimeMachineCacheDirectories(fs: FileSystemProviding) -> [String] {
        let candidates = [
            "~/DevBuild.noindex",
            "~/Library/Developer/Xcode/DerivedData",
            "~/Library/Developer/CoreSimulator/Caches",
            "~/.cargo/registry",
            "~/.cargo/git",
            "~/.rustup",
            "~/.npm",
            "~/.pnpm-store",
            "~/.yarn",
            "~/.cache",
            "~/.gradle/caches",
            "~/.gradle/wrapper",
            "~/go/pkg",
            "~/Library/Caches/ms-playwright",
            "~/Library/Caches/Homebrew",
            "~/Library/Caches/CocoaPods",
            "~/Library/Caches/pip",
            "~/Library/Caches/uv",
        ]
        var existing: [String] = []
        var seen = Set<String>()
        for raw in candidates {
            let expanded = fs.expandTilde(raw)
            if fs.isDirectory(atPath: expanded) && !seen.contains(expanded) {
                seen.insert(expanded)
                existing.append(expanded)
            }
        }
        return existing
    }

    /// Returns the most likely primary source workspace root(s) for SCCACHE_BASEDIRS and git maintenance,
    /// deduplicating case-insensitive APFS aliases (e.g. `~/projects` vs `~/Projects`) and symlinks via `(dev, ino)`.
    public static func detectWorkspaceRoots(fs: FileSystemProviding) -> [String] {
        let candidates = ["~/Developer", "~/apps", "~/src", "~/code", "~/projects", "~/Projects", "~/workspace", "~/work"]
        var roots: [String] = []
        var seenIDs = Set<String>()
        for raw in candidates {
            let expanded = fs.expandTilde(raw)
            guard fs.isDirectory(atPath: expanded) else { continue }
            var st = stat()
            let key: String
            if stat(expanded, &st) == 0 {
                key = "\(st.st_dev):\(st.st_ino)"
            } else {
                key = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
            }
            if seenIDs.insert(key).inserted {
                roots.append(expanded)
            }
        }
        return roots
    }

    /// Auto-detects installed Layer 2 toolchains so `devmac wizard` highlights relevant packs upfront.
    public static func detectToolchainModules(fs: FileSystemProviding, runner: CommandRunner) -> [OptInModule: String] {
        var detected: [OptInModule: String] = [:]
        if runner.which("cargo") != nil {
            detected[.rust] = "cargo detected"
        }
        if fs.isDirectory(atPath: "/Applications/Xcode.app") || runner.which("xcodebuild") != nil {
            detected[.xcode] = "Xcode detected"
        }
        var cacheTools: [String] = []
        for t in ["go", "uv", "npm", "bun", "pnpm", "cmake"] where runner.which(t) != nil {
            cacheTools.append(t)
        }
        if !cacheTools.isEmpty {
            detected[.caches] = cacheTools.prefix(4).joined(separator: ", ") + " detected"
        }
        var containerTools: [String] = []
        if fs.isDirectory(atPath: "/Applications/Docker.app") { containerTools.append("Docker") }
        if fs.isDirectory(atPath: "/Applications/OrbStack.app") || runner.which("orb") != nil { containerTools.append("OrbStack") }
        if runner.which("podman") != nil { containerTools.append("Podman") }
        if runner.which("colima") != nil { containerTools.append("Colima") }
        if runner.which("container") != nil { containerTools.append("Apple container") }
        if !containerTools.isEmpty {
            detected[.containers] = containerTools.joined(separator: ", ") + " detected"
        }
        var aiTools: [String] = []
        if runner.which("ollama") != nil || fs.isDirectory(atPath: "/Applications/Ollama.app") { aiTools.append("Ollama") }
        if fs.isDirectory(atPath: "/Applications/LM Studio.app") { aiTools.append("LM Studio") }
        if fs.isDirectory(atPath: fs.expandTilde("~/.cache/huggingface")) { aiTools.append("HuggingFace") }
        if !aiTools.isEmpty {
            detected[.localAI] = aiTools.joined(separator: ", ") + " detected"
        }
        var jvmTools: [String] = []
        if runner.which("gradle") != nil || fs.isDirectory(atPath: fs.expandTilde("~/.gradle")) { jvmTools.append("Gradle") }
        if runner.which("flutter") != nil { jvmTools.append("Flutter") }
        if runner.which("adb") != nil || fs.isDirectory(atPath: fs.expandTilde("~/Library/Android/sdk")) { jvmTools.append("Android SDK") }
        if !jvmTools.isEmpty {
            detected[.jvmMobile] = jvmTools.joined(separator: ", ") + " detected"
        }
        return detected
    }
}
