import XCTest
@testable import DiskCleanCore

/// Every test uses a new temporary folder and deletes it afterwards. The user's files are never touched.
class TempDirTestCase: XCTestCase {
    private(set) var tmp: URL!

    override func setUpWithError() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        // /var is a symbolic link to /private/var, so use the real path.
        let real = base.path.hasPrefix("/var/") ? "/private" + base.path : base.path
        tmp = URL(fileURLWithPath: real).appendingPathComponent("diskclean-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        _ = try? run("/bin/chmod", ["-R", "u+rwx", tmp.path])
        try FileManager.default.removeItem(at: tmp)
    }

    @discardableResult
    func file(_ rel: String, bytes: Int = 10) throws -> URL {
        try write(rel, Data(repeating: 7, count: bytes))
    }

    @discardableResult
    func write(_ rel: String, _ data: Data) throws -> URL {
        let url = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    @discardableResult
    func dir(_ rel: String) throws -> URL {
        let url = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    func inode(_ url: URL) -> UInt64 {
        var st = stat()
        return lstat(url.path, &st) == 0 ? st.st_ino : 0
    }

    @discardableResult
    func run(_ tool: String, _ args: [String], cwd: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        process.currentDirectoryURL = cwd
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
