import CDirScan
import Foundation

/// Kinds of files. The values follow the order of DS_KIND_* in CDirScan.h.
public enum FileKind: Int, CaseIterable, Codable, Sendable {
    case other, image, video, audio, model, archive, document, code, database, binary

    public var label: String {
        switch self {
        case .other: String(localized: "Other")
        case .image: String(localized: "Images")
        case .video: String(localized: "Video")
        case .audio: String(localized: "Audio")
        case .model: String(localized: "AI models")
        case .archive: String(localized: "Archives")
        case .document: String(localized: "Documents")
        case .code: String(localized: "Code")
        case .database: String(localized: "Databases")
        case .binary: String(localized: "Binaries")
        }
    }

    public static func of(name: String) -> FileKind {
        FileKind(rawValue: Int(ds_kind_for_name(name))) ?? .other
    }
}

/// Bytes per kind. There are hundreds of thousands of nodes, so they are packed into 32 bits in units of 4KiB.
public struct KindSizes: Equatable, Sendable {
    private var units = SIMD16<UInt32>(repeating: 0)
    private static let unit: UInt64 = 4096

    public init() {}

    public subscript(kind: FileKind) -> UInt64 {
        get { UInt64(units[kind.rawValue]) * Self.unit }
        set { units[kind.rawValue] = UInt32(clamping: (newValue + Self.unit - 1) / Self.unit) }
    }

    public static func += (a: inout KindSizes, b: KindSizes) { a.units = a.units &+ b.units }

    /// Stops at 0 so that subtracting twice does not wrap around.
    public static func -= (a: inout KindSizes, b: KindSizes) {
        a.units = a.units &- pointwiseMin(a.units, b.units)
    }

    public var total: UInt64 { FileKind.allCases.reduce(0) { $0 + self[$1] } }

    /// (kind, share) from largest to smallest. The shares add up to 1.
    public var shares: [(kind: FileKind, share: Double)] {
        let sum = total
        guard sum > 0 else { return [] }
        return FileKind.allCases
            .map { ($0, Double(self[$0]) / Double(sum)) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
    }

    public func share(of kinds: FileKind...) -> Double {
        let sum = total
        guard sum > 0 else { return 0 }
        return Double(kinds.reduce(0) { $0 + self[$1] }) / Double(sum)
    }
}

/// Marks that tell what a folder is. The values match DS_MARK_* in CDirScan.h.
public struct Markers: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let git = Markers(rawValue: 1 << 0)
    public static let packageJSON = Markers(rawValue: 1 << 1)
    public static let cargo = Markers(rawValue: 1 << 2)
    public static let pyvenv = Markers(rawValue: 1 << 3)
    public static let cacheDirTag = Markers(rawValue: 1 << 4)
    public static let gradle = Markers(rawValue: 1 << 5)
    public static let podfile = Markers(rawValue: 1 << 6)
    public static let pubspec = Markers(rawValue: 1 << 7)
    public static let pyproject = Markers(rawValue: 1 << 8)
    public static let cmake = Markers(rawValue: 1 << 9)
    public static let env = Markers(rawValue: 1 << 10)
    public static let key = Markers(rawValue: 1 << 11)
    public static let swiftPM = Markers(rawValue: 1 << 12)
    /// A folder with only requirements.txt may be a set of scripts, so it does not count as a build project.
    public static let requirements = Markers(rawValue: 1 << 13)
    public static let socket = Markers(rawValue: 1 << 14)
    /// A LevelDB data folder (the .log in it is data, not a log)
    public static let levelDB = Markers(rawValue: 1 << 15)

    /// Marks of the top folder of a code project
    public static let project: Markers = [
        .git, .packageJSON, .cargo, .gradle, .podfile, .pubspec, .pyproject, .cmake, .swiftPM, .requirements,
    ]
}
