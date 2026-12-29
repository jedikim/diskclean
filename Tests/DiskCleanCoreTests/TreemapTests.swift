import XCTest
@testable import DiskCleanCore

final class TreemapTests: XCTestCase {
    private let bounds = CGRect(x: 10, y: 20, width: 800, height: 500)

    func testAreaIsProportionalToSize() {
        let values = [500, 300, 120, 60, 15, 4, 1].map(Double.init)
        let rects = Treemap.layout(values, in: bounds)
        for (value, rect) in zip(values, rects) {
            XCTAssertEqual(rect.width * rect.height, 400 * value, accuracy: 0.5)
            XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(rect))
        }
    }

    func testTilesDoNotOverlap() {
        let rects = Treemap.layout((1...60).map { Double(61 - $0) * Double(61 - $0) }, in: bounds)
        for i in rects.indices { for j in rects.indices where j > i {
            let overlap = rects[i].intersection(rects[j])
            XCTAssertLessThan(overlap.isNull ? 0 : overlap.width * overlap.height, 0.01)
        } }
    }

    func testEmptyZeroAndSingleValues() {
        XCTAssertEqual(Treemap.layout([], in: bounds), [])
        XCTAssertEqual(Treemap.layout([5], in: bounds), [bounds])
        XCTAssertEqual(Treemap.layout([0, 0], in: bounds).map(\.width), [0, 0])
        let withZero = Treemap.layout([3, 0], in: bounds)
        XCTAssertEqual(withZero[0], bounds)
        XCTAssertEqual(withZero[1].width, 0)
        XCTAssertEqual(Treemap.layout([1, 2], in: .zero).count, 2)
    }

    func testSizeText() {
        XCTAssertEqual(UInt64(0).sizeText, "0B")
        XCTAssertEqual(UInt64(999).sizeText, "999B")
        XCTAssertEqual(UInt64(1_500_000).sizeText, "1.50MB")
        XCTAssertEqual(UInt64(12_440_000_000).sizeText, "12.4GB")
        XCTAssertEqual(UInt64(999_960_000).sizeText, "1.00GB")
        XCTAssertEqual(UInt64(250_000_000_000).sizeText, "250GB")
    }
}
