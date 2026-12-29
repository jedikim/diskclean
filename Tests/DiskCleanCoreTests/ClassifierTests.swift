import XCTest
@testable import DiskCleanCore

/// Scans a temporary folder as if it were the home folder, then judges it.
final class ClassifierTests: TempDirTestCase {
    private var home: String { tmp.path }

    private func classify(times: [String: Int] = [:], now: Date = Date()) throws -> ([String: Verdict], FileNode, Classifier) {
        var options = ScanOptions()
        options.bigFile = 1
        options.smallDirectory = 0
        let root = try XCTUnwrap(DiskScanner(options: options).scan(path: home)).root
        var classifier = Classifier(home: home, timesDeleted: times.reduce(into: [:]) { $0[home + "/" + $1.key] = $1.value }, now: now)
        classifier.minimumSize = 1
        let found = classifier.candidates(in: root).map { (String($0.path.dropFirst(home.count + 1)), $0.verdict) }
        return (Dictionary(uniqueKeysWithValues: found), root, classifier)
    }

    func testRegenerableFolders() throws {
        try file("app/package.json"); try file("app/node_modules/react/index.js")
        try file("app/.next/cache/a"); try file("app/src/main.ts")
        try file("api/requirements.txt"); try file("api/.venv/pyvenv.cfg"); try file("api/.venv/lib/x.py")
        try file("lone/venv/pyvenv.cfg")
        try file("rusty/Cargo.toml"); try file("rusty/target/debug/bin")
        try file("notrust/target/plan.txt")
        try file(".npm/_cacache/x"); try file(".cache/uv/x"); try file("Library/Caches/com.foo.bar/x")
        try file("Library/Application Support/Slack/Service Worker/CacheStorage/x")
        let (found, _, _) = try classify()
        XCTAssertEqual(found["app/node_modules"]?.category, .redownload)
        XCTAssertEqual(found["app/.next"]?.category, .redownload)
        XCTAssertEqual(found["api/.venv"]?.category, .redownload)
        XCTAssertEqual(found["lone/venv"]?.category, .review)
        XCTAssertEqual(found["rusty/target"]?.category, .redownload)
        XCTAssertNil(found["notrust/target"])
        XCTAssertEqual(found[".npm/_cacache"]?.category, .redownload)
        XCTAssertEqual(found[".cache/uv"]?.category, .redownload)
        XCTAssertEqual(found["Library/Caches/com.foo.bar"]?.category, .redownload)
        XCTAssertEqual(found["Library/Application Support/Slack/Service Worker/CacheStorage"]?.category, .redownload)
        XCTAssertNil(found["app"]); XCTAssertNil(found["app/src"])
    }

    func testGeneratedContentAndTests() throws {
        try file("outputs/images/a.png", bytes: 90_000); try file("outputs/b.txt", bytes: 1_000)
        try file("story/episode_생성그림/a.png", bytes: 9_000)
        try file("testdrawing/a.txt"); try file("pixeltest/a.txt")
        try file("code/chatbot-test/a.txt")
        try file("latest/a.txt"); try file("contest-entry/a.txt")
        try file("repo/.git/HEAD"); try file("repo/tests/a.py")
        try file("test-with-repo/x/.git/HEAD"); try file("test-with-key/key.env")
        try file("Documents/outputs/a.png", bytes: 9_000)
        let (found, _, _) = try classify()
        XCTAssertEqual(found["outputs"]?.category, .generated)
        XCTAssertTrue(try XCTUnwrap(found["outputs"]).reason.contains("%"))
        XCTAssertEqual(found["story/episode_생성그림"]?.category, .generated)
        XCTAssertEqual(found["testdrawing"]?.category, .review)
        XCTAssertEqual(found["pixeltest"]?.category, .review)
        XCTAssertEqual(found["code/chatbot-test"]?.category, .generated)
        XCTAssertNil(found["latest"]); XCTAssertNil(found["contest-entry"])
        XCTAssertNil(found["repo/tests"], "tests inside a repository is source code")
        XCTAssertNil(found["test-with-repo"], "a folder with a repository is never recommended as a whole, even if it is called test")
        XCTAssertEqual(found["test-with-key"]?.category, .review)
        XCTAssertEqual(found["Documents/outputs"]?.category, .review)
    }

    func testFiles() throws {
        try file("Documents/내 백업.dmg"); try file("Downloads/App.dmg"); try file("Downloads/tool.pkg"); try file("Downloads/data.zip"); try file("x/server.log")
        try file("Downloads/movie.crdownload"); try file("Downloads/note.txt")
        try file("models/sd.safetensors", bytes: 50_000_001)
        let (found, _, _) = try classify()
        XCTAssertEqual(found["Downloads/App.dmg"]?.category, .review, "may be a backup the user made")
        XCTAssertEqual(found["Downloads/tool.pkg"]?.category, .redownload)
        XCTAssertEqual(found["Documents/내 백업.dmg"]?.category, .review)
        XCTAssertEqual(found["Downloads/data.zip"]?.category, .review)
        XCTAssertEqual(found["x/server.log"]?.category, .generated)
        XCTAssertEqual(found["Downloads/movie.crdownload"]?.category, .generated)
        XCTAssertNil(found["Downloads/note.txt"])
        XCTAssertEqual(found["models/sd.safetensors"]?.category, .review)
    }

    func testImportantIsNeverRecommended() throws {
        try file(".claude/projects/a/s.jsonl"); try file(".codex/sessions/a.jsonl")
        try file("Library/Application Support/Exodus/wallet"); try file(".ssh/id_ed25519")
        try file("Library/Keychains/login.keychain-db"); try file("Documents/계약서.hwp")
        try file(".cache/huggingface/token"); try file("Library/Caches/com.apple.Safari/x")
        try file("work/.git/HEAD"); try file("work/main.c")
        let (found, root, classifier) = try classify()
        XCTAssertEqual(found.keys.sorted(), [])
        func category(_ rel: String) throws -> CleanCategory {
            classifier.verdict(for: try XCTUnwrap(root.node(at: home + "/" + rel), rel)).category
        }
        XCTAssertEqual(try category(".claude/projects"), .important)
        XCTAssertEqual(try category("Library/Application Support/Exodus"), .important)
        XCTAssertEqual(try category("Documents/계약서.hwp"), .important)
        XCTAssertEqual(try category("work"), .important)
        XCTAssertEqual(try category("work/.git"), .important)
        XCTAssertEqual(try category("Library/Keychains/login.keychain-db"), .locked)
        XCTAssertEqual(try category("Documents"), .locked)
        XCTAssertTrue(classifier.verdict(for: try XCTUnwrap(root.node(at: home + "/Documents"))).reason.contains("you can go inside"))
        XCTAssertFalse(classifier.verdict(for: try XCTUnwrap(root.node(at: home + "/Library/Keychains"))).reason.contains("you can go inside"))
        XCTAssertEqual(classifier.verdict(for: root).category, .locked)
    }

    /// Things that were wrongly recommended when real disks were scanned
    func testNeverReachesIntoInstalledThingsOrHistory() throws {
        try file(".codex/sessions/2026/09/a.jsonl.zst", bytes: 100_000_001)
        try file(".claude/projects/x/node_modules/a.js"); try file(".claude/projects/x/server.log")
        try file("Applications/My Editor.app/Contents/Resources/app/package.json")
        try file("Applications/My Editor.app/Contents/Resources/app/dist/a.js")
        try file("Applications/My Editor.app/Contents/Resources/app/node_modules/a.js")
        try file("miniconda3/lib/python3.12/site-packages/onnx/backend/test/a.py")
        try file("miniconda3/pkgs/a.conda")
        try file(".windsurf/extensions/foo/package.json"); try file(".windsurf/extensions/foo/dist/a.js")
        try file(".tool/package.json"); try file(".tool/node_modules/a.js"); try file(".tool/venv/pyvenv.cfg")
        try file(".tool/cache/CACHEDIR.TAG")
        try file("Pictures/사진.photoslibrary/resources/output/a.jpg")
        try file("sdk/.git/HEAD"); try file("sdk/cache/engine.bin", bytes: 500_000_001)
        let later = Date().addingTimeInterval(400 * 86_400)
        let (found, root, classifier) = try classify(now: later)
        XCTAssertEqual(found.keys.sorted(), [".tool/cache", ".windsurf/extensions", "miniconda3/pkgs"])
        XCTAssertEqual(found[".windsurf/extensions"]?.category, .review)
        let session = try XCTUnwrap(root.node(at: home + "/.codex/sessions/2026/09/a.jsonl.zst"))
        XCTAssertEqual(classifier.verdict(for: session).ruleID, "ai-history")
        let app = try XCTUnwrap(root.node(at: home + "/Applications/My Editor.app/Contents"))
        XCTAssertEqual(classifier.verdict(for: app).category, .important)
    }

    /// Nothing irreplaceable may land in the categories that move without asking or start out ticked.
    func testIrreplaceableThingsAreNotTreatedAsRebuildable() throws {
        try file("pilot/requirements.txt"); try file("pilot/out/scene.glb", bytes: 90_000); try file("pilot/out/make.py", bytes: 9_000)
        try file("web/package.json"); try file("web/out/scene.npz", bytes: 90_000)
        try file("backtest/engine.py"); try file("dumps/prod.dmp")
        try file("db/CURRENT"); try file("db/000123.log"); try file("db/write.log"); try file("other/000007.log")
        try file(".langflow/.langflow-venv/pyvenv.cfg"); try file(".langflow/.langflow-venv/CACHEDIR.TAG")
        try file(".ollama/models/blob"); try file(".lmstudio/models/mine.gguf")
        try file(".cache/lm-studio/conversations/a.json"); try file(".cache/uv/x")
        try file("Library/Caches/JetBrains/IntelliJ/LocalHistory/a"); try file("Library/Caches/Google/AndroidStudio2026.1/LocalHistory/a")
        try file("Library/Caches/Google/Chrome/x")
        let (found, _, _) = try classify()
        for path in ["pilot/out", "web/out", "dumps/prod.dmp", ".ollama/models", ".lmstudio/models", ".cache/lm-studio",
                     "Library/Caches/JetBrains", "Library/Caches/Google/AndroidStudio2026.1"] {
            XCTAssertEqual(found[path]?.category, .review, path)
        }
        for path in ["backtest", "db/000123.log", "db/write.log", "other/000007.log", ".langflow/.langflow-venv"] { XCTAssertNil(found[path], path) }
        XCTAssertNil(found["pilot/out"]?.restoreHint)
        XCTAssertEqual(found[".cache/uv"]?.category, .redownload)
        XCTAssertEqual(found["Library/Caches/Google/Chrome"]?.category, .redownload)
    }

    func testWorkFolderNamedTestIsOpenedInsteadOfRecommendedWhole() throws {
        try file("Documents/player-test/editor/.git/HEAD"); try file("Documents/player-test/editor/Cargo.toml")
        try file("Documents/player-test/editor/target/debug/app"); try file("Documents/player-test/editor/main.rs")
        let (found, root, classifier) = try classify()
        XCTAssertEqual(found.keys.sorted(), ["Documents/player-test/editor/target"])
        let whole = try XCTUnwrap(root.node(at: home + "/Documents/player-test"))
        XCTAssertEqual(classifier.verdict(for: whole).category, .important)
    }

    func testToolFoldersWithHistoryAreImportantInTheMap() throws {
        try file(".claude/projects/a.jsonl"); try file(".claude/debug/x.txt"); try file(".codex/sessions/a.jsonl")
        let (found, root, classifier) = try classify()
        XCTAssertEqual(found.keys.sorted(), [".claude/debug"])
        for name in [".claude", ".codex"] {
            let node = try XCTUnwrap(root.node(at: home + "/" + name))
            XCTAssertEqual(classifier.verdict(for: node).category, .important, name)
        }
    }

    func testTitlesTellGenericFoldersApart() throws {
        try file("Library/Application Support/Notion/Partitions/notion/Service Worker/CacheStorage/x")
        try file("app/package.json"); try file("app/node_modules/x"); try file(".cache/uv/x"); try file(".gradle/caches/x")
        let root = try XCTUnwrap(DiskScanner(options: { var o = ScanOptions(); o.smallDirectory = 0; return o }()).scan(path: home)).root
        func title(_ rel: String) throws -> String { Classifier(home: home).title(for: try XCTUnwrap(root.node(at: home + "/" + rel))) }
        XCTAssertEqual(try title("Library/Application Support/Notion/Partitions/notion/Service Worker/CacheStorage"), "Notion › CacheStorage")
        XCTAssertEqual(try title("app/node_modules"), "app › node_modules")
        XCTAssertEqual(try title(".gradle/caches"), ".gradle › caches")
        XCTAssertEqual(try title(".cache/uv"), "uv")
        try file("Library/Application Support/Google/Chrome/Profile 2/Service Worker/CacheStorage/x")
        let chrome = try XCTUnwrap(DiskScanner(options: { var o = ScanOptions(); o.smallDirectory = 0; return o }()).scan(path: home)).root
        let cache = try XCTUnwrap(chrome.node(at: home + "/Library/Application Support/Google/Chrome/Profile 2/Service Worker/CacheStorage"))
        XCTAssertEqual(Classifier(home: home).title(for: cache), "Chrome Profile 2 › CacheStorage")
    }

    func testOutFolderIsOnlyCalledBuildOutputWhenItLooksLikeOne() throws {
        try file("a/package.json"); try file("a/out/main.js", bytes: 50_000)
        try file("b/pyproject.toml"); try file("b/out/shot.mp4", bytes: 50_000)
        try file("demo/readme.txt")
        let (found, _, _) = try classify()
        XCTAssertEqual(found["a/out"]?.ruleID, "build-output")
        XCTAssertEqual(found["b/out"]?.ruleID, "generated-output")
        XCTAssertNil(found["b/out"]?.restoreHint)
        XCTAssertEqual(found["demo"]?.category, .review)
    }

    func testInsideRecommendedFolderInheritsVerdict() throws {
        try file("app/node_modules/pkg/lib/a.js")
        let (_, root, classifier) = try classify()
        let node = try XCTUnwrap(root.node(at: home + "/app/node_modules/pkg/lib"))
        XCTAssertEqual(classifier.verdict(for: node).ruleID, "node-modules")
    }

    func testHistoryBringsBackFoldersDeletedBefore() throws {
        try file("scrapes/a.html"); try file("app/node_modules/x"); try file("Documents/drafts/a.md")
        let (found, _, _) = try classify(times: ["scrapes": 3, "app/node_modules": 2, "Documents/drafts": 1])
        XCTAssertEqual(found["scrapes"]?.ruleID, "history")
        XCTAssertTrue(try XCTUnwrap(found["scrapes"]).reason.contains("3 times"))
        XCTAssertEqual(found["app/node_modules"]?.ruleID, "node-modules")
        XCTAssertEqual(found["Documents/drafts"]?.category, .important)
    }

    func testOldLargeDownloads() throws {
        try file("Downloads/talk.mp4", bytes: 51_000_000)
        XCTAssertNil(try classify().0["Downloads/talk.mp4"])
        let later = Date().addingTimeInterval(100 * 86_400)
        XCTAssertEqual(try classify(now: later).0["Downloads/talk.mp4"]?.ruleID, "old-download")
    }

    func testLockedLocations() {
        let places = ProtectedLocations(home: "/Users/me", appSupport: "/Users/me/Library/Application Support/DiskClean")
        for path in ["/", "/Users", "/Users/me", "/Users/me/Library", "/Users/me/Documents", "/Users/other/x", "/System/x",
                     "/Library/Extensions", "/private/var/db", "/private/var/folders/ab", "/private/var/folders/ab/cd/T",
                     "/Users/me/Library/Keychains/x", "/Users/me/.Trash/x", "/Applications", "/Volumes/backup/x",
                     "/Users/me/Library/Application Support/DiskClean/history.sqlite"] {
            XCTAssertTrue(places.isLocked(path), path)
        }
        for path in ["/Users/me/x", "/Users/me/Documents/x", "/Library/Caches/x", "/private/tmp/x", "/Applications/Foo.app",
                     "/private/var/folders/ab/cd/T/x", "/Users/me/Library/Caches/x", "/Users/meow"] {
            XCTAssertEqual(places.isLocked(path), path == "/Users/meow", path)
        }
    }
}
