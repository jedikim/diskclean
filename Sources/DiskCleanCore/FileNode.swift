import Foundation

/// One node of the scanned tree. After the scan it is changed on the main thread only.
public final class FileNode: Identifiable, @unchecked Sendable {
    public enum State: UInt8, Sendable {
        case ok
        /// Could not be read (owned by another user or the system)
        case denied
        /// Skipped because Full Disk Access is missing
        case needsPermission
        /// On another volume, so not entered
        case otherVolume
        /// Only in iCloud or similar, and not downloaded
        case cloudOnly
    }

    public let name: String
    public let isDirectory: Bool
    /// Weak, because a node being deleted can outlive its parent.
    public internal(set) weak var parentRef: FileNode?
    public internal(set) var children: [FileNode] = []
    public internal(set) var size: UInt64 = 0
    public internal(set) var files: UInt64 = 0
    public internal(set) var kinds = KindSizes()
    public internal(set) var newest: Int64 = 0
    public internal(set) var inode: UInt64 = 0
    /// Marks directly in this folder, and marks anywhere below it
    public internal(set) var markers: Markers = []
    public internal(set) var subMarkers: Markers = []
    public internal(set) var state: State = .ok
    /// Folders below this one that could not be read
    public internal(set) var unreadable: UInt32 = 0
    /// The names inside, if this node bundles the old items of a temporary folder. Its `path` is then not a real path.
    public internal(set) var bundled: [String]?
    var pending: Int32 = 0
    var ownModified: Int64 = 0
    var owner: uid_t = 0
    var isTemporaryParent = false

    public init(name: String, isDirectory: Bool, parent: FileNode?) {
        self.name = name
        self.isDirectory = isDirectory
        self.parentRef = parent
    }

    public var parent: FileNode? { parentRef }
    public var id: ObjectIdentifier { ObjectIdentifier(self) }

    public var path: String {
        guard let parent else { return name }
        let base = parent.path
        return base == "/" ? "/" + name : base + "/" + name
    }

    /// The name to show. Differs from `name` only for bundled temporary items.
    public var displayName: String { bundled == nil ? name : String(localized: "Old temporary items") }

    public var modified: Date? {
        newest > 0 ? Date(timeIntervalSince1970: TimeInterval(newest)) : nil
    }

    /// Size of the small items that were merged instead of being shown
    public var smallItemsSize: UInt64 {
        let shown = children.reduce(0) { $0 + $1.size }
        return size > shown ? size - shown : 0
    }

    public func child(named name: String) -> FileNode? { children.first { $0.name == name } }

    /// Finds a node by absolute path. nil for small items that were merged.
    public func node(at path: String) -> FileNode? {
        let base = self.path
        if path == base { return self }
        let prefix = base == "/" ? "/" : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        for child in children {
            let childPath = prefix + child.name
            if path == childPath { return child }
            if path.hasPrefix(childPath + "/") { return child.node(at: path) }
        }
        return nil
    }

    /// Takes the node out of the tree and lowers the totals above it. `reattach` undoes this.
    public func detach() {
        guard let parent, let index = parent.children.firstIndex(where: { $0 === self }) else { return }
        parent.children.remove(at: index)
        for node in parent.attachedChain {
            node.size -= min(node.size, size)
            node.files -= min(node.files, files)
            node.kinds -= kinds
        }
    }

    public func reattach() {
        guard let parent, !parent.children.contains(where: { $0 === self }) else { return }
        let index = parent.children.firstIndex { $0.size < size } ?? parent.children.endIndex
        parent.children.insert(self, at: index)
        for node in parent.attachedChain {
            node.size += size
            node.files += files
            node.kinds += kinds
        }
    }

    /// This node and the ancestors it is really attached to. Stops at a detached folder so that totals never change twice.
    private var attachedChain: [FileNode] {
        var chain = [self]
        while let last = chain.last, let up = last.parentRef, up.children.contains(where: { $0 === last }) { chain.append(up) }
        return chain
    }

    /// Visits this node and everything below. Returning false skips what is below.
    public func walk(_ body: (FileNode) -> Bool) {
        guard body(self) else { return }
        for child in children { child.walk(body) }
    }
}
