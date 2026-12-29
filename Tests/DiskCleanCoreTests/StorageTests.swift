import XCTest
@testable import DiskCleanCore

/// Choosing, recognizing and switching external storage
final class StorageTests: TempDirTestCase {
    private func share(_ address: String, _ subfolder: String = "") -> StorageLocation {
        StorageLocation(volume: .share(address: address), volumeName: "backup", subfolder: subfolder)
    }

    private func mounted(_ source: String) -> Mount { Mount(path: "/Volumes/backup", source: source, type: "smbfs", isLocal: false) }

    // MARK: Recognizing a share

    func testShareIsRecognizedUnderItsOtherNames() {
        let nas = share("smb://me@nas._smb._tcp.local/backup")
        for source in ["//me@nas._smb._tcp.local/backup", "//ME@NAS.local/backup", "//WORKGROUP;me@nas/Backup", "//nas/backup", "//me@nas.local:445/backup/"] {
            XCTAssertTrue(nas.matches(mounted(source)), source)
        }
        for source in ["//me@nas2._smb._tcp.local/backup", "//me@nas.local/public", "//me@nas.local/backup/inner", "//me@nas.example.com/backup", "/dev/disk3s1", "map auto_home"] {
            XCTAssertFalse(nas.matches(mounted(source)), source)
        }
    }

    /// Many NAS systems give every account its own "home" share under the same address.
    func testShareOfAnotherAccountOrProtocolIsNotTakenForIt() {
        let home = share("smb://alice@nas.local/backup")
        XCTAssertTrue(home.matches(mounted("//alice@nas._smb._tcp.local/backup")))
        XCTAssertFalse(home.matches(mounted("//bob@nas._smb._tcp.local/backup")))
        XCTAssertFalse(home.matches(mounted("//GUEST:@nas/backup")))
        XCTAssertFalse(home.matches(Mount(path: "/Volumes/backup", source: "nas:/backup", type: "nfs", isLocal: false)))
    }

    func testAddressesWithNumbersAreComparedInFull() {
        XCTAssertTrue(share("smb://192.0.2.10/backup").matches(mounted("//me@192.0.2.10/backup")))
        XCTAssertFalse(share("smb://192.0.2.10/backup").matches(mounted("//me@192.0.2.11/backup")))
    }

    func testEncodedNamesAndOtherProtocols() {
        XCTAssertTrue(share("smb://me%40home@my%20nas.local/%EB%B0%B1%EC%97%85").matches(mounted("//me%40home@my%20nas._smb._tcp.local/" + "백업".decomposedStringWithCanonicalMapping)))
        XCTAssertTrue(share("nfs://nas.local/volume1/backup").matches(Mount(path: "/Volumes/backup", source: "nas:/volume1/backup", type: "nfs", isLocal: false)))
    }

    func testADriveIsNeverTakenForAShareOrTheOtherWayAround() {
        let drive = StorageLocation(volume: .drive(uuid: nil), volumeName: "backup")
        XCTAssertFalse(drive.matches(mounted("//me@nas.local/backup")))
        XCTAssertFalse(share("smb://nas.local/backup").matches(Mount(path: "/Volumes/backup", source: "//me@nas.local/backup", type: "apfs", isLocal: true)))
    }

    func testTypedAddresses() {
        XCTAssertEqual(StorageLocation.normalized(address: " nas.local/backup "), "smb://nas.local/backup")
        XCTAssertEqual(StorageLocation.normalized(address: "\\\\nas\\backup"), "smb://nas/backup")
        XCTAssertEqual(StorageLocation.normalized(address: "SMB://nas/backup/mac"), "SMB://nas/backup/mac")
        for bad in ["", "nas", "smb://", "smb://nas", "smb:///backup", "file:///Users", "ftp://nas/x", "my nas/x"] {
            XCTAssertNil(StorageLocation.normalized(address: bad), bad)
        }
    }

    func testTextForTheScreenNeverShowsTheAccount() {
        let location = share("smb://someone@nas.local/backup", "mac/old")
        XCTAssertEqual(location.server, "nas.local/backup")
        XCTAssertEqual(share("smb://me@my%20nas.local/%EB%B0%B1%EC%97%85").server, "my nas.local/백업")
        XCTAssertEqual(location.title, "backup › mac › old")
        XCTAssertNil(StorageLocation(volume: .drive(uuid: "A"), volumeName: "SSD").server)
    }

    // MARK: Choosing a folder

    func testFolderOnTheStartupDiskIsRefused() throws {
        for folder in [tmp!, FileManager.default.homeDirectoryForCurrentUser] {
            XCTAssertThrowsError(try StorageLocation(folder: folder)) { XCTAssertEqual($0 as? CleanupError, .storageOnStartupDisk) }
        }
        XCTAssertThrowsError(try StorageLocation(folder: tmp.appendingPathComponent("missing")))
    }

    func testProbeLeavesNothingBehind() throws {
        let folder = try dir("disk")
        XCTAssertGreaterThan(try ArchiveMover(folder: folder.path).probe().free, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        try file("disk/DiskClean Archive/2026-01-01/keep.tar")
        _ = try ArchiveMover(folder: folder.path).probe()
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted(), ["DiskClean Archive", "DiskClean Archive/2026-01-01", "DiskClean Archive/2026-01-01/keep.tar"])
        try run("/bin/chmod", ["555", folder.path + "/DiskClean Archive"])
        XCTAssertThrowsError(try ArchiveMover(folder: folder.path).probe())
    }

    // MARK: Switching storage

    private func makeEngine(_ store: HistoryStore) -> CleanupEngine {
        let base = tmp.path
        return CleanupEngine(store: store, trash: TrashMover(folder: tmp.appendingPathComponent("trash")), locations: ProtectedLocations(home: base, appSupport: base + "/db"),
                             connect: { ArchiveMover(folder: base + "/" + $0.volumeName + "/" + $0.subfolder) },
                             connected: { ArchiveMover(folder: base + "/" + $0.volumeName + "/" + $0.subfolder) })
    }

    private func drive(_ name: String, _ subfolder: String = "") -> StorageLocation {
        StorageLocation(volume: .drive(uuid: name), volumeName: name, subfolder: subfolder)
    }

    private func item(_ rel: String) throws -> CleanupItem {
        var options = ScanOptions(); options.smallDirectory = 0; options.bigFile = 1
        let root = try XCTUnwrap(DiskScanner(options: options).scan(path: tmp.path)).root  // nodes do not keep their parents alive
        let node = try XCTUnwrap(root.node(at: tmp.path + "/" + rel))
        return CleanupItem(node: node, verdict: Classifier(home: tmp.path).verdict(for: node))
    }

    func testArchivesStayRestorableAfterSwitchingStorage() throws {
        try dir("first"); try dir("second")
        try file("w/a.bin", bytes: 5_000); try file("w/b.bin", bytes: 6_000)
        let first = StorageLocation(volume: .drive(uuid: "1"), volumeName: "first"), second = StorageLocation(volume: .drive(uuid: "2"), volumeName: "second")
        let folder = tmp.appendingPathComponent("db")
        var a: DeletionRecord!, b: DeletionRecord!
        do {
            let engine = makeEngine(try HistoryStore(directory: folder))
            XCTAssertThrowsError(try engine.remove(item("w/a.bin"), method: .storage)) { XCTAssertEqual($0 as? CleanupError, .storageNotSet) }
            XCTAssertTrue(exists(tmp.appendingPathComponent("w/a.bin")))
            try engine.use(first)
            a = try engine.remove(item("w/a.bin"), method: .storage)
            try engine.use(second)
            b = try engine.remove(item("w/b.bin"), method: .storage)
        }
        XCTAssertEqual(a.storage, first); XCTAssertEqual(b.storage, second)
        XCTAssertTrue(try XCTUnwrap(b.destination).hasPrefix(tmp.path + "/second/"))
        // Reopened, and storage turned off altogether
        let engine = makeEngine(try HistoryStore(directory: folder))
        XCTAssertEqual(try engine.store.storage(), second)
        try engine.forgetStorage()
        XCTAssertNil(try engine.store.storage())
        try engine.restore(a); try engine.restore(b)
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("w/a.bin")).count, 5_000)
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("w/b.bin")).count, 6_000)
    }

    func testArchivesAreFoundAgainAfterTheirFolderWasRenamedAndChosenAgain() throws {
        try dir("ssd/Old"); try dir("else")
        try file("w/a.bin", bytes: 5_000); try file("w/b.bin", bytes: 6_000)
        let engine = makeEngine(try HistoryStore(directory: tmp.appendingPathComponent("db")))
        try engine.use(drive("ssd", "Old"))
        let a = try engine.remove(item("w/a.bin"), method: .storage), b = try engine.remove(item("w/b.bin"), method: .storage)
        try FileManager.default.moveItem(atPath: tmp.path + "/ssd/Old", toPath: tmp.path + "/ssd/New")
        try engine.use(drive("else"))
        XCTAssertEqual(try engine.store.deletion(a.id)?.storage, drive("ssd", "Old"), "its archive is not there")
        try engine.use(drive("ssd", "New"))
        try engine.restore(a)
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("w/a.bin")).count, 5_000)
        try engine.purge(b)
        XCTAssertFalse(exists(tmp.appendingPathComponent("ssd/New" + String(try XCTUnwrap(b.destination).dropFirst((tmp.path + "/ssd/Old").count)))))
    }

    func testARecordKeepsItsStorageWhileItsArchiveIsThere() throws {
        try dir("ssd"); try file("w/a.bin", bytes: 5_000)
        let engine = makeEngine(try HistoryStore(directory: tmp.appendingPathComponent("db")))
        try engine.use(drive("ssd"))
        let record = try engine.remove(item("w/a.bin"), method: .storage)
        try FileManager.default.copyItem(atPath: tmp.path + "/ssd", toPath: tmp.path + "/clone")
        try engine.use(drive("clone"))
        XCTAssertEqual(try engine.store.deletion(record.id)?.storage, drive("ssd"))
        try FileManager.default.removeItem(atPath: tmp.path + "/ssd")
        XCTAssertThrowsError(try engine.restore(record)) {
            guard case .archiveNotFound = $0 as? CleanupError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try engine.store.deletion(record.id)?.state, .moved)
        try engine.use(drive("clone"))
        try engine.restore(record)
        XCTAssertTrue(exists(tmp.appendingPathComponent("w/a.bin")))
    }

    func testDemoNeverTouchesAnything() throws {
        try dir("ssd"); try dir("trash"); let a = try file("w/a.bin", bytes: 5_000), old = try file("w/render-cache/x")
        let store = try HistoryStore(directory: tmp.appendingPathComponent("db"))
        let record = try makeEngine(store).remove(item("w/a.bin"), method: .trash)
        try file("w/a.bin", bytes: 5_000)
        let demo = CleanupEngine(store: store, isDemo: true, connect: { _ in XCTFail("connected"); throw CleanupError.demo }, connected: { _ in XCTFail("connected"); return nil })
        let refused: (Error) -> Void = { XCTAssertEqual($0 as? CleanupError, .demo) }
        for method in [MoveMethod.trash, .storage] { XCTAssertThrowsError(try demo.remove(item("w/a.bin"), method: method), "", refused) }
        XCTAssertThrowsError(try demo.use(drive("ssd")), "", refused)
        XCTAssertThrowsError(try demo.restore(record), "", refused)
        XCTAssertThrowsError(try demo.purge(record), "", refused)
        XCTAssertThrowsError(try demo.recoverInterrupted(), "", refused)
        XCTAssertThrowsError(try demo.reconcileTrash(), "", refused)
        XCTAssertTrue(try exists(a) && exists(old) && exists(URL(fileURLWithPath: XCTUnwrap(record.destination))))
        XCTAssertEqual(try store.deletions().count, 1)
    }

    func testArchivesAreFoundWhenAFolderInsideTheOldStorageIsChosen() throws {
        try dir("nas/mac/archive"); try dir("w")
        try file("nas/diskclean-임시보관/2026-01-02/101112-사진.bin".decomposedStringWithCanonicalMapping, bytes: 7_000)
        let engine = makeEngine(try HistoryStore(directory: tmp.appendingPathComponent("db")))
        let id = try engine.store.begin(DeletionDraft(path: tmp.path + "/w/사진.bin", name: "사진.bin", isDirectory: false, size: 7_000, files: 1, category: .review, ruleID: "x", reason: "", method: .storage, inode: 1))
        try engine.store.finish(id, destination: "/Volumes/nas/diskclean-임시보관/2026-01-02/101112-사진.bin", inode: 1)
        try engine.use(drive("nas", "mac/archive"))
        try engine.restore(try XCTUnwrap(engine.store.deletion(id)))
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("w/사진.bin")).count, 7_000)
    }

    /// Without its folder there is no telling whether an archive was deleted or only moved.
    func testMissingArchiveFolderDoesNotCountAsDeleted() throws {
        try dir("ssd"); try file("w/a.bin", bytes: 5_000)
        let engine = makeEngine(try HistoryStore(directory: tmp.appendingPathComponent("db")))
        try engine.use(drive("ssd"))
        let record = try engine.remove(item("w/a.bin"), method: .storage)
        let mover = ArchiveMover(folder: tmp.path + "/ssd"), destination = try XCTUnwrap(record.destination)
        XCTAssertEqual(mover.presence(destination), .present)
        try engine.store.setPhase(record.id, .purging)
        try FileManager.default.moveItem(atPath: tmp.path + "/ssd/DiskClean Archive", toPath: tmp.path + "/ssd/moved")
        XCTAssertEqual(mover.presence(destination), .unknown)
        try engine.recoverInterrupted(connected: { _ in mover })
        XCTAssertEqual(try engine.store.deletion(record.id)?.state, .moved, "the archive still exists")
        try FileManager.default.moveItem(atPath: tmp.path + "/ssd/moved", toPath: tmp.path + "/ssd/DiskClean Archive")
        try FileManager.default.removeItem(atPath: destination)
        XCTAssertEqual(mover.presence(destination), .absent)
        try engine.recoverInterrupted(connected: { _ in mover })
        XCTAssertEqual(try engine.store.deletion(record.id)?.state, .purged)
    }

    func testStorageThatCannotBeWrittenIsNotKept() throws {
        try dir("good"); try dir("bad")
        let engine = makeEngine(try HistoryStore(directory: tmp.appendingPathComponent("db")))
        let good = StorageLocation(volume: .drive(uuid: "1"), volumeName: "good")
        try engine.use(good)
        try run("/bin/chmod", ["555", tmp.path + "/bad"])
        XCTAssertThrowsError(try engine.use(StorageLocation(volume: .drive(uuid: "2"), volumeName: "bad")))
        XCTAssertEqual(try engine.store.storage(), good)
    }

    /// The first version used another folder name and did not record which storage it was.
    func testArchivesOfTheFirstVersionAreAdoptedAndRestored() throws {
        try dir("nas"); try dir("other"); try dir("w")
        let archive = try file("nas/diskclean-임시보관/2026-01-02/101112-사진.bin".decomposedStringWithCanonicalMapping, bytes: 7_000)
        let store = try HistoryStore(directory: tmp.appendingPathComponent("db"))
        let id = try store.begin(DeletionDraft(path: tmp.path + "/w/사진.bin", name: "사진.bin", isDirectory: false, size: 7_000, files: 1, category: .review, ruleID: "x", reason: "", method: .storage, inode: 1))
        try store.finish(id, destination: "/Volumes/nas-1/diskclean-임시보관/2026-01-02/101112-사진.bin", inode: 1)
        let engine = makeEngine(store)
        let nas = StorageLocation(volume: .drive(uuid: "1"), volumeName: "nas"), other = StorageLocation(volume: .drive(uuid: "2"), volumeName: "other")
        try engine.use(other)
        XCTAssertNil(try store.deletion(id)?.storage, "its archive is not there")
        try engine.use(nas)
        XCTAssertEqual(try store.deletion(id)?.storage, nas)
        try engine.use(other)
        try engine.restore(try XCTUnwrap(store.deletion(id)))
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("w/사진.bin")).count, 7_000)
        XCTAssertFalse(exists(archive))
    }
}
