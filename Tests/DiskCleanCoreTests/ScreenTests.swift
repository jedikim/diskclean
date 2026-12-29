import AppKit
import SwiftUI
import XCTest
@testable import DiskClean
@testable import DiskCleanCore

/// Draws the real screens in an invisible window and checks that the list on the left follows every move. Uses a stand-in Trash and storage.
@MainActor
final class ScreenTests: TempDirTestCase {
    private var model: AppModel!
    private var windows: [NSWindow] = []

    private func start() async throws {
        // Only re-downloadable items, which move without the review sheet.
        for (i, name) in ["a", "b", "c", "d"].enumerated() { try file("home/Downloads/\(name).pkg", bytes: (9 - i) << 20) }
        for name in ["web", "app"] {
            try file("home/\(name)/package.json")
            try file("home/\(name)/node_modules/a.bin", bytes: 60 << 20)
        }
        let home = tmp.path + "/home", db = tmp.appendingPathComponent("db")
        let trash = TrashMover(folder: try dir("trash")), storage = ArchiveMover(folder: try dir("storage").path)
        model = AppModel(scanPath: home, home: home) {
            let store = try HistoryStore(directory: db)
            try store.setStorage(StorageLocation(volume: .drive(uuid: "A"), volumeName: "Backup"))
            return (store, CleanupEngine(store: store, trash: trash, locations: ProtectedLocations(home: home, appSupport: db.path), connect: { _ in storage }))
        }
        try await until("ready") { !self.model.isRecovering }
        model.startScan()
        try await until("scan") { self.model.result != nil && !self.model.isScanning }
    }

    private func until(_ what: String, seconds: Double = 10, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func show(_ view: some View) -> NSView {
        let host = NSHostingView(rootView: view.environment(model).frame(width: 1100, height: 700))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        windows.append(window)
        return host
    }

    /// Rows really drawn in the list on the left
    private func rows(_ view: NSView) -> Int {
        view.layoutSubtreeIfNeeded()
        var stack = [view]
        while let next = stack.popLast() {
            if let table = next as? NSTableView { return table.numberOfRows }
            stack += next.subviews
        }
        return 0
    }

    private func move(_ rels: [String], _ method: MoveMethod) async throws {
        for rel in rels { model.toggle(try XCTUnwrap(model.result?.root.node(at: tmp.path + "/home/" + rel), rel)) }
        XCTAssertEqual(model.selection.count, rels.count)
        model.requestMove(method)
        XCTAssertNil(model.review)
        try await until("move") { !self.model.hasActiveMoves }
        for rel in rels { XCTAssertFalse(exists(tmp.appendingPathComponent("home/" + rel)), rel) }
    }

    func testMovedItemsLeaveTheMapList() async throws {
        try await start()
        model.open(try XCTUnwrap(model.result?.root.node(at: tmp.path + "/home/Downloads")))
        let view = show(RootView())
        try await until("list") { self.rows(view) == 4 }
        try await move(["a.pkg", "b.pkg"].map { "Downloads/" + $0 }, .trash)
        try await until("two rows sent to the Trash disappear") { self.rows(view) == 2 }
        try await move(["Downloads/c.pkg"], .storage)
        try await until("the row sent to storage disappears") { self.rows(view) == 1 }
        model.restore(model.records.filter { $0.method == .trash })
        try await until("restored rows come back") { self.rows(view) == 3 }
    }

    func testMovedItemsLeaveTheRecommendList() async throws {
        try await start()
        let view = show(RootView())
        XCTAssertEqual(model.candidates.count, 2)
        try await until("list") { self.rows(view) >= 2 }
        let shown = rows(view)
        try await move(["web/node_modules"], .trash)
        try await until("the moved row disappears") { self.rows(view) == shown - 1 }
        try await move(["app/node_modules"], .storage)
        try await until("turns into the empty message") { self.rows(view) == 0 }
    }
}
