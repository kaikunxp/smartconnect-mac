import SwiftUI
import AppKit

final class SmartConnectAppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep Smart Connect running persistently in the macOS menu bar when the main window is closed.
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

@main
struct SmartConnectMacApp: App {
    @NSApplicationDelegateAdaptor(SmartConnectAppDelegate.self) private var appDelegate
    @StateObject private var client = DaemonClient()
    @State private var showCommandPalette = false

    var body: some Scene {
        Window("Smart Connect", id: "main") {
            MainDashboardView(client: client, showCommandPalette: $showCommandPalette)
                .frame(minWidth: 960, minHeight: 640)
                .onAppear {
                    appDelegate.onTerminate = { [weak client] in
                        Task { @MainActor in
                            client?.shutdown()
                        }
                    }
                    client.start()
                }
        }
        .defaultSize(width: 1160, height: 760)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandMenu("Smart Connect") {
                Button("Command Palette…") {
                    showCommandPalette = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Pair New Phone…") {
                    Task { await client.requestPairingQR() }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Divider()

                ForEach(Array(SidebarTab.allCases.enumerated()), id: \.element.id) { idx, tab in
                    if idx < 9 {
                        Button(tab.rawValue) {
                            client.selectedTab = tab
                        }
                        .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
                    }
                }

                Divider()

                Button("Quit Smart Connect") {
                    client.shutdown()
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }

        MenuBarExtra(isInserted: .constant(true)) {
            MenuBarView(client: client)
        } label: {
            Image(systemName: client.status.connected
                  ? "iphone.radiowaves.left.and.right"
                  : "iphone.slash")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.menu)
    }
}
