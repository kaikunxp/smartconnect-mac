import SwiftUI
import AppKit

final class SmartConnectAppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?
    var onOpenMainWindow: (() -> Void)?
    var hideDockWhenClosed: () -> Bool = { true }
    var shouldStartInBackground: () -> Bool = {
        CommandLine.arguments.contains("--background")
            || UserDefaults.standard.bool(forKey: "startInMenuBar")
    }

    private var closeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, self.hideDockWhenClosed() else { return }
            let closing = note.object as? NSWindow
            // Wait a tick for the window to leave the visible list, then hide Dock icon if no app windows remain.
            DispatchQueue.main.async {
                let anyVisible = NSApp.windows.contains { w in
                    w !== closing && w.isVisible && w.canBecomeMain
                }
                if !anyVisible {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }

        if shouldStartInBackground() {
            DispatchQueue.main.async {
                for w in NSApp.windows where w.canBecomeMain {
                    w.orderOut(nil)
                }
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep Smart Connect running persistently in the macOS menu bar when the main window is closed.
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.setActivationPolicy(.regular)
        if !flag {
            onOpenMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = closeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        onTerminate?()
    }
}

@main
struct SmartConnectMacApp: App {
    @NSApplicationDelegateAdaptor(SmartConnectAppDelegate.self) private var appDelegate
    @StateObject private var client = DaemonClient()
    @State private var showCommandPalette = false
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Smart Connect", id: "main") {
            MainDashboardView(client: client, showCommandPalette: $showCommandPalette)
                .frame(minWidth: 960, minHeight: 640)
                .onAppear {
                    appDelegate.hideDockWhenClosed = { [weak client] in
                        client?.hideDockWhenClosed ?? true
                    }
                    appDelegate.onOpenMainWindow = {
                        NSApp.setActivationPolicy(.regular)
                        openWindow(id: "main")
                    }
                    appDelegate.onTerminate = { [weak client] in
                        MainActor.assumeIsolated {
                            client?.shutdown()
                        }
                    }
                    client.start()
                }
        }
        .defaultSize(width: 1160, height: 760)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    client.selectedTab = .settings
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandMenu("Smart Connect") {
                Button("Command Palette…") {
                    showCommandPalette = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Pair New Phone…") {
                    Task { await client.requestPairingQR() }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Button("Check for Updates…") {
                    client.selectedTab = .settings
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                    Task { await client.updater.checkForUpdates() }
                }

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
        .menuBarExtraStyle(.window)
    }
}
