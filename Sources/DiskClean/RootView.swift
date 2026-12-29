import DiskCleanCore
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            CapacityHeader()
            if !model.hasFullAccess { AccessBanner() }
            Divider()
            Group {
                if let message = model.fatalError {
                    ContentUnavailableView("The record database could not be opened", systemImage: "externaldrive.badge.xmark", description: Text(message))
                } else if model.tab == .history {
                    HistoryView()
                } else if model.result == nil {
                    StartView()
                } else if model.tab == .recommend {
                    RecommendView()
                } else {
                    MapView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.tab != .history, model.result != nil { ActionBar() }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $model.tab) {
                    ForEach(Tab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("External Storage", systemImage: "externaldrive") { model.showsStorage = true }
                    .help("Choose where archives go: an external drive or a network share")
            }
            ToolbarItem(placement: .primaryAction) {
                if model.isScanning {
                    Button("Stop Scan", systemImage: "stop.fill") { model.cancelScan() }
                } else {
                    Button("Scan", systemImage: "arrow.clockwise") { model.startScan() }
                        .disabled(model.hasActiveMoves)
                        .help(model.hasActiveMoves ? "You can scan once the moves are done" : "Scan the disk again")
                }
            }
        }
        .overlay(alignment: .bottom) { NoticeView().padding(.bottom, 64) }
        .sheet(item: $model.review) { ReviewSheet(request: $0) }
        .sheet(isPresented: $model.showsStorage) { StorageSheet() }
    }
}

/// The whole disk in one line. The length of the bar is the capacity.
private struct CapacityHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let sums = Dictionary(grouping: model.candidates, by: \.verdict.category).mapValues { $0.reduce(UInt64(0)) { $0 + $1.node.size } }
        let recommended = sums.values.reduce(0, +)
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(model.space.free.sizeText).font(.system(size: 26, weight: .semibold))
                    Text("free of \(model.space.total.sizeText)").foregroundStyle(.secondary)
                }
                if model.result != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(recommended.sizeText).font(.system(size: 17, weight: .medium))
                        Text("to clean up").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let progress = model.progress {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("\(progress.files.formatted()) files · \(progress.bytes.sizeText)").monospacedDigit()
                        Text(progress.currentPath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).frame(maxWidth: 260, alignment: .leading)
                    }
                    .font(.callout)
                } else if let last = model.scans.first {
                    Text("Last scan \(last.finishedAt.shortText)").font(.callout).foregroundStyle(.secondary)
                }
            }
            RatioBar(parts: parts(sums, recommended), height: 14)
            if model.result != nil {
                HStack(spacing: 14) {
                    ForEach([CleanCategory.redownload, .generated, .review], id: \.self) { category in
                        legend(category.color, category.label, sums[category] ?? 0)
                    }
                    legend(.neutralFill, String(localized: "Everything else"), model.space.used - min(model.space.used, recommended + model.unseen))
                    legend(.secondary.opacity(0.6), String(localized: "Not accounted for"), model.unseen)
                        .help("Folders that could not be read without permission, plus space used by system volumes and snapshots")
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func parts(_ sums: [CleanCategory: UInt64], _ recommended: UInt64) -> [RatioBar.Part] {
        let used = model.space.used
        guard model.result != nil else {
            return [.init(id: "used", value: Double(used), color: .neutralFill, help: String(localized: "Used \(used.sizeText)")),
                    .init(id: "free", value: Double(model.space.free), color: .primary.opacity(0.07), help: String(localized: "Free \(model.space.free.sizeText)"))]
        }
        var parts = [CleanCategory.redownload, .generated, .review, .important].map {
            RatioBar.Part(id: $0.rawValue, value: Double(sums[$0] ?? 0), color: $0.color, help: "\($0.label) \((sums[$0] ?? 0).sizeText)")
        }
        parts.append(.init(id: "rest", value: Double(used - min(used, recommended + model.unseen)), color: .neutralFill, help: String(localized: "Everything else")))
        parts.append(.init(id: "unseen", value: Double(model.unseen), color: .secondary.opacity(0.6), help: String(localized: "Not accounted for \(model.unseen.sizeText)")))
        parts.append(.init(id: "free", value: Double(model.space.free), color: .primary.opacity(0.07), help: String(localized: "Free \(model.space.free.sizeText)")))
        return parts
    }

    private func legend(_ color: Color, _ label: String, _ bytes: UInt64) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 9)
            Text(label).foregroundStyle(.secondary)
            SizeText(bytes: bytes)
        }
    }
}

private struct AccessBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Without Full Disk Access, Documents, Desktop, Downloads, the Trash and other folders are not read").fontWeight(.medium)
                Text("Turn on DiskClean in System Settings, then reopen the app. If it is already on, remove it from the list with − and add it again.").foregroundStyle(.secondary)
            }
            .font(.callout)
            Spacer()
            Button("Open Settings") { model.openAccessSettings() }
            Button("Check Again") { model.recheckAccess() }
            Button("Scan Everything Anyway") { model.startScan(everything: true) }
                .disabled(model.isScanning || model.hasActiveMoves)
                .help("Skips the permission check and tries to read every folder. Without permission macOS may ask folder by folder")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }
}

private struct StartView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            if let progress = model.progress {
                Text(progress.bytes.sizeText).font(.system(size: 44, weight: .semibold)).contentTransition(.numericText())
                Text("Read \(progress.files.formatted()) files in \(progress.directories.formatted()) folders").monospacedDigit()
                ProgressView(value: min(1, Double(progress.bytes) / Double(max(1, model.space.used)))).frame(width: 340)
                Text(progress.currentPath).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(width: 480)
                Button("Stop") { model.cancelScan() }
            } else {
                Image(systemName: "internaldrive").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Scan the disk to find what you can delete").font(.title3)
                Text("Scanning only reads. Nothing moves until you choose it. It usually takes about a minute.").foregroundStyle(.secondary)
                Button("Start Scan") { model.startScan() }.disabled(model.isRecovering).buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// Total of the selected items, the two move buttons and the work under way
private struct ActionBar: View {
    @Environment(AppModel.self) private var model
    @ViewState private var showsActivities = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                if model.selection.isEmpty {
                    Text("Choose items to clean up").foregroundStyle(.secondary)
                } else {
                    Text("\(model.selection.count) selected").foregroundStyle(.secondary)
                    Text(model.selectedSize.sizeText).font(.title3.weight(.semibold)).monospacedDigit()
                    Button("Deselect") { model.clearSelection() }.buttonStyle(.link)
                }
                Spacer()
                if !model.activities.isEmpty {
                    Button { showsActivities.toggle() } label: { activityLabel }
                        .popover(isPresented: $showsActivities, arrowEdge: .top) { ActivityList() }
                }
                Button("Move to External Storage", systemImage: "externaldrive") { model.requestMove(.storage) }
                    .disabled(model.selection.isEmpty || model.isScanning)
                    .help(model.storage.map { "Moves to \($0.title). The original is deleted once the copy is verified, so the space is freed right away" }
                        ?? "Choose an external drive or a network share first")
                Button("Move to Trash", systemImage: "trash") { model.requestMove(.trash) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.selection.isEmpty || model.isScanning)
                    .keyboardShortcut(.delete, modifiers: .command)
                    .help("Moves right away and can be undone. The space is freed when you empty the Trash")
            }
            .controlSize(.large)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }

    @ViewBuilder private var activityLabel: some View {
        let active = model.activities.filter(\.isActive), failed = model.activities.count - active.count
        HStack(spacing: 6) {
            if let current = active.first(where: { if case .running = $0.phase { true } else { false } }), case .running(let phase, let fraction) = current.phase {
                ProgressView(value: fraction).frame(width: 70)
                Text("\(phase) \(Int(fraction * 100))% · \(active.count) left")
            } else if !active.isEmpty {
                ProgressView().controlSize(.small)
                Text("Moving \(active.count)")
            }
            if failed > 0 { Label("Failed: \(failed)", systemImage: "exclamationmark.triangle") }
        }
        .monospacedDigit()
    }
}

private struct ActivityList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.activities) { activity in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: "\(activity.title)  \(activity.size.sizeText)").lineLimit(1)
                            switch activity.phase {
                            case .waiting: Text("Waiting its turn").foregroundStyle(.secondary)
                            case .running(let phase, let fraction): ProgressView(value: fraction) { Text(phase).foregroundStyle(.secondary) }
                            case .failed(let why): Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(.callout)
                        Spacer(minLength: 0)
                        Button(activity.isActive ? "Cancel" : "Close", systemImage: "xmark") { model.cancelActivity(activity) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    .padding(10)
                    Divider()
                }
            }
        }
        .frame(width: 380)
        .frame(maxHeight: 360)
    }
}

private struct NoticeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let notice = model.notice {
            HStack(spacing: 14) {
                Text(verbatim: notice.text).fixedSize(horizontal: false, vertical: true)
                if !notice.undo.isEmpty {
                    Button("Undo") { model.restore(notice.undo) }.keyboardShortcut("z")
                }
                Button("Close", systemImage: "xmark") { model.notice = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: 620)
            .fixedSize(horizontal: true, vertical: false)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
            .transition(.opacity)
            .task(id: notice.id) {
                try? await Task.sleep(for: .seconds(12))
                if !Task.isCancelled { model.notice = nil }
            }
        }
    }
}
