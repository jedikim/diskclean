import CDirScan
import Foundation

public enum CleanupError: LocalizedError, Equatable {
    case locked
    case missing
    case changed
    case symlinkInPath
    case otherVolume
    case immutable
    case noPermission(String)
    case occupied(String)
    case notInTrash
    case trashFailed(String)
    case storageNotSet
    case storageOnStartupDisk
    case storageReadOnly
    case storageFileTooLarge
    case badAddress
    case storageUnavailable(String)
    case storageFull(needed: UInt64, free: UInt64)
    case verifyFailed
    case archiveFailed(String)
    case archiveDamaged
    case archiveNotFound(String)
    case restoreFailed(String)
    case notOurArchive
    case inUse(String)
    case lockedInside(Int)
    case socketsInside(Int)
    case leftAt(String)
    case hiddenMetadataInside(Int)
    /// The move finished but could not be recorded. The original is no longer in place.
    case movedButNotRecorded(String)
    case failed(String, Int32)
    case cancelled
    /// The app runs with made-up data.
    case demo

    static func system(_ what: LocalizedStringResource, _ code: Int32) -> CleanupError { .failed(String(localized: what), code) }

    public var errorDescription: String? { String(localized: message) }

    private var message: LocalizedStringResource {
        switch self {
        case .locked: "This is a system or standard folder, so it cannot be deleted"
        case .missing: "The item is already gone"
        case .changed: "It changed since the scan. Please scan again"
        case .symlinkInPath: "Stopped because the path goes through a symbolic link"
        case .otherVolume: "Another disk is mounted here"
        case .immutable: "macOS has locked this item (“Locked” in Finder, or system protection)"
        case .noPermission(let what): "No permission: \(what)"
        case .occupied(let path): "Something else is already in that place: \(path)"
        case .notInTrash: "This is not the item that was in the Trash. It may have been emptied"
        case .trashFailed(let why): "Could not move to the Trash: \(why)"
        case .storageNotSet: "Choose an external storage folder first"
        case .storageOnStartupDisk: "This folder is on the startup disk, so moving files there would not free any space. Choose a folder on an external drive or a network share"
        case .storageReadOnly: "This volume is read-only on this Mac. Drives formatted with NTFS cannot be written to"
        case .storageFileTooLarge: "This drive is formatted with FAT32, which cannot hold files of 4 GB or more. Format it with exFAT or APFS, or use the Trash"
        case .badAddress: "Enter the address like smb://server/share"
        case .storageUnavailable(let why): "The storage is not available: \(why)"
        case .storageFull(let needed, let free): "Not enough space in storage (needs \(needed.sizeText), \(free.sizeText) free)"
        case .verifyFailed: "What was written to storage differs from the original, so the original was kept"
        case .archiveFailed(let why): "Archiving failed, so the original was kept: \(why)"
        case .archiveDamaged: "The archive differs from what was stored, so it was not restored. The archive is untouched"
        case .archiveNotFound(let path): "The archive was not found at: \(path). If its folder was renamed or moved, choose it again under External Storage"
        case .restoreFailed(let why): "Could not restore. The archive is untouched: \(why)"
        case .notOurArchive: "This file is not in DiskClean’s archive folder"
        case .inUse(let who): "\(who) is using it, so the original was kept. Quit it and try again"
        case .lockedInside(let count): "\(count) items inside are locked, so the original was kept (“Locked” in Finder)"
        case .socketsInside(let count): "\(count) sockets of running programs are inside, so the original was kept"
        case .hiddenMetadataInside(let count): "\(count) files starting with “._” would be left out of the archive, so the original was kept. You can still move it to the Trash"
        case .movedButNotRecorded(let place): "Moved, but the record could not be saved. It will be settled the next time you open the app. It is now at: \(place)"
        case .leftAt(let path): "Something new appeared in its place during the move. The original is intact at: \(path)"
        case .failed(let what, let code):
            code == EPERM || code == EACCES
                ? "No permission: \(what). Full Disk Access may be needed"
                : "\(what): \(String(cString: strerror(code)))"
        case .cancelled: "Cancelled"
        case .demo: "This is made-up data, so nothing is moved or connected"
        }
    }
}

struct FileIdentity: Equatable {
    let inode: UInt64
    let device: dev_t
    let isDirectory: Bool

    /// Reads without following symbolic links.
    static func read(_ path: String) throws -> (FileIdentity, stat) {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { throw CleanupError.missing }
            throw CleanupError.system("Checking \((path as NSString).lastPathComponent)", errno)
        }
        return (FileIdentity(inode: st.st_ino, device: st.st_dev, isDirectory: st.st_mode & S_IFMT == S_IFDIR), st)
    }

    static func exists(_ path: String) -> Bool { presence(path) == .present }

    enum Presence { case present, absent, unknown }

    /// Tells what really does not exist from what cannot be seen because of permissions or a lost connection.
    static func presence(_ path: String) -> Presence {
        var st = stat()
        if lstat(path, &st) == 0 { return .present }
        return errno == ENOENT || errno == ENOTDIR ? .absent : .unknown
    }
}

/// The last check right before a move. Looks at the file system again instead of trusting the verdict.
public struct SafetyGuard {
    private let locations: ProtectedLocations

    public init(locations: ProtectedLocations = ProtectedLocations()) { self.locations = locations }

    /// An inode of 0 means the scan did not know it, so it is not compared.
    @discardableResult
    func check(path: String, inode: UInt64) throws -> FileIdentity {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), path.count > 1, !parts.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw CleanupError.locked
        }
        guard !locations.isLocked(path) else { throw CleanupError.locked }

        let parent = (path as NSString).deletingLastPathComponent
        guard let resolved = realpath(parent, nil) else {
            if errno == ENOENT { throw CleanupError.missing }
            throw CleanupError.system("Checking the enclosing folder", errno)
        }
        defer { free(resolved) }
        guard String(cString: resolved) == parent else { throw CleanupError.symlinkInPath }

        let (identity, st) = try FileIdentity.read(path)
        let (parentIdentity, parentStat) = try FileIdentity.read(parent)
        guard identity.device == parentIdentity.device else { throw CleanupError.otherVolume }
        guard inode == 0 || identity.inode == inode else { throw CleanupError.changed }

        let blocked = UInt32(UF_IMMUTABLE | UF_APPEND) | UInt32(SF_IMMUTABLE | SF_APPEND) | UInt32(SF_RESTRICTED | SF_NOUNLINK)
        guard st.st_flags & blocked == 0 else { throw CleanupError.immutable }
        guard access(parent, W_OK | X_OK) == 0 else { throw CleanupError.noPermission(String(localized: "\(parent) is not writable")) }
        if parentStat.st_mode & S_ISVTX != 0, st.st_uid != getuid(), parentStat.st_uid != getuid() {
            throw CleanupError.noPermission(String(localized: "It belongs to another user"))
        }
        return identity
    }

    /// Checks that an item can really be moved before recommending it.
    public func isMovable(path: String, inode: UInt64) -> Bool { (try? check(path: path, inode: inode)) != nil }
}
