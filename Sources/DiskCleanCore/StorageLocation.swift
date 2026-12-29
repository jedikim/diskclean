import Foundation
import NetFS

/// The folder the user chose for archives, on an external drive or a network share.
/// Remembers the volume itself rather than its path, because it may be mounted under another name next time.
public struct StorageLocation: Codable, Equatable, Sendable {
    public enum Volume: Codable, Equatable, Sendable {
        /// Some file systems have no UUID. Such a drive is recognized by its name.
        case drive(uuid: String?)
        /// Address of a share, such as `smb://user@nas.local/backup`. Never contains a password.
        case share(address: String)
    }

    public static let folderName = "DiskClean Archive"
    /// Names the archive folder has had, newest first. Archives in all of them can be restored.
    static let folderNames = [folderName, "diskclean-임시보관"]

    public let volume: Volume
    public let volumeName: String
    /// The chosen folder relative to the top of the volume. Empty for the top itself.
    public let subfolder: String

    init(volume: Volume, volumeName: String, subfolder: String = "") {
        self.volume = volume
        self.volumeName = volumeName
        self.subfolder = subfolder
    }

    /// Checks a folder the user picked. Can touch the network, so do not call it on the main thread.
    public init(folder: URL) throws {
        guard let resolved = realpath(folder.path, nil) else { throw CleanupError.failed(folder.lastPathComponent, errno) }
        var path = String(cString: resolved)
        free(resolved)
        // Picking the archive folder itself means the folder that holds it.
        if Self.folderNames.contains(where: { (path as NSString).lastPathComponent == $0 }) { path = (path as NSString).deletingLastPathComponent }

        let mount = try Mount.containing(path)
        guard mount.disk == nil || mount.disk != (try? Mount.containing("/System/Volumes/Data"))?.disk else { throw CleanupError.storageOnStartupDisk }
        guard !mount.isReadOnly else { throw CleanupError.storageReadOnly }

        let values = try? URL(fileURLWithPath: mount.path).resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey, .volumeURLForRemountingKey])
        volumeName = values?.volumeName ?? (mount.path as NSString).lastPathComponent
        subfolder = String(path.dropFirst(mount.path.count).drop { $0 == "/" })
        if mount.isLocal {
            volume = .drive(uuid: values?.volumeUUIDString)
        } else {
            let fallback = mount.source.hasPrefix("//") ? "smb:" + mount.source : mount.source
            volume = .share(address: Self.withoutPassword(values?.volumeURLForRemounting?.absoluteString ?? fallback))
        }
    }

    // MARK: Text for the screen

    /// "Backup SSD" or "Backup SSD › Mac"
    public var title: String { ([volumeName] + subfolder.split(separator: "/").map(String.init)).joined(separator: " › ") }

    /// The address without the user name, or nil for a drive
    public var server: String? {
        guard case .share(let address) = volume else { return nil }
        guard let parts = URLComponents(string: address), let host = parts.host else { return volumeName }
        return host + parts.path
    }

    // MARK: Connecting

    /// Where the chosen folder is now, if its volume is connected. Returns at once without touching the network.
    public func connectedPath() -> String? {
        Mount.all().first(where: matches).map { subfolder.isEmpty ? $0.path : $0.path + "/" + subfolder }
    }

    func matches(_ mount: Mount) -> Bool {
        switch volume {
        case .share(let address): return Self.isSame(address, mount)
        case .drive(let uuid):
            guard mount.isLocal, let values = try? URL(fileURLWithPath: mount.path).resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey]) else { return false }
            return uuid.map { $0 == values.volumeUUIDString } ?? (values.volumeUUIDString == nil && values.volumeName == volumeName)
        }
    }

    /// Whether a mount is the share at this address. Many servers show every account other contents under the same address,
    /// so if both name an account, it must be the same.
    private static func isSame(_ address: String, _ mount: Mount) -> Bool {
        guard !mount.isLocal, let wanted = Endpoint(address), let found = Endpoint(mount.source), wanted == found else { return false }
        if let one = wanted.account, let other = found.account, one != other { return false }
        let kinds = ["smbfs": "smb", "afpfs": "afp", "nfs": "nfs", "webdav": "http"]
        guard let one = wanted.kind, let other = kinds[mount.type] else { return true }
        return one == other
    }

    /// Connects to the share if needed. macOS itself asks for the login and keeps it in the keychain.
    /// Can take several seconds, so do not call it on the main thread.
    public func connect() throws -> String {
        if let path = connectedPath() { return path }
        guard case .share(let address) = volume else {
            throw CleanupError.storageUnavailable(String(localized: "Connect “\(volumeName)” to this Mac and try again"))
        }
        let mounted = try Self.mount(address)
        return connectedPath() ?? (subfolder.isEmpty ? mounted : mounted + "/" + subfolder)
    }

    /// Connects to a server address typed by the user and returns the top folder of the share.
    public static func connect(address: String) throws -> URL {
        guard let normalized = normalized(address: address) else { throw CleanupError.badAddress }
        return URL(fileURLWithPath: try mount(normalized))
    }

    /// Accepts `smb://server/share`, `server/share` and `\\server\share`.
    static func normalized(address: String) -> String? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        if !text.contains("://") { text = "smb://" + text.drop { $0 == "/" } }
        guard let scheme = text.components(separatedBy: "://").first?.lowercased(), ["smb", "cifs", "afp", "nfs", "http", "https"].contains(scheme),
              let endpoint = Endpoint(text), !endpoint.host.contains(" "), let url = URL(string: text) else { return nil }
        return url.absoluteString
    }

    private static func mount(_ address: String) throws -> String {
        guard let url = URL(string: address) else { throw CleanupError.badAddress }
        func existing() -> String? { Mount.all().first { isSame(address, $0) }?.path }
        // Mounting it again would only add a second copy of the volume in Finder.
        if let path = existing() { return path }
        var points: Unmanaged<CFArray>?
        let code = NetFSMountURLSync(url as CFURL, nil, nil, nil, nil, nil, &points)
        let mounted = points?.takeRetainedValue() as? [String]
        // EEXIST: already connected, for example under another name of the same server
        guard code == 0 || code == EEXIST, let path = mounted?.first ?? existing() else {
            if code == ECANCELED || code == -128 { throw CleanupError.cancelled }
            throw CleanupError.storageUnavailable(reason(code))
        }
        return path
    }

    /// Why connecting failed. The negative codes are the ones of NetFS, which has no texts for them.
    static func reason(_ code: Int32) -> String {
        switch code {
        case 0, EEXIST: String(localized: "it is already connected, perhaps with another account. Disconnect it in Finder and try again")
        case ENOENT, ENODEV, ENXIO, -5998: String(localized: "there is no such shared folder on the server")
        case EAUTH, EACCES, EPERM, -5999, -5045, -5046: String(localized: "the server did not accept this account")
        case EHOSTUNREACH, EHOSTDOWN, ENETUNREACH, ENETDOWN, ETIMEDOUT, ECONNREFUSED, ECONNRESET: String(localized: "the server does not answer")
        case -5996, -5997: String(localized: "the server only offers a connection that macOS does not support")
        default: code > 0 ? String(cString: strerror(code)) : String(localized: "error \(code)")
        }
    }

    private static func withoutPassword(_ address: String) -> String {
        guard var parts = URLComponents(string: address), parts.password != nil else { return address }
        parts.password = nil
        return parts.string ?? address
    }

    /// Server and folder of a share, read from an address (`smb://user@nas.local/backup`) or a mount source (`//user@nas.local/backup`, `nas:/export`).
    struct Endpoint: Equatable {
        let host: String
        let path: String
        /// nil if the text does not name one
        let account: String?
        /// "smb", "afp", "nfs" or "http", or nil for a mount source, which does not say
        let kind: String?

        static func == (one: Endpoint, other: Endpoint) -> Bool { one.host == other.host && one.path == other.path }

        init?(_ text: String) {
            var authority: Substring, folder: Substring
            if let start = text.range(of: "://")?.upperBound ?? (text.hasPrefix("//") ? text.index(text.startIndex, offsetBy: 2) : nil) {
                let rest = text[start...]
                let slash = rest.firstIndex(of: "/") ?? rest.endIndex
                (authority, folder) = (rest[..<slash], rest[slash...])
            } else if let colon = text.range(of: ":/") {
                (authority, folder) = (text[..<colon.lowerBound], text[text.index(before: colon.upperBound)...])
            } else { return nil }
            let scheme = text.range(of: "://").map { text[..<$0.lowerBound].lowercased() }
            kind = scheme.map { ["cifs": "smb", "https": "http"][$0] ?? $0 }
            var user: Substring?
            if let at = authority.lastIndex(of: "@") {
                user = authority[..<at].prefix { $0 != ":" }  // without the password
                user = user?.split(separator: ";").last  // without the domain
                authority = authority[authority.index(after: at)...]
            }
            for port in [":445", ":548", ":2049"] where authority.hasSuffix(port) { authority = authority.dropLast(port.count) }

            func plain(_ part: Substring) -> String {
                (part.removingPercentEncoding ?? String(part)).precomposedStringWithCanonicalMapping.lowercased()
            }
            account = user.map(plain).flatMap { $0.isEmpty ? nil : $0 }
            // The same server can appear as "nas", "nas.local" or "nas._smb._tcp.local".
            var name = plain(authority)
            if name.hasSuffix(".") { name.removeLast() }
            for suffix in ["._smb._tcp.local", "._afpovertcp._tcp.local", "._nfs._tcp.local", ".local"] where name.hasSuffix(suffix) {
                name.removeLast(suffix.count)
                break
            }
            host = name
            path = plain(folder).split(separator: "/").joined(separator: "/")
            guard !host.isEmpty, !path.isEmpty else { return nil }
        }
    }
}

/// A mounted volume
struct Mount {
    let path: String
    let source: String
    let type: String
    let isLocal: Bool
    let isReadOnly: Bool

    private init(_ entry: statfs) {
        var entry = entry
        func text<T>(_ field: inout T) -> String { withUnsafeBytes(of: &field) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) } }
        path = text(&entry.f_mntonname)
        source = text(&entry.f_mntfromname)
        type = text(&entry.f_fstypename)
        isLocal = entry.f_flags & UInt32(MNT_LOCAL) != 0
        isReadOnly = entry.f_flags & UInt32(MNT_RDONLY) != 0
    }

    init(path: String, source: String, type: String, isLocal: Bool, isReadOnly: Bool = false) {
        (self.path, self.source, self.type, self.isLocal, self.isReadOnly) = (path, source, type, isLocal, isReadOnly)
    }

    /// The physical disk, such as "disk3" for /dev/disk3s5. Volumes on the same disk share its free space.
    var disk: String? {
        guard source.hasPrefix("/dev/disk") else { return nil }
        return "disk" + source.dropFirst("/dev/disk".count).prefix { $0.isNumber }
    }

    static func containing(_ path: String) throws -> Mount {
        var entry = statfs()
        guard statfs(path, &entry) == 0 else { throw CleanupError.failed((path as NSString).lastPathComponent, errno) }
        return Mount(entry)
    }

    /// Everything mounted now. Uses what the system already knows, so a server that does not answer cannot make it hang.
    static func all() -> [Mount] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        guard count > 0, let list else { return [] }
        defer { free(list) }
        return (0..<Int(count)).map { Mount(list[$0]) }
    }
}
