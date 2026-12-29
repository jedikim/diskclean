import DiskCleanCore
import SwiftUI

/// Shows what is inside anything that may not be easy to get back, and asks before moving it.
struct ReviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: ReviewRequest

    var body: some View {
        @Bindable var model = model
        let approved = model.reviews.filter { $0.approved && $0.findings != nil }
        let count = approved.count + request.easy.count
        let bytes = approved.reduce(UInt64(0)) { $0 + $1.item.size } + request.easy.reduce(UInt64(0)) { $0 + $1.1.size }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(request.method == .trash ? "Check before moving to the Trash" : "Check before moving to external storage").font(.title3.weight(.semibold))
                Text("Only ticked items are moved. Items that need care are not ticked, so look at them and tick them yourself.").foregroundStyle(.secondary)
                if !request.easy.isEmpty {
                    Text("\(request.easy.count) re-downloadable items (\(request.easy.reduce(UInt64(0)) { $0 + $1.1.size }.sizeText)) move along with them.").foregroundStyle(.secondary)
                }
            }
            .padding(18)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach($model.reviews) { $review in
                        ReviewRow(review: $review)
                        Divider()
                    }
                }
            }
            .frame(minHeight: 180, maxHeight: 420)
            Divider()
            HStack {
                if model.reviews.contains(where: { $0.findings == nil }) {
                    ProgressView().controlSize(.small)
                    Text("Checking the contents").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { model.reviews = []; dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move \(count) items (\(bytes.sizeText))") { model.confirmReview() }
                    .buttonStyle(.borderedProminent)
                    .disabled(count == 0)
            }
            .padding(14)
        }
        .frame(width: 660)
    }
}

private struct ReviewRow: View {
    @Environment(AppModel.self) private var model
    @Binding var review: Review

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle("Move", isOn: $review.approved).labelsHidden().toggleStyle(.checkbox).disabled(review.findings == nil)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(review.item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Label(review.item.verdict.category.label, systemImage: review.item.verdict.category.symbol).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    SizeText(bytes: review.item.size).fontWeight(.medium)
                }
                Text(shortPath(review.item.path)).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text(review.item.verdict.reason).font(.callout)
                if let findings = review.findings {
                    ForEach(findings) { finding in
                        Label {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(finding.text)
                                if finding.path != review.item.path {
                                    Text(String(finding.path.dropFirst(review.item.path.count + 1))).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                            }
                        } icon: {
                            Image(systemName: finding.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                                .foregroundStyle(finding.severity == .warning ? Color(light: 0xdc3c3d, dark: 0xdc3c3d) : .secondary)
                        }
                        .font(.callout)
                    }
                    if !review.item.contents.isEmpty {
                        DisclosureGroup("Show Large Items") {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(review.item.contents.prefix(12), id: \.path) { entry in
                                    HStack {
                                        Text(entry.path).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        if entry.size > 0 { SizeText(bytes: entry.size).foregroundStyle(.secondary) }
                                    }
                                }
                            }
                            .font(.callout)
                        }
                        .font(.callout)
                    }
                } else {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Looking for Git work, keys and documents").font(.callout).foregroundStyle(.secondary) }
                }
            }
            Button("Show in Finder", systemImage: "folder") { model.reveal(review.item.path) }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}
