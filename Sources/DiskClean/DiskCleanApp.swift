import SwiftUI

@main
struct DiskCleanApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ViewState private var model = AppModel()

    var body: some Scene {
        Window("DiskClean", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear { delegate.model = model }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.recheckAccess() }
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(replacing: .help) { Link("DiskClean Help", destination: Manual.url) }
            CommandGroup(after: .toolbar) {
                Button("Scan Again") { model.startScan() }.keyboardShortcut("r").disabled(model.isScanning || model.hasActiveMoves)
                Divider()
                ForEach(Array(Tab.allCases.enumerated()), id: \.element) { index, tab in
                    Button(tab.title) { model.tab = tab }.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
            }
        }
        Settings { StorageSettings().environment(model).padding(.vertical, 8) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting halfway keeps the original but interrupts the work, so ask first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.hasActiveMoves else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = String(localized: "Items are still being moved. Quit anyway?")
        alert.informativeText = String(localized: "Moves in progress will stop. An original is never deleted before its copy in storage is verified, and the rest is settled the next time you open the app.")
        alert.addButton(withTitle: String(localized: "Keep Moving"))
        alert.addButton(withTitle: String(localized: "Quit"))
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}
