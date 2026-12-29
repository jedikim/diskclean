import AppKit
import DiskCleanCore
import Observation
import SwiftUI

enum Tab: CaseIterable, Identifiable {
    case recommend, map, history
    var id: Self { self }
    var title: LocalizedStringKey {
        switch self {
        case .recommend: "Recommendations"
        case .map: "Disk Map"
        case .history: "History"
        }
    }
}

/// One move that is under way or failed
struct Activity: Identifiable {
    enum Phase: Equatable { case waiting, running(String, Double), failed(String) }
    let id = UUID()
    let title: String
    let path: String
    let size: UInt64
    let cancel = CancelFlag()
    var phase: Phase = .waiting
    var isActive: Bool { if case .failed = phase { false } else { true } }
}

/// An item to confirm before moving
struct Review: Identifiable {
    let node: FileNode
    let item: CleanupItem
    var findings: [Finding]?
    var approved: Bool
    var id: ObjectIdentifier { node.id }

    /// Whether this item has to be ticked by hand
    var needsExplicitApproval: Bool {
        item.verdict.category == .important || (findings ?? []).contains { $0.severity == .warning }
    }
}

struct ReviewRequest: Identifiable {
    let id = UUID()
    let method: MoveMethod
    /// Items that can be downloaded again and move without asking
    let easy: [(FileNode, CleanupItem)]
}

struct Notice: Identifiable {
    let id = UUID()
    let text: String
    var undo: [DeletionRecord] = []
}

@MainActor @Observable
final class AppModel {
    // Screen
    var tab: Tab = .recommend
    var focus: FileNode?
    var mapNode: FileNode?
    var notice: Notice?
    var fatalError: String?

    // Scan
    private(set) var result: ScanResult?
    private(set) var candidates: [Candidate] = []
    private(set) var progress: ScanProgress?
    private(set) var space = VolumeSpace.startupDisk()
    private(set) var hasFullAccess = true
    private(set) var previousSizes: [String: UInt64] = [:]
    /// Goes up whenever the tree changes. SwiftUI cannot see changes in FileNode,
    /// so any view that shows the contents or sizes of the tree has to read this too.
    private(set) var revision = 0

    // Selection and moves
    private(set) var selection: [ObjectIdentifier: FileNode] = [:]
    var review: ReviewRequest?
    var reviews: [Review] = []
    private(set) var activities: [Activity] = []
    private(set) var moving: Set<ObjectIdentifier> = []

    // External storage
    private(set) var storage: StorageLocation?
    /// Free space in the storage, or nil while it is not connected
    private(set) var storageFree: UInt64?
    private(set) var isCheckingStorage = false
    private(set) var storageProblem: String?
    var showsStorage = false

    // Records
    var search = "" { didSet { if search != oldValue { reloadHistory() } } }
    private(set) var records: [DeletionRecord] = []
    private(set) var frequent: [FrequentDeletion] = []
    private(set) var scans: [ScanRecord] = []
    private(set) var kept: [MoveMethod: (count: Int, bytes: UInt64)] = [:]
    private(set) var busyRecords: Set<Int64> = []
    /// No new work starts while work left over from last time is being settled.
    private(set) var isRecovering = true

    private let store: HistoryStore?
    private let engine: CleanupEngine?
    private var scanner: DiskScanner?
    private var classifier: Classifier
    private var verdicts: [ObjectIdentifier: Verdict] = [:]
    /// Items moved since this scan. Restoring one puts it back on the map without a new scan.
    private var movedNodes: [Int64: FileNode] = [:]
    /// The storage whose free space is being read right now
    private var measuredStorage: StorageLocation?
    private let trashQueue = AppModel.queue(4)
    private let storageQueue = AppModel.queue(1)

    /// For development: `open DiskClean.app --args -scanPath <folder> -dataDir <folder>` works on a test folder only.
    private let scanPath: String?
    private let home: String
    /// Made-up data for trying out the app and for screenshots: `open DiskClean.app --args -demo map`
    private let sample: SampleData?

    private static func queue(_ width: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = width
        queue.qualityOfService = .userInitiated
        return queue
    }

    convenience init() {
        let options = UserDefaults.standard
        if ProcessInfo.processInfo.arguments.contains("-demo") {
            let sample = SampleData()
            self.init(scanPath: nil, home: sample.home, sample: sample) {
                let store = try HistoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("DiskClean-demo-\(UUID().uuidString)"))
                try sample.fill(store)
                return (store, CleanupEngine(store: store, isDemo: true))
            }
            return
        }
        self.init(scanPath: options.string(forKey: "scanPath")) {
            let store = try options.string(forKey: "dataDir").map { try HistoryStore(directory: URL(fileURLWithPath: $0)) } ?? HistoryStore()
            return (store, CleanupEngine(store: store))
        }
    }

    init(scanPath: String?, home: String = NSHomeDirectory(), sample: SampleData? = nil, open: () throws -> (HistoryStore, CleanupEngine)) {
        self.scanPath = scanPath
        self.home = home
        self.sample = sample
        Display.home = home
        classifier = Classifier(home: home)
        do {
            let (store, engine) = try open()
            let stuck = try engine.interrupted()
            self.store = store
            self.engine = engine
            Task.detached(priority: .userInitiated) { [weak self] in
                _ = try? engine.recoverInterrupted(stuck)
                if sample == nil { _ = try? engine.reconcileTrash() }
                await self?.finishRecovery()
            }
        } catch {
            store = nil
            engine = nil
            isRecovering = false
            fatalError = error.localizedDescription
        }
        measure()
        reloadHistory()
        refreshStorage()
    }

    // MARK: Scan

    var isScanning: Bool { progress != nil }
    var hasActiveMoves: Bool { isRecovering || activities.contains(where: \.isActive) || !busyRecords.isEmpty }

    /// Disk usage the scan could not account for
    var unseen: UInt64 {
        guard let result, scanPath == nil else { return 0 }
        return space.used > result.root.size ? space.used - result.root.size : 0
    }

    /// With `everything`, reads every folder whatever the permission check says. Without permission macOS may ask folder by folder.
    func startScan(everything: Bool = false) {
        guard !isScanning, !hasActiveMoves else { return }
        measure()
                previousSizes = (try? store?.previousSizes()) ?? [:]
        let times = (try? store?.timesDeleted()) ?? [:]
        let classifier = Classifier(home: home, timesDeleted: times)
        if let sample { return finishScan(sample.result, classifier.candidates(in: sample.result.root), classifier, nil) }
        let granted = hasFullAccess
        let scanner = DiskScanner(options: Permissions.scanOptions(fullDiskAccess: granted || everything))
        self.scanner = scanner
        progress = ScanProgress()

        Task {
            while self.scanner === scanner {
                progress = scanner.progress
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        Task.detached(priority: .userInitiated) { [store, scanPath, home] in
            let result = scanPath.map { scanner.scan(path: $0) } ?? scanner.scanStartupDisk()
            var found: [Candidate] = []
            var saveError: String?
            if let result {
                // If some folders were still blocked, do not record the scan as having had full access.
                let blocked = granted ? [] : Permissions.protectedPaths().intersection(result.deniedPaths)
                let fullAccess = granted || (everything && blocked.isEmpty)
                if everything, !blocked.isEmpty {
                    saveError = String(localized: "\(blocked.count) protected folders could not be read. In System Settings, remove DiskClean from the list with −, add it again, then reopen the app")
                }
                let safety = SafetyGuard(locations: ProtectedLocations(home: home))
                found = classifier.candidates(in: result.root).filter {
                    $0.node.bundled != nil || safety.isMovable(path: $0.path, inode: $0.node.inode)
                }
                do {
                    try store?.saveScan(result, space: .startupDisk(), recommended: found.reduce(0) { $0 + $1.node.size }, fullAccess: fullAccess)
                } catch { saveError = error.localizedDescription }
            }
            let finished = found, message = saveError
            await MainActor.run { self.finishScan(result, finished, classifier, message) }
        }
    }

    func cancelScan() { scanner?.cancel() }

    private func finishScan(_ result: ScanResult?, _ found: [Candidate], _ classifier: Classifier, _ saveError: String?) {
        scanner = nil
        progress = nil
        measure()
        guard let result else { return }
        self.classifier = classifier
        self.result = result
        candidates = found
        selection = [:]
        verdicts = [:]
        movedNodes = [:]
        focus = nil
        // Nearly everything worth removing is in the home folder, so start there. The path bar leads up to the whole disk.
        mapNode = result.root.node(at: home) ?? result.root
        revision += 1
        reloadHistory()
        if let saveError { notice = Notice(text: saveError) }
    }

    func verdict(for node: FileNode) -> Verdict {
        if let known = verdicts[node.id] { return known }
        let verdict = classifier.verdict(for: node)
        verdicts[node.id] = verdict
        return verdict
    }

    func title(for node: FileNode) -> String { classifier.title(for: node) }

    /// For views that show the contents of a folder: the list redraws after a move or a restore.
    func children(of node: FileNode) -> [FileNode] {
        _ = revision
        return node.children
    }

    func size(of node: FileNode) -> UInt64 {
        _ = revision
        return node.size
    }

    func canOpen(_ node: FileNode) -> Bool { node.isDirectory && !node.children.isEmpty }

    /// Opens a folder on the map.
    func open(_ node: FileNode) {
        guard canOpen(node) else { focus = node; return }
        mapNode = node
        focus = node
        tab = .map
    }

    /// How much bigger or smaller than in the last scan. nil when there is nothing to compare with.
    func growth(of node: FileNode) -> Int64? {
        guard node.bundled == nil, let before = previousSizes[node.path] else { return nil }
        let change = Int64(clamping: node.size) - Int64(clamping: before)
        return abs(change) >= 10_000_000 ? change : nil
    }

    func recheckAccess() {
        measure()
        followFinder()
        refreshStorage()
    }

    /// Reads the free space and the permission again.
    private func measure() {
        space = sample?.space ?? .startupDisk()
        let access = sample != nil || Permissions.hasFullDiskAccess()
        if access != hasFullAccess { hasFullAccess = access }
    }

    // MARK: External storage

    /// Shows whether the storage is connected now, without connecting to it.
    private func refreshStorage() {
        guard !isCheckingStorage else { return }
        storage = (try? store?.storage()) ?? nil
        guard let storage else { return storageFree = nil }
        if let sample { return storageFree = sample.storageFree }
        // A server that stopped answering can hold this up for minutes, so ask once at a time and not on the threads shared by all tasks.
        guard measuredStorage != storage else { return }
        measuredStorage = storage
        DispatchQueue.global(qos: .utility).async {
            let free = storage.connectedPath().flatMap(VolumeSpace.of)?.free
            Task { @MainActor in
                if self.measuredStorage == storage { self.measuredStorage = nil }
                guard self.storage == storage, !self.isCheckingStorage else { return }
                self.storageFree = free
                if free != nil { self.storageProblem = nil }
            }
        }
    }

    func useStorage(folder: URL) { changeStorage { try StorageLocation(folder: folder) } }

    func useStorage(address: String) { changeStorage { try StorageLocation(folder: StorageLocation.connect(address: address)) } }

    /// Connects to the current storage and tries writing to it.
    func checkStorage() {
        guard let storage else { return }
        changeStorage { storage }
    }

    func forgetStorage() {
        guard !hasActiveMoves, !isCheckingStorage else { return }
        try? engine?.forgetStorage()
        storageProblem = nil
        refreshStorage()
    }

    private func changeStorage(_ find: @escaping @Sendable () throws -> StorageLocation) {
        if sample != nil { return storageProblem = CleanupError.demo.localizedDescription }
        guard let engine, !hasActiveMoves, !isCheckingStorage else { return }
        isCheckingStorage = true
        storageProblem = nil
        Task.detached(priority: .userInitiated) {
            var problem: String?
            do {
                try engine.use(try find())
            } catch CleanupError.cancelled {
                // The user closed the login window.
            } catch { problem = error.localizedDescription }
            let message = problem
            await MainActor.run {
                self.isCheckingStorage = false
                self.storageProblem = message
                self.refreshStorage()
                self.reloadHistory()
            }
        }
    }

    // MARK: Selection

    var selectedSize: UInt64 { selection.values.reduce(0) { $0 + $1.size } }

    /// Whether this item or a folder above it is selected
    func isSelected(_ node: FileNode) -> Bool {
        var current: FileNode? = node
        while let n = current {
            if selection[n.id] != nil { return true }
            current = n.parent
        }
        return false
    }

    func canSelect(_ node: FileNode) -> Bool {
        node.parent != nil && node.state == .ok && !moving.contains(node.id) && verdict(for: node).category != .locked
    }

    func toggle(_ node: FileNode) {
        if selection.removeValue(forKey: node.id) != nil { return }
        guard canSelect(node), !isSelected(node) else { return }
        // Selecting a folder absorbs anything selected inside it.
        selection = selection.filter { !isInside($0.value, node) }
        selection[node.id] = node
    }

    func setSelected(_ nodes: [FileNode], _ on: Bool) {
        for node in nodes where on != (selection[node.id] != nil) { toggle(node) }
    }

    func clearSelection() { selection = [:] }

    private func isInside(_ node: FileNode, _ ancestor: FileNode) -> Bool {
        var current = node.parent
        while let n = current {
            if n === ancestor { return true }
            current = n.parent
        }
        return false
    }

    // MARK: Moving

    /// Moves right away if everything selected can be downloaded again; otherwise opens the review sheet.
    func requestMove(_ method: MoveMethod) {
        guard !isScanning, !isRecovering else { return }
        if method == .storage, storage == nil { showsStorage = true; return }
        let chosen = selection.values.sorted { $0.size > $1.size }.map { ($0, CleanupItem(node: $0, verdict: verdict(for: $0))) }
        guard !chosen.isEmpty else { return }
        let easy = chosen.filter { $0.1.verdict.category == .redownload }
        let hard = chosen.filter { $0.1.verdict.category != .redownload }
        guard !hard.isEmpty else { return move(easy, method) }

        reviews = hard.map { Review(node: $0.0, item: $0.1, findings: $0.1.bundled == nil ? nil : [], approved: $0.1.verdict.recommended && $0.1.verdict.category != .important) }
        let request = ReviewRequest(method: method, easy: easy)
        review = request
        for (node, item) in hard where item.bundled == nil {
            Task.detached(priority: .userInitiated) {
                let findings = ContentInspector().inspect(path: item.path, strict: item.verdict.needsCloseLook)
                await MainActor.run {
                    guard self.review?.id == request.id, let i = self.reviews.firstIndex(where: { $0.id == node.id }) else { return }
                    self.reviews[i].findings = findings
                    if self.reviews[i].needsExplicitApproval { self.reviews[i].approved = false }
                }
            }
        }
    }

    func confirmReview() {
        guard let review else { return }
        let approved = reviews.filter { $0.approved && $0.findings != nil }.map { ($0.node, $0.item) }
        self.review = nil
        reviews = []
        move(review.easy + approved, review.method)
    }

    private func move(_ items: [(FileNode, CleanupItem)], _ method: MoveMethod) {
        guard let engine, !items.isEmpty else { return }
        clearSelection()
        focus = nil
        let batch = MoveBatch(total: items.count, method: method)
        for (node, item) in items {
            let activity = Activity(title: item.name, path: item.path, size: item.size)
            activities.append(activity)
            moving.insert(node.id)
            if method == .trash { detach(node) }

            let id = activity.id, cancel = activity.cancel
            let throttle = Throttle()
            (method == .trash ? trashQueue : storageQueue).addOperation { [weak self] in
                let outcome = Result {
                    try engine.remove(item, method: method, cancel: cancel) { done, step in
                        guard throttle.allow(step) else { return }
                        let fraction = item.size > 0 ? min(1, Double(done) / Double(item.size)) : 0
                        Task { @MainActor in self?.update(id, .running(step.label, fraction)) }
                    }
                }
                Task { @MainActor in self?.finish(node, id, outcome, batch) }
            }
        }
        revision += 1
    }

    private func detach(_ node: FileNode) {
        withAnimation(.easeOut(duration: 0.25)) {
            node.detach()
            candidates.removeAll { $0.node === node || isInside($0.node, node) }
            revision += 1
        }
        if let current = mapNode, current === node || isInside(current, node) { mapNode = node.parent ?? result?.root }
    }

    private func update(_ id: UUID, _ phase: Activity.Phase) {
        guard let i = activities.firstIndex(where: { $0.id == id }) else { return }
        activities[i].phase = phase
    }

    private func finish(_ node: FileNode, _ id: UUID, _ outcome: Result<DeletionRecord, Error>, _ batch: MoveBatch) {
        moving.remove(node.id)
        switch outcome {
        case .success(let record):
            batch.moved.append(record)
            movedNodes[record.id] = node
            activities.removeAll { $0.id == id }
            if batch.method == .storage { detach(node) }
            if let note = record.note { batch.notes.append("\(record.name): \(note)") }
        case .failure(let error):
            switch error as? CleanupError {
            case .missing:
                // Deleted by the user since the scan. Not a failure, so just drop it from the lists.
                batch.gone += 1
                activities.removeAll { $0.id == id }
                if batch.method == .storage { detach(node) }
            case .movedButNotRecorded:
                batch.failed += 1
                update(id, .failed(error.localizedDescription))
                if batch.method == .storage { detach(node) }
            case .cancelled:
                batch.failed += 1
                activities.removeAll { $0.id == id }
                if batch.method == .trash { reattach(node) }
            default:
                batch.failed += 1
                update(id, .failed(error.localizedDescription))
                if batch.method == .trash { reattach(node) }
            }
        }
        batch.left -= 1
        guard batch.left == 0 else { return }
        measure()
        reloadHistory()
        let count = batch.moved.count, bytes = batch.moved.reduce(UInt64(0)) { $0 + $1.size }.sizeText
        var parts: [String] = []
        if count > 0 {
            parts.append(batch.method == .trash ? String(localized: "Moved \(count) items (\(bytes)) to the Trash") : String(localized: "Moved \(count) items (\(bytes)) to external storage"))
            if batch.failed > 0 { parts.append(String(localized: "Could not be moved: \(batch.failed)")) }
        }
        if batch.gone > 0 { parts.append(String(localized: "Already gone and taken off the list: \(batch.gone)")) }
        guard !parts.isEmpty else { return }
        notice = Notice(text: ([parts.joined(separator: ". ")] + batch.notes).joined(separator: "\n"), undo: batch.moved)
    }

    private func reattach(_ node: FileNode) {
        withAnimation(.easeOut(duration: 0.25)) {
            node.reattach()
            let verdict = verdict(for: node)
            if verdict.recommended, !candidates.contains(where: { $0.node === node }) {
                let candidate = Candidate(node: node, path: node.path, verdict: verdict, timesDeleted: 0)
                candidates.insert(candidate, at: candidates.firstIndex { $0.node.size < node.size } ?? candidates.endIndex)
            }
            revision += 1
        }
    }

    func cancelActivity(_ activity: Activity) {
        activity.cancel.cancel()
        if !activity.isActive { activities.removeAll { $0.id == activity.id } }
    }

    // MARK: Records

    private func finishRecovery() {
        isRecovering = false
        reloadHistory()
        if sample != nil { openDemo(UserDefaults.standard.string(forKey: "demo") ?? "") }
    }

    /// Opens one of the screens in the manual: recommend, map, history, storage, setup or review.
    private func openDemo(_ screen: String) {
        guard let screen = ["recommend", "map", "history", "storage", "setup", "review"].first(where: { $0 == screen }) else { return }
        startScan()
        let largest = candidates.first { $0.verdict.category == .redownload }?.node
        switch screen {
        case "map": tab = .map; focus = result?.root.node(at: home + "/Projects/render-lab/renders")
        case "history": tab = .history
        case "storage": showsStorage = true
        case "setup": forgetStorage(); showsStorage = true
        case "review":
            setSelected(candidates.filter { $0.verdict.category != .important }.prefix(6).map(\.node), true)
            requestMove(.storage)
        default:
            focus = largest
            setSelected(candidates.filter { $0.verdict.category == .redownload }.prefix(3).map(\.node), true)
        }
    }

    func reloadHistory() {
        guard let store else { return }
        do {
            records = try store.deletions(search: search)
            frequent = try store.frequent()
            scans = try store.scans()
            let held = try store.held(.trash) + store.held(.storage)
            kept = Dictionary(grouping: held, by: \.method).mapValues { ($0.count, $0.reduce(0) { $0 + $1.size }) }
        } catch { notice = Notice(text: error.localizedDescription) }
    }

    /// Follows what the user emptied or put back in Finder.
    private func followFinder() {
        guard let engine, sample == nil, !hasActiveMoves else { return }
        Task.detached(priority: .utility) {
            guard let changed = try? engine.reconcileTrash(), changed > 0 else { return }
            await MainActor.run { self.reloadHistory() }
        }
    }

    func contents(of record: DeletionRecord) -> [ContentEntry] { (try? store?.contents(of: record.id)) ?? [] }

    func restore(_ targets: [DeletionRecord]) {
        let onMap = targets.allSatisfy { movedNodes[$0.id] != nil }
        run(targets, done: { String(localized: "Put back \($0) items") + (onMap ? "" : ". " + String(localized: "They will appear on the map after the next scan")) }, each: { record in
            if let node = self.movedNodes.removeValue(forKey: record.id) { self.reattach(node) }
        }) { engine, record in try engine.restore(record) }
    }

    /// Cannot be undone, so call this only after the user confirmed on screen.
    func purge(_ targets: [DeletionRecord]) {
        run(targets, done: { String(localized: "Permanently deleted \($0) items") }, each: { self.movedNodes[$0.id] = nil }) { engine, record in try engine.purge(record) }
    }

    func heldRecords(_ method: MoveMethod) -> [DeletionRecord] {
        (try? store?.held(method)) ?? []
    }

    private func run(_ targets: [DeletionRecord], done: @escaping (Int) -> String, each: @escaping @MainActor (DeletionRecord) -> Void, _ body: @escaping @Sendable (CleanupEngine, DeletionRecord) throws -> Void) {
        guard let engine, !isRecovering else { return }
        let targets = targets.filter { $0.state == .moved && !busyRecords.contains($0.id) }
        guard !targets.isEmpty else { return }
        busyRecords.formUnion(targets.map(\.id))
        notice = nil
        Task.detached(priority: .userInitiated) {
            var succeeded = 0
            var problem: String?
            for record in targets {
                do {
                    try body(engine, record)
                    succeeded += 1
                    await each(record)
                } catch { problem = problem ?? "\(record.name): \(error.localizedDescription)" }
                await MainActor.run { _ = self.busyRecords.remove(record.id); self.reloadHistory(); self.measure() }
            }
            let count = succeeded, message = problem
            await MainActor.run {
                let summary = count > 0 ? done(count) : nil
                self.notice = Notice(text: [summary, message].compactMap(\.self).joined(separator: "\n"))
            }
        }
    }

    // MARK: Finder

    func reveal(_ path: String) {
        // Even checking can hang when a server does not answer, so keep it off the main thread.
        Task.detached(priority: .userInitiated) {
            let target = FileManager.default.fileExists(atPath: path) ? path : (path as NSString).deletingLastPathComponent
            await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target)]) }
        }
    }

    func openAccessSettings() { NSWorkspace.shared.open(Permissions.settingsURL) }
}

/// What paths on screen are shortened against
@MainActor enum Display {
    static var home = NSHomeDirectory()
}

enum Manual {
    static var url: URL {
        URL(string: "https://jedikim.github.io/diskclean/" + (Bundle.main.preferredLocalizations.first == "ko" ? "ko/" : ""))!
    }
    static var storage: URL { URL(string: url.absoluteString + "#storage")! }
}

@MainActor
private final class MoveBatch {
    let method: MoveMethod
    var left: Int
    var failed = 0
    var gone = 0
    var notes: [String] = []
    var moved: [DeletionRecord] = []
    init(total: Int, method: MoveMethod) { left = total; self.method = method }
}

/// Reports progress to the screen only a few times a second.
private final class Throttle: @unchecked Sendable {
    private var last = Date.distantPast
    private var step: MoveStep?
    func allow(_ step: MoveStep) -> Bool {
        let now = Date()
        guard step != self.step || now.timeIntervalSince(last) > 0.15 else { return false }
        self.step = step
        last = now
        return true
    }
}
