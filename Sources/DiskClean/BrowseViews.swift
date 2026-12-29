import DiskCleanCore
import SwiftUI

/// One line of a list. The bar shows the size relative to the largest item in the list.
struct ItemRow: View {
    @Environment(AppModel.self) private var model
    let node: FileNode
    let detail: String
    let category: CleanCategory
    let share: Double
    var times = 0
    var title: String?

    var body: some View {
        HStack(spacing: 8) {
            Toggle("Select", isOn: Binding(get: { model.isSelected(node) }, set: { _ in model.toggle(node) }))
                .labelsHidden().toggleStyle(.checkbox)
                .disabled(!model.canSelect(node))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title ?? node.displayName).lineLimit(1).truncationMode(.middle)
                    if times > 0 { Text("Deleted \(times)×").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                    Spacer(minLength: 4)
                    if let change = model.growth(of: node) {
                        Text((change > 0 ? "+" : "−") + change.magnitude.sizeText).font(.caption).foregroundStyle(.secondary).help("Compared with the last scan")
                    }
                    if node.state == .ok { SizeText(bytes: model.size(of: node)).fontWeight(.medium) } else { Text(stateText).font(.caption).foregroundStyle(.secondary) }
                }
                GeometryReader { geometry in
                    RoundedRectangle(cornerRadius: 2).fill(category.color).frame(width: max(2, geometry.size.width * min(1, share)))
                }
                .frame(height: 5)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .opacity(model.moving.contains(node.id) ? 0.45 : 1)
    }

    private var stateText: String {
        switch node.state {
        case .ok: ""
        case .denied: String(localized: "Can’t read")
        case .needsPermission: String(localized: "Needs permission")
        case .otherVolume: String(localized: "Other volume")
        case .cloudOnly: String(localized: "Only in the cloud")
        }
    }
}

struct RecommendView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.candidates.isEmpty {
            ContentUnavailableView("Nothing to clean up", systemImage: "checkmark.circle", description: Text("You can still look through large folders on the disk map"))
        } else {
            BrowseLayout {
                List(selection: focusBinding(model)) {
                    let largest = Double(model.candidates.first?.node.size ?? 1)
                    let repeated = model.candidates.filter { $0.timesDeleted > 0 }.sorted { $0.timesDeleted > $1.timesDeleted }
                    if !repeated.isEmpty { section(String(localized: "Often deleted"), "clock.arrow.circlepath", String(localized: "You deleted these before and they came back"), repeated, largest) }
                    ForEach([CleanCategory.redownload, .generated, .review, .important], id: \.self) { category in
                        let items = model.candidates.filter { $0.verdict.category == category && $0.timesDeleted == 0 }
                        if !items.isEmpty { section(category.label, category.symbol, category.explanation, items, largest) }
                    }
                }
                .contextMenu(forSelectionType: ObjectIdentifier.self) { _ in } primaryAction: { ids in
                    if let node = model.candidates.first(where: { ids.contains($0.id) })?.node { model.open(node) }
                }
            } map: {
                TreemapView(source: .candidates, build: { TileBuilder.candidates(model, $0) }, open: model.open)
            }
        }
    }

    private func section(_ title: String, _ symbol: String, _ help: String, _ items: [Candidate], _ largest: Double) -> some View {
        let nodes = items.map(\.node)
        let all = nodes.allSatisfy { model.isSelected($0) }
        return Section {
            ForEach(items) { item in
                ItemRow(node: item.node, detail: item.verdict.reason + " · " + shortPath(item.path), category: item.verdict.category,
                        share: Double(item.node.size) / largest, times: item.timesDeleted, title: model.title(for: item.node))
                    .tag(item.node.id)
            }
        } header: {
            HStack {
                Label(title, systemImage: symbol)
                SizeText(bytes: nodes.reduce(0) { $0 + $1.size })
                Spacer()
                Button(all ? "Deselect All" : "Select All") { model.setSelected(nodes, !all) }.buttonStyle(.link).font(.callout)
            }
            .help(help)
        }
    }
}

struct MapView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let node = model.mapNode {
            let children = model.children(of: node)
            BrowseLayout {
                VStack(spacing: 0) {
                    breadcrumbs(node)
                    Divider()
                    List(selection: focusBinding(model)) {
                        let largest = Double(max(1, children.first?.size ?? 1))
                        ForEach(children) { child in
                            let verdict = model.verdict(for: child)
                            HStack(spacing: 4) {
                                ItemRow(node: child, detail: detail(child, of: node, verdict), category: verdict.mapCategory, share: Double(child.size) / largest)
                                Button { model.open(child) } label: {
                                    Image(systemName: "chevron.right.circle").font(.title3).frame(width: 26, height: 34).contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless).help("Go inside").accessibilityLabel("Go inside \(child.name)")
                                .opacity(model.canOpen(child) ? 1 : 0).disabled(!model.canOpen(child))
                            }
                            .tag(child.id)
                        }
                        if node.smallItemsSize > 0 { plainRow(String(localized: "Small items"), String(localized: "Folders under 1 MB and files under 4 MB"), node.smallItemsSize) }
                        if node.parent == nil, model.unseen > 0 { plainRow(String(localized: "Space not accounted for"), String(localized: "Folders without permission, system volumes, snapshots"), model.unseen) }
                    }
                    .contextMenu(forSelectionType: ObjectIdentifier.self) { _ in } primaryAction: { ids in
                        if let child = children.first(where: { ids.contains($0.id) }) { model.open(child) }
                    }
                }
            } map: {
                TreemapView(source: .folder(node.id), build: { TileBuilder.folder(model, node, $0) }, open: model.open)
            }
        }
    }

    private func detail(_ child: FileNode, of parent: FileNode, _ verdict: Verdict) -> String {
        let percent = parent.size > 0 ? Int((Double(child.size) / Double(parent.size) * 100).rounded()) : 0
        return "\(percent)% · \(verdict.category.label) · \(verdict.reason)"
    }

    private func plainRow(_ title: String, _ detail: String, _ bytes: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Text(title); Spacer(); SizeText(bytes: bytes) }
            Text(detail).font(.caption)
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 26)
        .selectionDisabled()
    }

    private func breadcrumbs(_ node: FileNode) -> some View {
        var chain: [FileNode] = []
        var current: FileNode? = node
        while let n = current { chain.insert(n, at: 0); current = n.parent }
        return HStack(spacing: 2) {
            Button("Enclosing Folder", systemImage: "arrow.up") { if let parent = node.parent { model.mapNode = parent; model.focus = nil } }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(node.parent == nil).keyboardShortcut(.upArrow, modifiers: .command)
                .padding(.trailing, 6)
            ForEach(Array(chain.suffix(4).enumerated()), id: \.element.id) { index, step in
                if index > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                Button(step.parent == nil ? String(localized: "Disk") : step.name) { model.mapNode = step; model.focus = nil }
                    .buttonStyle(.borderless).lineLimit(1).truncationMode(.middle).disabled(step === node)
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(step === node ? 1 : 0)
            }
            Spacer(minLength: 8)
            SizeText(bytes: model.size(of: node)).fontWeight(.medium)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
    }
}

/// List on the left, map on the right, details under the map
private struct BrowseLayout<Sidebar: View, Map: View>: View {
    @ViewBuilder let list: Sidebar
    @ViewBuilder let map: Map

    init(@ViewBuilder list: () -> Sidebar, @ViewBuilder map: () -> Map) {
        self.list = list()
        self.map = map()
    }

    var body: some View {
        HSplitView {
            list.frame(minWidth: 360, idealWidth: 400, maxWidth: 560)
            VStack(spacing: 0) {
                map.padding(8).frame(minWidth: 360, minHeight: 220)
                Divider()
                InspectorView().frame(height: 176)
            }
            .layoutPriority(1)
        }
    }
}

@MainActor
private func focusBinding(_ model: AppModel) -> Binding<ObjectIdentifier?> {
    Binding(get: { model.focus?.id }, set: { id in
        guard let id else { return }
        model.focus = model.candidates.first { $0.id == id }?.node ?? model.mapNode?.children.first { $0.id == id }
    })
}

@MainActor func shortPath(_ path: String) -> String {
    let home = Display.home
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}

/// Details of the focused tile: why it was judged that way and what is inside
struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let node = model.focus {
            let verdict = model.verdict(for: node)
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(node.displayName).font(.headline).lineLimit(1).truncationMode(.middle)
                        SizeText(bytes: model.size(of: node)).font(.headline)
                    }
                    Text(shortPath(node.path)).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Label { Text(verdict.reason).lineLimit(2) } icon: { Image(systemName: verdict.category.symbol).foregroundStyle(verdict.category == .locked || verdict.category == .important ? .secondary : verdict.category.color) }
                    if let hint = verdict.restoreHint { Text(hint).foregroundStyle(.secondary).lineLimit(2) }
                    Text(facts(node)).font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    HStack {
                        if model.canOpen(node), model.mapNode !== node || model.tab != .map {
                            Button("Go Inside", systemImage: "arrow.right.circle") { model.open(node) }.buttonStyle(.borderedProminent)
                        }
                        Button(model.isSelected(node) ? "Deselect" : "Select for Cleanup") { model.toggle(node) }.disabled(!model.canSelect(node))
                        Button("Show in Finder") { model.reveal(node.path) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                KindBreakdown(kinds: node.kinds).frame(maxWidth: 260, alignment: .leading)
                if node.bundled != nil || !model.children(of: node).isEmpty { contents(node).frame(maxWidth: 260, alignment: .leading) }
            }
            .padding(14)
        } else {
            Text("Click a tile to see why and what is inside. Double-click to go inside, ⌘-click to select it for cleanup.")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func facts(_ node: FileNode) -> String {
        var parts = [String(localized: "Files: \(node.files.formatted())")]
        if let date = node.modified { parts.append(String(localized: "Last changed \(date.formatted(date: .abbreviated, time: .omitted))")) }
        if node.unreadable > 0 { parts.append(String(localized: "Unreadable folders: \(node.unreadable)")) }
        return parts.joined(separator: " · ")
    }

    private func contents(_ node: FileNode) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Inside").font(.callout).foregroundStyle(.secondary)
            if let names = node.bundled {
                ForEach(names.prefix(6), id: \.self) { Text($0).font(.callout).lineLimit(1).truncationMode(.middle) }
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(model.children(of: node)) { child in
                            Button { model.open(child) } label: {
                                HStack {
                                    Text(child.displayName).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 6)
                                    SizeText(bytes: child.size).foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Click to go to this item")
                        }
                    }
                    .font(.callout)
                }
            }
        }
    }
}

/// Share of each kind of file
struct KindBreakdown: View {
    let kinds: KindSizes

    var body: some View {
        let shares = kinds.shares
        VStack(alignment: .leading, spacing: 5) {
            Text("Kinds of files").font(.callout).foregroundStyle(.secondary)
            RatioBar(parts: FileKind.chartOrder.map { kind in
                .init(id: "\(kind.rawValue)", value: Double(kinds[kind]), color: kind.color, help: "\(kind.label) \(kinds[kind].sizeText)")
            })
            ForEach(shares.prefix(5), id: \.kind) { entry in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(entry.kind.color).frame(width: 9, height: 9)
                    Text(entry.kind.label)
                    Spacer(minLength: 6)
                    Text(entry.share < 0.01 ? "Under 1%" : "\(Int((entry.share * 100).rounded()))%").monospacedDigit()
                    SizeText(bytes: kinds[entry.kind]).foregroundStyle(.secondary).frame(width: 62, alignment: .trailing)
                }
                .font(.callout)
            }
        }
    }
}
