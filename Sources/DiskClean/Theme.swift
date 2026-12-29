import DiskCleanCore
import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        })
    }
    static let chartSurface = Color(light: 0xffffff, dark: 0x191919)
    static let neutralFill = Color(light: 0xc9ccd1, dark: 0x4a4d52)
}

extension CleanCategory {
    /// Only things that can be removed get a color. Important and locked are gray.
    var color: Color {
        switch self {
        case .redownload: Color(light: 0x00b894, dark: 0x00a888)
        case .generated: Color(light: 0x257de0, dark: 0x338ced)
        case .review: Color(light: 0xf47230, dark: 0xe76624)
        case .important, .locked: .neutralFill
        }
    }

    var symbol: String {
        switch self {
        case .redownload: "arrow.down.circle"
        case .generated: "sparkles"
        case .review: "questionmark.circle"
        case .important: "exclamationmark.shield"
        case .locked: "lock"
        }
    }

    var explanation: String {
        switch self {
        case .redownload: String(localized: "Can be downloaded or built again")
        case .generated: String(localized: "Looks like output from tests or content generation")
        case .review: String(localized: "May be fine to delete, but needs a look from you")
        case .important: String(localized: "May be hard to get back once deleted")
        case .locked: String(localized: "This app cannot delete these")
        }
    }
}

extension Verdict {
    /// On the map only recommendations get a color. Orange on every folder we could not judge would suggest they are safe to delete.
    var mapCategory: CleanCategory { recommended || category == .locked ? category : .important }
}

extension FileKind {
    /// Fixed order and colors in the ratio bar
    static let chartOrder: [FileKind] = [.image, .video, .audio, .model, .archive, .document, .code, .database, .binary, .other]

    var color: Color {
        switch self {
        case .image: Color(light: 0x257de0, dark: 0x338ced)
        case .video: Color(light: 0xf47230, dark: 0xe76624)
        case .audio: Color(light: 0x00b894, dark: 0x00a888)
        case .model: Color(light: 0xf2a600, dark: 0xd28e05)
        case .archive: Color(light: 0xee7fac, dark: 0xe24d8b)
        case .document: Color(light: 0x008a17, dark: 0x0aac23)
        case .code: Color(light: 0x6a4ce2, dark: 0x9887ef)
        case .database: Color(light: 0xec4647, dark: 0xeb6263)
        case .binary: Color(light: 0x7d828a, dark: 0x8b9098)
        case .other: .neutralFill
        }
    }
}

/// A horizontal stacked bar with a 2pt gap between parts
struct RatioBar: View {
    struct Part: Identifiable {
        let id: String
        let value: Double
        let color: Color
        var help = ""
    }
    let parts: [Part]
    var height: CGFloat = 10

    var body: some View {
        GeometryReader { geometry in
            let shown = parts.filter { $0.value > 0 }
            let total = shown.reduce(0) { $0 + $1.value }
            let width = max(0, geometry.size.width - CGFloat(max(0, shown.count - 1)) * 2)
            HStack(spacing: 2) {
                ForEach(shown) { part in
                    Rectangle().fill(part.color)
                        .frame(width: total > 0 ? max(1, width * part.value / total) : 0)
                        .help(part.help)
                }
            }
            .frame(width: geometry.size.width, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .frame(height: height)
    }
}

struct SizeText: View {
    let bytes: UInt64
    var body: some View { Text(bytes.sizeText).monospacedDigit() }
}

extension Date {
    /// 2026-12-29 19:44
    var shortText: String {
        formatted(Date.VerbatimFormatStyle(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: Calendar(identifier: .gregorian)))
    }
}

/// `@State` became a macro in the macOS 27 SDK, and its plugin comes only with Xcode.
/// Under this name the property wrapper itself is used, so Apple's command line tools are enough to build the app.
typealias ViewState = SwiftUI.State
