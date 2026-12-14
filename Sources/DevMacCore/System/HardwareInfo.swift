import Foundation

public enum HardwareInspector {
    public static func detect(runner: CommandRunner) -> HardwareProfile {
        let pCores = parseInt(runner.run("/usr/sbin/sysctl", ["-n", "hw.perflevel0.physicalcpu"]).stdout)
        let eCores = parseInt(runner.run("/usr/sbin/sysctl", ["-n", "hw.perflevel1.physicalcpu"]).stdout) ?? 0
        let total = parseInt(runner.run("/usr/sbin/sysctl", ["-n", "hw.ncpu"]).stdout) ?? max(1, (pCores ?? 4) + eCores)
        let memBytes = parseInt64(runner.run("/usr/sbin/sysctl", ["-n", "hw.memsize"]).stdout) ?? (16 * 1024 * 1024 * 1024)
        let arch = runner.run("/usr/bin/uname", ["-m"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = runner.run("/usr/bin/sw_vers", ["-productVersion"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let battOut = runner.run("/usr/bin/pmset", ["-g", "batt"]).stdout
        let hasBattery = battOut.contains("InternalBattery")

        let pmCapOut = runner.run("/usr/bin/pmset", ["-g", "cap"]).stdout
        let pmLiveOut = runner.run("/usr/bin/pmset", ["-g"]).stdout
        let supportsHighPower = supportsHighPowerMode(pmsetCapOutput: pmCapOut, pmsetLiveOutput: pmLiveOut)

        return HardwareProfile(
            performanceCores: pCores ?? total,
            efficiencyCores: eCores,
            totalCores: total,
            memoryGiB: max(4, Int(memBytes / (1024 * 1024 * 1024))),
            architecture: arch.isEmpty ? "arm64" : arch,
            macOSVersion: version.isEmpty ? "unknown" : version,
            hasBattery: hasBattery,
            supportsHighPowerMode: supportsHighPower
        )
    }

    /// Matches the exact `highpowermode` capability token in `pmset -g cap` (so `lowpowermode`
    /// or generic `powermode` on non-High-Power Macs like MacBook Air never false-positives).
    public static func supportsHighPowerMode(pmsetCapOutput: String, pmsetLiveOutput: String) -> Bool {
        let capTokens = Set(
            pmsetCapOutput
                .lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
        if !capTokens.isEmpty {
            return capTokens.contains("highpowermode")
        }
        for raw in pmsetLiveOutput.components(separatedBy: .newlines) {
            let parts = raw.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0.isWhitespace })
            if let first = parts.first?.lowercased(), first == "highpowermode" {
                return true
            }
        }
        return false
    }

    private static func parseInt(_ raw: String) -> Int? {
        Int(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseInt64(_ raw: String) -> Int64? {
        Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
