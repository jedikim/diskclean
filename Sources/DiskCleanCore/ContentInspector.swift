import Foundation

public struct Finding: Identifiable, Equatable, Sendable {
    public enum Severity: Int, Sendable { case notice, warning }
    public let severity: Severity
    public let text: String
    public let path: String

    init(_ severity: Severity, _ text: LocalizedStringResource, path: String) {
        self.severity = severity
        self.text = String(localized: text)
        self.path = path
    }

    public var id: String { path + text }
}

/// Looks inside an item before it is moved and collects what the user should know. Read-only.
public struct ContentInspector {
    private static let maxRepositories = 30

    public init() {}

    /// With `strict`, recent changes, model files and files missing from Git also have to be confirmed by the user.
    public func inspect(path: String, strict: Bool = false) -> [Finding] {
        var findings: [Finding] = []
        var options = ScanOptions()
        options.smallDirectory = 0
        options.bigFile = 1 << 20

        guard let result = DiskScanner(options: options).scan(path: path) else {
            // A single file
            var st = stat()
            if lstat(path, &st) == 0, let recent = recentFinding(Int64(st.st_mtimespec.tv_sec), path: path, strict: strict) { findings.append(recent) }
            return findings
        }
        let root = result.root

        var repositories: [String] = []
        var secrets: [String] = []
        root.walk { node in
            guard node.isDirectory else { return false }
            // Repositories and sample keys inside downloaded packages are not the user's.
            if node.name == "node_modules" || node.name == "site-packages" || node.markers.contains(.pyvenv) { return false }
            if node.markers.contains(.git) { repositories.append(node.path) }
            if !node.markers.isDisjoint(with: [.env, .key]) { secrets.append(node.path) }
            return node.name != ".git"
        }

        for repository in repositories.prefix(Self.maxRepositories) { findings += Self.gitFindings(repository) }
        if repositories.count > Self.maxRepositories {
            findings.append(Finding(.warning, "Git repositories: \(repositories.count). Only the first \(Self.maxRepositories) were checked", path: path))
        }
        for folder in secrets.prefix(10) {
            findings.append(Finding(.warning, "Contains keys or environment files", path: folder))
        }
        let documents = root.kinds[.document]
        if documents > 1_000_000 {
            // A few notes next to generated output are only mentioned; many documents have to be confirmed.
            let many = documents > 20_000_000 || root.kinds.share(of: .document) > 0.05
            findings.append(Finding(many ? .warning : .notice, "Documents: \(root.kinds[.document].sizeText)", path: path))
        }
        if root.kinds[.database] > 0 {
            findings.append(Finding(.warning, "Databases: \(root.kinds[.database].sizeText)", path: path))
        }
        if strict { findings += Self.unsavedFindings(root, path: path, hasRepository: !repositories.isEmpty) }
        if let recent = recentFinding(root.newest, path: path, strict: strict) { findings.append(recent) }
        if result.deniedCount > 0 {
            findings.append(Finding(.notice, "Folders that could not be read: \(result.deniedCount)", path: path))
        }
        return findings.sorted { $0.severity.rawValue > $1.severity.rawValue }
    }

    private func recentFinding(_ newest: Int64, path: String, strict: Bool) -> Finding? {
        let days = Int((Date().timeIntervalSince1970 - Double(newest)) / 86_400)
        guard newest > 0, days < 7 else { return nil }
        return Finding(strict ? .warning : .notice, days < 1 ? "Contains files changed today" : "Contains files changed \(days) days ago", path: path)
    }

    /// What may exist nowhere else: model files, files missing from Git
    private static func unsavedFindings(_ root: FileNode, path: String, hasRepository: Bool) -> [Finding] {
        func warn(_ text: LocalizedStringResource) -> Finding { Finding(.warning, text, path: path) }
        var findings: [Finding] = []
        if root.kinds[.model] > 0 { findings.append(warn("AI model files: \(root.kinds[.model].sizeText). If you trained them yourself, they cannot be obtained again")) }
        guard !hasRepository else { return findings }
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1, !FileIdentity.exists(folder + "/.git") { folder = (folder as NSString).deletingLastPathComponent }
        if folder.count > 1 {
            if let tracked = git(folder, ["ls-files", "-z", "--", path]) {
                let count = UInt64(tracked.split(separator: "\0").count)
                if root.files > count { findings.append(warn("Files missing from Git: \((root.files - count).formatted())")) }
            }
        } else if root.kinds[.code] > 0 {
            findings.append(warn("Code missing from Git: \(root.kinds[.code].sizeText)"))
        }
        return findings
    }

    /// Looks for uncommitted or unpushed work. Never runs commands from the repository's own settings.
    static func gitFindings(_ repository: String) -> [Finding] {
        func warn(_ text: LocalizedStringResource) -> Finding { Finding(.warning, text, path: repository) }
        guard let status = git(repository, ["status", "--porcelain", "--ignore-submodules=all"]) else {
            return [warn("The Git repository could not be checked")]
        }
        var findings: [Finding] = []
        let changes = status.split(separator: "\n").count
        if changes > 0 { findings.append(warn("Uncommitted changes: \(changes)")) }
        let remotes = git(repository, ["remote"]) ?? ""
        if remotes.isEmpty {
            findings.append(warn("No remote repository, so this code exists only on this Mac"))
        } else {
            let unpushed = git(repository, ["rev-list", "--count", "--branches", "--not", "--remotes"])
            if let count = unpushed.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), count > 0 {
                findings.append(warn("Unpushed commits: \(count)"))
            }
        }
        if let stash = git(repository, ["stash", "list"]), !stash.isEmpty { findings.append(warn("Contains stashed work")) }
        return findings
    }

    private static func git(_ repository: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", repository] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}
