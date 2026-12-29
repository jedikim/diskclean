import AppKit
import DiskCleanCore
import SwiftUI

/// Where archives go, and how to set it up. Used both in Settings and as a sheet.
struct StorageSettings: View {
    @Environment(AppModel.self) private var model
    @ViewState private var address = ""

    var body: some View {
        let isBusy = model.isCheckingStorage || model.hasActiveMoves
        Form {
            Section("External storage") {
                if let storage = model.storage {
                    LabeledContent {
                        HStack(spacing: 8) {
                            Button("Check Connection") { model.checkStorage() }
                            Button("Stop Using") { model.forgetStorage() }
                                .help("New items no longer go there. Archives already in it stay and can still be restored")
                        }
                        .disabled(isBusy)
                    } label: {
                        Text(verbatim: storage.title)
                        Text(verbatim: storage.server ?? String(localized: "External drive"))
                        status
                    }
                } else {
                    Text("Choose a place outside this Mac. DiskClean copies an item there, reads the copy back to verify it, and only then deletes the original, so the space is freed right away.")
                        .foregroundStyle(.secondary)
                }
                if model.isCheckingStorage {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Connecting and writing a test file").foregroundStyle(.secondary) }
                }
                if let problem = model.storageProblem {
                    Label { Text(verbatim: problem).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                }
            }
            Section {
                LabeledContent {
                    Button("Choose Folder…", action: chooseFolder).disabled(isBusy)
                } label: {
                    Text("External drive")
                    Text("Connect a USB drive or SSD and choose a folder on it. APFS, Mac OS Extended and exFAT all work.")
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        TextField("Server address", text: $address, prompt: Text(verbatim: "smb://nas.local/backup")).labelsHidden().textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading).frame(width: 210).onSubmit(connect)
                        Button("Connect", action: connect).disabled(isBusy || address.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } label: {
                    Text("NAS or shared folder")
                    Text("macOS asks for the name and password. To use a folder inside the share, connect first and then use Choose Folder.")
                }
            } header: {
                Text(model.storage == nil ? "Set up" : "Change")
            } footer: {
                HStack {
                    Text("Items go to a “\(StorageLocation.folderName)” folder in the place you choose.").foregroundStyle(.secondary)
                    Spacer()
                    Link("Setup Guide", destination: Manual.storage)
                }
                .font(.callout)
            }
        }
        .formStyle(.grouped)
        .frame(width: 600)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var status: some View {
        if let free = model.storageFree {
            Label("Connected, \(free.sizeText) free", systemImage: "checkmark.circle")
        } else {
            Label("Not connected now. A share is connected when you move something; plug in a drive first", systemImage: "circle.dashed")
        }
    }

    private func connect() {
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.useStorage(address: address)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.message = String(localized: "Choose a folder on an external drive or a network share")
        panel.prompt = String(localized: "Use This Folder")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        model.useStorage(folder: folder)
    }
}

struct StorageSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            StorageSettings()
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
    }
}
