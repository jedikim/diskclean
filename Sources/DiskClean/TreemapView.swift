import DiskCleanCore
import SwiftUI

struct Tile {
    enum Content {
        case node(FileNode)
        /// Small items that are not shown one by one
        case small(parent: FileNode)
        case unseen
        /// A group on the recommendations map
        case category
    }
    let content: Content
    let id: String
    let title: String
    let size: UInt64
    let category: CleanCategory?
    let depth: Int
    /// Has other tiles inside, so it gets a title strip at the top
    var isGroup = false
    var rect: CGRect
    var node: FileNode? { if case .node(let node) = content { node } else { nil } }
}

/// A map proportional to size. Tiles are drawn in one pass instead of being views, so it stays fast with many items.
struct TreemapView: View {
    enum Source: Equatable { case candidates, folder(ObjectIdentifier) }

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let source: Source
    let build: (CGSize) -> [Tile]
    let open: (FileNode) -> Void

    @ViewState private var tiles: [Tile] = []
    @ViewState private var previous: [String: CGRect] = [:]
    @ViewState private var blend = 1.0
    @ViewState private var hovered: String?
    @ViewState private var pointer = CGPoint.zero

    private struct Key: Equatable { let source: Source; let revision: Int; let size: CGSize }

    var body: some View {
        GeometryReader { geometry in
            canvas
                .contentShape(Rectangle())
                .onContinuousHover(perform: hover)
                .gesture(taps)
                .contextMenu { menu }
                .overlay(alignment: .topLeading) { tooltip(in: geometry.size) }
                .onChange(of: Key(source: source, revision: model.revision, size: geometry.size), initial: true) { old, new in
                    let same = old.source == new.source && old.size == new.size
                    relayout(new.size, animated: same && !tiles.isEmpty)
                }
        }
        .accessibilityElement()
        .accessibilityLabel("Map proportional to size. The list on the left has the same contents")
    }

    private var canvas: some View {
        TreemapCanvas(tiles: tiles, previous: previous, blend: blend, hovered: hovered, focus: model.focus?.id,
                      selected: { model.isSelected($0) }, moving: model.moving)
    }

    private func hover(_ phase: HoverPhase) {
        switch phase {
        case .active(let point):
            pointer = point
            hovered = tile(at: point)?.id
        case .ended: hovered = nil
        }
    }

    /// Click: details. Double-click: go inside. ⌘-click: select.
    private var taps: some Gesture {
        let double = SpatialTapGesture(count: 2).onEnded { tap in
            if let node = tile(at: tap.location)?.node { open(node) }
        }
        let command = SpatialTapGesture().modifiers(.command).onEnded { tap in
            if let node = tile(at: tap.location)?.node { model.toggle(node) }
        }
        let single = SpatialTapGesture().onEnded { tap in
            if let node = tile(at: tap.location)?.node { model.focus = node }
        }
        // A single click acts at once instead of waiting for a second one.
        return command.exclusively(before: single.simultaneously(with: double))
    }

    @ViewBuilder private var menu: some View {
        if let node = tiles.last(where: { $0.id == hovered })?.node ?? model.focus {
            Button(model.isSelected(node) ? "Deselect" : "Select for Cleanup") { model.toggle(node) }
                .disabled(!model.canSelect(node))
            if model.canOpen(node) { Button("Go Inside") { open(node) } }
            Button("Show in Finder") { model.reveal(node.path) }
        }
    }

    private func relayout(_ size: CGSize, animated: Bool) {
        let old = Dictionary(tiles.map { ($0.id, $0.rect) }, uniquingKeysWith: { a, _ in a })
        tiles = build(size)
        guard animated, !reduceMotion else { previous = [:]; blend = 1; return }
        previous = old
        blend = 0
        withAnimation(.easeInOut(duration: 0.28)) { blend = 1 }
    }

    private func tile(at point: CGPoint) -> Tile? { tiles.last { $0.rect.contains(point) } }

    @ViewBuilder private func tooltip(in size: CGSize) -> some View {
        if let tile = tiles.last(where: { $0.id == hovered }) {
            VStack(alignment: .leading, spacing: 3) {
                Text(tile.title).fontWeight(.medium).lineLimit(2)
                HStack(spacing: 6) {
                    SizeText(bytes: tile.size)
                    if let category = tile.node.map({ model.verdict(for: $0).category }) ?? tile.category { Label(category.label, systemImage: category.symbol).foregroundStyle(.secondary) }
                }
                if let node = tile.node {
                    Text(model.verdict(for: node).reason).foregroundStyle(.secondary).lineLimit(3)
                    if model.canOpen(node) { Text("Double-click to go inside").foregroundStyle(.secondary) }
                }
            }
            .font(.callout)
            .padding(8)
            .frame(maxWidth: 260, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            .offset(x: pointer.x + 276 > size.width ? max(0, pointer.x - 270) : pointer.x + 14,
                    y: pointer.y + 100 > size.height ? max(0, pointer.y - 96) : pointer.y + 16)
            .allowsHitTesting(false)
        }
    }
}

private struct TreemapCanvas: View, Animatable {
    let tiles: [Tile]
    let previous: [String: CGRect]
    var blend: Double
    let hovered: String?
    let focus: ObjectIdentifier?
    let selected: (FileNode) -> Bool
    let moving: Set<ObjectIdentifier>

    var animatableData: Double {
        get { blend }
        set { blend = newValue }
    }

    var body: some View {
        Canvas { context, _ in
            for tile in tiles { draw(tile, rect(of: tile), context) }
        }
    }

    private func rect(of tile: Tile) -> CGRect {
        guard blend < 1 else { return tile.rect }
        let from = previous[tile.id] ?? CGRect(x: tile.rect.midX, y: tile.rect.midY, width: 0, height: 0)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * blend }
        return CGRect(x: mix(from.minX, tile.rect.minX), y: mix(from.minY, tile.rect.minY),
                      width: mix(from.width, tile.rect.width), height: mix(from.height, tile.rect.height))
    }

    private func draw(_ tile: Tile, _ full: CGRect, _ context: GraphicsContext) {
        let rect = full.insetBy(dx: 1, dy: 1)
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        let shape = Path(roundedRect: rect, cornerRadius: min(4, rect.width / 4, rect.height / 4))
        let node = tile.node
        let isSelected = node.map(selected) ?? false
        let isMoving = node.map { moving.contains($0.id) } ?? false
        let base = tile.category?.color ?? .neutralFill
        let deletable = [.redownload, .generated, .review].contains(tile.category)

        context.fill(shape, with: .color(.chartSurface))
        context.fill(shape, with: .color(base.opacity(tile.isGroup ? 0.22 : isSelected ? 0.75 : deletable ? 0.42 : 0.55)))
        switch tile.content {
        case .small, .unseen: hatch(rect, shape, context)
        case .node, .category: break
        }
        if tile.id == hovered { context.fill(shape, with: .color(.primary.opacity(0.08))) }
        if isSelected {
            context.stroke(shape, with: .color(base), lineWidth: 2)
        } else if deletable, !tile.isGroup {
            context.stroke(shape, with: .color(base.opacity(0.8)), lineWidth: 1)
        }
        if let node, node.id == focus { context.stroke(shape, with: .color(.primary), lineWidth: 2) }

        guard rect.width > 44, rect.height > 17 else { return }
        var inner = context
        inner.clip(to: Path(rect.insetBy(dx: 5, dy: 2)))
        let mark = isMoving ? String(localized: "Moving · ") : isSelected ? "✓ " : ""
        let title = Text(mark + tile.title).font(.system(size: 11, weight: tile.isGroup || isSelected ? .semibold : .medium)).foregroundStyle(.primary)
        if tile.isGroup {
            let line = Text("\(title)  \(Text(tile.size.sizeText).font(.system(size: 10)).foregroundStyle(.secondary))")
            inner.draw(inner.resolve(line), at: CGPoint(x: rect.minX + 6, y: rect.minY + 3), anchor: .topLeading)
        } else {
            inner.draw(inner.resolve(title), in: CGRect(x: rect.minX + 6, y: rect.minY + 4, width: rect.width - 12, height: rect.height > 50 ? 28 : 14))
            if rect.height > 50 {
                let size = Text(tile.size.sizeText).font(.system(size: rect.width > 130 && rect.height > 90 ? 17 : 11).monospacedDigit()).foregroundStyle(.primary.opacity(0.8))
                inner.draw(inner.resolve(size), at: CGPoint(x: rect.minX + 6, y: rect.maxY - 5), anchor: .bottomLeading)
            }
        }
    }

    /// Tiles that are not real items are hatched.
    private func hatch(_ rect: CGRect, _ shape: Path, _ context: GraphicsContext) {
        var inner = context
        inner.clip(to: shape)
        var lines = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            lines.move(to: CGPoint(x: x, y: rect.maxY))
            lines.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += 8
        }
        inner.stroke(lines, with: .color(.secondary.opacity(0.22)), lineWidth: 1)
    }
}

@MainActor
enum TileBuilder {
    private static let header: CGFloat = 19

    /// Groups the recommendations by category.
    static func candidates(_ model: AppModel, _ size: CGSize) -> [Tile] {
        let groups = CleanCategory.allCases.map { category in (category, model.candidates.filter { $0.verdict.category == category }) }
            .filter { !$0.1.isEmpty }
            .map { ($0.0, $0.1, $0.1.reduce(UInt64(0)) { $0 + $1.node.size }) }
            .sorted { $0.2 > $1.2 }
        let rects = Treemap.layout(groups.map { Double($0.2) }, in: CGRect(origin: .zero, size: size))
        var tiles: [Tile] = []
        for ((category, items, total), rect) in zip(groups, rects) {
            tiles.append(Tile(content: .category, id: "category-" + category.rawValue, title: category.label,
                              size: total, category: category, depth: 0, isGroup: true, rect: rect))
            let inner = body(of: rect)
            for (item, itemRect) in zip(items, Treemap.layout(items.map { Double($0.node.size) }, in: inner)) where itemRect.width * itemRect.height > 6 {
                tiles.append(Tile(content: .node(item.node), id: key(item.node), title: model.title(for: item.node), size: item.node.size,
                                  category: category, depth: 1, rect: itemRect))
            }
        }
        return tiles
    }

    /// Shows the inside of a folder up to five levels deep, only where the tile is large enough.
    static func folder(_ model: AppModel, _ node: FileNode, _ size: CGSize) -> [Tile] {
        var tiles: [Tile] = []
        let unseen = node.parent == nil ? model.unseen : 0
        add(node, in: CGRect(origin: .zero, size: size), depth: 0, unseen: unseen, model, &tiles)
        return tiles
    }

    private static func add(_ node: FileNode, in rect: CGRect, depth: Int, unseen: UInt64, _ model: AppModel, _ tiles: inout [Tile]) {
        var parts: [(Tile.Content, UInt64)] = node.children.filter { $0.size > 0 }.map { (.node($0), $0.size) }
        if node.smallItemsSize > 0 { parts.append((.small(parent: node), node.smallItemsSize)) }
        if unseen > 0 { parts.append((.unseen, unseen)) }
        parts.sort { $0.1 > $1.1 }
        for ((content, size), tileRect) in zip(parts, Treemap.layout(parts.map { Double($0.1) }, in: rect)) {
            guard tileRect.width * tileRect.height > 12 else { continue }
            switch content {
            case .category: break
            case .unseen:
                tiles.append(Tile(content: content, id: "unseen", title: String(localized: "Space not accounted for"), size: size, category: nil, depth: depth, rect: tileRect))
            case .small:
                tiles.append(Tile(content: content, id: "small-" + key(node), title: String(localized: "Small items"), size: size, category: nil, depth: depth, rect: tileRect))
            case .node(let child):
                let verdict = model.verdict(for: child)
                let opens = depth < 4 && !verdict.recommended && child.children.count > 0 && tileRect.width > 90 && tileRect.height > 64
                tiles.append(Tile(content: content, id: key(child), title: child.displayName, size: size, category: verdict.mapCategory,
                                  depth: depth, isGroup: opens, rect: tileRect))
                if opens { add(child, in: body(of: tileRect), depth: depth + 1, unseen: 0, model, &tiles) }
            }
        }
    }

    private static func body(of rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + 3, y: rect.minY + header, width: max(0, rect.width - 6), height: max(0, rect.height - header - 3))
    }

    private static func key(_ node: FileNode) -> String { "\(UInt(bitPattern: node.id.hashValue))" }
}
