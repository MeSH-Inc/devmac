import Foundation

public enum VolumeValidationResult: Sendable, Equatable {
    case valid(VolumeInfo)
    case rejected(reason: String, info: VolumeInfo?)
}

public enum VolumeInspector {
    /// Lists all mounted external volumes under /Volumes using `diskutil info -plist`.
    public static func listExternalVolumes(runner: CommandRunner, fs: FileSystemProviding) -> [VolumeInfo] {
        let entries = fs.listDirectory(atPath: "/Volumes").sorted()
        var results: [VolumeInfo] = []
        for entry in entries {
            let mountPath = "/Volumes/\(entry)"
            guard fs.isDirectory(atPath: mountPath) else { continue }
            if let info = inspectVolume(atPath: mountPath, runner: runner, fs: fs), info.isExternal {
                results.append(info)
            }
        }
        return results
    }

    /// Inspects a single mounted volume path via `diskutil info -plist <path>`.
    public static func inspectVolume(atPath path: String, runner: CommandRunner, fs: FileSystemProviding) -> VolumeInfo? {
        let res = runner.run("/usr/sbin/diskutil", ["info", "-plist", path])
        guard res.succeeded, let data = res.stdout.data(using: .utf8) else {
            return nil
        }
        return parseDiskutilPlist(data, fallbackPath: path, isWritable: fs.isWritable(atPath: path))
    }

    /// Pure parser exposed for deterministic unit tests.
    public static func parseDiskutilPlist(_ data: Data, fallbackPath: String, isWritable: Bool) -> VolumeInfo? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }

        let mountPoint = (plist["MountPoint"] as? String) ?? fallbackPath
        guard !mountPoint.isEmpty else { return nil }

        let volumeName = (plist["VolumeName"] as? String) ?? URL(fileURLWithPath: mountPoint).lastPathComponent
        let fsPersonality = (plist["FilesystemName"] as? String)
            ?? (plist["FilesystemType"] as? String)
            ?? "Unknown"

        let internalFlag = plist["Internal"] as? Bool
        let isExternal: Bool
        if let isInternal = internalFlag {
            isExternal = !isInternal
        } else {
            isExternal = mountPoint.hasPrefix("/Volumes/")
        }

        let writableFlag = (plist["WritableVolume"] as? Bool) ?? (plist["Writable"] as? Bool) ?? isWritable
        let freeBytes = (plist["APFSContainerFree"] as? NSNumber)?.int64Value
            ?? (plist["FreeSpace"] as? NSNumber)?.int64Value
            ?? (plist["VolumeFreeSpace"] as? NSNumber)?.int64Value
            ?? 0
        let totalBytes = (plist["APFSContainerSize"] as? NSNumber)?.int64Value
            ?? (plist["TotalSize"] as? NSNumber)?.int64Value
            ?? (plist["Size"] as? NSNumber)?.int64Value
            ?? 0

        return VolumeInfo(
            mountPoint: mountPoint,
            volumeName: volumeName,
            fileSystemPersonality: fsPersonality,
            isExternal: isExternal,
            isWritable: writableFlag && isWritable,
            freeBytes: freeBytes,
            totalBytes: totalBytes
        )
    }

    /// Validates an external volume for Rust build/cache use.
    /// Explicitly rejects ExFAT/FAT32/NTFS because they break symlinks, permissions, hardlinks, and APFS clones.
    public static func validateForRustBuilds(
        atPath path: String,
        runner: CommandRunner,
        fs: FileSystemProviding,
        minimumFreeGiB: Int = 10
    ) -> VolumeValidationResult {
        guard fs.isDirectory(atPath: path) else {
            return .rejected(reason: "Volume path '\(path)' is not mounted or does not exist.", info: nil)
        }
        guard let info = inspectVolume(atPath: path, runner: runner, fs: fs) else {
            return .rejected(reason: "Could not inspect volume metadata via diskutil for '\(path)'.", info: nil)
        }
        if !info.isAPFS {
            return .rejected(
                reason: "Volume '\(info.volumeName)' uses '\(info.fileSystemPersonality)' instead of APFS. ExFAT/FAT32/NTFS break POSIX permissions, symlinks, hardlinks, and APFS copy-on-write clones required by Cargo/Git/kache.",
                info: info
            )
        }
        if !info.isWritable {
            return .rejected(reason: "Volume '\(info.volumeName)' at '\(info.mountPoint)' is not writable.", info: info)
        }
        if info.freeGiB < minimumFreeGiB {
            return .rejected(
                reason: "Volume '\(info.volumeName)' has only \(info.freeGiB) GiB free (minimum \(minimumFreeGiB) GiB recommended for Rust builds).",
                info: info
            )
        }
        return .valid(info)
    }
}
