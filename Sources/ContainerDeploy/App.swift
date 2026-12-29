import AppKit
import SwiftUI

@main
struct ContainerDeployApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @StateObject private var model = Model.shared

    var body: some Scene {
        Window("Container Deploy", id: "main") {
            MainView()
                .environmentObject(model)
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Profile") { model.edit(nil) }.keyboardShortcut("n")
                Divider()
                Button("Import Profiles…") { model.chooseImport() }.keyboardShortcut("i").disabled(model.sheet != nil)
                Button("Export Profiles…") { model.askForExport() }.keyboardShortcut("e").disabled(model.sheet != nil || model.profiles.isEmpty)
                Divider()
                Button("Check All Sites") { model.refresh() }.keyboardShortcut("r")
            }
        }
        SwiftUI.Settings { SettingsView().environmentObject(model) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard Model.shared.isRunning else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "A deployment is still running."
            alert.informativeText = "If you quit now, it may end halfway. You can start it again later."
            alert.addButton(withTitle: "Keep Running")
            alert.addButton(withTitle: "Quit Anyway")
            return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
        }
    }
}
