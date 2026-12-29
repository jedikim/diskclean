import XCTest
@testable import DiskCleanCore

final class SafetyTests: TempDirTestCase {
    private var safety: SafetyGuard {
        SafetyGuard(locations: ProtectedLocations(home: tmp.path, appSupport: tmp.path + "/Library/Application Support/DiskClean"))
    }

    private func assertRejects(_ expected: CleanupError, _ path: String, inode: UInt64 = 0, line: UInt = #line) {
        XCTAssertThrowsError(try safety.check(path: path, inode: inode), line: line) {
            XCTAssertEqual($0 as? CleanupError, expected, line: line)
        }
    }

    func testAcceptsOrdinaryItem() throws {
        let url = try file("a/한글.txt")
        XCTAssertNoThrow(try safety.check(path: url.path, inode: inode(url)))
    }

    func testRejectsReplacedItem() throws {
        let url = try file("a/x.txt")
        let old = inode(url)
        let other = try file("a/y.txt")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: other, to: url)
        assertRejects(.changed, url.path, inode: old)
    }

    func testRejectsSymlinkInParentPath() throws {
        try file("real/x.txt")
        try FileManager.default.createSymbolicLink(at: tmp.appendingPathComponent("link"), withDestinationURL: tmp.appendingPathComponent("real"))
        assertRejects(.symlinkInPath, tmp.path + "/link/x.txt")
    }

    func testRejectsProtectedAndMalformedPaths() throws {
        try dir("Documents"); try file("Library/Keychains/k"); try file("Library/Application Support/DiskClean/history.sqlite")
        for path in ["", "/", "relative", tmp.path, tmp.path + "/Documents", tmp.path + "/Library/Keychains/k",
                     tmp.path + "/Library/Application Support/DiskClean/history.sqlite", tmp.path + "/a/../Documents",
                     tmp.path + "/a//b", tmp.path + "/a/", "/System/Library", "/usr/bin/true"] {
            assertRejects(.locked, path)
        }
        assertRejects(.missing, tmp.path + "/nothing")
    }

    func testRejectsImmutableAndUnwritable() throws {
        let locked = try file("a/locked.txt")
        try run("/usr/bin/chflags", ["uchg", locked.path])
        assertRejects(.immutable, locked.path)
        try run("/usr/bin/chflags", ["nouchg", locked.path])
        let inside = try file("ro/x.txt")
        try run("/bin/chmod", ["555", tmp.path + "/ro"])
        XCTAssertThrowsError(try safety.check(path: inside.path, inode: 0)) {
            guard case .noPermission = $0 as? CleanupError else { return XCTFail("\($0)") }
        }
    }

    // MARK: Permission check

    /// macOS 27 has no per-user TCC folder. Judging by a file that does not exist would always say "no permission".
    func testAccessProbesExistOnThisMac() {
        let existing = Permissions.accessProbes().filter { var st = stat(); return lstat($0, &st) == 0 }
        XCTAssertFalse(existing.isEmpty, "no file on this macOS can be used for the check")
    }

    func testAccessIsDecidedOnlyByProbesThatExist() throws {
        let open = try file("open.db").path, folder = try dir("folder").path
        let closed = try file("closed.db").path
        try run("/bin/chmod", ["000", closed])
        let missing = tmp.path + "/missing/TCC.db"
        XCTAssertEqual(Permissions.access(probes: [missing, open]), .granted)
        XCTAssertEqual(Permissions.access(probes: [missing, folder]), .granted)
        XCTAssertEqual(Permissions.access(probes: [missing, closed]), .denied)
        XCTAssertEqual(Permissions.access(probes: [missing]), .unknown)
    }

    // MARK: Content check

    private func git(_ args: String..., at rel: String) throws {
        try run("/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + args,
                cwd: tmp.appendingPathComponent(rel))
    }

    func testInspectorFindsUnsavedGitWork() throws {
        try file("p/repo/a.txt")
        try git("init", at: "p/repo"); try git("add", ".", at: "p/repo"); try git("commit", "-m", "x", at: "p/repo")
        let local = ContentInspector().inspect(path: tmp.path + "/p").map(\.text)
        XCTAssertTrue(local.contains { $0.contains("only on this Mac") }, "\(local)")

        try git("init", "--bare", "../../origin.git", at: "p/repo")
        try git("remote", "add", "origin", tmp.path + "/origin.git", at: "p/repo")
        try git("push", "origin", "main", at: "p/repo")
        XCTAssertEqual(ContentInspector.gitFindings(tmp.path + "/p/repo"), [])

        try file("p/repo/b.txt"); try git("add", ".", at: "p/repo"); try git("commit", "-m", "y", at: "p/repo")
        try file("p/repo/c.txt")
        let texts = ContentInspector().inspect(path: tmp.path + "/p").map(\.text)
        XCTAssertTrue(texts.contains("Unpushed commits: 1"), "\(texts)")
        XCTAssertTrue(texts.contains("Uncommitted changes: 1"), "\(texts)")
    }

    func testInspectorDoesNotRunRepositoryCommands() throws {
        try file("repo/a.txt")
        try git("init", at: "repo")
        let proof = tmp.path + "/ran"
        let hook = try write("evil.sh", Data("#!/bin/sh\ntouch '\(proof)'\n".utf8))
        try run("/bin/chmod", ["755", hook.path])
        try git("config", "core.fsmonitor", hook.path, at: "repo")
        _ = ContentInspector().inspect(path: tmp.path + "/repo")
        XCTAssertFalse(FileManager.default.fileExists(atPath: proof))
    }

    func testInspectorFindsKeysDocumentsAndDatabases() throws {
        try file("p/key.env"); try file("p/deep/server.pem"); try file("p/보고서.docx", bytes: 1_200_000)
        try file("p/app.sqlite", bytes: 9_000); try file("p/node_modules/pkg/test.pem")
        let findings = ContentInspector().inspect(path: tmp.path + "/p")
        XCTAssertEqual(findings.filter { $0.text.contains("keys") }.map(\.path).sorted(), [tmp.path + "/p", tmp.path + "/p/deep"])
        XCTAssertTrue(findings.contains { $0.text.hasPrefix("Documents") })
        XCTAssertTrue(findings.contains { $0.text.hasPrefix("Databases") })
        XCTAssertTrue(findings.contains { $0.text.contains("today") && $0.severity == .notice })
    }

    func testCloseLookFindsWorkThatExistsNowhereElse() throws {
        try file("repo/tracked.txt"); try file("repo/out/a.glb"); try file("repo/out/make.py"); try file("repo/out/net.pt", bytes: 9_000)
        try write("repo/.gitignore", Data("out/\n".utf8))
        try git("init", at: "repo"); try git("add", ".", at: "repo"); try git("commit", "-m", "x", at: "repo")
        let inside = ContentInspector().inspect(path: tmp.path + "/repo/out", strict: true)
        XCTAssertTrue(inside.contains { $0.text.contains("Files missing from Git: 3") && $0.severity == .warning }, "\(inside.map(\.text))")
        XCTAssertTrue(inside.contains { $0.text.contains("AI model") && $0.severity == .warning })
        XCTAssertTrue(inside.contains { $0.text.contains("today") && $0.severity == .warning })

        try file("loose/main.py")
        try run("/usr/bin/touch", ["-t", "202001010000", tmp.path + "/loose/main.py"])
        XCTAssertEqual(ContentInspector().inspect(path: tmp.path + "/loose", strict: true).map(\.severity), [.warning])
        XCTAssertEqual(ContentInspector().inspect(path: tmp.path + "/loose"), [])
    }

    func testInspectorIsQuietForPlainOldFolder() throws {
        try file("p/a.png")
        try run("/usr/bin/touch", ["-t", "202001010000", tmp.path + "/p/a.png"])
        XCTAssertEqual(ContentInspector().inspect(path: tmp.path + "/p"), [])
    }
}
