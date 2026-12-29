import CDirScan
import Foundation

/// One item to move. Detached from the scan tree, so it can be handed to the background.
public struct CleanupItem: Sendable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: UInt64
    public let files: UInt64
    public let kinds: KindSizes
    public let inode: UInt64
    public let verdict: Verdict
    public let bundled: [String]?
    public let contents: [ContentEntry]

    public init(node: FileNode, verdict: Verdict) {
        path = node.path
        name = node.displayName
        isDirectory = node.isDirectory
        size = node.size
        files = node.files
        kinds = node.kinds
        inode = node.inode
        self.verdict = verdict
        bundled = node.bundled
        contents = Self.largest(in: node)
    }

    /// The contents kept in the record: the 300 largest.
    private static func largest(in node: FileNode, limit: Int = 300) -> [ContentEntry] {
        if let names = node.bundled { return names.prefix(limit).map { ContentEntry(path: $0, size: 0) } }
        var entries: [ContentEntry] = []
        func collect(_ node: FileNode, prefix: String) {
            for child in node.children {
                entries.append(ContentEntry(path: prefix + child.name + (child.isDirectory ? "/" : ""), size: child.size))
                collect(child, prefix: prefix + child.name + "/")
            }
        }
        collect(node, prefix: "")
        return Array(entries.sorted { $0.size > $1.size }.prefix(limit))
    }
}

/// Ties checking, moving and recording into one order. Each item fails on its own without affecting the others.
public final class CleanupEngine: @unchecked Sendable {
    public let store: HistoryStore
    private let trash: TrashMover
    private let connect: (StorageLocation) throws -> ArchiveMover
    private let connected: (StorageLocation) -> ArchiveMover?
    private let guardian: SafetyGuard
    private let isDemo: Bool

    /// `connect` may ask for a login. `connected` only returns storage that is connected already.
    /// With `isDemo`, the records can be read but nothing is ever moved, deleted or connected.
    public init(store: HistoryStore, trash: TrashMover = TrashMover(), locations: ProtectedLocations = ProtectedLocations(), isDemo: Bool = false,
                connect: @escaping (StorageLocation) throws -> ArchiveMover = { ArchiveMover(folder: try $0.connect()) },
                connected: @escaping (StorageLocation) -> ArchiveMover? = { $0.connectedPath().map(ArchiveMover.init(folder:)) }) {
        self.store = store
        self.trash = trash
        self.isDemo = isDemo
        self.connect = connect
        self.connected = connected
        self.guardian = SafetyGuard(locations: locations)
    }

    private func refuseInDemo() throws { if isDemo { throw CleanupError.demo } }

    // MARK: External storage

    /// Uses this folder for new archives from now on, once writing to it has been tried out.
    /// Earlier records remember their own storage, so their archives can still be restored.
    @discardableResult
    public func use(_ location: StorageLocation) throws -> VolumeSpace {
        try refuseInDemo()
        let space = try connect(location).probe()
        try store.setStorage(location)
        try findArchives(connected: connected)
        return space
    }

    /// Stops offering external storage. Nothing in it is deleted.
    public func forgetStorage() throws { try store.setStorage(nil) }

    /// Ties archives to the current storage if they are there and not where their record says. This happens when the folder was renamed
    /// or the server has a new address, and for records of the first version, which do not say where they went.
    private func findArchives(connected: (StorageLocation) -> ArchiveMover?) throws {
        guard let current = try store.storage() else { return }
        // The archives may also be in a folder above the chosen one.
        var places = [current]
        while let last = places.last, !last.subfolder.isEmpty {
            places.append(StorageLocation(volume: last.volume, volumeName: last.volumeName, subfolder: (last.subfolder as NSString).deletingLastPathComponent))
        }
        let movers = places.compactMap { place in connected(place).map { (place, $0) } }
        guard !movers.isEmpty else { return }
        for record in try store.held(.storage) where record.storage != current {
            guard let destination = record.destination, record.storage.flatMap(connected)?.presence(destination) != .present,
                  let (place, _) = movers.first(where: { $0.1.presence(destination) == .present }) else { continue }
            try store.setStorage(place, of: record.id)
        }
    }

    private func mover(for location: StorageLocation?) throws -> ArchiveMover {
        guard let location = try location ?? store.storage() else { throw CleanupError.storageNotSet }
        return try connect(location)
    }

    // MARK: Moving

    static let stagingPrefix = ".diskclean-moving-"
    /// Lets tests step in right after the original is renamed
    var afterStaging: (String) -> Void = { _ in }

    @discardableResult
    public func remove(_ item: CleanupItem, method: MoveMethod, cancel: CancelFlag = CancelFlag(),
                       progress: @escaping ArchiveMover.Progress = { _, _ in }) throws -> DeletionRecord {
        try refuseInDemo()
        try cancel.check()
        if item.bundled == nil { try guardian.check(path: item.path, inode: item.inode) }
        let location = method == .storage ? try store.storage() : nil
        let mover = method == .storage ? try mover(for: location) : nil

        let id = try store.begin(DeletionDraft(
            path: item.path, name: item.name, isDirectory: item.isDirectory, size: item.size, files: item.files,
            kinds: item.kinds, category: item.verdict.category, ruleID: item.verdict.ruleID, reason: item.verdict.reason,
            method: method, inode: item.inode, isBundle: item.bundled != nil, contents: item.contents, storage: location))
        var staged: TemporaryBundle?
        /// Where the item is once the original has left its place. From then on it is not recorded as failed but stays pending until the next launch settles it.
        var arrived: String?
        do {
            var source = item.path
            var inode = item.inode
            if let names = item.bundled {
                let bundle = TemporaryBundle(in: (item.path as NSString).deletingLastPathComponent)
                // Record the place before gathering, so that the next launch can put everything back if this one is cut short.
                try store.setStaging(id, bundle.folder)
                staged = bundle
                try bundle.stage(names: names)
                source = bundle.folder
                inode = try FileIdentity.read(source).0.inode
                try store.setStaging(id, bundle.folder, inode: inode)
            }
            if let mover {
                if let who = OpenPaths.snapshot().writer(under: source) { throw CleanupError.inUse(who) }
                let archive = try mover.archive(source, inode: inode, size: item.size, cancel: cancel, progress: progress)
                progress(item.size, .removing)
                let staging = try hideOriginal(source, archive: archive, mover: mover, id: id, isBundle: staged != nil)
                arrived = archive.path
                let code = ds_remove_tree(staging)
                let leftover = code == 0 ? nil : String(localized: "Everything is archived, but part of the original could not be deleted (\(String(cString: strerror(code)))). What is left is at: \(staging)")
                let notes = [archive.note, leftover].compactMap(\.self).joined(separator: ". ")
                try store.finish(id, destination: archive.path, inode: inode, sha256: archive.sha256, note: notes.isEmpty ? nil : notes)
            } else {
                if staged != nil { try store.setPhase(id, .trashing) }
                let destination = try trash.move(source)
                arrived = destination
                try store.finish(id, destination: destination, inode: inode)
            }
        } catch {
            if let arrived { throw CleanupError.movedButNotRecorded(arrived) }
            var note = error.localizedDescription
            if let staged, FileIdentity.exists(staged.folder), staged.unstage() > 0 {
                note += ". " + String(localized: "Some temporary items are still in \(staged.folder)")
            }
            try? store.setState(id, .failed, note: note)
            throw error
        }
        guard let record = try store.deletion(id) else { throw CleanupError.missing }
        return record
    }

    /// Prepares to delete an original that has a verified copy. Renames it so that nothing new can open it, compares one last time
    /// and puts it back if anything differs. Returns where the original is, ready to be deleted.
    private func hideOriginal(_ source: String, archive: StoredArchive, mover: ArchiveMover, id: Int64, isBundle: Bool) throws -> String {
        let staging = isBundle ? source
            : (source as NSString).deletingLastPathComponent + "/" + Self.stagingPrefix + UUID().uuidString
        var hidden = false
        do {
            try store.recordCopy(id, destination: archive.path, sha256: archive.sha256, staging: staging)
            if !isBundle {
                // Renaming alters the change time of the top item, so look once more right before.
                if try !FileIdentity.read(source).0.isDirectory, try TreeFacts.read(source) != archive.source { throw CleanupError.changed }
                guard renamex_np(source, staging, UInt32(RENAME_EXCL)) == 0 else { throw CleanupError.system("Renaming the original", errno) }
                hidden = true
            }
            afterStaging(staging)
            // A program that already has it open can keep writing after the rename, so check for that too.
            if let who = OpenPaths.snapshot().writer(under: staging) { throw CleanupError.inUse(who) }
            guard try TreeFacts.read(staging).sameContents(as: archive.source) else { throw CleanupError.changed }
            try store.setPhase(id, .deleting)
            return staging
        } catch {
            if hidden, renamex_np(staging, source, UInt32(RENAME_EXCL)) != 0 {
                // Delete neither the original nor the copy, and say where it is.
                throw CleanupError.leftAt(staging)
            }
            try? mover.purge(archive.path)
            try? store.forgetCopy(id)
            throw error
        }
    }

    // MARK: Interrupted work

    /// Work left unfinished last time. Read it right after launch, before new work starts, so the two do not mix.
    public func interrupted() throws -> [DeletionRecord] { try store.unfinished() }

    /// Settles work that was cut short. When unsure it deletes nothing and says where things are; what cannot be seen now is left for next time.
    /// Can take long, so do not call it on the main thread. `connected` must only return storage that is already connected.
    @discardableResult
    public func recoverInterrupted(_ records: [DeletionRecord]? = nil, connected: ((StorageLocation) -> ArchiveMover?)? = nil) throws -> Int {
        try refuseInDemo()
        let connected = connected ?? self.connected
        var settled = 0
        for stale in try records ?? store.unfinished() {
            // Leave it alone if its state changed after it was read.
            guard let record = try store.deletion(stale.id), record.state == stale.state, record.phase == stale.phase else { continue }
            let mover = record.method == .storage ? try (record.storage ?? store.storage()).flatMap(connected) : nil
            switch record.phase {
            case .restoring: if try recoverRestore(record, mover) { settled += 1 }
            case .purging: if try recoverPurge(record, mover) { settled += 1 }
            default: if try recoverMove(record, mover) { settled += 1 }
            }
        }
        try findArchives(connected: connected)
        return settled
    }

    private static var stopped: String { String(localized: "The app quit partway through.") + " " }

    private func recoverMove(_ record: DeletionRecord, _ mover: ArchiveMover?) throws -> Bool {
        let stopped = Self.stopped
        let staging = record.staging.map { (path: $0, presence: FileIdentity.presence($0)) }
        if let staging, staging.presence == .unknown { return false }
        let hidden = staging?.presence == .present ? staging?.path : nil

        if let destination = record.destination, record.phase == .deleting {
            // Original and copy had been compared to the end, so it counts as moved. Delete what is left only while the copy is visible.
            var note: String?
            if let hidden, mover?.presence(destination) != .present || ds_remove_tree(hidden) != 0 {
                note = stopped + String(localized: "Everything is archived, but a partly deleted original is left at: \(hidden)")
            }
            try store.finish(record.id, destination: destination, inode: record.inode, note: note)
            return true
        }

        var note: String
        if record.isBundle {
            let parent = (record.path as NSString).deletingLastPathComponent
            if let hidden {
                let left = TemporaryBundle(folder: hidden, parent: parent).unstage()
                note = left == 0 ? stopped + String(localized: "The temporary items are back in place") : stopped + String(localized: "\(left) temporary items are left at: \(hidden)")
            } else if record.phase == .trashing {
                switch trash.find(inode: record.inode) {
                case .found(let path):
                    try store.finish(record.id, destination: path, inode: record.inode)
                    return true
                case .unknown: return false
                case .absent: note = stopped + String(localized: "They had gone to the Trash but are no longer there")
                }
            } else {
                note = stopped + String(localized: "The temporary items were not moved")
            }
        } else {
            if let hidden, renamex_np(hidden, record.path, UInt32(RENAME_EXCL)) != 0 {
                note = stopped + String(localized: "The original is intact at: \(hidden)")
            } else {
                switch FileIdentity.presence(record.path) {
                case .unknown: return false
                case .present where (try? FileIdentity.read(record.path).0.inode) == record.inode: note = stopped + String(localized: "The original is untouched")
                default:
                    if record.method == .trash {
                        switch trash.find(inode: record.inode) {
                        case .found(let path):
                            try store.finish(record.id, destination: path, inode: record.inode)
                            return true
                        case .unknown: return false
                        case .absent: break
                        }
                    }
                    note = stopped + String(localized: "The original is not in its place. Look in: \(record.method.label)")
                }
            }
        }
        if let destination = record.destination { note += ". " + String(localized: "A copy is left in storage: \(destination)") }
        try store.setState(record.id, .failed, note: note)
        return true
    }

    private func recoverRestore(_ record: DeletionRecord, _ mover: ArchiveMover?) throws -> Bool {
        guard let destination = record.destination, let target = record.staging else {
            try store.clearPhase(record.id)
            return true
        }
        let parent = (target as NSString).deletingLastPathComponent
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] where name.hasPrefix(ArchiveMover.workPrefix) {
            _ = ds_remove_tree(parent + "/" + name)  // a half-restored copy; the archive is elsewhere
        }
        let kept: FileIdentity.Presence = record.method == .storage ? mover?.presence(destination) ?? .unknown
            : trash.holds(destination, inode: record.inode).map { $0 ? .present : .absent } ?? .unknown
        switch FileIdentity.presence(target) {
        case .unknown: return false
        case .present:
            // In storage only verified items are put here. For the Trash, the inode tells whether it is the same item.
            if record.method == .trash, (try? FileIdentity.read(target).0.inode) != record.inode {
                if kept == .unknown { return false }
                break
            }
            var notes: [String] = []
            if record.isBundle {
                let left = TemporaryBundle(folder: target, parent: parent).unstage()
                if left > 0 { notes.append(String(localized: "\(left) items whose names were taken are in \(target)")) }
            }
            if record.method == .storage, kept != .absent { notes.append(String(localized: "An archive may be left in storage: \(destination)")) }
            try store.setState(record.id, .restored, note: notes.isEmpty ? nil : notes.joined(separator: ". "))
            return true
        case .absent:
            if kept == .unknown { return false }
            if kept == .absent {
                // Once a bundle is unpacked this place is empty, and its archive had been deleted by then.
                try store.setState(record.id, .restored, note: record.isBundle ? nil : Self.stopped + String(localized: "The restored item is no longer in its place"))
                return true
            }
        }
        try store.clearPhase(record.id)
        return true
    }

    private func recoverPurge(_ record: DeletionRecord, _ mover: ArchiveMover?) throws -> Bool {
        guard let destination = record.destination else { return false }
        let kept: FileIdentity.Presence = record.method == .storage ? mover?.presence(destination) ?? .unknown
            : trash.holds(destination, inode: record.inode).map { $0 ? .present : .absent } ?? .unknown
        switch kept {
        case .unknown: return false
        case .absent: try store.setState(record.id, .purged)
        case .present: try store.clearPhase(record.id, note: Self.stopped + String(localized: "Permanent deletion did not finish, so part of it may already be gone"))
        }
        return true
    }

    // MARK: Restoring

    public func restore(_ stale: DeletionRecord, cancel: CancelFlag = CancelFlag(),
                        progress: @escaping ArchiveMover.Progress = { _, _ in }) throws {
        try refuseInDemo()
        guard let record = try store.deletion(stale.id), record.state == .moved, let destination = record.destination else { throw CleanupError.missing }
        // A bundle comes back inside its temporary folder, and then its items go to their own places.
        let parent = (record.path as NSString).deletingLastPathComponent
        let target = record.isBundle ? parent + "/" + TemporaryBundle.folderPrefix + UUID().uuidString : record.path
        if FileIdentity.exists(target) { throw CleanupError.occupied(target) }
        let mover = record.method == .storage ? try mover(for: record.storage) : nil
        try store.setPhase(record.id, .restoring, staging: target)
        do {
            if let mover {
                try mover.restore(destination, isArchive: record.isDirectory || record.isBundle, sha256: record.sha256, to: target, cancel: cancel, progress: progress)
            } else {
                try trash.restore(from: destination, inode: record.inode, to: target)
            }
        } catch {
            try? store.clearPhase(record.id)
            throw error
        }
        var notes: [String] = []
        // The contents were verified, so the archive can go, but only once the restored files are certain to be on the disk.
        if let mover {
            do {
                let code = ds_flush_volume(parent)
                guard code == 0 else { throw CleanupError.system("Committing to disk", code) }
                try mover.purge(destination)
            } catch { notes.append(String(localized: "The archive was kept in storage: \(destination)")) }
        }
        if record.isBundle {
            let left = TemporaryBundle(folder: target, parent: parent).unstage()
            if left > 0 { notes.append(String(localized: "\(left) items whose names were taken are in \(target)")) }
        }
        try store.setState(record.id, .restored, note: notes.isEmpty ? nil : notes.joined(separator: ". "))
    }

    /// Brings the records in line with what was emptied or put back in Finder. Touches no files. Returns how many changed.
    @discardableResult
    public func reconcileTrash() throws -> Int {
        try refuseInDemo()
        var changed = 0
        for record in try store.held(.trash) where record.phase == nil {
            guard let destination = record.destination, trash.holds(destination, inode: record.inode) == false else { continue }
            let back = (try? FileIdentity.read(record.path).0.inode) == record.inode
            try store.setState(record.id, back ? .restored : .purged,
                               note: back ? String(localized: "Put back in Finder") : String(localized: "No longer in the Trash. It was probably emptied or moved in Finder"))
            changed += 1
        }
        return changed
    }

    /// Deletes something kept in the Trash or in storage for good. Cannot be undone.
    public func purge(_ stale: DeletionRecord) throws {
        try refuseInDemo()
        guard let record = try store.deletion(stale.id), record.state == .moved, let destination = record.destination else { throw CleanupError.missing }
        let mover = record.method == .storage ? try mover(for: record.storage) : nil
        try store.setPhase(record.id, .purging)
        do {
            if let mover { try mover.purge(destination) } else { try trash.purge(destination, inode: record.inode) }
        } catch {
            try? store.clearPhase(record.id)
            throw error
        }
        try store.setState(record.id, .purged)
    }
}

/// Gathers tens of thousands of old temporary items into one folder and moves them at once.
struct TemporaryBundle {
    static let folderPrefix = "DiskClean temporary items "
    let folder: String
    let parent: String

    init(folder: String, parent: String) { self.folder = folder; self.parent = parent }
    init(in parent: String) { self.init(folder: parent + "/" + Self.folderPrefix + UUID().uuidString, parent: parent) }

    /// Leaves behind anything in use again since the scan or open right now. Checks every file inside.
    func stage(names: [String], now: Date = Date()) throws {
        guard mkdir(folder, 0o700) == 0 else { throw CleanupError.system("Creating a folder for the bundle", errno) }
        let cutoff = Int64(now.timeIntervalSince1970 - ScanOptions.temporaryAge)
        let busy = OpenPaths.snapshot().namesInUse(in: parent)
        var moved = 0
        for name in names where !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !busy.contains(name) {
            var st = stat()
            let source = parent + "/" + name
            guard lstat(source, &st) == 0, st.st_uid == getuid(), let facts = try? TreeFacts.read(source),
                  facts.newest < cutoff, facts.sockets == 0, facts.locked == 0, facts.unreadable == 0 else { continue }
            if renamex_np(source, folder + "/" + name, UInt32(RENAME_EXCL)) == 0 { moved += 1 }
        }
        guard moved > 0 else {
            rmdir(folder)
            throw CleanupError.missing
        }
    }

    /// Puts the items back and returns how many could not be.
    func unstage() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        var left = 0
        for name in names where renamex_np(folder + "/" + name, parent + "/" + name, UInt32(RENAME_EXCL)) != 0 { left += 1 }
        if left == 0 { rmdir(folder) }
        return left
    }
}
