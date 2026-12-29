import CDirScan
import Foundation
import os

public struct ScanOptions: Sendable {
    /// Threads wait for each other in the kernel, so more of them only burn CPU.
    public var threads = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 6))
    /// Smaller files are merged into their folder.
    public var bigFile: UInt64 = 4 << 20
    /// Smaller folders are merged into their parent.
    public var smallDirectory: UInt64 = 1 << 20
    /// Paths not to open at all: folders that make macOS ask for permission
    public var permissionSkips: Set<String> = []
    /// Folders where apps pile up temporary files. Old items in them are shown as one bundle.
    public var temporaryParents: Set<String> = []
    public static let temporaryAge: TimeInterval = 3 * 86_400

    public init() {}
}

public struct ScanProgress: Sendable {
    public var files: UInt64 = 0
    public var directories: UInt64 = 0
    public var bytes: UInt64 = 0
    public var currentPath = ""
    public init() {}
}

public struct ScanResult: @unchecked Sendable {
    public let root: FileNode
    public let startedAt: Date
    public let finishedAt: Date
    public let files: UInt64
    public let directories: UInt64
    /// Folders that could not be read (the first few), and how many there are
    public let deniedPaths: [String]
    public let deniedCount: Int
    public let skippedForPermission: [String]
}

/// Reads a directory tree with several threads. Use an instance only once.
public final class DiskScanner: @unchecked Sendable {
    private struct Job { let node: FileNode; let path: String }
    private struct Found { let node: FileNode; let hardlink: Bool }

    private final class Collector {
        var dirs: [(node: FileNode, flags: UInt32, mount: Bool)] = []
        var files: [Found] = []
        unowned let parent: FileNode
        init(parent: FileNode) { self.parent = parent }
    }

    private static let datalessFlag: UInt32 = 0x4000_0000  // SF_DATALESS

    private let options: ScanOptions
    private let condition = NSCondition()
    private var stack: [Job] = []
    private var outstanding = 0
    private var cancelled = false
    private var device: dev_t = 0
    private var seenLinks = Set<UInt64>()
    private var totals = ScanProgress()
    private var denied: [String] = []
    private var deniedCount = 0
    private var skipped: [String] = []
    private var openPaths: OpenPaths?

    public init(options: ScanOptions = ScanOptions()) { self.options = options }

    public func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    public var progress: ScanProgress {
        condition.lock()
        defer { condition.unlock() }
        return totals
    }

    /// Scans the whole startup disk. Reads the data volume but shows paths such as `/Users`.
    public func scanStartupDisk() -> ScanResult? {
        let data = "/System/Volumes/Data"
        let root = FileNode(name: "/", isDirectory: true, parent: nil)
        var jobs: [Job] = []
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: data)) ?? []).sorted()
        for name in names where name != "Volumes" && name != "home" {
            var inData = stat(), atRoot = stat()
            guard lstat("\(data)/\(name)", &inData) == 0, inData.st_mode & S_IFMT == S_IFDIR else { continue }
            // Only folders joined by firmlinks get the short path; the rest keep their real one.
            let linked = lstat("/\(name)", &atRoot) == 0
                && atRoot.st_ino == inData.st_ino && atRoot.st_dev == inData.st_dev
            let shown = linked ? name : "System/Volumes/Data/\(name)"
            jobs.append(Job(node: FileNode(name: shown, isDirectory: true, parent: root), path: "/" + shown))
        }
        var st = stat()
        guard stat(data, &st) == 0 else { return nil }
        return run(root: root, jobs: jobs, device: st.st_dev)
    }

    /// Scans a single folder.
    public func scan(path: String) -> ScanResult? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
        let root = FileNode(name: path, isDirectory: true, parent: nil)
        return run(root: root, jobs: [Job(node: root, path: path)], device: st.st_dev)
    }

    private func run(root: FileNode, jobs: [Job], device: dev_t) -> ScanResult? {
        ds_disable_materialization()
        let started = Date()
        // Read this beforehand; inside the lock it could stall the screen that reads the progress.
        if !options.temporaryParents.isEmpty { openPaths = OpenPaths.snapshot() }
        self.device = device
        if jobs.count != 1 || jobs[0].node !== root {
            root.children = jobs.map(\.node)
            root.pending = Int32(jobs.count)
        }
        stack = jobs
        outstanding = jobs.count

        let group = DispatchGroup()
        for _ in 0..<options.threads {
            group.enter()
            let thread = Thread { [self] in
                work()
                group.leave()
            }
            thread.stackSize = 1 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        group.wait()
        guard !cancelled else { return nil }
        if root.children.count > 1 { root.children.sort { $0.size > $1.size } }
        return ScanResult(
            root: root, startedAt: started, finishedAt: Date(),
            files: totals.files, directories: totals.directories,
            deniedPaths: denied, deniedCount: deniedCount, skippedForPermission: skipped.sorted())
    }

    private func work() {
        while true {
            condition.lock()
            while stack.isEmpty && outstanding > 0 && !cancelled { condition.wait() }
            guard !cancelled, let job = stack.popLast() else {
                condition.broadcast()
                condition.unlock()
                return
            }
            condition.unlock()
            process(job)
        }
    }

    private func process(_ job: Job) {
        let node = job.node
        if options.permissionSkips.contains(job.path) {
            node.state = .needsPermission
            finish(job, collector: Collector(parent: node), result: ds_dir_result())
            return
        }
        node.isTemporaryParent = options.temporaryParents.contains(job.path)
        let collector = Collector(parent: node)
        var result = ds_dir_result()
        ds_scan_dir(job.path, device, node.isTemporaryParent ? 0 : options.bigFile, Unmanaged.passUnretained(collector).toOpaque(), { ctx, entry in
            let collector = Unmanaged<Collector>.fromOpaque(ctx!).takeUnretainedValue()
            let e = entry!.pointee
            let isDir = e.type == UInt8(DS_ENTRY_DIR)
            let child = FileNode(name: String(cString: e.name), isDirectory: isDir, parent: collector.parent)
            child.inode = e.fileid
            child.ownModified = e.mtime
            child.owner = e.uid
            if isDir {
                collector.dirs.append((child, e.flags, e.mountpoint != 0))
            } else {
                child.size = e.bytes
                child.files = 1
                child.newest = e.mtime
                child.kinds[FileKind(rawValue: Int(e.kind)) ?? .other] = e.bytes
                collector.files.append(Found(node: child, hardlink: e.type == UInt8(DS_ENTRY_HARDLINK)))
            }
        }, &result)

        switch result.error {
        case 0: break
        case EXDEV: node.state = .otherVolume
        case EDEADLK: node.state = .cloudOnly
        case ENOENT, ENOTDIR, ELOOP: break  // vanished or changed during the scan
        default: node.state = .denied
        }
        finish(job, collector: collector, result: result)
    }

    /// Attaches the result of one folder to the tree. The tree only ever changes inside this lock.
    private func finish(_ job: Job, collector: Collector, result: ds_dir_result) {
        let node = job.node
        var jobs: [Job] = []
        for entry in collector.dirs {
            if entry.mount {
                entry.node.state = .otherVolume
            } else if entry.flags & Self.datalessFlag != 0 {
                entry.node.state = .cloudOnly
            } else {
                let base = job.path == "/" ? "" : job.path
                jobs.append(Job(node: entry.node, path: base + "/" + entry.node.name))
            }
        }
        var kinds = KindSizes()
        withUnsafeBytes(of: result.kind_bytes) { raw in
            let values = raw.bindMemory(to: UInt64.self)
            for kind in FileKind.allCases { kinds[kind] = values[kind.rawValue] }
        }

        condition.lock()
        defer { condition.unlock() }

        if node.inode == 0 { node.inode = result.fileid }
        node.size += result.bytes
        node.files += result.files
        node.kinds += kinds
        node.newest = max(node.newest, result.newest)
        node.markers = Markers(rawValue: result.markers)
        node.subMarkers.formUnion(node.markers)
        if node.state == .denied {
            deniedCount += 1
            node.unreadable += 1
            if denied.count < 500 { denied.append(job.path) }
        } else if node.state == .needsPermission {
            node.unreadable += 1
            skipped.append(job.path)
        }

        for found in collector.files {
            if found.hardlink {
                guard seenLinks.insert(found.node.inode).inserted else { continue }
            }
            node.size += found.node.size
            node.files += 1 - (found.hardlink ? 0 : 1)
            node.kinds += found.node.kinds
            node.newest = max(node.newest, found.node.newest)
            if found.node.size >= options.bigFile || node.isTemporaryParent { node.children.append(found.node) }
            totals.bytes += found.node.size
            if found.hardlink { totals.files += 1 }
        }
        node.children.append(contentsOf: collector.dirs.map(\.node))
        node.pending = Int32(jobs.count)

        totals.files += result.files
        totals.directories += 1
        totals.bytes += result.bytes
        totals.currentPath = job.path

        outstanding += jobs.count - 1
        stack.append(contentsOf: jobs)
        if jobs.isEmpty { rollUp(node) }
        if outstanding == 0 || jobs.count > 1 { condition.broadcast() }
    }

    /// Part of recorded paths, so it is the same in every language. Shown as `FileNode.displayName`.
    public static let bundleName = "Old temporary items"

    /// Bundles items in a temporary folder that are mine and have not changed for long.
    private func bundleOldItems(in node: FileNode) {
        let cutoff = Int64(Date().timeIntervalSince1970 - ScanOptions.temporaryAge)
        let me = getuid()
        let busy = openPaths?.namesInUse(in: node.path) ?? []
        let bundle = FileNode(name: Self.bundleName, isDirectory: true, parent: node)
        var names: [String] = []
        node.children.removeAll { child in
            guard child.owner == me, child.state == .ok, child.unreadable == 0, !busy.contains(child.name),
                  !child.subMarkers.contains(.socket),
                  max(child.newest, child.ownModified) < cutoff else {
                return !child.isDirectory && child.size < options.bigFile
            }
            names.append(child.name)
            bundle.size += child.size
            bundle.files += child.files
            bundle.kinds += child.kinds
            bundle.newest = max(bundle.newest, child.newest)
            return true
        }
        guard !names.isEmpty else { return }
        bundle.bundled = names
        node.children.append(bundle)
    }

    /// Sorts a folder once everything below it is done and adds it to its parent.
    private func rollUp(_ start: FileNode) {
        var node = start
        while true {
            let parent = node.parentRef
            if node.isTemporaryParent { bundleOldItems(in: node) }
            node.children.removeAll {
                // The size of a folder that could not be read is unknown, so do not hide it for looking small.
                $0.isDirectory && $0.size < options.smallDirectory && $0.state != .needsPermission && $0.state != .denied
            }
            node.children.sort { $0.size > $1.size }
            node.children = Array(node.children)  // give back spare capacity
            guard let parent else { return }
            parent.size += node.size
            parent.files += node.files
            parent.kinds += node.kinds
            parent.newest = max(parent.newest, node.newest)
            parent.subMarkers.formUnion(node.subMarkers)
            parent.unreadable += node.unreadable
            parent.pending -= 1
            guard parent.pending == 0 else { return }
            node = parent
        }
    }
}
