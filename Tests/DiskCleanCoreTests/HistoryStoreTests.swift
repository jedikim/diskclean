import XCTest
@testable import DiskCleanCore

final class HistoryStoreTests: TempDirTestCase {
    private func store() throws -> HistoryStore { try HistoryStore(directory: tmp.appendingPathComponent("db")) }

    private func draft(_ path: String, size: UInt64 = 100, bundle: Bool = false) -> DeletionDraft {
        var kinds = KindSizes()
        kinds[.image] = 8192
        return DeletionDraft(path: path, name: (path as NSString).lastPathComponent, isDirectory: true, size: size, files: 3,
                             kinds: kinds, category: .generated, ruleID: "test-folder", reason: "why", method: .trash,
                             inode: .max - 5, isBundle: bundle, contents: [ContentEntry(path: "안/깊은 파일.png", size: 60)])
    }

    func testRoundTripAndReopen() throws {
        do {
            let s = try store()
            let id = try s.begin(draft("/a/한글 '폴더\"%_"))
            XCTAssertEqual(try s.deletion(id)?.state, .pending)
            try s.finish(id, destination: "/Trash/x", inode: 77, sha256: "abc")
        }
        let s = try store()
        let record = try XCTUnwrap(s.deletions().first)
        XCTAssertEqual(record.path, "/a/한글 '폴더\"%_")
        XCTAssertEqual(record.state, .moved)
        XCTAssertEqual(record.destination, "/Trash/x")
        XCTAssertEqual(record.inode, 77)
        XCTAssertEqual(record.kinds[.image], 8192)
        XCTAssertEqual(try s.contents(of: record.id), [ContentEntry(path: "안/깊은 파일.png", size: 60)])
    }

    func testSearchMatchesPathAndContentsLiterally() throws {
        let s = try store()
        _ = try s.begin(draft("/a/one_100%")); _ = try s.begin(draft("/a/oneX100"))
        XCTAssertEqual(try s.deletions(search: "one_100%").count, 1)
        XCTAssertEqual(try s.deletions(search: "깊은 파일").count, 2)
        XCTAssertEqual(try s.deletions(search: "nothing").count, 0)
        XCTAssertEqual(try s.deletions(search: "").count, 2)
    }

    func testTimesDeletedIgnoresFailedAndRestored() throws {
        let s = try store()
        for state in [DeletionState.moved, .purged, .restored, .failed] {
            try s.setState(try s.begin(draft("/a/x", size: 50)), state)
        }
        try s.setState(try s.begin(draft("/a/y")), .moved)
        XCTAssertEqual(try s.timesDeleted(), ["/a/x": 2, "/a/y": 1])
        let frequent = try s.frequent()
        XCTAssertEqual(frequent.map(\.path), ["/a/x"])
        XCTAssertEqual(frequent.first?.bytes, 100)
    }

    func testSearchFindsKoreanNamesInEitherUnicodeForm() throws {
        let s = try store()
        _ = try s.begin(draft("/a/" + "여행 사진".decomposedStringWithCanonicalMapping))
        _ = try s.begin(draft("/a/" + "여행 영상".precomposedStringWithCanonicalMapping))
        XCTAssertEqual(try s.deletions(search: "여행".precomposedStringWithCanonicalMapping).count, 2)
        XCTAssertEqual(try s.deletions(search: "여행".decomposedStringWithCanonicalMapping).count, 2)
    }

    /// Keeps using a database made by the first version.
    func testOpensDatabaseFromFirstVersion() throws {
        let folder = try dir("old")
        try run("/usr/bin/sqlite3", [folder.path + "/history.sqlite", """
            CREATE TABLE deletions(id INTEGER PRIMARY KEY, path TEXT NOT NULL, name TEXT NOT NULL, is_dir INTEGER NOT NULL, size INTEGER NOT NULL,
              files INTEGER NOT NULL, kinds TEXT NOT NULL, category TEXT NOT NULL, rule_id TEXT NOT NULL, reason TEXT NOT NULL,
              method TEXT NOT NULL, state TEXT NOT NULL, destination TEXT, sha256 TEXT, inode INTEGER NOT NULL,
              is_bundle INTEGER NOT NULL, note TEXT, created REAL NOT NULL, updated REAL NOT NULL);
            INSERT INTO deletions VALUES(1,'/a/x','x',1,5,1,'{}','redownload','r','why','trash','moved','/t/x',NULL,9,0,NULL,1,1);
            """])
        for _ in 0..<2 {
            let s = try HistoryStore(directory: folder)
            XCTAssertEqual(try s.deletions().map(\.path), ["/a/x"])
            XCTAssertNil(try s.deletion(1)?.staging)
        }
    }

    func testScanSizesCompareWithPreviousScan() throws {
        let s = try store()
        try file("big/a.bin", bytes: 60_000_000)
        let result = try XCTUnwrap(DiskScanner().scan(path: tmp.path))
        XCTAssertEqual(try s.previousSizes(), [:])
        try s.saveScan(result, space: VolumeSpace(total: 100, free: 10), recommended: 5, fullAccess: true)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(s.previousSizes()[tmp.path + "/big"]), 60_000_000)
        let scan = try XCTUnwrap(s.scans().first)
        XCTAssertEqual(scan.diskFree, 10)
        XCTAssertEqual(scan.recommended, 5)
        XCTAssertTrue(scan.fullAccess)
    }

    func testSecondCopyOfTheAppCannotOpenTheSameRecords() throws {
        let first = try store()
        XCTAssertThrowsError(try store()) { XCTAssertTrue($0.localizedDescription.contains("already open")) }
        _ = try first.begin(draft("/a/x"))
    }

    func testConcurrentWritesAreAllKept() throws {
        let s = try store()
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            if let id = try? s.begin(draft("/c/\(i)")) { try? s.setState(id, .moved) }
        }
        XCTAssertEqual(try s.timesDeleted().count, 100)
    }
}
