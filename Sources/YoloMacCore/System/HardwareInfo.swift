import Foundation

public enum HardwareInspector {
    public static func detect(runner: CommandRunner) -> HardwareProfile {
        let pCores = parseInt(runner.run("/usr/sbin/sysctl", ["-n", "hw.perflevel0.physicalcpu"]).stdout)
        let eCores = parseInt(runner.run("/usr/sbin/sysctl", ["-n", "hw.perflevel1.physicalcpu"]).stdout) ?? 0
        let total = parseInt(runner.run("/usr/sbin/sysctl", ["-n", "hw.ncpu"]).stdout) ?? max(1, (pCores ?? 4) + eCores)
        let memBytes = parseInt64(runner.run("/usr/sbin/sysctl", ["-n", "hw.memsize"]).stdout) ?? (16 * 1024 * 1024 * 1024)
        let arch = runner.run("/usr/bin/uname", ["-m"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = runner.run("/usr/bin/sw_vers", ["-productVersion"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        return HardwareProfile(
            performanceCores: pCores ?? total,
            efficiencyCores: eCores,
            totalCores: total,
            memoryGiB: max(4, Int(memBytes / (1024 * 1024 * 1024))),
            architecture: arch.isEmpty ? "arm64" : arch,
            macOSVersion: version.isEmpty ? "unknown" : version
        )
    }

    private static func parseInt(_ raw: String) -> Int? {
        Int(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseInt64(_ raw: String) -> Int64? {
        Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
