import Foundation

/// A made-up disk for trying out the app and taking screenshots. None of these files exist, and nothing on the real disk is read or moved.
public struct SampleData: Sendable {
    public let home = "/Users/demo"
    public let space = VolumeSpace(total: 494_000_000_000, free: 61_300_000_000)
    public let storageFree: UInt64 = 1_420_000_000_000
    public let result: ScanResult

    public init() {
        let day: Int64 = 86_400, now = Int64(Date().timeIntervalSince1970)

        func folder(_ name: String, _ marks: Markers = [], _ children: [FileNode]) -> FileNode {
            let node = FileNode(name: name, isDirectory: true, parent: nil)
            node.markers = marks
            node.subMarkers = marks
            for child in children {
                child.parentRef = node
                node.size += child.size
                node.files += child.files
                node.kinds += child.kinds
                node.newest = max(node.newest, child.newest)
                node.subMarkers.formUnion(child.subMarkers)
            }
            node.children = children.sorted { $0.size > $1.size }
            return node
        }
        /// A folder or file shown as one block, with its size in MB, number of files, age in days and mix of kinds
        func block(_ name: String, _ megabytes: Double, _ files: UInt64 = 1, days: Int64 = 40, marks: Markers = [], isFile: Bool = false, _ kinds: [FileKind: Double] = [:]) -> FileNode {
            let node = FileNode(name: name, isDirectory: !isFile, parent: nil)
            node.size = UInt64(megabytes * 1e6)
            node.files = files
            node.newest = now - days * day
            node.markers = marks
            node.subMarkers = marks
            let mix = isFile && kinds.isEmpty ? [FileKind.of(name: name): 1] : kinds.isEmpty ? [.other: 1] : kinds
            for (kind, share) in mix { node.kinds[kind] = UInt64(Double(node.size) * share) }
            return node
        }
        func file(_ name: String, _ megabytes: Double, days: Int64 = 40) -> FileNode { block(name, megabytes, days: days, isFile: true) }
        let code: [FileKind: Double] = [.code: 0.82, .binary: 0.1, .other: 0.08]

        let temporary = block(DiskScanner.bundleName, 5_240, 8_412, days: 12, [.other: 0.6, .code: 0.25, .image: 0.15])
        temporary.bundled = ["build-1f3a", "npm-9c21", "pytest-of-demo", "render-cache", "swift-generated", "tmp-export"]

        let user = folder("demo", [], [
            folder("Projects", [], [
                folder("web-shop", [.git, .packageJSON], [block("node_modules", 6_800, 184_220, days: 9, code), block(".next", 2_900, 3_120, days: 9, code), block(".git", 640, 2_210, days: 9), block("src", 86, 1_240, days: 3, [.code: 1])]),
                folder("photo-app", [.git, .swiftPM], [block(".build", 9_300, 21_040, days: 6, [.binary: 0.9, .code: 0.1]), block("Assets", 1_250, 410, days: 6, [.image: 1])]),
                folder("render-lab", [.git, .cargo], [block("target", 12_400, 38_700, days: 20, marks: .cacheDirTag, [.binary: 0.95, .code: 0.05]), block("renders", 7_600, 2_960, days: 34, [.image: 0.7, .video: 0.3])]),
            ]),
            folder("Library", [], [
                folder("Developer", [], [
                    folder("Xcode", [], [block("DerivedData", 18_600, 210_400, days: 2, [.binary: 0.8, .code: 0.2]), block("Archives", 4_100, 1_020, days: 90, [.binary: 1])]),
                    folder("CoreSimulator", [], [block("Devices", 21_300, 98_300, days: 5, [.binary: 0.7, .other: 0.3])]),
                ]),
                folder("Caches", [], [block("com.example.browser", 3_700, 40_210, days: 1), block("com.example.music", 2_300, 5_020, days: 1, [.audio: 1])]),
                block("Application Support", 32_800, 120_300, days: 1, [.database: 0.4, .other: 0.6]),
                block("Containers", 19_400, 80_100, days: 1),
            ]),
            folder(".cache", [], [folder("huggingface", [], [block("hub", 24_500, 340, days: 60, [.model: 1])]), block("uv", 4_300, 90_100, days: 15, code)]),
            folder(".ollama", [], [block("models", 14_200, 28, days: 45, [.model: 1])]),
            folder("Downloads", [], [file("holiday-photos.zip", 6_300, days: 210), file("editor-installer.pkg", 1_150, days: 130), file("lecture-recording.mp4", 3_800, days: 160)]),
            folder("Movies", [], [file("wedding-4k.mov", 38_200, days: 400), file("trip-2025.mov", 17_600, days: 300)]),
            block("Pictures", 41_000, 18_400, days: 4, [.image: 0.9, .video: 0.1]),
            block("Documents", 8_700, 6_120, days: 1, [.document: 0.8, .image: 0.2]),
        ])
        let root = folder("/", [], [
            folder("Users", [], [user]),
            block("Applications", 28_900, 310_000, days: 20, [.binary: 0.8, .image: 0.2]),
            folder("private", [], [folder("tmp", [], [temporary])]),
            folder("opt", [], [block("homebrew", 9_800, 160_000, days: 10, [.binary: 0.7, .code: 0.3])]),
        ])
        result = ScanResult(root: root, startedAt: Date().addingTimeInterval(-52), finishedAt: Date(), files: root.files, directories: 214_300,
                            deniedPaths: [], deniedCount: 0, skippedForPermission: [])
    }

    /// Records to look at in the history
    public func fill(_ store: HistoryStore) throws {
        let storage = StorageLocation(volume: .share(address: "smb://nas.local/backup"), volumeName: "backup")
        try store.setStorage(storage)
        try store.saveScan(result, space: space, recommended: 118_000_000_000, fullAccess: true)
        let classifier = Classifier(home: home)
        func add(_ path: String, _ method: MoveMethod, _ state: DeletionState) throws {
            guard let node = result.root.node(at: home + path) else { return }
            let item = CleanupItem(node: node, verdict: classifier.verdict(for: node))
            let id = try store.begin(DeletionDraft(
                path: item.path, name: item.name, isDirectory: item.isDirectory, size: item.size, files: item.files, kinds: item.kinds,
                category: item.verdict.category, ruleID: item.verdict.ruleID, reason: item.verdict.reason, method: method, inode: 1,
                contents: item.contents, storage: method == .storage ? storage : nil))
            let place = method == .trash ? home + "/.Trash/" + item.name : "/Volumes/backup/\(StorageLocation.folderName)/2026-01-15/101500-\(item.name)" + (item.isDirectory ? ".tar" : "")
            try store.finish(id, destination: place, inode: 1)
            if state != .moved { try store.setState(id, state) }
        }
        try add("/Library/Developer/Xcode/DerivedData", .trash, .purged)
        try add("/Projects/web-shop/node_modules", .trash, .purged)
        try add("/Library/Developer/Xcode/DerivedData", .trash, .purged)
        try add("/Movies/trip-2025.mov", .storage, .moved)
        try add("/Projects/render-lab/renders", .storage, .moved)
        try add("/Downloads/editor-installer.pkg", .trash, .restored)
        try add("/Library/Caches/com.example.music", .trash, .moved)
    }
}
