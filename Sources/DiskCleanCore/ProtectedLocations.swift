import Foundation

/// Places that must never be deleted as a whole. Used both when judging and right before deleting.
public struct ProtectedLocations: Sendable {
    public let home: String
    /// Everything under these is locked
    let lockedTrees: [String]
    /// Only the folder itself is locked; what is inside can be removed
    let lockedExact: Set<String>
    /// Inside lockedTrees but left open
    let openTrees: [String]

    public init(home: String = NSHomeDirectory(), appSupport: String = HistoryStore.defaultDirectory.path) {
        self.home = home
        lockedTrees = [
            "/System", "/usr", "/bin", "/sbin", "/dev", "/cores", "/etc", "/var", "/tmp", "/Volumes", "/Library",
            "/private/etc", "/private/var", "/.vol", "/Network", "/Users/Shared/.",
            "\(home)/Library/Keychains", "\(home)/.Trash", "\(home)/Library/Application Support/com.apple.TCC",
            appSupport, Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundlePath : appSupport,
        ]
        openTrees = ["/Library/Caches", "/private/var/folders"]
        let homeFolders = [
            "", "/Library", "/Library/Application Support", "/Library/Caches", "/Library/Containers",
            "/Library/Group Containers", "/Library/Preferences", "/Library/Developer", "/Library/Mobile Documents",
            "/Library/CloudStorage", "/Library/Logs", "/Documents", "/Desktop", "/Downloads", "/Pictures", "/Movies",
            "/Music", "/Applications", "/.config", "/.local", "/.ssh", "/.gnupg", "/.cache",
        ]
        lockedExact = Set(
            ["/", "/Users", "/Users/Shared", "/Applications", "/Applications/Utilities", "/opt", "/opt/homebrew",
             "/private", "/private/tmp", "/private/var/folders", "/Library/Caches"]
                + homeFolders.map { home + $0 })
    }

    /// The folder itself cannot be deleted but items inside can be chosen
    func isContainerOnly(_ path: String) -> Bool { lockedExact.contains(path) }

    public func isLocked(_ path: String) -> Bool {
        if lockedExact.contains(path) { return true }
        if path.hasPrefix(home + "/") {
            return lockedTrees.contains { $0.hasPrefix(home + "/") && (path == $0 || path.hasPrefix($0 + "/")) }
        }
        if openTrees.contains(where: { path.hasPrefix($0 + "/") }) {
            // Keep the frame the system creates, such as /private/var/folders/xx/yyyy/T.
            if path.hasPrefix("/private/var/folders/") {
                return path.split(separator: "/").count < 7
            }
            return false
        }
        // Leave other users' home folders alone.
        if path.hasPrefix("/Users/"), !home.hasPrefix(path + "/"),
           !path.hasPrefix("/Users/Shared/") { return true }
        if home.hasPrefix(path + "/") { return true }
        return lockedTrees.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}
