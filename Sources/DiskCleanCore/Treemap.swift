import CoreGraphics
import Foundation

public enum Treemap {
    /// Splits a rectangle into areas proportional to the values (squarified). Give the values largest first. 0 or less becomes an empty rectangle.
    public static func layout(_ values: [Double], in bounds: CGRect) -> [CGRect] {
        var rects = [CGRect](repeating: CGRect(origin: bounds.origin, size: .zero), count: values.count)
        let total = values.reduce(0) { $0 + max($1, 0) }
        guard total > 0, bounds.width > 0, bounds.height > 0 else { return rects }
        let scale = Double(bounds.width * bounds.height) / total
        var free = bounds
        var start = 0
        while start < values.count, values[start] > 0 {
            let side = Double(min(free.width, free.height))
            guard side > 0 else { break }
            // Keep adding to the row until one more would make the shapes worse.
            var end = start
            var sum = 0.0
            var worst = Double.infinity
            while end < values.count, values[end] > 0 {
                let next = sum + values[end] * scale
                let thickness = next / side
                let longest = values[start] * scale / thickness, shortest = values[end] * scale / thickness
                let ratio = max(longest / thickness, thickness / shortest)
                if ratio > worst { break }
                worst = ratio
                sum = next
                end += 1
            }
            let last = end >= values.count || values[end] <= 0
            let alongHeight = free.width >= free.height
            let thickness = last ? (alongHeight ? free.width : free.height) : CGFloat(sum / side)
            var offset: CGFloat = 0
            for i in start..<end {
                let length = CGFloat(values[i] * scale / sum) * CGFloat(side)
                rects[i] = alongHeight
                    ? CGRect(x: free.minX, y: free.minY + offset, width: thickness, height: length)
                    : CGRect(x: free.minX + offset, y: free.minY, width: length, height: thickness)
                offset += length
            }
            if alongHeight {
                free = CGRect(x: free.minX + thickness, y: free.minY, width: max(0, free.width - thickness), height: free.height)
            } else {
                free = CGRect(x: free.minX, y: free.minY + thickness, width: free.width, height: max(0, free.height - thickness))
            }
            start = end
        }
        return rects
    }
}
