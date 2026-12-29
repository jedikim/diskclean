import CDirScan
import XCTest
@testable import DiskCleanCore

final class ScannerTests: TempDirTestCase {
    private func scan(_ configure: (inout ScanOptions) -> Void = { _ in }) throws -> ScanResult {
        var options = ScanOptions()
        options.bigFile = 100_000
        options.smallDirectory = 0
        configure(&options)
        return try XCTUnwrap(DiskScanner(options: options).scan(path: tmp.path))
    }

    func testTotalMatchesDu() throws {
        for i in 0..<30 { try file("a/b\(i % 5)/f\(i).txt", bytes: 5_000 * (i + 1)) }
        try file("한글 폴더/사진 📷.jpg", bytes: 300_000)
        try file("a/new\nline.mp4", bytes: 200_000)
        let result = try scan()
        let du = try XCTUnwrap(UInt64(run("/usr/bin/du", ["-sk", tmp.path]).split(separator: "\t")[0]))
        XCTAssertEqual(result.root.size / 1024, du)
        XCTAssertEqual(result.files, 32)
        XCTAssertEqual(result.root.files, 32)
        XCTAssertNotNil(result.root.node(at: tmp.path + "/한글 폴더/사진 📷.jpg"))
        XCTAssertNotNil(result.root.node(at: tmp.path + "/a/new\nline.mp4"))
    }

    func testKindsRollUpToParent() throws {
        try file("media/a.png", bytes: 40_960)
        try file("media/deep/b.mp4", bytes: 122_880)
        let kinds = try scan().root.kinds
        XCTAssertEqual(kinds[.image], 40_960)
        XCTAssertEqual(kinds[.video], 122_880)
        XCTAssertEqual(kinds.shares.first?.kind, .video)
        XCTAssertEqual(kinds.shares.map(\.share).reduce(0, +), 1, accuracy: 0.0001)
    }

    func testHardLinkCountedOnce() throws {
        let original = try file("one.bin", bytes: 500_000)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: original, to: tmp.appendingPathComponent("sub/two.bin"))
        let result = try scan()
        XCTAssertLessThan(result.root.size, 600_000)
        XCTAssertGreaterThanOrEqual(result.root.size, 500_000)
        XCTAssertEqual(result.files, 1)
        XCTAssertEqual(result.root.files, 1)
    }

    func testDoesNotFollowSymlinks() throws {
        try file("real/big.bin", bytes: 400_000)
        try FileManager.default.createSymbolicLink(
            at: tmp.appendingPathComponent("link"), withDestinationURL: tmp.appendingPathComponent("real"))
        try FileManager.default.createSymbolicLink(
            at: tmp.appendingPathComponent("real/loop"), withDestinationURL: tmp)
        XCTAssertLessThan(try scan().root.size, 500_000)
    }

    func testUnreadableDirectoryIsReported() throws {
        try file("locked/x.bin", bytes: 50_000)
        try run("/bin/chmod", ["000", tmp.appendingPathComponent("locked").path])
        let result = try scan()
        XCTAssertEqual(result.deniedPaths, [tmp.path + "/locked"])
        XCTAssertEqual(result.root.unreadable, 1)
        XCTAssertEqual(result.root.child(named: "locked")?.state, .denied)
    }

    func testPermissionSkipsAreNotOpenedButShown() throws {
        try file("private/x.bin", bytes: 500_000)
        let path = tmp.path + "/private"
        let result = try scan { $0.permissionSkips = [path]; $0.smallDirectory = 1 << 20 }
        XCTAssertEqual(result.skippedForPermission, [path])
        XCTAssertEqual(result.root.child(named: "private")?.state, .needsPermission)
        XCTAssertEqual(result.root.size, 0)
    }

    func testUnreadableFolderStaysVisibleEvenWhenSmall() throws {
        try file("Documents/x.bin", bytes: 5_000); try file("big.bin", bytes: 2_000_000)
        try run("/bin/chmod", ["000", tmp.path + "/Documents"])
        let root = try scan { $0.smallDirectory = 1 << 20 }.root
        XCTAssertEqual(root.child(named: "Documents")?.state, .denied)
    }

    func testSmallDirectoriesFoldIntoParentWithoutLosingSize() throws {
        try file("tiny/a.txt", bytes: 5_000)
        try file("big/a.bin", bytes: 2_000_000)
        let root = try scan { $0.smallDirectory = 1 << 20 }.root
        XCTAssertEqual(root.children.map(\.name), ["big"])
        XCTAssertGreaterThan(root.smallItemsSize, 0)
    }

    func testDetachAndReattachKeepTotals() throws {
        try file("a/x.bin", bytes: 300_000)
        try file("b/y.bin", bytes: 200_000)
        let root = try scan().root
        let before = (root.size, root.files, root.kinds)
        let node = try XCTUnwrap(root.node(at: tmp.path + "/a"))
        node.detach()
        XCTAssertEqual(root.size, before.0 - node.size)
        XCTAssertNil(root.child(named: "a"))
        node.reattach()
        XCTAssertEqual(root.size, before.0)
        XCTAssertEqual(root.files, before.1)
        XCTAssertEqual(root.kinds, before.2)
        XCTAssertEqual(root.children.map(\.name), ["a", "b"])
    }

    func testChangingDetachedFolderDoesNotTouchTheRest() throws {
        try file("a/in/x.bin", bytes: 300_000); try file("b.bin", bytes: 200_000)
        let root = try scan().root
        let total = root.size
        let a = try XCTUnwrap(root.node(at: tmp.path + "/a")), inner = try XCTUnwrap(root.node(at: tmp.path + "/a/in"))
        inner.detach(); a.detach()
        let left = root.size
        inner.reattach()
        XCTAssertEqual(root.size, left)
        a.reattach()
        XCTAssertEqual(root.size, total)
    }

    func testOldTemporaryItemsAreBundled() throws {
        try file("T/old-dir/deep/a.bin", bytes: 30_000); try file("T/old.log", bytes: 5_000)
        try file("T/fresh.txt"); try file("T/old-but-active/new.txt")
        try run("/usr/bin/touch", ["-t", "202001010000", "T/old-dir/deep/a.bin", "T/old-dir/deep", "T/old-dir", "T/old.log", "T/old-but-active"]
            .map { $0.hasPrefix("T/") ? tmp.path + "/" + $0 : $0 })
        let result = try scan { $0.temporaryParents = [self.tmp.path + "/T"] }
        let parent = try XCTUnwrap(result.root.child(named: "T"))
        let bundle = try XCTUnwrap(parent.child(named: DiskScanner.bundleName))
        XCTAssertEqual(bundle.bundled?.sorted(), ["old-dir", "old.log"])
        XCTAssertEqual(bundle.files, 2)
        XCTAssertGreaterThanOrEqual(bundle.size, 35_000)
        XCTAssertNotNil(parent.child(named: "old-but-active"))
        XCTAssertGreaterThanOrEqual(parent.size, bundle.size)
    }

    func testCancelReturnsNil() throws {
        let scanner = DiskScanner()
        scanner.cancel()
        XCTAssertNil(scanner.scan(path: tmp.path))
    }

    func testEveryKnownExtensionIsFound() {
        // Binary search misses entries if the table is not sorted.
        let samples: [(String, FileKind)] = [
            ("a.7z", .archive), ("a.zst", .archive), ("A.JPG", .image), ("m.safetensors", .model),
            ("m.gguf", .model), ("d.hwp", .document), ("d.docx", .document), ("x.sqlite3", .database),
            ("v.webm", .video), ("s.flac", .audio), ("c.swift", .code), ("l.dylib", .binary),
            ("t.tar", .archive), ("p.pages", .document), ("i.webp", .image), ("k.key", .document),
            ("noext", .other), (".hidden", .other), ("x.unknownverylongext", .other),
        ]
        for (name, kind) in samples { XCTAssertEqual(FileKind.of(name: name), kind, name) }
        XCTAssertEqual(FileKind.allCases.count, Int(DS_KIND_COUNT))
    }

    func testExtensionTableIsSorted() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("../../Sources/CDirScan/CDirScan.c"), encoding: .utf8)
        let table = source.components(separatedBy: "EXTS[] = {")[1].components(separatedBy: "};")[0]
        let exts = table.matches(of: #/\{"([a-z0-9]+)"/#).map { String($0.1) }
        XCTAssertGreaterThan(exts.count, 100)
        XCTAssertEqual(exts, exts.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) })
    }
}
