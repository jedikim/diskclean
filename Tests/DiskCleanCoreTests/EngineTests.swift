import XCTest
@testable import DiskCleanCore

/// Moves, records and restores from start to finish with a stand-in Trash and storage (temporary folders).
final class EngineTests: TempDirTestCase {
    private var store: HistoryStore!
    private var engine: CleanupEngine!
    private var storageRoot: URL!
    private var archiver: ArchiveMover!

    override func setUpWithError() throws {
        try super.setUpWithError()
        storageRoot = try dir("storage")
        archiver = ArchiveMover(folder: storageRoot.path)
        store = try HistoryStore(directory: tmp.appendingPathComponent("db"))
        try store.setStorage(StorageLocation(volume: .drive(uuid: "A"), volumeName: "Backup"))
        try makeEngine()
    }

    private func makeEngine() throws {
        let mover = archiver!
        engine = CleanupEngine(store: store, trash: TrashMover(folder: try dir("trash")),
                               locations: ProtectedLocations(home: tmp.path, appSupport: tmp.path + "/db"), connect: { _ in mover })
    }

    private func item(_ rel: String, temporaryParent: String? = nil) throws -> CleanupItem {
        var options = ScanOptions()
        options.smallDirectory = 0
        options.bigFile = 1
        if let temporaryParent { options.temporaryParents = [tmp.path + "/" + temporaryParent] }
        let root = try XCTUnwrap(DiskScanner(options: options).scan(path: tmp.path)).root
        let node = try XCTUnwrap(root.node(at: tmp.path + "/" + rel), rel)
        return CleanupItem(node: node, verdict: Classifier(home: tmp.path).verdict(for: node))
    }

    /// One line each for name, permissions, links, contents and extended attributes, for comparing.
    private func snapshot(_ url: URL) throws -> [String] {
        let names = try FileManager.default.subpathsOfDirectory(atPath: url.path).sorted()
        return try names.map { name in
            let path = url.path + "/" + name
            var st = stat()
            XCTAssertEqual(lstat(path, &st), 0)
            let type = st.st_mode & S_IFMT
            let body = type == S_IFREG ? try Data(contentsOf: URL(fileURLWithPath: path)).base64EncodedString()
                : type == S_IFLNK ? try FileManager.default.destinationOfSymbolicLink(atPath: path) : ""
            let tag = type == S_IFLNK ? "" : try run("/usr/bin/xattr", ["-p", "user.tag", path])
            return "\(name)|\(String(st.st_mode, radix: 8))|\(type == S_IFDIR ? 0 : st.st_mtimespec.tv_sec)|\(body)|\(tag)"
        }
    }

    private func makeTree(_ rel: String) throws -> URL {
        try file("\(rel)/a.txt", bytes: 5_000); try file("\(rel)/한글 📷/줄\n바꿈.png", bytes: 90_000)
        try file("\(rel)/-rf"); try file("\(rel)/@list"); try dir("\(rel)/빈 폴더")
        let root = tmp.appendingPathComponent(rel)
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link", withDestinationPath: "/etc/hosts")
        try run("/bin/chmod", ["750", root.path + "/a.txt"])
        try run("/usr/bin/xattr", ["-w", "user.tag", "표시", root.path + "/a.txt"])
        return root
    }

    // MARK: Trash

    func testTrashAndRestore() throws {
        let url = try makeTree("work/old")
        let before = try snapshot(url)
        let record = try engine.remove(try item("work/old"), method: .trash)
        XCTAssertFalse(exists(url))
        XCTAssertEqual(record.state, .moved)
        XCTAssertTrue(try store.contents(of: record.id).contains { $0.path == "a.txt" })
        try engine.restore(record)
        XCTAssertEqual(try snapshot(url), before)
        XCTAssertEqual(try store.deletion(record.id)?.state, .restored)
    }

    func testRestoreNeverOverwrites() throws {
        for method in [MoveMethod.trash, .storage] {
            let url = try file("w/x.txt", bytes: 100)
            let record = try engine.remove(try item("w/x.txt"), method: method)
            try write("w/x.txt", Data("new".utf8))
            XCTAssertThrowsError(try engine.restore(record)) { XCTAssertEqual($0 as? CleanupError, .occupied(url.path)) }
            XCTAssertEqual(try Data(contentsOf: url), Data("new".utf8))
            XCTAssertEqual(try store.deletion(record.id)?.state, .moved)
            try FileManager.default.removeItem(at: url)
        }
    }

    func testRestoreRecreatesMissingParent() throws {
        try file("gone/deep/x.txt")
        let record = try engine.remove(try item("gone/deep/x.txt"), method: .trash)
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("gone"))
        try engine.restore(record)
        XCTAssertTrue(exists(tmp.appendingPathComponent("gone/deep/x.txt")))
    }

    func testPurgeOnlyDeletesTheSameItem() throws {
        try file("w/x.txt")
        let record = try engine.remove(try item("w/x.txt"), method: .trash)
        let trashed = URL(fileURLWithPath: try XCTUnwrap(record.destination))
        let keep = try file("keep.txt")
        try FileManager.default.removeItem(at: trashed)
        try FileManager.default.moveItem(at: keep, to: trashed)  // a different file with the same name in the Trash
        XCTAssertThrowsError(try engine.purge(record)) { XCTAssertEqual($0 as? CleanupError, .notInTrash) }
        XCTAssertTrue(exists(trashed))
    }

    func testPurgeRemovesAndRecords() throws {
        _ = try makeTree("w/dir")
        for method in [MoveMethod.trash, .storage] {
            _ = try? makeTree("w/dir")
            let record = try engine.remove(try item("w/dir"), method: method)
            try engine.purge(record)
            XCTAssertFalse(exists(URL(fileURLWithPath: try XCTUnwrap(record.destination))))
            XCTAssertEqual(try store.deletion(record.id)?.state, .purged)
        }
        XCTAssertEqual(try store.timesDeleted()[tmp.path + "/w/dir"], 2)
    }

    /// The records follow what the user emptied or put back in Finder.
    func testReconcileFollowsWhatFinderDid() throws {
        for name in ["held", "emptied", "putback", "replaced"] { try file("w/\(name)/a.bin") }
        var records: [String: DeletionRecord] = [:]
        for name in ["held", "emptied", "putback", "replaced"] { records[name] = try engine.remove(try item("w/\(name)"), method: .trash) }
        func trashed(_ name: String) throws -> URL { URL(fileURLWithPath: try XCTUnwrap(records[name]?.destination)) }
        let files = FileManager.default
        try files.removeItem(at: try trashed("emptied"))
        try files.moveItem(at: try trashed("putback"), to: tmp.appendingPathComponent("w/putback"))
        try files.removeItem(at: try trashed("replaced")); try files.createDirectory(at: try trashed("replaced"), withIntermediateDirectories: false)

        XCTAssertEqual(try engine.reconcileTrash(), 3)
        func state(_ name: String) throws -> DeletionState? { try store.deletion(try XCTUnwrap(records[name]).id)?.state }
        XCTAssertEqual(try state("held"), .moved)
        XCTAssertEqual(try state("emptied"), .purged)
        XCTAssertEqual(try state("putback"), .restored)
        XCTAssertEqual(try state("replaced"), .purged)
        XCTAssertTrue(exists(try trashed("replaced")), "only looks, deletes nothing")
        XCTAssertEqual(try store.held(.trash).map(\.name), ["held"])
        XCTAssertEqual(try engine.reconcileTrash(), 0)
    }

    func testRejectedItemLeavesNoRecordAndOthersContinue() throws {
        try file("w/a.txt"); try file("w/b.txt")
        let a = try item("w/a.txt"), b = try item("w/b.txt")
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("w/a.txt"))
        XCTAssertThrowsError(try engine.remove(a, method: .trash)) { XCTAssertEqual($0 as? CleanupError, .missing) }
        XCTAssertNoThrow(try engine.remove(b, method: .trash))
        XCTAssertEqual(try store.deletions().map(\.name), ["b.txt"])
    }

    // MARK: External storage

    func testStorageRoundTripKeepsEverything() throws {
        let url = try makeTree("work/project")
        let before = try snapshot(url)
        var steps = Set<MoveStep>()
        let record = try engine.remove(try item("work/project"), method: .storage) { _, step in steps.insert(step) }
        XCTAssertFalse(exists(url))
        XCTAssertEqual(steps, [.copying, .verifying, .removing])
        let archive = try XCTUnwrap(record.destination)
        XCTAssertTrue(archive.hasPrefix(storageRoot.path + "/DiskClean Archive/20"), archive)
        XCTAssertTrue(archive.hasSuffix(".tar"))
        XCTAssertNotNil(record.sha256)
        XCTAssertTrue(archive.unicodeScalars.elementsEqual(ArchiveMover.diskForm(archive).unicodeScalars), "paths in storage have to be NFD to be found again")
        try engine.restore(record)
        XCTAssertEqual(try snapshot(url), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/work"), ["project"])
        XCTAssertFalse(exists(URL(fileURLWithPath: archive)), "the archive goes once the item is back")
    }

    func testSingleFileInStorageKeepsExtensionAndDate() throws {
        let url = try file("w/영상 원본.mp4", bytes: 9_000_000)
        try run("/usr/bin/touch", ["-t", "202001010000", url.path])
        let before = try snapshot(url.deletingLastPathComponent())
        let record = try engine.remove(try item("w/영상 원본.mp4"), method: .storage)
        XCTAssertTrue(try XCTUnwrap(record.destination).hasSuffix("영상 원본.mp4"))
        try engine.restore(record)
        XCTAssertEqual(try snapshot(url.deletingLastPathComponent()), before)
    }

    private func assertFailedMoveKeepsOriginal(_ rel: String, _ expected: (CleanupError?) -> Bool, line: UInt = #line) throws {
        let url = tmp.appendingPathComponent(rel)
        let target = try item(rel)
        XCTAssertThrowsError(try engine.remove(target, method: .storage), line: line) {
            XCTAssertTrue(expected($0 as? CleanupError), "\($0)", line: line)
        }
        XCTAssertTrue(exists(url), line: line)
        XCTAssertEqual(try store.deletions().first?.state, .failed, line: line)
        let left = try FileManager.default.subpathsOfDirectory(atPath: storageRoot.path).filter { $0.contains(".partial") || $0.hasSuffix(".tar") }
        XCTAssertEqual(left, [], "leaves no half-written file", line: line)
    }

    func testCorruptedCopyKeepsOriginal() throws {
        _ = try makeTree("w/d")
        archiver.afterCopy = { path in
            let handle = FileHandle(forWritingAtPath: path)!
            handle.seek(toFileOffset: 700)
            handle.write(Data([1, 2, 3]))
            try? handle.close()
        }
        try makeEngine()
        try assertFailedMoveKeepsOriginal("w/d") { $0 == .verifyFailed }
    }

    func testOriginalChangedDuringCopyIsKept() throws {
        let url = try makeTree("w/d")
        archiver.afterCopy = { _ in try? Data("late".utf8).write(to: url.appendingPathComponent("새 파일.txt")) }
        try makeEngine()
        try assertFailedMoveKeepsOriginal("w/d") { $0 == .changed }
        XCTAssertTrue(exists(url.appendingPathComponent("새 파일.txt")))
    }

    func testDamagedArchiveIsNotRestoredNorDeleted() throws {
        let url = try makeTree("w/d")
        let record = try engine.remove(try item("w/d"), method: .storage)
        let archive = URL(fileURLWithPath: try XCTUnwrap(record.destination))
        let handle = try FileHandle(forWritingTo: archive)
        handle.seek(toFileOffset: 700); handle.write(Data([9, 9])); try handle.close()
        XCTAssertThrowsError(try engine.restore(record)) {
            XCTAssertEqual($0 as? CleanupError, .archiveDamaged)
            XCTAssertFalse($0.localizedDescription.contains("original was kept"), "the original is already gone")
        }
        XCTAssertFalse(exists(url))
        XCTAssertTrue(exists(archive))
        XCTAssertEqual(try store.deletion(record.id)?.state, .moved)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/w"), [], "leaves no half-restored folder")
    }

    func testUnreadableFileInsideKeepsOriginal() throws {
        _ = try makeTree("w/d")
        try run("/bin/chmod", ["000", tmp.path + "/w/d/a.txt"])
        try assertFailedMoveKeepsOriginal("w/d") { if case .archiveFailed = $0 { true } else { false } }
    }

    func testUnwritableStorageKeepsOriginal() throws {
        _ = try makeTree("w/d")
        try run("/bin/chmod", ["555", storageRoot.path])
        try assertFailedMoveKeepsOriginal("w/d") { if case .storageUnavailable = $0 { true } else { false } }
    }

    func testNotEnoughSpaceKeepsOriginal() throws {
        let url = try file("w/x.bin")
        XCTAssertThrowsError(try archiver.archive(url.path, inode: 0, size: 1 << 60)) {
            guard case .storageFull = $0 as? CleanupError else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(exists(url))
    }

    func testCancelKeepsOriginal() throws {
        let url = try file("w/big.bin", bytes: 20_000_000)
        let cancel = CancelFlag()
        XCTAssertThrowsError(try engine.remove(try item("w/big.bin"), method: .storage, cancel: cancel) { _, _ in cancel.cancel() }) {
            XCTAssertEqual($0 as? CleanupError, .cancelled)
        }
        XCTAssertTrue(exists(url))
    }

    func testPathsOutsideTheArchiveFolderAreRejected() throws {
        let other = try file("storage/backup/소중한.txt")
        XCTAssertThrowsError(try archiver.purge(other.path))
        XCTAssertThrowsError(try archiver.purge(storageRoot.path + "/DiskClean Archive/../backup/소중한.txt"))
        XCTAssertTrue(exists(other))
    }

    /// An ordinary file named .tar must not be mistaken for an archive and unpacked.
    func testPlainTarFileComesBackUntouched() throws {
        for i in 0..<3 { try file("src/\(i).txt", bytes: 2_000 + i) }
        try dir("w")
        try run("/usr/bin/tar", ["-cf", tmp.path + "/w/backup.tar", "-C", tmp.path, "src"])
        let url = tmp.appendingPathComponent("w/backup.tar")
        let before = try Data(contentsOf: url)
        let record = try engine.remove(try item("w/backup.tar"), method: .storage)
        XCTAssertFalse(exists(url))
        try engine.restore(record)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // MARK: Changes during a move

    /// Notices a change even if size and date in seconds are the same and another file has a later date.
    func testInPlaceEditIsNoticedEvenWithFutureDatedSibling() throws {
        let url = try makeTree("w/d")
        try file("w/d/future.txt")
        try run("/usr/bin/touch", ["-t", "209901010000", url.path + "/future.txt"])
        let victim = url.appendingPathComponent("a.txt")
        archiver.afterCopy = { _ in
            let handle = FileHandle(forWritingAtPath: victim.path)!
            handle.write(Data("EDIT".utf8))
            try? handle.close()
        }
        try makeEngine()
        try assertFailedMoveKeepsOriginal("w/d") { $0 == .changed }
        XCTAssertTrue(try Data(contentsOf: victim).starts(with: Data("EDIT".utf8)))
    }

    /// A change after the last check and the rename still puts the original back instead of deleting it.
    func testLateChangeAfterStagingPutsOriginalBack() throws {
        let url = try makeTree("w/d")
        engine.afterStaging = { try? Data("late".utf8).write(to: URL(fileURLWithPath: $0 + "/늦은 파일.txt")) }
        try assertFailedMoveKeepsOriginal("w/d") { $0 == .changed }
        XCTAssertTrue(exists(url.appendingPathComponent("늦은 파일.txt")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/w"), ["d"])
    }

    func testItemBeingWrittenIsNotMovedToStorage() throws {
        let url = try makeTree("w/d")
        let handle = try FileHandle(forWritingTo: url.appendingPathComponent("a.txt"))
        defer { try? handle.close() }
        try assertFailedMoveKeepsOriginal("w/d") { if case .inUse = $0 { true } else { false } }
    }

    func testReadOnlyFoldersCanBeMovedAndPurged() throws {
        for method in [MoveMethod.storage, .trash] {
            let url = try makeTree("w/mod")
            // Inner folders are read-only, as in the Go module cache.
            try run("/bin/chmod", ["-R", "a-w", url.path])
            if method == .trash { try run("/bin/chmod", ["u+w", url.path]) }  // macOS refuses to trash a folder that is read-only at the top
            let before = try snapshot(url)
            let record = try engine.remove(try item("w/mod"), method: method)
            XCTAssertNil(record.note)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/w"), [])
            if method == .storage {
                try engine.restore(record)
                XCTAssertEqual(try snapshot(url), before)
                var st = stat()
                XCTAssertEqual(lstat(url.path, &st), 0)
                XCTAssertEqual(st.st_mode & 0o777, 0o555, "gets its permissions back")
                try run("/bin/chmod", ["-R", "u+w", url.path])
                try FileManager.default.removeItem(at: url)
                continue
            }
            try engine.purge(record)
            XCTAssertFalse(exists(URL(fileURLWithPath: try XCTUnwrap(record.destination))))
        }
    }

    func testFinderLockedFileInsideIsRefusedBeforeCopying() throws {
        let url = try makeTree("w/d")
        try run("/usr/bin/chflags", ["uchg", url.path + "/a.txt"])
        defer { _ = try? run("/usr/bin/chflags", ["nouchg", url.path + "/a.txt"]) }
        try assertFailedMoveKeepsOriginal("w/d") { $0 == .lockedInside(1) }
    }

    func testArchiveIsFoundWhenShareMountsElsewhere() throws {
        let url = try makeTree("w/d")
        let before = try snapshot(url)
        let record = try engine.remove(try item("w/d"), method: .storage)
        let other = tmp.appendingPathComponent("storage-1")
        try FileManager.default.moveItem(at: storageRoot, to: other)
        archiver = ArchiveMover(folder: other.path)
        try makeEngine()
        try engine.restore(record)
        XCTAssertEqual(try snapshot(url), before)
    }

    /// macOS tar takes files starting with "._" for its own metadata and drops them silently.
    func testFilesThatTarWouldDropAreRefusedForStorageButTrashWorks() throws {
        _ = try makeTree("w/d")
        try file("w/d/__MACOSX/._orphan", bytes: 200)
        try assertFailedMoveKeepsOriginal("w/d") { $0 == .hiddenMetadataInside(1) }
        let record = try engine.remove(try item("w/d"), method: .trash)
        try engine.restore(record)
        XCTAssertTrue(exists(tmp.appendingPathComponent("w/d/__MACOSX/._orphan")))
    }

    func testLostAttributesAreReported() throws {
        let url = try file("w/사진.jpg", bytes: 9_000)
        try run("/usr/bin/xattr", ["-w", "user.tag", "빨강", url.path])
        archiver.afterCopy = { removexattr($0, "user.tag", 0) }
        try makeEngine()
        XCTAssertTrue(try XCTUnwrap(engine.remove(try item("w/사진.jpg"), method: .storage).note).contains("user.tag"))
    }

    func testSingleFileEditedWithDatePutBackIsNoticed() throws {
        let url = try file("w/x.txt", bytes: 5_000)
        archiver.afterCopy = { _ in
            var st = stat()
            lstat(url.path, &st)
            let handle = FileHandle(forWritingAtPath: url.path)!
            handle.write(Data("EDIT".utf8)); try? handle.close()
            var times = [st.st_atimespec, st.st_mtimespec]
            utimensat(AT_FDCWD, url.path, &times, 0)
        }
        try makeEngine()
        try assertFailedMoveKeepsOriginal("w/x.txt") { $0 == .changed }
    }

    // MARK: When a record cannot be saved

    /// Makes only certain updates fail, as if the disk were full.
    private func breakDatabase(when condition: String) throws {
        try run("/usr/bin/sqlite3", [tmp.path + "/db/history.sqlite", "CREATE TRIGGER broken BEFORE UPDATE ON deletions WHEN \(condition) BEGIN SELECT RAISE(FAIL,'disk full'); END;"])
    }
    private func repairDatabase() throws { try run("/usr/bin/sqlite3", [tmp.path + "/db/history.sqlite", "DROP TRIGGER broken;"]) }

    func testMoveIsNotCalledFailedWhenOnlyTheRecordFails() throws {
        let mover = archiver!
        for method in [MoveMethod.storage, .trash] {
            let url = try makeTree("w/d")
            let before = try snapshot(url), target = try item("w/d")
            try breakDatabase(when: "NEW.state='moved'")
            XCTAssertThrowsError(try engine.remove(target, method: method)) {
                guard case .movedButNotRecorded = $0 as? CleanupError else { return XCTFail("\($0)") }
            }
            try repairDatabase()
            XCTAssertFalse(exists(url))
            XCTAssertEqual(try store.deletions().first?.state, .pending, "unfinished, not failed")
            XCTAssertEqual(try engine.recoverInterrupted(connected: { _ in mover }), 1)
            let record = try XCTUnwrap(store.deletions().first)
            XCTAssertEqual(record.state, .moved)
            try engine.restore(record)
            XCTAssertEqual(try snapshot(url), before)
            try FileManager.default.removeItem(at: url)
        }
    }

    func testOriginalReturnsWhenDeletePhaseCannotBeRecorded() throws {
        let url = try makeTree("w/d")
        let before = try snapshot(url)
        try breakDatabase(when: "NEW.phase='deleting'")
        XCTAssertThrowsError(try engine.remove(try item("w/d"), method: .storage))
        XCTAssertEqual(try snapshot(url), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/w"), ["d"])
    }

    // MARK: Interrupted work

    /// Recreates the records and files as they were when the app died, then opens it again.
    private func interrupted(_ rel: String, _ method: MoveMethod = .storage, bundle: Bool = false) throws -> (id: Int64, record: () throws -> DeletionRecord) {
        let url = tmp.appendingPathComponent(rel)
        let id = try store.begin(DeletionDraft(path: url.path, name: url.lastPathComponent, isDirectory: true, size: 10, files: 1,
                                               category: .review, ruleID: "x", reason: "", method: method, inode: inode(url), isBundle: bundle))
        return (id, { try XCTUnwrap(self.store.deletion(id)) })
    }

    func testRecoveryFinishesHalfDeletedOriginal() throws {
        let url = try makeTree("w/d")
        let move = try interrupted("w/d")
        let archive = try archiver.archive(url.path, inode: 0, size: 0)
        let staging = tmp.path + "/w/" + CleanupEngine.stagingPrefix + "x"
        try store.recordCopy(move.id, destination: archive.path, sha256: archive.sha256, staging: staging)
        try FileManager.default.moveItem(atPath: url.path, toPath: staging)
        try store.setPhase(move.id, .deleting)
        try FileManager.default.removeItem(atPath: staging + "/a.txt")  // dies here
        // While the storage is not visible, keep what is left of the original and say so.
        try engine.recoverInterrupted(connected: { _ in nil })
        XCTAssertEqual(try move.record().state, .moved)
        XCTAssertTrue(try XCTUnwrap(move.record().note).contains(staging))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging))
        try engine.restore(try move.record())
        XCTAssertTrue(exists(url.appendingPathComponent("a.txt")), "everything comes back from the copy")
    }

    func testRecoveryDeletesLeftoverOnlyWhenArchiveIsVisible() throws {
        let url = try makeTree("w/d")
        let move = try interrupted("w/d")
        let archive = try archiver.archive(url.path, inode: 0, size: 0)
        let staging = tmp.path + "/w/" + CleanupEngine.stagingPrefix + "x"
        try store.recordCopy(move.id, destination: archive.path, sha256: archive.sha256, staging: staging)
        try FileManager.default.moveItem(atPath: url.path, toPath: staging)
        try store.setPhase(move.id, .deleting)
        let mover = archiver!
        try engine.recoverInterrupted(connected: { _ in mover })
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging))
        XCTAssertEqual(try move.record().state, .moved)
        XCTAssertNil(try move.record().note)
    }

    func testRecoveryPutsUntouchedOriginalBack() throws {
        let url = try makeTree("w/d")
        let before = try snapshot(url)
        let move = try interrupted("w/d")
        let staging = tmp.path + "/w/" + CleanupEngine.stagingPrefix + "x"
        try store.recordCopy(move.id, destination: storageRoot.path + "/DiskClean Archive/x.tar", sha256: "x", staging: staging)
        try FileManager.default.moveItem(atPath: url.path, toPath: staging)  // dies before the comparison
        try engine.recoverInterrupted(connected: { _ in nil })
        XCTAssertEqual(try snapshot(url), before)
        XCTAssertEqual(try move.record().state, .failed)
        XCTAssertTrue(try XCTUnwrap(move.record().note).contains("The original is untouched"))
        XCTAssertTrue(try XCTUnwrap(move.record().note).contains("A copy is left in storage"))
    }

    func testRecoveryReturnsBundledTemporaryItems() throws {
        try file("T/old/a.bin"); try file("T/keep.txt")
        let move = try interrupted("T/" + DiskScanner.bundleName, bundle: true)
        let bundle = TemporaryBundle(in: tmp.path + "/T")
        try store.setStaging(move.id, bundle.folder)
        try FileManager.default.createDirectory(atPath: bundle.folder, withIntermediateDirectories: false)
        try FileManager.default.moveItem(atPath: tmp.path + "/T/old", toPath: bundle.folder + "/old")
        try engine.recoverInterrupted(connected: { _ in nil })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/T").sorted(), ["keep.txt", "old"])
        XCTAssertEqual(try move.record().state, .failed)
    }

    func testRecoveryExplainsMovesThatNeverStarted() throws {
        try file("w/still/a"); try file("w/gone/a")
        let still = try interrupted("w/still"), gone = try interrupted("w/gone", .trash)
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("w/gone"))
        XCTAssertEqual(try engine.recoverInterrupted(connected: { _ in nil }), 2)
        XCTAssertTrue(try XCTUnwrap(still.record().note).contains("The original is untouched"))
        XCTAssertTrue(try XCTUnwrap(gone.record().note).contains("Look in: Trash"))
        XCTAssertEqual(try engine.recoverInterrupted(connected: { _ in nil }), 0)
    }

    func testRecoveryFindsBundleInTrash() throws {
        try file("T/old/a.bin")
        try run("/usr/bin/touch", ["-t", "202001010000", tmp.path + "/T/old/a.bin", tmp.path + "/T/old"])
        let bundle = try item("T/" + DiskScanner.bundleName, temporaryParent: "T")
        try breakDatabase(when: "NEW.state='moved'")
        XCTAssertThrowsError(try engine.remove(bundle, method: .trash))
        try repairDatabase()
        try engine.recoverInterrupted(connected: { _ in nil })
        let record = try XCTUnwrap(store.deletions().first)
        XCTAssertEqual(record.state, .moved)
        try engine.restore(record)
        XCTAssertTrue(exists(tmp.appendingPathComponent("T/old/a.bin")))
    }

    /// If the folder above cannot be seen, do not conclude that things are gone; leave it for next time.
    func testRecoveryWaitsWhenItCannotSee() throws {
        let url = try makeTree("w/d")
        let move = try interrupted("w/d")
        let staging = tmp.path + "/w/" + CleanupEngine.stagingPrefix + "x"
        try store.recordCopy(move.id, destination: storageRoot.path + "/DiskClean Archive/x.tar", sha256: "x", staging: staging)
        try FileManager.default.moveItem(atPath: url.path, toPath: staging)
        for phase in [MovePhase.copied, .deleting] {
            try store.setPhase(move.id, phase)
            try run("/bin/chmod", ["000", tmp.path + "/w"])
            XCTAssertEqual(try engine.recoverInterrupted(connected: { _ in nil }), 0)
            try run("/bin/chmod", ["755", tmp.path + "/w"])
            XCTAssertEqual(try move.record().state, .pending)
            XCTAssertEqual(try move.record().staging, staging)
        }
        try store.setPhase(move.id, .copied)
        XCTAssertEqual(try engine.recoverInterrupted(connected: { _ in nil }), 1)
        XCTAssertTrue(exists(url))
    }

    /// Moments a restore can die: before the item is in place, after, and after the archive is deleted
    func testRecoveryCompletesInterruptedRestore() throws {
        let mover = archiver!
        for method in [MoveMethod.storage, .trash] {
            for step in 0..<3 where !(method == .trash && step == 2) {
                let url = try makeTree("w/d")
                let before = try snapshot(url)
                let record = try engine.remove(try item("w/d"), method: method)
                let place = try XCTUnwrap(record.destination)
                try store.setPhase(record.id, .restoring, staging: url.path)
                if step == 0 { try file("w/\(ArchiveMover.workPrefix)x/half.txt") }
                if step >= 1 {
                    if method == .storage { try mover.restore(place, isArchive: true, sha256: record.sha256, to: url.path) }
                    else { try FileManager.default.moveItem(atPath: place, toPath: url.path) }
                }
                if step == 2 { try mover.purge(place) }
                XCTAssertEqual(try engine.recoverInterrupted(connected: { _ in mover }), 1)
                let after = try XCTUnwrap(store.deletion(record.id))
                XCTAssertNil(after.phase)
                if step == 0 {
                    XCTAssertEqual(after.state, .moved)
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/w"), [], "clears away the half-restored piece")
                    try engine.restore(after)
                } else {
                    XCTAssertEqual(after.state, .restored)
                    XCTAssertEqual(after.note != nil, method == .storage && step == 1, "only mentions an archive that is left")
                }
                XCTAssertEqual(try snapshot(url), before)
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    func testRecoveryUnpacksBundleLeftInItsFolder() throws {
        try file("T/old/a.bin")
        try run("/usr/bin/touch", ["-t", "202001010000", tmp.path + "/T/old/a.bin", tmp.path + "/T/old"])
        let mover = archiver!
        let record = try engine.remove(try item("T/" + DiskScanner.bundleName, temporaryParent: "T"), method: .storage)
        let folder = TemporaryBundle(in: tmp.path + "/T").folder
        try store.setPhase(record.id, .restoring, staging: folder)
        try mover.restore(try XCTUnwrap(record.destination), isArchive: true, sha256: record.sha256, to: folder)
        try mover.purge(try XCTUnwrap(record.destination))  // dies before unpacking
        try engine.recoverInterrupted(connected: { _ in mover })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/T"), ["old"])
        XCTAssertEqual(try store.deletion(record.id)?.state, .restored)
    }

    /// Touches no file unless the start could be recorded.
    func testRestoreAndPurgeRecordThemselvesBeforeTouchingFiles() throws {
        for method in [MoveMethod.storage, .trash] {
            let url = try makeTree("w/d")
            let record = try engine.remove(try item("w/d"), method: method)
            try breakDatabase(when: "NEW.phase IN('restoring','purging')")
            XCTAssertThrowsError(try engine.restore(record))
            XCTAssertThrowsError(try engine.purge(record))
            try repairDatabase()
            XCTAssertFalse(exists(url))
            XCTAssertTrue(exists(URL(fileURLWithPath: try XCTUnwrap(record.destination))))
            XCTAssertEqual(try store.deletion(record.id)?.state, .moved)
            try engine.purge(record)
        }
    }

    func testRecoveryCompletesInterruptedPurge() throws {
        let mover = archiver!
        for method in [MoveMethod.storage, .trash] {
            _ = try makeTree("w/d")
            let record = try engine.remove(try item("w/d"), method: method)
            try store.setPhase(record.id, .purging)
            try FileManager.default.removeItem(atPath: try XCTUnwrap(record.destination))
            try engine.recoverInterrupted(connected: { _ in nil })
            XCTAssertEqual(try store.deletion(record.id)?.state, method == .storage ? .moved : .purged, "waits while the storage is not visible")
            try engine.recoverInterrupted(connected: { _ in mover })
            XCTAssertEqual(try store.deletion(record.id)?.state, .purged)
        }
    }

    // MARK: Bundles of temporary items

    /// Temporary folders with sockets of running programs or open files are not bundled.
    func testBundleLeavesItemsInUse() throws {
        for name in ["dead", "sock", "open", "inner"] { try file("T/\(name)/a.bin", bytes: 3_000) }
        try run("/usr/bin/python3", ["-c", "import socket; s=socket.socket(socket.AF_UNIX); s.bind('s')"], cwd: tmp.appendingPathComponent("T/sock"))
        try run("/usr/bin/find", [tmp.path + "/T", "-exec", "/usr/bin/touch", "-h", "-t", "202001010000", "{}", "+"])
        let handle = try FileHandle(forReadingFrom: tmp.appendingPathComponent("T/open/a.bin"))
        defer { try? handle.close() }
        let bundle = try item("T/" + DiskScanner.bundleName, temporaryParent: "T")
        XCTAssertEqual(bundle.bundled?.sorted(), ["dead", "inner"])
        // Only a file inside changed after the scan; the folder's date is the same.
        let inner = try FileHandle(forWritingTo: tmp.appendingPathComponent("T/inner/a.bin"))
        inner.write(Data("new".utf8)); try inner.close()
        _ = try engine.remove(bundle, method: .trash)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/T").sorted(), ["inner", "open", "sock"])
    }

    func testBundleMovesOnlyOldItemsAndRestores() throws {
        for method in [MoveMethod.trash, .storage] {
            for name in ["old1/a.bin", "old2/b.bin", "busy/c.bin"] { try file("T/" + name, bytes: 3_000) }
            try run("/usr/bin/touch", ["-t", "202001010000"] + ["old1/a.bin", "old1", "old2/b.bin", "old2", "busy/c.bin", "busy"].map { tmp.path + "/T/" + $0 })
            let bundle = try item("T/" + DiskScanner.bundleName, temporaryParent: "T")
            XCTAssertEqual(bundle.bundled?.count, 3)
            try file("T/busy/new.bin")  // in use again after the scan
            let record = try engine.remove(bundle, method: method)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/T"), ["busy"])
            try file("T/old1/newer.bin")  // the same name appears anew
            try engine.restore(record)
            let names = try FileManager.default.contentsOfDirectory(atPath: tmp.path + "/T")
            XCTAssertTrue(names.contains("old2"))
            XCTAssertTrue(exists(tmp.appendingPathComponent("T/old1/newer.bin")))
            XCTAssertTrue(try XCTUnwrap(store.deletion(record.id)?.note).contains("1 item"))
            try FileManager.default.removeItem(at: tmp.appendingPathComponent("T"))
        }
    }
}
