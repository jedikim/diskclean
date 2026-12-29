import Foundation

public enum CleanCategory: String, CaseIterable, Codable, Sendable {
    case redownload, generated, review, important, locked

    public var label: String {
        switch self {
        case .redownload: String(localized: "Re-downloadable")
        case .generated: String(localized: "Test & generated")
        case .review: String(localized: "Needs review")
        case .important: String(localized: "Important")
        case .locked: String(localized: "Locked")
        }
    }
}

public struct Verdict: Equatable, Sendable {
    public let category: CleanCategory
    public let ruleID: String
    public let reason: String
    /// How to get it back after deleting it
    public let restoreHint: String?
    /// Whether it goes on the recommendation list
    public let recommended: Bool
    /// A folder that only works as a whole (an app, chat history, an installed library), so nothing inside is recommended separately
    public let sealed: Bool

    init(_ category: CleanCategory, _ ruleID: String, _ reason: LocalizedStringResource, _ hint: LocalizedStringResource? = nil, recommended: Bool = true, sealed: Bool = false) {
        self.init(category, ruleID, text: String(localized: reason), hint: hint.map { String(localized: $0) }, recommended: recommended, sealed: sealed)
    }

    /// For text that is already in the user's language
    init(_ category: CleanCategory, _ ruleID: String, text: String, hint: String? = nil, recommended: Bool = true, sealed: Bool = false) {
        self.category = category
        self.ruleID = ruleID
        self.reason = text
        self.restoreHint = hint
        self.recommended = recommended
        self.sealed = sealed
    }
}

extension Verdict {
    /// Judged only by name or place, so recent changes, models and files missing from Git need checking before a move
    public var needsCloseLook: Bool {
        ["generated-output", "test-folder", "old-copy", "unknown", "unknown-cache", "history", "important", "model-file",
         "old-large", "old-download", "archive", "dump"].contains(ruleID)
    }
}

public struct Candidate: Identifiable {
    public let node: FileNode
    public let path: String
    public let verdict: Verdict
    /// How often this path was deleted before
    public let timesDeleted: Int
    public var id: ObjectIdentifier { node.id }

    public init(node: FileNode, path: String, verdict: Verdict, timesDeleted: Int) {
        self.node = node
        self.path = path
        self.verdict = verdict
        self.timesDeleted = timesDeleted
    }
}

/// Judges by path, name, marker files in the folder and the mix of file kinds. Never reads file contents.
public struct Classifier {
    public var minimumSize: UInt64 = 10_000_000
    private let home: String
    private let locations: ProtectedLocations
    private let timesDeleted: [String: Int]
    private let now: Date

    public init(home: String = NSHomeDirectory(), timesDeleted: [String: Int] = [:], now: Date = Date()) {
        self.home = home
        self.locations = ProtectedLocations(home: home)
        self.timesDeleted = timesDeleted
        self.now = now
    }

    // MARK: Recommendations

    /// Recommendations, largest first. Nothing inside a recommended folder is recommended separately.
    public func candidates(in root: FileNode) -> [Candidate] {
        var found: [Candidate] = []
        visit(root, path: root.path, insideProject: false, into: &found)
        return found.sorted { $0.node.size > $1.node.size }
    }

    private func visit(_ node: FileNode, path: String, insideProject: Bool, into found: inout [Candidate]) {
        guard node.size >= minimumSize, node.state == .ok else { return }
        let times = timesDeleted[path] ?? 0
        let own = ownVerdict(node, path: path, insideProject: insideProject)
        if let verdict = own, verdict.recommended {
            found.append(Candidate(node: node, path: path, verdict: verdict, timesDeleted: times))
            return
        }
        if times > 0, !locations.isLocked(path) {
            let base = fallback(node, path: path)
            let verdict = Verdict(
                base.category == .important ? .important : .review, "history",
                text: String(localized: "Deleted \(times) times before and back again"), hint: base.restoreHint)
            found.append(Candidate(node: node, path: path, verdict: verdict, timesDeleted: times))
            return
        }
        if own?.sealed == true { return }
        let project = insideProject || !node.markers.isDisjoint(with: .project)
        let base = path == "/" ? "/" : path + "/"
        for child in node.children { visit(child, path: base + child.name, insideProject: project, into: &found) }
    }

    /// Judges any item picked on the map. Inside a recommended folder, that folder's verdict applies.
    public func verdict(for node: FileNode) -> Verdict {
        var chain: [FileNode] = []
        var current: FileNode? = node
        while let n = current { chain.append(n); current = n.parent }
        var insideProject = false
        for n in chain.reversed() {
            if let verdict = ownVerdict(n, path: n.path, insideProject: insideProject),
               verdict.recommended || verdict.sealed || n === node { return verdict }
            insideProject = insideProject || !n.markers.isDisjoint(with: .project)
        }
        return fallback(node, path: node.path)
    }

    /// Adds the app or project name to folders whose own name does not say what they belong to.
    public func title(for node: FileNode) -> String {
        let generic: Set<String> = [
            "node_modules", ".venv", "venv", "env", "target", "build", "dist", "out", "caches", "cache", ".cache", "hub", "pkgs",
            "extensions", "store", "registry", "models", "dists", "output", "outputs", "results", "logs", "tmp", "temp", "bin", "lib",
        ]
        let path = node.path
        guard path.hasPrefix(home + "/"), node.bundled == nil else { return node.displayName }
        let parts = path.dropFirst(home.count + 1).split(separator: "/")
        if parts.count > 3, parts[0] == "Library", parts[1] == "Application Support", Self.electronCaches.contains(node.name) {
            // Browsers have a cache of the same name in every profile.
            let profile = parts.first { $0 == "Default" || $0.hasPrefix("Profile ") }
            return profile.map { "\(parts[3]) \($0) › \(node.name)" } ?? "\(parts[2]) › \(node.name)"
        }
        guard parts.count > 1, generic.contains(node.name.lowercased()) || Self.buildCaches[node.name] != nil else { return node.name }
        return "\(parts[parts.count - 2]) › \(node.name)"
    }

    // MARK: Rules

    private struct PathRule {
        let parts: [Substring]
        let verdict: Verdict
        init(_ pattern: String, _ verdict: Verdict) {
            parts = pattern.split(separator: "/")
            self.verdict = verdict
        }
        func matches(_ path: [Substring]) -> Bool {
            path.count == parts.count && zip(parts, path).allSatisfy { $0 == "*" || $0 == $1 }
        }
    }

    /// Path rules relative to the home folder. The first match wins.
    private static let pathRules: [PathRule] = {
        func cache(_ p: String, _ id: String, _ what: LocalizedStringResource, _ how: LocalizedStringResource) -> PathRule {
            PathRule(p, Verdict(.redownload, id, what, how))
        }
        func review(_ p: String, _ id: String, _ what: LocalizedStringResource, _ how: LocalizedStringResource? = nil) -> PathRule {
            PathRule(p, Verdict(.review, id, what, how))
        }
        func generated(_ p: String, _ id: String, _ what: LocalizedStringResource, _ how: LocalizedStringResource? = nil) -> PathRule {
            PathRule(p, Verdict(.generated, id, what, how))
        }
        func keep(_ p: String, _ id: String, _ what: LocalizedStringResource) -> PathRule {
            PathRule(p, Verdict(.important, id, what, recommended: false, sealed: true))
        }
        let auto: LocalizedStringResource = "Rebuilt by the program when needed"
        return [
            // Cannot be obtained again: chat history, wallets, backups
            keep(".claude/projects", "ai-history", "Claude Code chat history"),
            keep(".claude/file-history", "ai-history", "Claude Code file history"),
            keep(".codex/sessions", "ai-history", "Codex chat history"),
            keep(".codex/archived_sessions", "ai-history", "Codex archived chats"),
            keep(".cursor/projects", "ai-history", "Cursor chat history"),
            keep(".lmstudio/conversations", "ai-history", "LM Studio chat history"),
            keep("Library/Application Support/Exodus", "wallet", "Cryptocurrency wallet"),
            keep("Library/Application Support/MobileSync", "phone-backup", "iPhone and iPad backups"),
            keep("Library/Mail", "mail", "Mail"),
            PathRule(".claude", Verdict(.important, "ai-history", "Contains Claude Code settings and chat history", recommended: false)),
            PathRule(".codex", Verdict(.important, "ai-history", "Contains Codex settings and chat history", recommended: false)),
            keep("Library/Messages", "messages", "Messages"),

            // Package managers
            cache(".npm/_cacache", "npm-cache", "npm download cache", "Downloaded again by npm install"),
            cache(".npm/_npx", "npm-cache", "Packages run with npx", "Downloaded again by npx"),
            generated(".npm/_logs", "logs", "npm logs"),
            cache("Library/pnpm/store", "pnpm-store", "pnpm package store", "Downloaded again by pnpm install"),
            cache(".yarn/cache", "yarn-cache", "Yarn cache", "Downloaded again by yarn install"),
            cache(".bun/install/cache", "bun-cache", "Bun cache", "Downloaded again by bun install"),
            cache(".gradle/caches", "gradle-cache", "Gradle cache", "Downloaded again when you build"),
            cache(".gradle/wrapper/dists", "gradle-cache", "Gradle distributions", "Downloaded again when you build"),
            generated(".gradle/daemon", "logs", "Gradle daemon logs"),
            cache(".m2/repository", "maven-cache", "Maven repository", "Downloaded again when you build"),
            cache(".cargo/registry", "cargo-cache", "Cargo package cache", "Downloaded again by cargo build"),
            cache(".cargo/git", "cargo-cache", "Cargo Git cache", "Downloaded again by cargo build"),
            cache("go/pkg/mod", "go-cache", "Go module cache", "Downloaded again by go build"),
            cache(".pub-cache/hosted", "pub-cache", "Dart and Flutter package cache", "Downloaded again by flutter pub get"),
            cache(".pub-cache/git", "pub-cache", "Dart and Flutter Git cache", "Downloaded again by flutter pub get"),
            cache(".cocoapods/repos", "cocoapods", "CocoaPods index", "Downloaded again by pod install"),
            cache("miniconda3/pkgs", "conda-pkgs", "Conda package cache", "Downloaded again by conda install"),
            cache("anaconda3/pkgs", "conda-pkgs", "Conda package cache", "Downloaded again by conda install"),
            cache("miniforge3/pkgs", "conda-pkgs", "Conda package cache", "Downloaded again by conda install"),
            review("miniconda3/envs/*", "conda-env", "Conda environment", "Create it again with conda create"),
            review("anaconda3/envs/*", "conda-env", "Conda environment", "Create it again with conda create"),

            // Versions of development tools. They may be in use, so ask.
            review(".rustup/toolchains/*", "toolchain", "Rust toolchain", "Download it again with rustup toolchain install"),
            review(".nvm/versions/node/*", "toolchain", "Node.js version", "Download it again with nvm install"),
            cache(".nvm/.cache", "nvm-cache", "nvm download cache", "Downloaded again by nvm install"),
            review(".pyenv/versions/*", "toolchain", "Python version", "Download it again with pyenv install"),
            review(".rbenv/versions/*", "toolchain", "Ruby version", "Download it again with rbenv install"),
            review("Library/Android/sdk/*", "android-sdk", "Android SDK component", "Download it again in Android Studio"),
            review(".android/avd/*", "emulator", "Android virtual device", "Data inside the virtual device is lost"),
            cache(".android/cache", "android-cache", "Android tools cache", auto),
            review(".Genymobile/Genymotion/*", "emulator", "Genymotion virtual device", "Data inside the virtual device is lost"),
            review(".vscode/extensions", "editor-ext", "VS Code extensions", "Has to be installed again in VS Code"),
            review(".cursor/extensions", "editor-ext", "Cursor extensions", "Has to be installed again in Cursor"),
            review(".windsurf/extensions", "editor-ext", "Windsurf extensions", "Has to be installed again in Windsurf"),
            review(".local/share/uv/tools/*", "uv-tool", "Command-line tool installed with uv", "Install it again with uv tool install"),
            review(".antigravity/extensions", "editor-ext", "Antigravity extensions", "Has to be installed again in the editor"),

            // Xcode
            cache("Library/Developer/Xcode/DerivedData", "xcode-derived", "Xcode build products", "Built again when you build"),
            cache("Library/Developer/Xcode/iOS DeviceSupport", "xcode-support", "iOS device debug files", "Downloaded again when you connect the device"),
            cache("Library/Developer/CoreSimulator/Caches", "xcode-sim", "Simulator cache", auto),
            review("Library/Developer/CoreSimulator/Devices", "xcode-sim", "Simulator devices", "App data inside the simulators is lost"),
            review("Library/Developer/Xcode/Archives", "xcode-archive", "Archived builds of released apps", "Debug information for released versions is lost"),

            // AI models and tools
            cache(".cache/huggingface/hub", "hf-cache", "Models downloaded from Hugging Face", "Downloaded again when you use the model"),
            cache(".cache/huggingface/xet", "hf-cache", "Hugging Face transfer cache", "Downloaded again when you use the model"),
            cache(".cache/huggingface/datasets", "hf-cache", "Hugging Face dataset cache", "Downloaded again when you use the dataset"),
            review(".ollama/models", "local-models", "Ollama models. May include models you made yourself", "Get downloaded models again with ollama pull"),
            review(".lmstudio/models", "local-models", "LM Studio models. May include models you made yourself", "Get downloaded models again in LM Studio"),
            generated(".dspy_cache", "dspy-cache", "Cache of DSPy results"),
            generated(".codex/generated_images", "ai-images", "Images made by Codex"),
            generated(".codex/log", "logs", "Codex logs"),
            generated(".codex/tmp", "logs", "Codex temporary files"),
            generated(".codex/.tmp", "logs", "Codex temporary files"),
            generated(".claude/debug", "logs", "Claude Code debug logs"),
            cache(".claude/plugins/cache", "app-cache", "Claude Code plugin cache", "Downloaded again when you use the plugin"),

            // General caches and logs
            cache("Library/Caches/Google/*", "app-cache", "Google app cache", auto),
            cache("Library/Caches/*", "app-cache", "App cache", auto),
            cache("Library/Application Support/Caches/*", "app-cache", "App update cache", auto),
            cache("Library/Containers/*/Data/Library/Caches", "app-cache", "App cache", auto),
            cache("Library/Group Containers/*/Library/Caches", "app-cache", "App cache", auto),
            generated("Library/Logs/*", "logs", "App logs"),
        ]
    }()

    /// Judge only what is inside (login tokens and the like are mixed in)
    private static let descendOnly: Set<String> = [".cache/huggingface", "Library/Caches/Google"]

    /// Folders in ~/.cache that are certain to be downloaded or built again. Some programs keep history there, so ask about the rest.
    private static let knownCaches: Set<String> = [
        "uv", "pip", "pipx", "poetry", "torch", "whisper", "puppeteer", "ms-playwright", "node", "node-gyp", "yarn", "pnpm", "bun",
        "deno", "prisma", "typescript", "turbo", "electron", "electron-builder", "fontconfig", "gh", "go-build", "golangci-lint",
        "bazel", "bazelisk", "ccache", "sccache", "zig", "rattler", "conda", "mamba", "pre-commit", "matplotlib", "clip", "cycles",
        "codex-runtimes", "llama.cpp", "helm", "terraform", "composer", "nvim", "mesa_shader_cache",
    ]

    /// Folders that have to be treated like a single file
    private static let bundles: Set<String> = [
        "app", "framework", "xcframework", "bundle", "plugin", "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary",
        "fcpbundle", "logicx", "band", "aplibrary", "sparsebundle", "utm", "pvm", "vmwarevm", "dsym",
    ]

    private static let condaRoots: Set<Substring> = ["miniconda3", "anaconda3", "miniforge3"]

    private static let electronCaches: Set<String> = [
        "Cache", "Code Cache", "GPUCache", "CachedData", "CachedExtensionVSIXs", "CachedProfilesData", "ShaderCache",
        "GrShaderCache", "GraphiteDawnCache", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache", "Crashpad",
        "component_crx_cache", "extensions_crx_cache", "CacheStorage", "ScriptCache",
    ]

    private static let buildCaches: [String: LocalizedStringResource] = [
        ".next": "Next.js build output", ".nuxt": "Nuxt build output", ".turbo": "Turborepo cache",
        ".parcel-cache": "Parcel cache", ".svelte-kit": "SvelteKit build output", ".angular": "Angular cache",
        ".expo": "Expo cache", "__pycache__": "Python bytecode", ".pytest_cache": "pytest cache",
        ".mypy_cache": "mypy cache", ".ruff_cache": "Ruff cache", ".tox": "tox test environments", ".nox": "nox test environments",
        ".dart_tool": "Dart build cache", ".terraform": "Terraform plugins", "DerivedData": "Xcode build products",
        "storybook-static": "Storybook build output",
    ]

    private static let testOutputs: Set<String> = [
        "coverage", "htmlcov", "test-results", "playwright-report", ".playwright-mcp", "test_output", "test-output",
    ]

    private static let outputNames: Set<String> = [
        "output", "outputs", "results", "renders", "render", "rendered", "generated", "generated_images", "samples",
        "temp", "tmp", "frames", "thumbnails", "wandb", "mlruns", "lightning_logs", "runs",
        "logs", "생성", "생성물", "생성그림", "결과", "결과물", "임시",
    ]

    private static let installers: Set<String> = ["dmg", "pkg", "iso", "xip", "ipsw", "apk", "msi", "deb", "vsix"]
    private static let partials: Set<String> = ["part", "crdownload", "download", "partial"]
    private static let dumps: Set<String> = ["log", "hprof", "heapsnapshot"]

    private func ownVerdict(_ node: FileNode, path: String, insideProject: Bool) -> Verdict? {
        if let names = node.bundled {
            return Verdict(.generated, "temp", "\(names.count.formatted()) temporary items unchanged for over 3 days", "Mostly left behind by programs and tests")
        }
        if locations.isLocked(path) { return lockedVerdict(path) }
        guard path.hasPrefix(home + "/") else { return outsideHome(node, path: path) }

        let relative = path.dropFirst(home.count + 1)
        let parts = relative.split(separator: "/")
        let name = node.name

        if Self.descendOnly.contains(String(relative)) { return nil }
        if parts.count >= 3, parts[0] == "Library", parts[1] == "Caches" || parts[1] == "Containers",
           parts[2].hasPrefix("com.apple.") || parts[2] == "CloudKit" {
            return Verdict(.review, "apple-cache", "Cache managed by macOS", "macOS cleans it up by itself", recommended: false)
        }
        if parts.count == 2, parts[0] == ".cache" {
            return Self.knownCaches.contains(String(parts[1]).lowercased())
                ? Verdict(.redownload, "app-cache", "Program cache", "Rebuilt by the program when needed")
                : Verdict(.review, "unknown-cache", "In the cache folder, but check which program it belongs to", "Mostly rebuilt automatically")
        }
        // The editor's Local History sits in the same folder as its caches.
        if parts.count >= 3, parts[0] == "Library", parts[1] == "Caches",
           parts[2] == "JetBrains" || (parts.count == 4 && parts[2] == "Google" && parts[3].hasPrefix("AndroidStudio")) {
            return Verdict(.review, "ide-cache", "Developer tool cache. Also holds the editor’s local change history", "The cache is rebuilt, but the local history is lost")
        }
        if let rule = Self.pathRules.first(where: { $0.matches(parts) }) { return rule.verdict }

        if node.isDirectory {
            let ext = (name as NSString).pathExtension.lowercased()
            if ext == "app" {
                return Verdict(.important, "application", "Installed app", "The app has to be installed again", recommended: false, sealed: true)
            }
            if Self.bundles.contains(ext) {
                return Verdict(.important, "bundle", "A document or library that only works as a whole", recommended: false, sealed: true)
            }
            if name == "site-packages" || (parts.count == 2 && Self.condaRoots.contains(parts[0]) && name != "envs") {
                return Verdict(.review, "installed-library", "Part of an installed Python. Deleting pieces of it breaks it", recommended: false, sealed: true)
            }
        }
        if parts[0] == "Library" {
            if node.isDirectory, parts.count > 3, parts[1] == "Application Support", Self.electronCaches.contains(name) {
                return Verdict(.redownload, "app-cache", "App cache (\(String(parts[2])))", "Rebuilt when you open the app")
            }
            // Never recommend other app data by name alone.
            return node.isDirectory ? nil : fileVerdict(node, parts: parts, insideProject: true)
        }
        // Inside a hidden folder that a tool manages itself, even a familiar name may be part of the tool.
        if parts[0].hasPrefix("."), parts.count > 1 {
            // The virtual environment of an installed tool can carry a cache tag too.
            return node.markers.contains(.cacheDirTag) && !node.markers.contains(.pyvenv)
                ? Verdict(.redownload, "cache-tag", "Folder marked as a cache", "Rebuilt by the program when needed") : nil
        }
        if node.isDirectory {
            return folderVerdict(node, parts: parts, insideProject: insideProject)
        }
        return fileVerdict(node, parts: parts, insideProject: insideProject)
    }

    private func folderVerdict(_ node: FileNode, parts: [Substring], insideProject: Bool) -> Verdict? {
        let name = node.name
        let parentMarkers = node.parent?.markers ?? []
        if name == ".git" { return Verdict(.important, "git", "Git history. Deleting it loses your commits", recommended: false) }
        if name == "node_modules" {
            return Verdict(.redownload, "node-modules", "npm package folder", "Download it again with npm install")
        }
        if node.markers.contains(.pyvenv) {
            return !parentMarkers.isDisjoint(with: [.pyproject, .requirements])
                ? Verdict(.redownload, "venv", "Python virtual environment", "Install it again from requirements or pyproject")
                : Verdict(.review, "venv", "Python virtual environment with no package list next to it", "You have to reinstall the packages yourself")
        }
        if name == "target", node.markers.contains(.cacheDirTag) || parentMarkers.contains(.cargo) {
            return Verdict(.redownload, "build-output", "Rust build products", "Build it again with cargo build")
        }
        if name == "Pods", parentMarkers.contains(.podfile) {
            return Verdict(.redownload, "build-output", "CocoaPods libraries", "Download it again with pod install")
        }
        if name == ".build", parentMarkers.contains(.swiftPM) {
            return Verdict(.redownload, "build-output", "Swift build products", "Build it again with swift build")
        }
        if name == ".gradle", insideProject {
            return Verdict(.redownload, "build-output", "Gradle project cache", "Built again when you build")
        }
        if let what = Self.buildCaches[name] {
            return Verdict(.redownload, "build-output", what, "Created again when you build or run")
        }
        if Self.testOutputs.contains(name) {
            return Verdict(.generated, "test-output", "Test results", "Created again when you run the tests")
        }
        let builders: Markers = name == "out" ? [.packageJSON, .gradle, .cmake] : [.packageJSON, .gradle, .cmake, .pubspec, .pyproject, .cargo]
        if ["build", "dist", "out"].contains(name), !parentMarkers.isDisjoint(with: builders.union([.pyproject, .requirements])) {
            // Call it a build result only if it is mostly code or binaries. Unknown kinds such as 3D files count as work.
            guard !parentMarkers.isDisjoint(with: builders), node.kinds.share(of: .code, .binary) >= 0.6 else {
                return Verdict(.review, "generated-output", "Looks like output made by the project. Check that you can make it again")
            }
            return Verdict(.generated, "build-output", "Build output folder", "Created again when you build")
        }
        if node.markers.contains(.cacheDirTag) {
            return Verdict(.redownload, "cache-tag", "Folder marked as a cache", "Rebuilt by the program when needed")
        }

        // From here on it is a guess by name. Not done inside a tool's hidden folder.
        guard !parts.contains(where: { $0.hasPrefix(".") }) else { return nil }
        let lower = name.precomposedStringWithCanonicalMapping.lowercased()
        let tokens = lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let personal = ["Documents", "Desktop", "Pictures", "Movies", "Music"].contains(String(parts[0]))
        let sensitive = sensitiveContents(node)

        let looksOutput = Self.outputNames.contains(lower) || tokens.last.map {
            ["output", "outputs", "renders", "thumbnails", "생성그림", "생성물", "결과물"].contains($0)
        } == true
        if looksOutput {
            let media = node.kinds.share(of: .image, .video, .audio)
            let reason: LocalizedStringResource = media > 0.5
                ? "Looks like generated output: \(Int(media * 100))% images, video and audio" : "Looks like program output or a temporary folder"
            return judge("generated-output", reason, personal: personal, sensitive: sensitive)
        }
        guard !insideProject else { return nil }
        let testWords: Set = ["test", "tests", "testing", "tmp", "temp", "poc", "playground", "sandbox", "scratch", "테스트", "임시", "연습"]
        // With a repository inside, a folder called test may be real work. Look inside for things to download again instead.
        guard !node.subMarkers.contains(.git) else { return nil }
        if Self.hasTestAffix(lower), testWords.isDisjoint(with: tokens) {
            return Verdict(.review, "test-folder", text: Self.joined("The name contains “test”, so it may be for testing", sensitive))
        }
        if !testWords.isDisjoint(with: tokens) {
            return judge("test-folder", "The name suggests a test folder", personal: personal, sensitive: sensitive)
        }
        if tokens.contains("demo") || tokens.contains("데모") { return Verdict(.review, "test-folder", text: Self.joined("The name suggests a demo folder", sensitive)) }
        let oldWords: Set = ["old", "backup", "bak", "copy", "백업", "복사본", "이전"]
        if !oldWords.isDisjoint(with: tokens) {
            return Verdict(.review, "old-copy", text: Self.joined("Looks like an old version or a backup", sensitive))
        }
        return nil
    }

    /// Names written together, such as `testdrawing` or `pixeltest`. Words such as `latest` are left out.
    private static func hasTestAffix(_ lower: String) -> Bool {
        let ordinary = ["latest", "contest", "greatest", "fastest", "newest", "protest", "attest", "backtest", "testament", "testimonial", "testify"]
        guard !ordinary.contains(where: { lower.hasPrefix($0) || lower.hasSuffix($0) }) else { return false }
        return lower.hasPrefix("test") || lower.hasSuffix("test")
    }

    private func judge(_ id: String, _ reason: LocalizedStringResource, personal: Bool, sensitive: String?) -> Verdict {
        Verdict(personal || sensitive != nil ? .review : .generated, id, text: Self.joined(reason, sensitive))
    }

    /// The reason followed by a second sentence, if there is one
    private static func joined(_ reason: LocalizedStringResource, _ detail: String?) -> String {
        [String(localized: reason), detail].compactMap(\.self).joined(separator: ". ")
    }

    private func sensitiveContents(_ node: FileNode) -> String? {
        var found: [String] = []
        if node.subMarkers.contains(.git) { found.append(String(localized: "a Git repository")) }
        if node.subMarkers.contains(.key) { found.append(String(localized: "key files")) }
        if node.subMarkers.contains(.env) { found.append(String(localized: "environment files")) }
        return found.isEmpty ? nil : String(localized: "Contains \(found.joined(separator: ", "))")
    }

    private func fileVerdict(_ node: FileNode, parts: [Substring], insideProject: Bool) -> Verdict? {
        let ext = (node.name as NSString).pathExtension.lowercased()
        let kind = FileKind.of(name: node.name)
        let inDownloads = parts[0] == "Downloads"
        if Self.installers.contains(ext) {
            // A disk image outside Downloads may be a backup the user made.
            return inDownloads && ext != "dmg" && ext != "iso"
                ? Verdict(.redownload, "installer", "Installer", "Download it again from the maker’s site")
                : Verdict(.review, "installer", "Installer or disk image", "Download it again from where you got it")
        }
        if Self.partials.contains(ext) { return Verdict(.generated, "partial-download", "Unfinished download") }
        if ext == "dmp" { return Verdict(.review, "dump", "Dump file. May be an exported database") }
        // 000123.log in LevelDB is stored data, not a log.
        let stem = (node.name as NSString).deletingPathExtension
        let isDatabaseLog = ext == "log" && (stem.allSatisfy(\.isNumber) || node.parent?.markers.contains(.levelDB) == true)
        if Self.dumps.contains(ext), !isDatabaseLog { return Verdict(.generated, "logs", "Log or dump file") }
        guard parts[0] != "Library" else { return nil }
        if kind == .model, node.size >= 50_000_000 {
            return Verdict(.review, "model-file", "AI model file. Can be downloaded again unless you trained it yourself", "Download it again from where you got it (Hugging Face, Civitai, …)")
        }
        if kind == .archive, inDownloads || node.size >= 100_000_000 {
            return Verdict(.review, "archive", inDownloads ? "Downloaded archive" : "Large archive")
        }
        let days = age(node)
        if inDownloads, days > 90, node.size >= 50_000_000 {
            return Verdict(.review, "old-download", "Download unchanged for \(days) days")
        }
        if !insideProject, days > 180, node.size >= 500_000_000 {
            return Verdict(.review, "old-large", "Large file unchanged for \(days) days")
        }
        return nil
    }

    private func outsideHome(_ node: FileNode, path: String) -> Verdict? {
        let parts = path.split(separator: "/")
        if path.hasPrefix("/private/var/folders/"), parts.count == 7 {
            if parts[5] == "X" {
                return Verdict(.review, "app-clone", "Clone of a running app. It shares space with the original, so deleting it frees almost nothing", recommended: false)
            }
            return parts[5] == "T" ? recentTemporary
                : Verdict(.review, "temp", "Temporary cache used by macOS and apps", "macOS cleans it up by itself", recommended: false)
        }
        if path.hasPrefix("/private/tmp/"), parts.count == 3 { return recentTemporary }
        if path.hasPrefix("/Library/Caches/"), parts.count == 3 {
            return Verdict(.redownload, "app-cache", "App cache", "Rebuilt by the program when needed")
        }
        if parts.first == "Applications" {
            if parts.count == 2, node.name.hasPrefix("Install macOS") {
                return Verdict(.redownload, "installer", "macOS installer app", "Download it again from the App Store")
            }
            return Verdict(.important, "application", "Installed app", "The app has to be installed again", recommended: false)
        }
        if path.hasPrefix("/opt/homebrew/") {
            return Verdict(.important, "homebrew", "Program installed with Homebrew", "Safer to remove with brew uninstall", recommended: false)
        }
        return nil
    }

    private var recentTemporary: Verdict {
        Verdict(.review, "temp", "Temporary files used recently. A running program may be using them", recommended: false)
    }

    private func lockedVerdict(_ path: String) -> Verdict {
        let reason: LocalizedStringResource = path == home + "/.Trash" || path.hasPrefix(home + "/.Trash/")
            ? "This is the Trash. Items sent by this app can be emptied from History"
            : locations.isContainerOnly(path) ? "The folder itself cannot be deleted, but you can go inside and choose items"
            : "Used by the system, so it cannot be deleted"
        return Verdict(.locked, "locked", reason, recommended: false)
    }

    private func fallback(_ node: FileNode, path: String) -> Verdict {
        if locations.isLocked(path) { return lockedVerdict(path) }
        func important(_ reason: LocalizedStringResource) -> Verdict { Verdict(.important, "important", reason, recommended: false) }
        let parts = path.hasPrefix(home + "/") ? path.dropFirst(home.count + 1).split(separator: "/") : []
        if let first = parts.first {
            if ["Documents", "Desktop", "Pictures", "Movies", "Music"].contains(first) { return important("In a folder for personal documents or media") }
            if [".ssh", ".gnupg", ".aws", ".kube", ".config", ".docker"].contains(first) { return important("Contains keys or settings") }
            if first == "Library" { return important("App data. Deleting it may lose the app’s settings or contents") }
        }
        if node.name.hasSuffix(".photoslibrary") { return important("Photo library") }
        if let sensitive = sensitiveContents(node) { return Verdict(.important, "important", text: sensitive, recommended: false) }
        if node.kinds.share(of: .document) > 0.3 || FileKind.of(name: node.name) == .document { return important("Contains many documents") }
        if FileKind.of(name: node.name) == .database { return important("Database file") }
        return Verdict(.review, "unknown", "Could not be judged automatically. Look inside and decide", recommended: false)
    }

    private func age(_ node: FileNode) -> Int {
        guard node.newest > 0 else { return 0 }
        return max(0, Int(now.timeIntervalSince1970 - Double(node.newest)) / 86_400)
    }
}
