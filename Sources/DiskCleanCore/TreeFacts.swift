import CDirScan
import Foundation

/// Fingerprint of a tree. It changes if a single file does, even one with the same size and date, because its change time differs.
struct TreeFacts: Equatable {
    let digest: Data
    let entries: UInt64
    let newest: Int64
    let sockets: UInt64
    let locked: UInt64
    let unreadable: UInt64
    let appleDouble: UInt64
    let topChanged: Int64

    /// Comparison after renaming, which only changes the change time of the top item.
    func sameContents(as other: TreeFacts) -> Bool { digest == other.digest && entries == other.entries && unreadable == other.unreadable }

    static func read(_ path: String) throws -> TreeFacts {
        var raw = ds_tree_facts()
        let code = ds_tree_signature(path, &raw)
        guard code == 0 else {
            if code == ENOENT { throw CleanupError.missing }
            throw CleanupError.system("Comparing the contents", code)
        }
        return TreeFacts(digest: withUnsafeBytes(of: raw.digest) { Data($0) }, entries: raw.entries, newest: raw.newest,
                         sockets: raw.sockets, locked: raw.locked, unreadable: raw.unreadable,
                         appleDouble: raw.apple_double, topChanged: raw.top_changed)
    }
}

/// Paths that programs have open right now
struct OpenPaths {
    struct Use { let path: String; let pid: Int32; let writable: Bool }
    let uses: [Use]

    static func snapshot() -> OpenPaths {
        final class Box { var uses: [Use] = [] }
        let box = Box()
        ds_each_open_path(Unmanaged.passUnretained(box).toOpaque()) { ctx, path, pid, writable in
            let box = Unmanaged<Box>.fromOpaque(ctx!).takeUnretainedValue()
            box.uses.append(Use(path: OpenPaths.normalized(String(cString: path!)), pid: pid, writable: writable != 0))
        }
        return OpenPaths(uses: box.uses)
    }

    /// Brings different spellings of the same place into one form.
    static func normalized(_ path: String) -> String {
        if path.hasPrefix("/System/Volumes/Data/") { return String(path.dropFirst("/System/Volumes/Data".count)) }
        if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { return "/private" + path }
        return path
    }

    /// Name of a program that is writing inside this item
    func writer(under path: String) -> String? {
        uses.first { $0.writable && ($0.path == path || $0.path.hasPrefix(path + "/")) }.map { Self.name(of: $0.pid) }
    }

    /// Names of the items directly in a folder that someone is using
    func namesInUse(in parent: String) -> Set<String> {
        let prefix = parent + "/"
        return Set(uses.compactMap { use in
            use.path.hasPrefix(prefix) ? use.path.dropFirst(prefix.count).split(separator: "/").first.map(String.init) : nil
        })
    }

    private static func name(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : String(localized: "process \(pid)")
    }
}
