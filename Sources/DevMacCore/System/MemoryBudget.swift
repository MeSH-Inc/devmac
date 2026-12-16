import Foundation

public struct MemoryConsumer: Codable, Sendable, Equatable {
    public let label: String
    public let megabytes: Int
    public let source: String // "live", "planned", "config"

    public init(label: String, megabytes: Int, source: String) {
        self.label = label
        self.megabytes = megabytes
        self.source = source
    }

    public var formattedGiB: String {
        let gib = Double(megabytes) / 1024.0
        if abs(gib - gib.rounded()) < 0.05 {
            return "\(Int(gib.rounded())) GiB"
        }
        return String(format: "%.1f GiB", gib)
    }
}

public struct HostMemoryBudgetReport: Codable, Sendable, Equatable {
    public let hostMemoryMiB: Int
    public let consumers: [MemoryConsumer]
    public let totalReservedMiB: Int
    public let remainingHeadroomMiB: Int
    public let recommendedMinHeadroomMiB: Int
    public let isOvercommitted: Bool
    public let warningSummary: String?

    public init(
        hostMemoryMiB: Int,
        consumers: [MemoryConsumer],
        totalReservedMiB: Int,
        remainingHeadroomMiB: Int,
        recommendedMinHeadroomMiB: Int,
        isOvercommitted: Bool,
        warningSummary: String?
    ) {
        self.hostMemoryMiB = hostMemoryMiB
        self.consumers = consumers
        self.totalReservedMiB = totalReservedMiB
        self.remainingHeadroomMiB = remainingHeadroomMiB
        self.recommendedMinHeadroomMiB = recommendedMinHeadroomMiB
        self.isOvercommitted = isOvercommitted
        self.warningSummary = warningSummary
    }
}

/// Cross-module host memory budget inspector that sums heavy static/non-pageable reservations
/// (Apple Silicon `iogpu.wired_limit_mb`, Docker/Colima/Podman VM RAM, and Gradle daemon `-Xmx`)
/// so overlapping modules never silently starve macOS WindowServer.
public enum HostMemoryBudget {
    public static func inspect(
        hardware: HardwareProfile,
        fs: FileSystemProviding,
        runner: CommandRunner,
        plannedGPUWiredLimitMiB: Int? = nil,
        plannedGradleHeapMiB: Int? = nil
    ) -> HostMemoryBudgetReport {
        let hostMiB = max(4096, hardware.memoryGiB * 1024)
        let minHeadroomMiB: Int = hardware.memoryGiB >= 24 ? max(8192, hostMiB / 5) : 6144
        var consumers: [MemoryConsumer] = []

        // 1. Apple Silicon GPU wired limit (`iogpu.wired_limit_mb`)
        let liveGPUMiB = hardware.isAppleSilicon
            ? RuleHelpers.readSysctl("iogpu.wired_limit_mb", runner: runner).flatMap(Int.init)
            : nil
        if let planned = plannedGPUWiredLimitMiB, planned > 0 {
            let source = (liveGPUMiB == planned) ? "live" : "planned"
            consumers.append(MemoryConsumer(label: "GPU wired cap", megabytes: planned, source: source))
        } else if let live = liveGPUMiB, live > 0 {
            consumers.append(MemoryConsumer(label: "GPU wired cap", megabytes: live, source: "live"))
        }

        // 2. Container runtime static VM RAM (Docker Desktop, Colima, Podman)
        if let dockerMiB = detectDockerDesktopMemoryMiB(fs: fs), dockerMiB > 0 {
            consumers.append(MemoryConsumer(label: "Docker Desktop VM", megabytes: dockerMiB, source: "config"))
        }
        if let colimaMiB = detectColimaMemoryMiB(fs: fs), colimaMiB > 0 {
            consumers.append(MemoryConsumer(label: "Colima VM", megabytes: colimaMiB, source: "config"))
        }
        if let podmanMiB = detectPodmanMemoryMiB(fs: fs), podmanMiB > 0 {
            consumers.append(MemoryConsumer(label: "Podman VM", megabytes: podmanMiB, source: "config"))
        }

        // 3. Gradle daemon JVM heap (`-Xmx`)
        let liveGradleMiB = detectGradleHeapMiB(fs: fs)
        if let live = liveGradleMiB, live > 0 {
            consumers.append(MemoryConsumer(label: "Gradle JVM heap", megabytes: live, source: "config"))
        } else if let planned = plannedGradleHeapMiB, planned > 0 {
            consumers.append(MemoryConsumer(label: "Gradle JVM heap", megabytes: planned, source: "planned"))
        }

        let totalMiB = consumers.reduce(0) { $0 + $1.megabytes }
        let remainingMiB = hostMiB - totalMiB
        let isOvercommitted = (consumers.count >= 2 && remainingMiB < minHeadroomMiB) || totalMiB >= hostMiB

        let warning: String?
        if isOvercommitted {
            let parts = consumers.map { "\($0.label) \($0.formattedGiB)" }.joined(separator: " + ")
            let totalGiBStr = formatMiBAsGiB(totalMiB)
            let minGiBStr = formatMiBAsGiB(minHeadroomMiB)
            let headroomPhrase: String
            if remainingMiB < 0 {
                headroomPhrase = "exceeds \(hardware.memoryGiB) GiB RAM by \(formatMiBAsGiB(-remainingMiB))"
            } else {
                headroomPhrase = "leaves only \(formatMiBAsGiB(remainingMiB)) of \(hardware.memoryGiB) GiB RAM for macOS/WindowServer"
            }
            warning = "Combined memory budget (\(parts) = \(totalGiBStr)) \(headroomPhrase) (recommended floor >= \(minGiBStr))."
        } else {
            warning = nil
        }

        return HostMemoryBudgetReport(
            hostMemoryMiB: hostMiB,
            consumers: consumers,
            totalReservedMiB: totalMiB,
            remainingHeadroomMiB: remainingMiB,
            recommendedMinHeadroomMiB: minHeadroomMiB,
            isOvercommitted: isOvercommitted,
            warningSummary: warning
        )
    }

    private static func formatMiBAsGiB(_ mib: Int) -> String {
        let gib = Double(mib) / 1024.0
        if abs(gib - gib.rounded()) < 0.05 {
            return "\(Int(gib.rounded())) GiB"
        }
        return String(format: "%.1f GiB", gib)
    }

    public static func detectDockerDesktopMemoryMiB(fs: FileSystemProviding) -> Int? {
        let candidates = [
            fs.expandTilde("~/Library/Group Containers/group.com.docker/settings-store.json"),
            fs.expandTilde("~/Library/Group Containers/group.com.docker/settings.json"),
        ]
        for path in candidates {
            guard let data = try? fs.readData(atPath: path),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if let mem = (obj["MemoryMiB"] as? Int) ?? (obj["memoryMiB"] as? Int), mem > 0 {
                return mem
            }
        }
        return nil
    }

    public static func detectColimaMemoryMiB(fs: FileSystemProviding) -> Int? {
        let path = fs.expandTilde("~/.colima/default/colima.yaml")
        guard let text = try? fs.readString(atPath: path) else { return nil }
        for raw in text.components(separatedBy: .newlines) {
            // Only parse top-level `memory: <GiB>` (not indented nested keys).
            guard !raw.hasPrefix(" ") && !raw.hasPrefix("\t") else { continue }
            let clean = raw.split(separator: "#", maxSplits: 1).first.map(String.init) ?? ""
            let trimmed = clean.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("memory:") {
                let valStr = String(trimmed.dropFirst("memory:".count)).trimmingCharacters(in: .whitespaces)
                if let gib = Int(valStr), gib > 0 {
                    return gib * 1024
                }
            }
        }
        return nil
    }

    public static func detectPodmanMemoryMiB(fs: FileSystemProviding) -> Int? {
        let dirs = [
            fs.expandTilde("~/.config/containers/podman/machine/applehv"),
            fs.expandTilde("~/.local/share/containers/podman/machine/applehv"),
        ]
        var maxMiB: Int? = nil
        for dir in dirs {
            for entry in fs.listDirectory(atPath: dir) where entry.hasSuffix(".json") {
                let full = "\(dir)/\(entry)"
                guard let data = try? fs.readData(atPath: full),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }
                if let resources = obj["Resources"] as? [String: Any],
                   let mem = resources["Memory"] as? Int, mem > 0 {
                    maxMiB = max(maxMiB ?? 0, mem)
                }
            }
        }
        return maxMiB
    }

    public static func detectGradleHeapMiB(fs: FileSystemProviding) -> Int? {
        let path: String
        if let custom = fs.environmentVariable("GRADLE_USER_HOME"), !custom.isEmpty {
            path = "\(custom)/gradle.properties"
        } else {
            path = fs.expandTilde("~/.gradle/gradle.properties")
        }
        guard let text = try? fs.readString(atPath: path) else { return nil }
        return parseGradleHeapMiB(from: text)
    }

    public static func parseGradleHeapMiB(from propertiesText: String) -> Int? {
        var found: Int? = nil
        for raw in propertiesText.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("!") { continue }
            guard trimmed.hasPrefix("org.gradle.jvmargs") else { continue }
            guard let sepIdx = trimmed.firstIndex(where: { $0 == "=" || $0 == ":" }) else { continue }
            let val = String(trimmed[trimmed.index(after: sepIdx)...])
            for token in val.split(whereSeparator: { $0.isWhitespace }) {
                let tok = String(token)
                if tok.hasPrefix("-Xmx"), tok.count > 5 {
                    let suffix = tok.last!.lowercased()
                    let numStr = String(tok.dropFirst(4).dropLast())
                    if let n = Int(numStr), n > 0 {
                        switch suffix {
                        case "g": found = n * 1024
                        case "m": found = n
                        case "k": found = max(1, n / 1024)
                        default: break
                        }
                    }
                }
            }
        }
        return found
    }
}
