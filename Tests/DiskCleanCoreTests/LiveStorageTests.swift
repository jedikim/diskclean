import XCTest
@testable import DiskCleanCore

/// Uses real volumes. Skipped unless asked for:
/// `DISKCLEAN_LIVE_DISK=1` makes disk images in the common formats and treats them as external drives.
/// `DISKCLEAN_LIVE_STORAGE=/Volumes/backup` uses that folder. Only files made by the test are written and deleted there.
final class LiveStorageTests: TempDirTestCase {
    func testAPFSDrive() throws { try withDiskImage("APFS") { try self.roundTrip(on: $0) } }
    func testExFATDrive() throws { try withDiskImage("ExFAT") { try self.roundTrip(on: $0) } }
    func testMacOSExtendedDrive() throws { try withDiskImage("HFS+") { try self.roundTrip(on: $0) } }

    func testFAT32DriveWorksButRefusesHugeItems() throws {
        try withDiskImage("MS-DOS FAT32") { folder in
            try self.roundTrip(on: folder)
            let small = try self.file("small.bin")
            // Checked before anything is copied, so the size only has to be claimed.
            XCTAssertThrowsError(try ArchiveMover(folder: folder.path).archive(small.path, inode: 0, size: 5_000_000_000)) {
                XCTAssertEqual($0 as? CleanupError, .storageFileTooLarge)
            }
        }
    }

    func testArchiveSurvivesPullingOutAnAPFSDrive() throws { try pullOut("APFS") }
    func testArchiveSurvivesPullingOutAMacOSExtendedDrive() throws { try pullOut("HFS+") }
    func testArchiveSurvivesPullingOutAnExFATDrive() throws { try pullOut("ExFAT") }

    /// Copies the disk image the moment a move is reported as done. The copy holds what a drive holds when it is pulled out right then.
    private func pullOut(_ format: String) throws {
        try withDiskImage(format) { volume in
            let original = try self.file("notes.bin", bytes: 3_000_000)
            try run("/bin/chmod", ["640", original.path])
            let engine = try self.makeEngine()
            try engine.use(StorageLocation(folder: volume))
            let node = try XCTUnwrap(self.scan().child(named: "notes.bin"))
            let record = try engine.remove(CleanupItem(node: node, verdict: Classifier(home: self.tmp.path).verdict(for: node)), method: .storage)
            try run("/bin/cp", [self.tmp.path + "/drive.dmg", self.tmp.path + "/pulled.dmg"])
            XCTAssertFalse(self.exists(original))
            try run("/usr/bin/hdiutil", ["detach", volume.path, "-force", "-quiet"])
            try run("/usr/bin/hdiutil", ["attach", self.tmp.path + "/pulled.dmg", "-nobrowse", "-quiet"])
            try engine.restore(record)
            XCTAssertEqual(try Data(contentsOf: original).count, 3_000_000)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: original.path)[.posixPermissions] as? Int, 0o640)
        }
    }

    private func makeEngine() throws -> CleanupEngine {
        CleanupEngine(store: try HistoryStore(directory: tmp.appendingPathComponent("db")), trash: TrashMover(folder: try dir("trash")),
                      locations: ProtectedLocations(home: tmp.path, appSupport: tmp.path + "/db"))
    }

    private var scanned: FileNode?  // nodes do not keep their parents alive
    private func scan() throws -> FileNode {
        var options = ScanOptions(); options.smallDirectory = 0; options.bigFile = 1
        let root = try XCTUnwrap(DiskScanner(options: options).scan(path: tmp.path)).root
        scanned = root
        return root
    }

    func testFolderGivenByTheUser() throws {
        guard let path = ProcessInfo.processInfo.environment["DISKCLEAN_LIVE_STORAGE"] else { throw XCTSkip("only when a folder is given") }
        try roundTrip(on: URL(fileURLWithPath: path))
    }

    private func withDiskImage(_ format: String, _ body: (URL) throws -> Void) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DISKCLEAN_LIVE_DISK"] == "1", "only when asked for")
        let image = tmp.path + "/drive.dmg", name = "DCTEST\(Int.random(in: 100...999))"
        try run("/usr/bin/hdiutil", ["create", "-size", "600m", "-fs", format, "-volname", name, "-quiet", image])
        try run("/usr/bin/hdiutil", ["attach", image, "-nobrowse", "-quiet"])
        let volume = URL(fileURLWithPath: "/Volumes/" + name)
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", volume.path, "-force", "-quiet"]) }
        XCTAssertTrue(exists(volume), "the disk image was not attached")
        try body(volume)
    }

    private func roundTrip(on folder: URL) throws {
        let start = Date()
        for i in 0..<500 { try file("work/여러 파일/\(i).txt", bytes: 3_000) }
        try file("work/big.bin", bytes: 60_000_000)
        try FileManager.default.createSymbolicLink(atPath: tmp.path + "/work/link", withDestinationPath: "/etc/hosts")
        try run("/usr/bin/xattr", ["-w", "user.tag", "red", tmp.path + "/work/big.bin"])
        try file("single.mp4", bytes: 9_000_000)
        try run("/usr/bin/tar", ["-cf", tmp.path + "/backup.tar", "-C", tmp.path, "work/여러 파일"])
        let tarBefore = try Data(contentsOf: tmp.appendingPathComponent("backup.tar"))
        let names = try FileManager.default.subpathsOfDirectory(atPath: tmp.path + "/work").sorted()
        let had = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()

        let engine = try makeEngine()
        let location = try StorageLocation(folder: folder)
        XCTAssertGreaterThan(try engine.use(location).free, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), had, "the test file left something behind")
        XCTAssertEqual(location.connectedPath(), folder.path, "the volume is not recognized again")

        let root = try scan()
        var records: [DeletionRecord] = []
        for name in ["work", "single.mp4", "backup.tar"] {
            let node = try XCTUnwrap(root.child(named: name))
            records.append(try engine.remove(CleanupItem(node: node, verdict: Classifier(home: tmp.path).verdict(for: node)), method: .storage))
            XCTAssertFalse(exists(tmp.appendingPathComponent(name)), name)
        }
        for record in records {
            XCTAssertTrue(exists(URL(fileURLWithPath: try XCTUnwrap(record.destination))))
            try engine.restore(record)
            XCTAssertFalse(exists(URL(fileURLWithPath: try XCTUnwrap(record.destination))))
        }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: tmp.path + "/work").sorted(), names)
        XCTAssertEqual(try run("/usr/bin/xattr", ["-p", "user.tag", tmp.path + "/work/big.bin"]), "red\n")
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("backup.tar")), tarBefore)
        // Leave the storage as it was, except for folders that already held something.
        let archives = folder.path + "/" + StorageLocation.folderName
        for day in (try? FileManager.default.contentsOfDirectory(atPath: archives)) ?? [] { rmdir(archives + "/" + day) }
        rmdir(archives)
        print(String(format: "LIVE %@: %.1f s", location.title, Date().timeIntervalSince(start)))
    }
}
