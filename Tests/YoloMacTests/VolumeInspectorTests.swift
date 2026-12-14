import XCTest
@testable import YoloMacCore

final class VolumeInspectorTests: XCTestCase {
    private func makePlist(
        mountPoint: String,
        name: String,
        fsName: String,
        isInternal: Bool,
        writable: Bool,
        freeBytes: Int64,
        totalBytes: Int64
    ) -> Data {
        let dict: [String: Any] = [
            "MountPoint": mountPoint,
            "VolumeName": name,
            "FilesystemName": fsName,
            "Internal": isInternal,
            "WritableVolume": writable,
            "APFSContainerFree": NSNumber(value: freeBytes),
            "APFSContainerSize": NSNumber(value: totalBytes),
        ]
        return try! PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    func testAcceptsExternalAPFSDriveWithHeadroom() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/DevSSD")

        let plistData = makePlist(
            mountPoint: "/Volumes/DevSSD",
            name: "DevSSD",
            fsName: "APFS",
            isInternal: false,
            writable: true,
            freeBytes: 400 * 1024 * 1024 * 1024,
            totalBytes: 1000 * 1024 * 1024 * 1024
        )
        let plistStr = String(data: plistData, encoding: .utf8)!
        let runner = MockCommandRunner { exe, args in
            if exe == "/usr/sbin/diskutil", args == ["info", "-plist", "/Volumes/DevSSD"] {
                return CommandResult(exitCode: 0, stdout: plistStr, stderr: "")
            }
            return CommandResult(exitCode: 1, stdout: "", stderr: "")
        }

        let result = VolumeInspector.validateForRustBuilds(atPath: "/Volumes/DevSSD", runner: runner, fs: fs)
        guard case .valid(let info) = result else {
            return XCTFail("Expected APFS external volume to validate, got \(result)")
        }
        XCTAssertTrue(info.isAPFS)
        XCTAssertTrue(info.isExternal)
        XCTAssertEqual(info.freeGiB, 400)
        XCTAssertEqual(info.recommendedCacheGiB, 40)
    }

    func testRejectsExFATExternalDrive() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/ThumbExFAT")

        let plistData = makePlist(
            mountPoint: "/Volumes/ThumbExFAT",
            name: "ThumbExFAT",
            fsName: "ExFAT",
            isInternal: false,
            writable: true,
            freeBytes: 500 * 1024 * 1024 * 1024,
            totalBytes: 1000 * 1024 * 1024 * 1024
        )
        let plistStr = String(data: plistData, encoding: .utf8)!
        let runner = MockCommandRunner { _, _ in
            CommandResult(exitCode: 0, stdout: plistStr, stderr: "")
        }

        let result = VolumeInspector.validateForRustBuilds(atPath: "/Volumes/ThumbExFAT", runner: runner, fs: fs)
        guard case .rejected(let reason, _) = result else {
            return XCTFail("Expected ExFAT volume to be rejected")
        }
        XCTAssertTrue(reason.contains("ExFAT"))
        XCTAssertTrue(reason.contains("APFS"))
    }

    func testRejectsLowFreeSpaceAPFSDrive() throws {
        let fs = try SandboxFileSystem()
        defer { fs.cleanup() }
        try fs.createDirectory(atPath: "/Volumes/SmallAPFS")

        let plistData = makePlist(
            mountPoint: "/Volumes/SmallAPFS",
            name: "SmallAPFS",
            fsName: "APFS",
            isInternal: false,
            writable: true,
            freeBytes: 4 * 1024 * 1024 * 1024,
            totalBytes: 50 * 1024 * 1024 * 1024
        )
        let plistStr = String(data: plistData, encoding: .utf8)!
        let runner = MockCommandRunner { _, _ in
            CommandResult(exitCode: 0, stdout: plistStr, stderr: "")
        }

        let result = VolumeInspector.validateForRustBuilds(atPath: "/Volumes/SmallAPFS", runner: runner, fs: fs)
        guard case .rejected(let reason, _) = result else {
            return XCTFail("Expected low-free-space volume to be rejected")
        }
        XCTAssertTrue(reason.contains("only 4 GiB free"))
    }
}
