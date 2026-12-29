import Foundation

public enum Permissions {
    public enum Access: Equatable, Sendable {
        case granted, denied
        /// None of the files used for the check exist
        case unknown
    }

    /// Places that open only with Full Disk Access. Trying to open them must not bring up a permission prompt.
    /// There are several because each macOS version lacks some of them.
    static func accessProbes(home: String = NSHomeDirectory()) -> [String] {
        ["/Library/Application Support/com.apple.TCC/TCC.db", home + "/Library/Safari", home + "/Library/Mail",
         home + "/Library/Application Support/com.apple.TCC/TCC.db"]
    }

    /// If any of them opens, access is granted. Files that do not exist are ignored.
    static func access(probes: [String]) -> Access {
        var denied = false
        for path in probes {
            let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            if fd >= 0 {
                close(fd)
                return .granted
            }
            if errno == EPERM || errno == EACCES { denied = true }
        }
        return denied ? .denied : .unknown
    }

    public static func hasFullDiskAccess() -> Bool { access(probes: accessProbes()) == .granted }

    public static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    /// Folders that bring up a prompt or are blocked without permission. Without it they are not opened but shown as needing permission.
    public static func protectedPaths(home: String = NSHomeDirectory()) -> Set<String> {
        let inHome = [
            ".Trash", "Desktop", "Documents", "Downloads",
            "Pictures/Photos Library.photoslibrary", "Pictures/Photo Booth Library",
            "Music/Music", "Movies/TV",
            "Library/Application Support/AddressBook", "Library/Application Support/CallHistoryDB",
            "Library/Application Support/CallHistoryTransactions",
            "Library/Application Support/CloudDocs", "Library/Application Support/FileProvider",
            "Library/Application Support/MobileSync", "Library/Application Support/com.apple.TCC",
            "Library/Application Support/com.apple.sharedfilelist", "Library/Application Support/Knowledge",
            "Library/Accounts", "Library/Biome", "Library/Calendars", "Library/CloudStorage",
            "Library/Containers", "Library/Cookies", "Library/CoreFollowUp", "Library/Daemon Containers",
            "Library/Group Containers", "Library/HomeKit", "Library/IdentityServices",
            "Library/IntelligencePlatform", "Library/Mail", "Library/Messages", "Library/Metadata/CoreSpotlight",
            "Library/Mobile Documents", "Library/PersonalizationPortrait", "Library/Reminders",
            "Library/Safari", "Library/Sharing", "Library/Shortcuts", "Library/StatusKit",
            "Library/Suggestions", "Library/Weather", "Library/com.apple.aiml.instrumentation",
            "Library/Caches/CloudKit", "Library/Caches/FamilyCircle", "Library/Caches/com.apple.HomeKit",
            "Library/Caches/com.apple.Safari", "Library/Caches/com.apple.containermanagerd",
            "Library/Caches/com.apple.ap.adprivacyd", "Library/Caches/com.apple.findmy.fmfcore",
            "Library/Caches/com.apple.findmy.fmipcore", "Library/Caches/com.apple.homed",
        ]
        return Set(inHome.map { home + "/" + $0 })
    }

    /// This user's temporary folders (real paths, symbolic links resolved)
    static func temporaryParents() -> Set<String> {
        var paths: Set<String> = ["/private/tmp"]
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0, let real = realpath(buffer, nil) {
            paths.insert(String(cString: real))
            free(real)
        }
        return paths
    }

    /// Scan settings that fit the current permission
    public static func scanOptions(fullDiskAccess: Bool, home: String = NSHomeDirectory()) -> ScanOptions {
        var options = ScanOptions()
        options.temporaryParents = temporaryParents()
        if !fullDiskAccess { options.permissionSkips = protectedPaths(home: home) }
        return options
    }
}

/// Capacity of the startup disk
public struct VolumeSpace: Equatable, Sendable {
    public let total: UInt64
    public let free: UInt64
    public var used: UInt64 { total > free ? total - free : 0 }

    public static func startupDisk() -> VolumeSpace { of(path: "/System/Volumes/Data") ?? VolumeSpace(total: 0, free: 0) }

    public static func of(path: String) -> VolumeSpace? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let block = UInt64(fs.f_bsize)
        return VolumeSpace(total: UInt64(fs.f_blocks) * block, free: UInt64(fs.f_bavail) * block)
    }
}

public extension UInt64 {
    /// Short, like "12.4GB". Uses decimal units like Finder.
    var sizeText: String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(self)
        var index = 0
        while value >= 999.5, index < units.count - 1 { value /= 1000; index += 1 }
        let digits = index < 2 || value >= 99.95 ? 0 : (value >= 9.995 ? 1 : 2)
        return String(format: "%.\(digits)f%@", value, units[index])
    }
}
