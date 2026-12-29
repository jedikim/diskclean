import CDirScan
import Foundation

/// The macOS Trash. Moving there is a rename on the same disk, so it finishes at once whatever the size.
public struct TrashMover {
    private let trashItem: (URL) throws -> URL
    private let isTrash: (String) -> Bool
    private let folder: String

    public init() {
        folder = NSHomeDirectory() + "/.Trash"
        let trash = folder + "/"
        trashItem = { url in
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            guard let result = result as URL? else { throw CleanupError.system("Moving to the Trash", EIO) }
            return result
        }
        isTrash = { $0.hasPrefix(trash) }
    }

    /// For tests: uses a folder instead of the real Trash.
    init(folder: URL) {
        self.folder = folder.path
        trashItem = { url in
            let target = folder.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        isTrash = { $0.hasPrefix(folder.path + "/") }
    }

    /// Returns the new path inside the Trash.
    func move(_ path: String) throws -> String {
        do {
            return try trashItem(URL(fileURLWithPath: path)).path
        } catch let error as CleanupError {
            throw error
        } catch {
            throw CleanupError.trashFailed(error.localizedDescription)
        }
    }

    func restore(from trashPath: String, inode: UInt64, to original: String) throws {
        try verify(trashPath, inode: inode)
        guard !FileIdentity.exists(original) else { throw CleanupError.occupied(original) }
        try FileManager.default.createDirectory(
            atPath: (original as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // RENAME_EXCL: never overwrites, even if someone creates the same name right after the check.
        guard renamex_np(trashPath, original, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw CleanupError.occupied(original) }
            throw CleanupError.system("Taking out of the Trash", errno)
        }
    }

    /// Cannot be undone. Deletes only the very item this app sent.
    func purge(_ trashPath: String, inode: UInt64) throws {
        try verify(trashPath, inode: inode)
        let code = ds_remove_tree(trashPath)
        guard code == 0 else { throw CleanupError.system("Deleting permanently", code) }
    }

    /// Whether the item is still in the Trash. nil when that cannot be seen.
    func holds(_ trashPath: String, inode: UInt64) -> Bool? {
        do {
            return try FileIdentity.read(trashPath).0.inode == inode
        } catch CleanupError.missing {
            // If the Trash folder itself is not visible, there is no telling whether it was emptied.
            return FileIdentity.exists((trashPath as NSString).deletingLastPathComponent) ? false : nil
        } catch { return nil }
    }

    enum Lookup: Equatable { case found(String), absent, unknown }

    /// Finds an item by inode when where it ended up was not recorded.
    func find(inode: UInt64) -> Lookup {
        guard inode != 0, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return .unknown }
        for name in names where (try? FileIdentity.read(folder + "/" + name).0.inode) == inode { return .found(folder + "/" + name) }
        return .absent
    }

    private func verify(_ trashPath: String, inode: UInt64) throws {
        guard isTrash(trashPath), !trashPath.contains("/../") else { throw CleanupError.notInTrash }
        do {
            let (identity, _) = try FileIdentity.read(trashPath)
            guard identity.inode == inode else { throw CleanupError.notInTrash }
        } catch CleanupError.missing {
            throw CleanupError.notInTrash
        }
    }
}
