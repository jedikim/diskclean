import CDirScan
import CryptoKit
import Foundation

public final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    public init() {}
    public func cancel() { lock.withLock { value = true } }
    public var isCancelled: Bool { lock.withLock { value } }
    func check() throws { if isCancelled { throw CleanupError.cancelled } }
}

/// What a move is doing right now
public enum MoveStep: Sendable {
    case copying, verifying, removing, restoring

    public var label: String {
        switch self {
        case .copying: String(localized: "Copying")
        case .verifying: String(localized: "Verifying")
        case .removing: String(localized: "Removing the original")
        case .restoring: String(localized: "Restoring")
        }
    }
}

struct StoredArchive {
    let path: String
    let sha256: String
    /// Fingerprint of the original while it was copied. Compared again right before deleting.
    let source: TreeFacts
    /// Explains what the storage could not keep, if anything
    var note: String?
}

/// Copies items to the storage folder and brings them back. Never deletes an original; CleanupEngine does that after recording the move.
public struct ArchiveMover {
    public typealias Progress = (_ done: UInt64, _ step: MoveStep) -> Void
    private static let chunk = 4 << 20
    static let workPrefix = ".diskclean-restore-"

    /// The folder the user chose, on a volume that is connected now
    let folder: String
    /// Lets tests step in between copying and verifying
    var afterCopy: (String) -> Void = { _ in }

    public init(folder: String) { self.folder = folder }

    // MARK: Sending

    /// Copy → commit to disk → read back and compare → check that the original did not change. Discards the copy on failure.
    func archive(_ path: String, inode: UInt64, size: UInt64, cancel: CancelFlag = CancelFlag(), progress: Progress = { _, _ in }) throws -> StoredArchive {
        let (identity, _) = try FileIdentity.read(path)
        guard inode == 0 || identity.inode == inode else { throw CleanupError.changed }
        guard let space = VolumeSpace.of(path: folder) else { throw CleanupError.storageUnavailable(String(localized: "The folder cannot be read")) }
        let needed = size + size / 20 + 10_000_000
        // FAT32 cannot hold a file of 4 GB or more.
        guard try needed < 1 << 32 || Mount.containing(folder).type != "msdos" else { throw CleanupError.storageFileTooLarge }
        guard space.free >= needed else { throw CleanupError.storageFull(needed: needed, free: space.free) }

        let before = try TreeFacts.read(path)
        guard before.unreadable == 0 else { throw CleanupError.noPermission(String(localized: "\(before.unreadable) items inside cannot be read")) }
        guard before.locked == 0 else { throw CleanupError.lockedInside(Int(before.locked)) }
        // tar leaves out sockets without saying so.
        guard before.sockets == 0 else { throw CleanupError.socketsInside(Int(before.sockets)) }
        guard !identity.isDirectory || before.appleDouble == 0 else { throw CleanupError.hiddenMetadataInside(Int(before.appleDouble)) }

        let destination = try reserveDestination(for: (path as NSString).lastPathComponent, isDirectory: identity.isDirectory)
        let partial = destination + ".partial"
        var finished = false
        defer { if !finished { unlink(partial) } }
        let written = identity.isDirectory
            ? try writeArchive(of: path, to: partial, cancel: cancel, progress: progress)
            : try copyFile(from: path, to: partial, cancel: cancel, progress: progress)
        afterCopy(partial)

        let readBack = try hash(of: partial, cancel: cancel) { progress($0, .verifying) }
        guard readBack == written else { throw CleanupError.verifyFailed }
        guard try TreeFacts.read(path) == before else { throw CleanupError.changed }
        try cancel.check()
        guard rename(partial, destination) == 0 else { throw CleanupError.system("Renaming the file in storage", errno) }
        do {
            try commitName(of: destination)
        } catch {
            unlink(destination)
            throw error
        }
        finished = true
        let lost = identity.isDirectory ? [] : Self.attributes(of: path).filter { Self.attributes(of: destination)[$0.key] != $0.value }.keys.sorted()
        return StoredArchive(path: destination, sha256: written, source: before, note: lost.isEmpty ? nil
            : String(localized: "The contents are complete, but the storage could not keep some extras (\(lost.joined(separator: ", ")))"))
    }

    // MARK: Restoring and deleting

    /// Puts the item in place only after its hash matches. The archive is left alone.
    /// Ordinary files can be named .tar too, so only the record decides whether it is an archive.
    func restore(_ stored: String, isArchive: Bool, sha256: String?, to original: String, cancel: CancelFlag = CancelFlag(), progress: Progress = { _, _ in }) throws {
        let archive = try locate(stored)
        guard FileIdentity.exists(archive) else { throw CleanupError.archiveNotFound(archive) }
        guard !FileIdentity.exists(original) else { throw CleanupError.occupied(original) }
        let parent = (original as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let work = parent + "/" + Self.workPrefix + UUID().uuidString
        defer { _ = ds_remove_tree(work) }

        var restored = work
        do {
            let digest: String
            if isArchive {
                guard mkdir(work, 0o700) == 0 else { throw CleanupError.system("Creating a folder to restore into", errno) }
                digest = try extractArchive(archive, into: work, cancel: cancel, progress: progress)
            } else {
                digest = try copyFile(from: archive, to: work, cancel: cancel, progress: progress)
            }
            guard sha256 == nil || digest == sha256 else { throw CleanupError.archiveDamaged }
            if isArchive {
                // Archives made by this app have exactly one item at the top.
                let names = try FileManager.default.contentsOfDirectory(atPath: work)
                guard names.count == 1 else { throw CleanupError.restoreFailed(String(localized: "The archive has a different format")) }
                restored = work + "/" + names[0]
            }
        } catch CleanupError.archiveFailed(let why) {
            throw CleanupError.restoreFailed(why)
        }
        // A read-only folder cannot be moved into another folder, so give it write permission for a moment.
        let (_, st) = try FileIdentity.read(restored)
        let mode = st.st_mode & 0o7777, readOnly = st.st_mode & S_IFMT == S_IFDIR && mode & S_IWUSR == 0
        if readOnly { chmod(restored, mode | S_IWUSR) }
        guard renamex_np(restored, original, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw CleanupError.occupied(original) }
            throw CleanupError.system("Moving to its original place", errno)
        }
        if readOnly { chmod(original, mode) }
    }

    /// Deletes an archive for good.
    func purge(_ stored: String) throws {
        let archive = try locate(stored)
        guard unlink(archive) == 0 else {
            if errno == ENOENT { throw CleanupError.archiveNotFound(archive) }
            throw CleanupError.system("Deleting the archive", errno)
        }
    }

    /// Writes, reads back and deletes a small file, to be sure that archives can really be kept here.
    public func probe() throws -> VolumeSpace {
        guard let space = VolumeSpace.of(path: folder) else { throw CleanupError.storageUnavailable(String(localized: "The folder cannot be read")) }
        let isNew = !FileIdentity.exists(root)
        do {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        } catch {
            throw CleanupError.storageUnavailable(String(localized: "The archive folder cannot be created (\(error.localizedDescription))"))
        }
        defer { if isNew { rmdir(root) } }  // created again with the first archive
        let path = root + "/.diskclean-check-" + UUID().uuidString
        let output = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw CleanupError.system("Creating a file", errno) }
        defer { unlink(path) }
        let sample = Data((0..<4096).map { _ in UInt8.random(in: 0...255) })
        let written = sample.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }
        do {
            defer { close(output) }
            guard written == sample.count else { throw CleanupError.system("Writing", errno) }
            try commit(output)
        }
        guard try hash(of: path, cancel: CancelFlag(), progress: { _ in }) == Self.hex(SHA256.hash(data: sample)) else { throw CleanupError.verifyFailed }
        return space
    }

    /// Absent only if the folder it was in is still there. Otherwise the archives may just have been moved.
    func presence(_ stored: String) -> FileIdentity.Presence {
        guard let path = try? locate(stored) else { return .unknown }
        let found = FileIdentity.presence(path)
        return found == .absent && !FileIdentity.exists((path as NSString).deletingLastPathComponent) ? .unknown : found
    }

    /// Extended attributes the user would miss, such as Finder tags and resource forks. Origin and quarantine marks are ignored.
    static func attributes(of path: String) -> [String: Data] {
        let ignored: Set<String> = ["com.apple.quarantine", "com.apple.provenance", "com.apple.lastuseddate#PS", "com.apple.macl",
                                    "com.apple.metadata:kMDItemWhereFroms", "com.apple.metadata:kMDItemDownloadedDate", "com.apple.TextEncoding"]
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: size)
        guard listxattr(path, &names, size, XATTR_NOFOLLOW) == size else { return [:] }
        var found: [String: Data] = [:]
        for name in names.split(separator: 0).map({ String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }) where !ignored.contains(name) {
            let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            var value = Data(count: max(0, length))
            if length > 0 { _ = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, length, 0, XATTR_NOFOLLOW) } }
            found[name] = value
        }
        return found
    }

    /// Turns a recorded path into one on the volume as it is mounted now, which may be under another name such as backup-1.
    private func locate(_ stored: String) throws -> String {
        let path = Self.diskForm(stored)
        // Archive names never contain "/", so the last match is the archive folder even if a folder above has the same name.
        guard let (range, name) = StorageLocation.folderNames.lazy.compactMap({ name in
            path.range(of: Self.diskForm("/" + name + "/"), options: .backwards).map { ($0, name) }
        }).first else { throw CleanupError.notOurArchive }
        let rest = path[range.upperBound...]
        guard !rest.isEmpty, !rest.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw CleanupError.notOurArchive
        }
        return Self.diskForm(folder + "/" + name) + "/" + rest
    }

    // MARK: Internals

    private var root: String { Self.diskForm(folder + "/" + StorageLocation.folderName) }

    /// On SMB a path opened in NFC turns into "no such file" after a few seconds. Use NFD only, like Finder does.
    static func diskForm(_ path: String) -> String { path.decomposedStringWithCanonicalMapping }

    private func reserveDestination(for name: String, isDirectory: Bool) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = root + "/" + formatter.string(from: Date())
        do {
            try FileManager.default.createDirectory(atPath: day, withIntermediateDirectories: true)
        } catch {
            throw CleanupError.storageUnavailable(String(localized: "The archive folder cannot be created (\(error.localizedDescription))"))
        }
        formatter.dateFormat = "HHmmss"
        // Replaces characters that SMB, exFAT and NTFS reject and shortens the name. The record and the tar keep the original name.
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let safe = name.precomposedStringWithCanonicalMapping.components(separatedBy: bad).joined(separator: "_")
        let ext = isDirectory ? "tar" : (safe as NSString).pathExtension
        let stem = String((isDirectory ? safe : (safe as NSString).deletingPathExtension).prefix(50))
        for attempt in 1...1_000 {
            let suffix = attempt == 1 ? "" : "-\(attempt)"
            let candidate = Self.diskForm("\(day)/\(formatter.string(from: Date()))-\(stem)\(suffix)" + (ext.isEmpty ? "" : ".\(ext)"))
            if !FileIdentity.exists(candidate), !FileIdentity.exists(candidate + ".partial") { return candidate }
        }
        throw CleanupError.storageUnavailable(String(localized: "No free name for the archive"))
    }

    private func create(_ path: String) throws -> Int32 {
        let output = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw CleanupError.system("Creating a file", errno) }
        // On a drive, keep what is written out of the cache so that verifying reads the drive itself.
        if (try? Mount.containing(path))?.isLocal == true { _ = fcntl(output, F_NOCACHE, 1) }
        return output
    }

    private func copyFile(from source: String, to target: String, cancel: CancelFlag, progress: Progress) throws -> String {
        let input = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw CleanupError.system("Reading the original", errno) }
        defer { close(input) }
        let output = try create(target)
        defer { close(output) }
        let digest = try pump(from: input, to: output, cancel: cancel) { progress($0, .copying) }
        // Dates and extended attributes are copied as far as the storage allows. The contents are already complete.
        _ = fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_STAT))
        carryPermissions(from: input, to: output)
        try commit(output)
        return digest
    }

    /// exFAT, FAT32 and many shares give every file the same permissions, so the real ones go along as an attribute.
    /// On the way back they are applied and the attribute is removed.
    private func carryPermissions(from input: Int32, to output: Int32) {
        let name = "local.diskclean.permissions"
        var from = stat(), to = stat()
        guard fstat(input, &from) == 0, fstat(output, &to) == 0 else { return }
        var mode = UInt16(from.st_mode & 0o7777)
        var kept: UInt16 = 0
        if fgetxattr(input, name, &kept, 2, 0, 0) == 2 {
            fchmod(output, mode_t(UInt16(littleEndian: kept) & 0o777))
            fremovexattr(output, name, 0)
        } else if mode != to.st_mode & 0o7777 {
            mode = mode.littleEndian
            fsetxattr(output, name, &mode, 2, 0, 0)
        }
    }

    private func writeArchive(of path: String, to target: String, cancel: CancelFlag, progress: Progress) throws -> String {
        let output = try create(target)
        defer { close(output) }

        // "./" keeps names that start with "-" or "@" from being read as options.
        let tar = TarProcess(["-c", "-f", "-", "-C", (path as NSString).deletingLastPathComponent, "./" + (path as NSString).lastPathComponent])
        let pipe = Pipe()
        tar.process.standardOutput = pipe
        try tar.start()
        let digest: String
        do {
            digest = try pump(from: pipe.fileHandleForReading.fileDescriptor, to: output, cancel: cancel) { progress($0, .copying) }
        } catch {
            tar.stop()
            throw error
        }
        try tar.finish()
        try commit(output)
        return digest
    }

    private func extractArchive(_ archive: String, into target: String, cancel: CancelFlag, progress: Progress) throws -> String {
        let input = open(archive, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw CleanupError.system("Reading the archive", errno) }
        defer { close(input) }
        let tar = TarProcess(["-x", "-p", "-f", "-", "-C", target])
        let pipe = Pipe()
        tar.process.standardInput = pipe
        try tar.start()
        let digest: String
        do {
            digest = try pump(from: input, to: pipe.fileHandleForWriting.fileDescriptor, cancel: cancel) { progress($0, .restoring) }
        } catch {
            tar.stop()
            throw error
        }
        try? pipe.fileHandleForWriting.close()
        try tar.finish()
        return digest
    }

    private func hash(of path: String, cancel: CancelFlag, progress: (UInt64) -> Void) throws -> String {
        let input = open(path, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw CleanupError.system("Checking the archive", errno) }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)  // read from the storage, not from what was just cached
        return try pump(from: input, to: nil, cancel: cancel, progress: progress)
    }

    private func commit(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { throw CleanupError.system("Committing to storage", errno) }
    }

    /// Makes sure the final name is on the drive too. Otherwise a drive pulled out right away still has the file under its temporary name.
    /// A server takes care of this by itself.
    private func commitName(of path: String) throws {
        guard try Mount.containing(path).isLocal else { return }
        let parent = (path as NSString).deletingLastPathComponent
        guard ds_flush_volume(parent) != 0 else { return }
        let fd = open(parent, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CleanupError.system("Committing to storage", errno) }
        defer { close(fd) }
        try commit(fd)
    }

    /// Reads and writes to the end while computing the SHA-256.
    private func pump(from input: Int32, to output: Int32?, cancel: CancelFlag, progress: (UInt64) -> Void) throws -> String {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunk, alignment: 16_384)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        var total: UInt64 = 0
        while true {
            try cancel.check()
            let count = read(input, buffer.baseAddress, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw CleanupError.system("Reading", errno)
            }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            if let output {
                var offset = 0
                while offset < count {
                    let n = write(output, buffer.baseAddress! + offset, count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw CleanupError.system("Writing", errno)
                    }
                    offset += n
                }
            }
            total += UInt64(count)
            progress(total)
        }
        return Self.hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}

/// The system tar (bsdtar). Keeps permissions, symbolic links and extended attributes.
private final class TarProcess {
    let process = Process()
    private let errors = Pipe()
    private var message = Data()
    private let reading = DispatchGroup()

    init(_ arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        process.standardError = errors
    }

    func start() throws {
        signal(SIGPIPE, SIG_IGN)  // if tar dies first, the app only gets an error
        do { try process.run() } catch { throw CleanupError.archiveFailed(error.localizedDescription) }
        reading.enter()
        DispatchQueue.global().async { [self] in
            message = errors.fileHandleForReading.readDataToEndOfFile()
            reading.leave()
        }
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    func finish() throws {
        process.waitUntilExit()
        reading.wait()
        guard process.terminationStatus == 0 else {
            let lines = String(decoding: message, as: UTF8.self).split(separator: "\n")
            throw CleanupError.archiveFailed(lines.first.map(String.init) ?? String(localized: "tar exited with code \(process.terminationStatus)"))
        }
    }
}
