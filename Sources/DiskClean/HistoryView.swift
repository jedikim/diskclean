import DiskCleanCore
import SwiftUI

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var selected: Int64?
    @ViewState private var purging: [DeletionRecord] = []

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("Search by path or by a file that was inside", text: $model.search).textFieldStyle(.roundedBorder).frame(maxWidth: 340)
                Spacer()
                heldSummary(.trash)
                heldSummary(.storage)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            HSplitView {
                table.frame(minWidth: 520).layoutPriority(1)
                side.frame(minWidth: 270, idealWidth: 320, maxWidth: 420)
            }
        }
        .confirmationDialog("Permanently delete \(purging.count) items (\(total(purging).sizeText))?", isPresented: Binding(get: { !purging.isEmpty }, set: { if !$0 { purging = [] } })) {
            Button("Delete Permanently", role: .destructive) { model.purge(purging); purging = [] }
            Button("Cancel", role: .cancel) { purging = [] }
        } message: {
            Text(verbatim: warning)
        }
    }

    private var warning: String {
        var lines = [purging.first?.method == .storage ? String(localized: "The archives in external storage are deleted and cannot be restored. The records stay.")
            : String(localized: "The files in the Trash are deleted and cannot be restored. The records stay.")]
        lines += purging.prefix(5).map { "• \($0.name)" }
        if purging.count > 5 { lines.append(String(localized: "and \(purging.count - 5) more")) }
        return lines.joined(separator: "\n")
    }

    private func total(_ records: [DeletionRecord]) -> UInt64 { records.reduce(0) { $0 + $1.size } }

    @ViewBuilder private func heldSummary(_ method: MoveMethod) -> some View {
        if let held = model.kept[method] {
            HStack(spacing: 8) {
                Text(method == .trash ? "In the Trash: \(held.count) (\(held.bytes.sizeText))" : "In external storage: \(held.count) (\(held.bytes.sizeText))").foregroundStyle(.secondary)
                Button(method == .trash ? "Empty Only What This App Sent" : "Delete Archives") { purging = model.heldRecords(method) }
            }
            .font(.callout)
        }
    }

    @ViewBuilder private var table: some View {
        if model.records.isEmpty {
            ContentUnavailableView(model.search.isEmpty ? "Nothing deleted yet" : "No matching records", systemImage: "tray",
                                   description: Text(model.search.isEmpty ? "Moved items stay listed here even after the files are gone" : "Try another name"))
        } else {
            Table(model.records, selection: $selected) {
                TableColumn("Name") { record in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: record.name).lineLimit(1).truncationMode(.middle)
                        Text(shortPath(record.path)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                TableColumn("Size") { SizeText(bytes: $0.size) }.width(70)
                TableColumn("Category") { Text($0.category.label) }.width(120)
                TableColumn("Kept in") { Text($0.method.label) }.width(100)
                TableColumn("State") { record in
                    HStack(spacing: 4) {
                        if model.busyRecords.contains(record.id) { ProgressView().controlSize(.mini) }
                        Text(record.state.label)
                    }
                }.width(80)
                TableColumn("Date") { Text($0.createdAt.shortText).monospacedDigit() }.width(min: 130, ideal: 150)
            }
            .contextMenu(forSelectionType: Int64.self) { ids in
                let chosen = model.records.filter { ids.contains($0.id) && $0.state == .moved }
                Button("Put Back") { model.restore(chosen) }.disabled(chosen.isEmpty)
                Button("Delete Permanently…", role: .destructive) { purging = chosen }.disabled(chosen.isEmpty)
            }
        }
    }

    private var side: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let record = model.records.first(where: { $0.id == selected }) { detail(record) }
                if !model.frequent.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Often deleted items").font(.headline)
                        ForEach(model.frequent.prefix(12)) { item in
                            VStack(alignment: .leading, spacing: 1) {
                                HStack { Text((item.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle); Spacer(); Text("\(item.count)×"); SizeText(bytes: item.bytes).foregroundStyle(.secondary) }
                                Text(shortPath(item.path)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Scans").font(.headline)
                    if model.scans.isEmpty { Text("Scans are listed here by date").foregroundStyle(.secondary) }
                    ForEach(model.scans.prefix(15)) { scan in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack { Text(scan.finishedAt.shortText); Spacer(); Text("\(scan.diskFree.sizeText) free").monospacedDigit() }
                            Text("Recommended \(scan.recommended.sizeText) · \(scan.files.formatted()) files · \(Int(scan.seconds.rounded())) s").font(.caption).foregroundStyle(.secondary)
                            if !scan.fullAccess { Text("Without full access").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func detail(_ record: DeletionRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: record.name).font(.headline).lineLimit(2)
                Spacer()
                SizeText(bytes: record.size).font(.headline)
            }
            Text(verbatim: record.path).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            Text(verbatim: record.reason).font(.callout)
            if let note = record.note { Label(note, systemImage: "info.circle").font(.callout).fixedSize(horizontal: false, vertical: true) }
            if let destination = record.destination, record.state == .moved {
                Text("Kept at: \(shortPath(destination))").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    Button("Put Back") { model.restore([record]) }
                    Button("Delete Permanently…", role: .destructive) { purging = [record] }
                    if record.method == .storage { Button("Show in Finder") { model.reveal(destination) } }
                }
                .disabled(model.busyRecords.contains(record.id))
            }
            if record.kinds.total > 0 { KindBreakdown(kinds: record.kinds) }
            let contents = model.contents(of: record)
            if !contents.isEmpty {
                DisclosureGroup("What was inside (largest \(contents.count) of \(record.files.formatted()) files)") {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(contents, id: \.path) { entry in
                            HStack { Text(entry.path).lineLimit(1).truncationMode(.middle); Spacer(); if entry.size > 0 { SizeText(bytes: entry.size).foregroundStyle(.secondary) } }
                        }
                    }
                    .font(.caption)
                }
                .font(.callout)
            }
            Divider()
        }
    }
}
