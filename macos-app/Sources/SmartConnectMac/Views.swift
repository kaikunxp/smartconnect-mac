import SwiftUI
import AppKit
import WebKit
import UniformTypeIdentifiers

// MARK: - macOS 26 / 27 Liquid Glass Design System

extension View {
    @ViewBuilder
    func liquidGlassCard(cornerRadius: CGFloat = 22) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    func liquidGlassCapsule(interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: Capsule())
            } else {
                self.glassEffect(.regular, in: Capsule())
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
        }
    }
}

// MARK: - Crisp Vector SVG Renderer for Pairing QR

struct SVGView: NSViewRepresentable {
    let svgPath: String
    let reloadToken: UUID

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard let svg = try? String(contentsOfFile: svgPath, encoding: .utf8) else { return }
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
          html, body {
            margin: 0; padding: 0; width: 100%; height: 100%;
            display: flex; align-items: center; justify-content: center;
            background: white; overflow: hidden;
          }
          svg { width: 100%; height: 100%; max-width: 260px; max-height: 260px; }
        </style>
        </head>
        <body>\(svg)</body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }
}

// MARK: - Main Content View

struct MainDashboardView: View {
    @ObservedObject var client: DaemonClient
    @Binding var showCommandPalette: Bool

    var body: some View {
        NavigationSplitView {
            List(SidebarTab.allCases, selection: $client.selectedTab) { tab in
                NavigationLink(value: tab) {
                    HStack(spacing: 10) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 22)
                        Text(tab == .messages
                             ? (client.streamAndroidMessages ? "Messages" : "Messages (No RCS)")
                             : tab.rawValue)
                            .font(.system(size: 14, weight: .medium))
                        Spacer()
                        if tab == .messages && client.streamAndroidMessages {
                            Text("RCS")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.2), in: Capsule())
                                .foregroundStyle(.green)
                        }
                        if tab == .notifications && !client.visibleNotifications.isEmpty {
                            Text("\(client.visibleNotifications.count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.22), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
            .safeAreaInset(edge: .bottom) {
                SidebarStatusFooter(client: client)
                    .padding(12)
            }
        } detail: {
            Group {
                switch client.selectedTab {
                case .overview:
                    OverviewTab(client: client, selectedTab: $client.selectedTab)
                case .mirrorControl:
                    MirrorControlTab(client: client)
                case .webcam:
                    WebcamTab(client: client)
                case .apps:
                    AppsTab(client: client)
                case .notifications:
                    NotificationsTab(client: client)
                case .messages:
                    MessagesTab(client: client)
                case .files:
                    FilesTab(client: client)
                case .clipboard:
                    ClipboardTab(client: client)
                case .settings:
                    SettingsTab(client: client)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Text(client.selectedTab == .messages
                         ? (client.streamAndroidMessages ? "Messages" : "Messages (No RCS)")
                         : client.selectedTab.rawValue)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .padding(.leading, 4)
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showCommandPalette = true
                    } label: {
                        Label("Command Palette", systemImage: "magnifyingglass")
                    }
                    .help("Command Palette (⌘K)")

                    Button {
                        Task { await client.requestPairingQR() }
                    } label: {
                        Label("Pair Phone", systemImage: "qrcode")
                    }
                    .help("Pair a Motorola phone via QR code")

                    if client.status.connected {
                        Button {
                            Task { await client.disconnectPhone() }
                        } label: {
                            Label("Disconnect", systemImage: "bolt.slash")
                        }
                        .help("Disconnect from phone")
                    } else if client.status.paired {
                        Button {
                            Task { await client.connectPhone() }
                        } label: {
                            Label("Connect", systemImage: "bolt.horizontal.circle")
                        }
                        .help("Connect to paired phone")
                    }
                }
            }
        }
        .sheet(isPresented: $client.showPairingSheet) {
            PairingSheetView(client: client)
        }
        .sheet(isPresented: $showCommandPalette) {
            CommandPaletteView(client: client, selectedTab: $client.selectedTab, isPresented: $showCommandPalette)
        }
        .overlay(alignment: .top) {
            if let target = client.pendingStreamApproval {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.16))
                            .frame(width: 42, height: 42)
                        Image(systemName: "iphone.radiowaves.left.and.right")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Allow on \(client.status.displayName)")
                                .font(.headline)
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Tap \"Allow\" or \"Start now\" on your phone to start streaming \(target).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 12)

                    Button("Dismiss") {
                        client.dismissStreamApproval()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: 640)
                .liquidGlassCard(cornerRadius: 18)
                .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
                .padding(.top, 16)
                .padding(.horizontal, 24)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: client.pendingStreamApproval)
    }
}

// MARK: - Accurate Battery, Wi-Fi & Cellular Visual Indicators

func batteryTint(level: Int, charging: Bool) -> Color {
    if charging { return .green }
    switch level {
    case ..<16: return .red
    case 16..<31: return .orange
    case 31..<55: return .yellow
    default: return .green
    }
}

func signalLabel(_ level: Int?) -> String {
    guard let level else { return "Unknown" }
    switch level {
    case ..<1: return "None"
    case 1: return "Weak"
    case 2: return "Fair"
    case 3: return "Good"
    default: return "Excellent"
    }
}

/// Custom proportional battery glyph reflecting exact percentage (0..100), charging bolt, and color.
struct BatteryLevelIcon: View {
    let level: Int
    let charging: Bool
    var scale: CGFloat = 1.0

    private var clamped: Double {
        Double(max(0, min(100, level))) / 100.0
    }

    private var tint: Color {
        batteryTint(level: level, charging: charging)
    }

    var body: some View {
        HStack(spacing: 1.5 * scale) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3 * scale, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.42), lineWidth: 1.15 * scale)
                    .frame(width: 21 * scale, height: 11 * scale)

                RoundedRectangle(cornerRadius: 1.8 * scale, style: .continuous)
                    .fill(tint)
                    .frame(width: max(2 * scale, (17 * scale) * clamped), height: 7 * scale)
                    .padding(.leading, 2 * scale)

                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 7.5 * scale, weight: .black))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.45), radius: 1)
                        .frame(width: 21 * scale, height: 11 * scale)
                }
            }
            Capsule()
                .fill(Color.primary.opacity(0.42))
                .frame(width: 2 * scale, height: 4.5 * scale)
        }
        .accessibilityLabel("Battery \(level) percent\(charging ? ", charging" : "")")
    }
}

/// Visual Wi-Fi signal icon using SF Symbol variable rendering based on Android's 0..4 signal level.
struct WifiSignalIcon: View {
    let connected: Bool
    let level: Int?
    var size: CGFloat = 13

    private var fraction: Double {
        guard connected else { return 0 }
        guard let level else { return 1.0 }
        return max(0.05, min(1.0, Double(level) / 4.0))
    }

    var body: some View {
        if connected {
            Image(systemName: "wifi", variableValue: fraction)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.blue)
        } else {
            Image(systemName: "wifi.slash")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

/// Visual 4-bar cellular signal meter reflecting Android's 0..4 dataSignal level.
struct CellularSignalIcon: View {
    let level: Int
    var height: CGFloat = 12

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.6) {
            ForEach(1...4, id: \.self) { bar in
                let active = bar <= max(0, min(4, level))
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(active ? Color.primary : Color.primary.opacity(0.22))
                    .frame(width: 2.6, height: height * (CGFloat(bar) / 4.0))
            }
        }
        .frame(height: height, alignment: .bottom)
        .accessibilityLabel("Cellular signal \(level) of 4 bars")
    }
}

// MARK: - Realistic Phone Device Frame Preview

struct PhoneDevicePreview: View {
    let wallpaperPath: String?
    let modelName: String
    let connected: Bool
    let battery: Int?
    let charging: Bool

    private var timeString: String {
        let f = DateFormatter()
        f.dateFormat = "h:mm"
        return f.string(from: Date())
    }

    var body: some View {
        ZStack {
            // Side hardware buttons (volume + power) on right edge
            VStack(spacing: 6) {
                Capsule().fill(.white.opacity(0.26)).frame(width: 2.5, height: 18)
                Capsule().fill(.white.opacity(0.26)).frame(width: 2.5, height: 12)
            }
            .offset(x: 56, y: -22)

            // Outer titanium/graphite chassis
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.24), Color(white: 0.11), Color(white: 0.19)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 110, height: 186)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.45), .white.opacity(0.12), .white.opacity(0.32)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.4
                        )
                )
                .shadow(color: .black.opacity(0.35), radius: 14, y: 7)

            // Inner display glass
            ZStack {
                if let path = wallpaperPath, let img = NSImage(contentsOfFile: path) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    // Motorola-inspired ambient lockscreen fallback
                    ZStack {
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.11, blue: 0.22),
                                Color(red: 0.16, green: 0.10, blue: 0.30),
                                Color(red: 0.05, green: 0.18, blue: 0.28)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Circle()
                            .fill(Color.cyan.opacity(0.32))
                            .frame(width: 84, height: 84)
                            .blur(radius: 20)
                            .offset(x: -18, y: -28)
                        Circle()
                            .fill(Color.indigo.opacity(0.40))
                            .frame(width: 90, height: 90)
                            .blur(radius: 22)
                            .offset(x: 24, y: 36)
                    }
                }

                // Subtle top/bottom vignette for legibility
                LinearGradient(
                    colors: [.black.opacity(0.38), .clear, .black.opacity(0.35)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Screen chrome: punch-hole camera, mini status bar, lockscreen clock, home bar
                VStack(spacing: 0) {
                    ZStack {
                        HStack {
                            Text(timeString)
                                .font(.system(size: 7.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.92))
                            Spacer()
                            if let bat = battery {
                                HStack(spacing: 2) {
                                    Circle()
                                        .fill(batteryTint(level: bat, charging: charging))
                                        .frame(width: 4.5, height: 4.5)
                                    Text("\(bat)%")
                                        .font(.system(size: 7, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.9))
                                }
                            }
                        }
                        .padding(.horizontal, 9)

                        // Center punch-hole camera
                        Circle()
                            .fill(Color.black)
                            .frame(width: 6.5, height: 6.5)
                            .overlay(
                                Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                            )
                    }
                    .padding(.top, 6)

                    if wallpaperPath == nil {
                        Spacer()
                        VStack(spacing: 3) {
                            Text(timeString)
                                .font(.system(size: 24, weight: .thin, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.95))
                            Text(connected ? "Smart Connect" : modelName)
                                .font(.system(size: 7.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                        }
                        Spacer()
                    } else {
                        Spacer()
                    }

                    // Bottom gesture pill
                    Capsule()
                        .fill(.white.opacity(0.72))
                        .frame(width: 34, height: 2.5)
                        .padding(.bottom, 5)
                }
            }
            .frame(width: 100, height: 176)
            .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
        }
        .frame(width: 114, height: 188)
    }
}

struct SidebarStatusFooter: View {
    @ObservedObject var client: DaemonClient
    @State private var showConnectionPopover = false

    var body: some View {
        Button {
            showConnectionPopover.toggle()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill((client.status.connected ? Color.green : (client.daemonRunning ? Color.orange : Color.red)).opacity(0.18))
                        .frame(width: 28, height: 28)
                    Circle()
                        .fill(client.status.connected ? Color.green : (client.daemonRunning ? Color.orange : Color.red))
                        .frame(width: 9, height: 9)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(client.effectiveDeviceName)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text(client.status.connected ? "Connected" : (client.status.paired ? "Standby" : "Unpaired"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let battery = client.status.battery {
                    HStack(spacing: 4) {
                        BatteryLevelIcon(level: battery, charging: client.status.charging, scale: 0.85)
                        Text("\(battery)%")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .liquidGlassCard(cornerRadius: 16)
        }
        .buttonStyle(.plain)
        .help("Click for connection details & quick actions")
        .popover(isPresented: $showConnectionPopover, arrowEdge: .trailing) {
            ConnectionDetailsPopover(client: client, isPresented: $showConnectionPopover)
        }
    }
}

struct ConnectionDetailsPopover: View {
    @ObservedObject var client: DaemonClient
    @Binding var isPresented: Bool
    @State private var editingName = false
    @State private var draftName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill((client.status.connected ? Color.green : Color.orange).opacity(0.18))
                        .frame(width: 34, height: 34)
                    Image(systemName: client.status.connected ? "iphone.radiowaves.left.and.right" : "iphone")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(client.status.connected ? .green : .orange)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if editingName {
                        HStack(spacing: 6) {
                            TextField("Phone nickname", text: $draftName)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .onSubmit { saveRename() }
                            Button("Save") { saveRename() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    } else {
                        HStack(spacing: 6) {
                            Text(client.effectiveDeviceName)
                                .font(.headline)
                                .lineLimit(1)
                            Button {
                                draftName = client.effectiveDeviceName
                                editingName = true
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Rename display name")
                        }
                    }
                    Text(client.status.model ?? (client.status.connected ? "Connected over LAN" : "Standby"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                StatusPill(
                    text: client.status.connected ? "Online" : (client.status.paired ? "Standby" : "Unpaired"),
                    color: client.status.connected ? .green : (client.status.paired ? .orange : .secondary)
                )
            }

            Divider()

            // Telemetry grid
            VStack(alignment: .leading, spacing: 9) {
                if let bat = client.status.battery {
                    HStack {
                        Text("Battery")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 6) {
                            BatteryLevelIcon(level: bat, charging: client.status.charging, scale: 0.95)
                            Text("\(bat)%\(client.status.charging ? " · Charging" : "")")
                                .font(.caption.weight(.medium).monospacedDigit())
                        }
                    }
                }

                HStack {
                    Text("Wi-Fi")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    HStack(spacing: 6) {
                        WifiSignalIcon(connected: client.status.wifi, level: client.status.wifiSignal, size: 12)
                        Text(client.status.wifi ? signalLabel(client.status.wifiSignal) : "Offline")
                            .font(.caption.weight(.medium))
                    }
                }

                if let cell = client.status.cellSignal {
                    HStack {
                        Text("Cellular")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 6) {
                            CellularSignalIcon(level: cell, height: 11)
                            Text("\(signalLabel(cell)) (\(cell)/4)")
                                .font(.caption.weight(.medium).monospacedDigit())
                        }
                    }
                }

                HStack {
                    Text("Bluetooth")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(client.status.bluetooth ? "Active" : client.bluetooth.stateDescription)
                        .font(.caption.weight(.medium))
                }

                Divider().opacity(0.5)

                popoverRow("Phone IP", client.status.phoneAddress ?? "—")
                popoverRow("Mac IP", client.status.pcAddress ?? "—")
                popoverRow("Mac BLE MAC", client.bluetooth.localAddress ?? "Unavailable")
                popoverRow("Daemon", client.daemonRunning ? "Running" : "Stopped")
            }

            Divider()

            HStack(spacing: 8) {
                if client.status.connected {
                    Button {
                        isPresented = false
                        Task { await client.disconnectPhone() }
                    } label: {
                        Label("Disconnect", systemImage: "bolt.slash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                } else if client.status.paired {
                    Button {
                        isPresented = false
                        Task { await client.connectPhone() }
                    } label: {
                        Label("Connect", systemImage: "bolt.horizontal.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }

                Button {
                    isPresented = false
                    Task { await client.requestPairingQR() }
                } label: {
                    Label("Pair…", systemImage: "qrcode")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button {
                    isPresented = false
                    client.selectedTab = .settings
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Open Settings")
            }
        }
        .padding(16)
        .frame(width: 310)
    }

    private func saveRename() {
        client.customDeviceName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        editingName = false
    }

    private func popoverRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
        }
    }
}

// MARK: - Overview Tab (Full-Canvas Bento + Ambient Wallpaper Hero)

struct OverviewTab: View {
    @ObservedObject var client: DaemonClient
    @Binding var selectedTab: SidebarTab
    @State private var isRenaming = false
    @State private var draftDeviceName = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Full-width Ambient Hero Banner
                ZStack(alignment: .leading) {
                    // Ambient blurred wallpaper backdrop
                    Group {
                        if let path = client.effectiveWallpaperPath,
                           let img = NSImage(contentsOfFile: path) {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFill()
                                .blur(radius: 45)
                                .opacity(0.28)
                        } else {
                            LinearGradient(
                                colors: [Color.accentColor.opacity(0.22), Color.indigo.opacity(0.14), Color.clear],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                    HStack(spacing: 28) {
                        // Realistic phone hardware frame with live/cached wallpaper
                        PhoneDevicePreview(
                            wallpaperPath: client.effectiveWallpaperPath,
                            modelName: client.status.model ?? client.effectiveDeviceName,
                            connected: client.status.connected,
                            battery: client.status.battery,
                            charging: client.status.charging
                        )

                        VStack(alignment: .leading, spacing: 14) {
                            HStack(spacing: 10) {
                                if isRenaming {
                                    TextField("Phone nickname", text: $draftDeviceName)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(maxWidth: 240)
                                        .onSubmit {
                                            client.customDeviceName = draftDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                                            isRenaming = false
                                        }
                                    Button("Save") {
                                        client.customDeviceName = draftDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                                        isRenaming = false
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    Button("Cancel") { isRenaming = false }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                } else {
                                    Text(client.effectiveDeviceName)
                                        .font(.system(size: 30, weight: .bold, design: .rounded))
                                    Button {
                                        draftDeviceName = client.effectiveDeviceName
                                        isRenaming = true
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Rename display name (saved locally on this Mac)")
                                }
                                StatusPill(
                                    text: client.status.connected ? "Connected" : (client.status.paired ? "Disconnected" : "Unpaired"),
                                    color: client.status.connected ? .green : (client.status.paired ? .orange : .secondary)
                                )
                            }

                            if let model = client.status.model, !model.isEmpty, model != client.effectiveDeviceName {
                                Text(model)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }

                            if client.status.connected {
                                HStack(spacing: 10) {
                                    if let bat = client.status.battery {
                                        HStack(spacing: 7) {
                                            BatteryLevelIcon(level: bat, charging: client.status.charging, scale: 1.0)
                                            Text("\(bat)%\(client.status.charging ? " ⚡" : "")")
                                                .font(.callout.weight(.medium).monospacedDigit())
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .liquidGlassCapsule()
                                    }
                                    HStack(spacing: 7) {
                                        WifiSignalIcon(connected: client.status.wifi, level: client.status.wifiSignal, size: 13)
                                        Text(client.status.wifi ? "Wi-Fi · \(signalLabel(client.status.wifiSignal))" : "Offline")
                                            .font(.callout.weight(.medium))
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .liquidGlassCapsule()

                                    if let cell = client.status.cellSignal {
                                        HStack(spacing: 7) {
                                            CellularSignalIcon(level: cell, height: 12)
                                            Text(signalLabel(cell))
                                                .font(.callout.weight(.medium))
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .liquidGlassCapsule()
                                    }
                                    if client.status.bluetooth {
                                        TelemetryPill(icon: "dot.radiowaves.left.and.right", label: "Bluetooth", tint: .cyan)
                                    }
                                }
                            } else {
                                Text(client.status.paired
                                     ? "Open Smart Connect on your Motorola phone or click Connect to resume."
                                     : "Pair your Motorola phone using the stock Smart Connect app — no root or ADB needed.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: 480, alignment: .leading)
                            }

                            HStack(spacing: 12) {
                                if client.status.connected {
                                    Button {
                                        Task { await client.disconnectPhone() }
                                    } label: {
                                        Label("Disconnect", systemImage: "bolt.slash")
                                            .padding(.horizontal, 6)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.large)
                                } else if client.status.paired {
                                    Button {
                                        Task { await client.connectPhone() }
                                    } label: {
                                        Label("Connect Now", systemImage: "bolt.horizontal.circle.fill")
                                            .padding(.horizontal, 6)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.large)
                                    .disabled(client.isBusy)
                                }

                                if client.status.paired {
                                    Button {
                                        Task { await client.requestPairingQR() }
                                    } label: {
                                        Label("Pair New Phone…", systemImage: "qrcode")
                                            .padding(.horizontal, 6)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.large)
                                    .disabled(client.isBusy)
                                } else {
                                    Button {
                                        Task { await client.requestPairingQR() }
                                    } label: {
                                        Label("Pair New Phone…", systemImage: "qrcode")
                                            .padding(.horizontal, 6)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.large)
                                    .disabled(client.isBusy)
                                }
                            }
                            .padding(.top, 2)
                        }
                        Spacer()
                    }
                    .padding(28)
                }
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .liquidGlassCard(cornerRadius: 24)

                if let release = client.updater.availableRelease {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Update Available: \(release.tagName)")
                                .font(.callout.weight(.semibold))
                            Text("A newer release of Smart Connect for macOS is ready on GitHub.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("View Update") {
                            selectedTab = .settings
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .liquidGlassCard(cornerRadius: 14)
                }

                if let msg = client.lastActionMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(msg)
                            .font(.callout)
                        Spacer()
                        Button {
                            client.lastActionMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .liquidGlassCard(cornerRadius: 14)
                }

                // Bento 2-column grid filling the canvas
                HStack(alignment: .top, spacing: 20) {
                    // Left column: Quick Actions + Recent Notifications
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Quick Actions")
                            .font(.system(size: 16, weight: .semibold, design: .rounded))

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                            QuickActionCard(
                                title: "Mirror Phone Screen",
                                subtitle: "Full screen over WebRTC H.264",
                                icon: "iphone.gen3.radiowaves.left.and.right",
                                tint: .cyan
                            ) {
                                client.startMirror(desktop: false)
                            }

                            QuickActionCard(
                                title: client.crossControlActive ? "Disarm Cross Control" : "Cross Control",
                                subtitle: client.crossControlActive ? "Armed on \(client.crossControlEdge.label) edge" : "Glide Mac mouse onto phone",
                                icon: "cursorarrow.motionlines",
                                tint: .indigo
                            ) {
                                client.toggleCrossControl()
                            }

                            QuickActionCard(
                                title: client.phoneMounted ? "Open ~/Phone" : (client.phoneMounting ? "Mounting…" : "Mount Storage"),
                                subtitle: client.phoneMounted ? "Mounted natively in Finder" : (client.phoneMounting ? "Connecting via NFSv3…" : "Browse /sdcard via NFSv3"),
                                icon: "externaldrive.connected.to.line.below",
                                tint: .blue
                            ) {
                                if client.phoneMounted { client.revealPhoneInFinder() }
                                else { client.mountPhone(openInFinder: true) }
                            }

                            QuickActionCard(
                                title: client.sharingActive ? "Stop Sharing" : "Share Folder",
                                subtitle: client.sharingActive ? (client.sharedFolderPath ?? "Active") : "Expose a Mac folder to phone",
                                icon: "folder.badge.person.crop",
                                tint: .purple
                            ) {
                                client.toggleShareFolder()
                            }
                        }

                        // Recent Notifications Bento Card
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Label("Recent Notifications", systemImage: "bell.badge.fill")
                                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                                Spacer()
                                Button("View All") { selectedTab = .notifications }
                                    .buttonStyle(.plain)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                            }

                            if client.visibleNotifications.isEmpty {
                                Text("You're all caught up. Incoming phone alerts will appear here and in macOS Notification Center.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 8)
                            } else {
                                ForEach(client.visibleNotifications.prefix(3)) { notif in
                                    HStack(alignment: .top, spacing: 12) {
                                        Circle()
                                            .fill(Color.accentColor.opacity(0.18))
                                            .frame(width: 34, height: 34)
                                            .overlay(
                                                Text(String((notif.app.isEmpty ? notif.title : notif.app).prefix(1)).uppercased())
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(Color.accentColor)
                                            )
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack {
                                                Text(notif.title.isEmpty ? notif.app : notif.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .lineLimit(1)
                                                Spacer()
                                                Text(notif.app)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if !notif.body.isEmpty {
                                                Text(notif.body)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(2)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 4)
                                }
                            }
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .liquidGlassCard(cornerRadius: 20)
                    }
                    .frame(maxWidth: .infinity)

                    // Right column: Live Link & Sync Status
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Live Link")
                            .font(.system(size: 16, weight: .semibold, design: .rounded))

                        VStack(alignment: .leading, spacing: 14) {
                            LinkRow(icon: "doc.on.clipboard", tint: .blue, title: "Clipboard Sync", value: client.status.connected ? "Active (2-way)" : "Standby")
                            Divider().opacity(0.4)
                            LinkRow(icon: "externaldrive", tint: .indigo, title: "Phone Storage", value: client.phoneMounted ? "Mounted at ~/Phone" : "Not Mounted")
                            Divider().opacity(0.4)
                            LinkRow(icon: "wifi", tint: .green, title: "Mac IP", value: client.status.pcAddress ?? "Detecting…")
                            Divider().opacity(0.4)
                            LinkRow(icon: "iphone", tint: .orange, title: "Phone IP", value: client.status.phoneAddress ?? "—")
                            Divider().opacity(0.4)
                            LinkRow(icon: "dot.radiowaves.left.and.right", tint: .cyan, title: "Bluetooth", value: client.bluetooth.stateDescription)
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .liquidGlassCard(cornerRadius: 20)
                    }
                    .frame(width: 280)
                }
            }
            .padding(28)
        }
    }
}

struct LinkRow: View {
    let icon: String
    let tint: Color
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }
            Spacer()
        }
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(color.opacity(0.16), in: Capsule())
        .foregroundStyle(color)
    }
}

struct TelemetryPill: View {
    let icon: String
    let label: String
    let tint: Color
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(label)
                .font(.callout.weight(.medium).monospacedDigit())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .liquidGlassCapsule()
    }
}

struct QuickActionCard: View {
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 44, height: 44)
                    .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .liquidGlassCard(cornerRadius: 18)
            .scaleEffect(hovered ? 1.015 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

// MARK: - Mirror & Cross Control Tab

struct MirrorControlTab: View {
    @ObservedObject var client: DaemonClient

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 20) {
                    // Screen Mirroring & Ready For Desktop Card
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.cyan)
                                .frame(width: 52, height: 52)
                                .background(Color.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Spacer()
                            StatusPill(text: client.status.connected ? "Ready" : "Disconnected", color: client.status.connected ? .green : .secondary)
                        }

                        Text("Screen Mirror & Desktop")
                            .font(.system(size: 20, weight: .bold, design: .rounded))

                        Text("Stream your phone's full screen or launch Motorola's Ready For Desktop environment in a hardware-accelerated macOS window with full mouse and keyboard input.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 10)

                        HStack(spacing: 12) {
                            Button {
                                client.startMirror(desktop: false)
                            } label: {
                                Label("Mirror Phone", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!client.status.connected)

                            Button {
                                client.startMirror(desktop: true)
                            } label: {
                                Label("Ready For Desktop", systemImage: "macwindow")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .disabled(!client.status.connected)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: 270, alignment: .topLeading)
                    .liquidGlassCard(cornerRadius: 22)

                    // Cross Control Card
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Image(systemName: "cursorarrow.motionlines")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.indigo)
                                .frame(width: 52, height: 52)
                                .background(Color.indigo.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Spacer()
                            StatusPill(
                                text: client.crossControlActive
                                    ? "Armed (\(client.crossControlEdge.label))"
                                    : (client.hasAccessibilityPermission ? "Ready" : "Permission Needed"),
                                color: client.crossControlActive
                                    ? .green
                                    : (client.hasAccessibilityPermission ? .secondary : .orange)
                            )
                        }

                        Text("Cross Control")
                            .font(.system(size: 20, weight: .bold, design: .rounded))

                        Text("Push your Mac cursor past the chosen screen edge to control and type directly on your phone. Push back or press ⌃⌥⎋ (Ctrl+Option+Esc) to return.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Picker("Phone Position", selection: $client.crossControlEdge) {
                            ForEach(CrossControlEdge.allCases) { edge in
                                Text(edge.label).tag(edge)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(client.crossControlActive)

                        Spacer(minLength: 8)

                        HStack(spacing: 12) {
                            if !client.hasAccessibilityPermission && !client.crossControlActive {
                                Button("Grant Accessibility Permission") {
                                    client.requestAccessibilityPermission()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.large)
                            } else {
                                Button(client.crossControlActive ? "Disarm Cross Control" : "Arm Cross Control") {
                                    client.toggleCrossControl()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                                .disabled(!client.status.connected && !client.crossControlActive)
                            }

                            Button("Accessibility Settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: 270, alignment: .topLeading)
                    .liquidGlassCard(cornerRadius: 22)
                }

                // Wireless Second Display Card (Sidecar-style Mac -> Phone display)
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Image(systemName: "rectangle.on.rectangle.angled")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.teal)
                            .frame(width: 48, height: 48)
                            .background(Color.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Wireless Second Display")
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                            Text("Stream your Mac display to your Motorola phone over WebRTC H.264 (VideoToolbox) with touch, mouse & keyboard input back to macOS.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        StatusPill(
                            text: client.secondDisplayActive
                                ? "Streaming"
                                : (!client.hasScreenRecordingPermission
                                   ? "Permission Needed"
                                   : (client.status.connected ? "Ready" : "Offline")),
                            color: client.secondDisplayActive
                                ? .green
                                : (!client.hasScreenRecordingPermission
                                   ? .orange
                                   : (client.status.connected ? .teal : .secondary))
                        )
                    }

                    HStack(spacing: 12) {
                        if !client.hasScreenRecordingPermission && !client.secondDisplayActive {
                            Button {
                                client.requestScreenRecordingPermission()
                            } label: {
                                Label("Grant Screen Recording Permission", systemImage: "lock.shield")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.large)
                        } else if client.secondDisplayActive {
                            Button {
                                client.stopSecondDisplay()
                            } label: {
                                Label("Stop Second Display", systemImage: "stop.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.large)
                        } else {
                            HStack(spacing: 10) {
                                Button {
                                    client.startSecondDisplay(extend: true)
                                } label: {
                                    Label("Extend Mac Display", systemImage: "rectangle.badge.plus")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.teal)
                                .controlSize(.large)
                                .disabled(!client.status.connected)

                                Button {
                                    client.startSecondDisplay(extend: false)
                                } label: {
                                    Label("Mirror Mac", systemImage: "display")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.large)
                                .disabled(!client.status.connected)
                            }
                        }

                        Button("Screen Recording Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .liquidGlassCard(cornerRadius: 22)
            }
            .padding(28)
        }
    }
}

// MARK: - Apps Tab

struct AppsTab: View {
    @ObservedObject var client: DaemonClient
    @State private var search = ""

    private var filtered: [PhoneApp] {
        if search.trimmingCharacters(in: .whitespaces).isEmpty {
            return client.apps
        }
        return client.apps.filter {
            $0.name.localizedCaseInsensitiveContains(search) ||
            $0.pkg.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search phone apps…", text: $search)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .liquidGlassCapsule()

                Button {
                    Task { await client.requestAppList() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 12)

            if filtered.isEmpty {
                ContentUnavailableView(
                    client.status.connected ? "No Apps Loaded Yet" : "Phone Not Connected",
                    systemImage: "square.grid.2x2",
                    description: Text(client.status.connected
                                      ? "Click Refresh to fetch your phone's installed apps and high-res icons."
                                      : "Connect your Motorola phone to browse its apps.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 128, maximum: 156), spacing: 18)], spacing: 18) {
                        ForEach(filtered) { app in
                            Button {
                                client.launchPhoneApp(app)
                            } label: {
                                VStack(spacing: 10) {
                                    if let iconURL = app.cachedIconURL,
                                       let img = NSImage(contentsOf: iconURL) {
                                        Image(nsImage: img)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 60, height: 60)
                                            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                            .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
                                    } else {
                                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                                            .fill(Color.accentColor.opacity(0.15))
                                            .frame(width: 60, height: 60)
                                            .overlay(
                                                Text(String(app.name.prefix(1)).uppercased())
                                                    .font(.title.weight(.semibold))
                                                    .foregroundStyle(Color.accentColor)
                                            )
                                    }
                                    Text(app.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .padding(.horizontal, 10)
                                .liquidGlassCard(cornerRadius: 18)
                                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help("Stream \(app.name) in a macOS window")
                        }
                    }
                    .padding(28)
                }
            }
        }
    }
}

// MARK: - Notifications Tab (Spacious Glass Cards)

struct NotificationsTab: View {
    @ObservedObject var client: DaemonClient
    @State private var replyDrafts: [String: String] = [:]

    private var ongoingNotifications: [PhoneNotification] {
        client.visibleNotifications.filter { $0.isOngoing }
    }

    private var regularNotifications: [PhoneNotification] {
        client.visibleNotifications.filter { !$0.isOngoing }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !client.visibleNotifications.isEmpty {
                HStack {
                    Text("\(client.visibleNotifications.count) active notifications")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        client.clearAllNotifications()
                    } label: {
                        Label("Clear All", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .padding(.bottom, 12)
            }

            if client.visibleNotifications.isEmpty {
                ContentUnavailableView(
                    "No Active Notifications",
                    systemImage: "bell.slash",
                    description: Text("Phone notifications — including ongoing media, calls, and progress bars — appear here and in macOS Notification Center as they arrive.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if !ongoingNotifications.isEmpty {
                            Text("Active & Ongoing")
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                            ForEach(ongoingNotifications) { notif in
                                notificationCard(notif)
                            }
                        }

                        if !regularNotifications.isEmpty {
                            if !ongoingNotifications.isEmpty {
                                Text("Recent")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 8)
                            }
                            ForEach(regularNotifications) { notif in
                                notificationCard(notif)
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 16)
                }
            }
        }
    }

    @ViewBuilder
    private func notificationCard(_ notif: PhoneNotification) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let appIconURL = client.apps.first(where: { $0.pkg == notif.pkg })?.cachedIconURL,
                   let nsImg = NSImage(contentsOf: appIconURL) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                Text(notif.app.isEmpty ? notif.pkg : notif.app)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(Color.accentColor)

                if notif.styleKind == 5 {
                    Label("Media", systemImage: "music.note")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.purple.opacity(0.16), in: Capsule())
                        .foregroundStyle(.purple)
                } else if notif.styleKind == 6 {
                    Label("Call", systemImage: "phone.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.16), in: Capsule())
                        .foregroundStyle(.green)
                } else if notif.isOngoing {
                    Label("Ongoing", systemImage: "bolt.circle.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }

                Spacer()

                if !notif.pkg.isEmpty {
                    Button("Mute App") {
                        Task { await client.setMuted(pkg: notif.pkg, mute: true) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }

                Button {
                    client.dismissNotification(key: notif.key)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .frame(width: 24, height: 24)
                        .background(.quaternary.opacity(0.6), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss on Mac")
            }

            if !notif.title.isEmpty {
                Text(notif.title)
                    .font(.system(size: 15, weight: .semibold))
            }
            if !notif.body.isEmpty {
                Text(notif.body)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if notif.progressIndeterminate == true {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else if let maxVal = notif.progressMax, maxVal > 0, let curVal = notif.progressCurrent {
                ProgressView(value: Double(max(0, min(curVal, maxVal))), total: Double(maxVal))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
            if let actions = notif.actions, !actions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(actions) { act in
                        Button(act.title) {
                            Task { await client.invokeNotificationAction(notif: notif, actionId: act.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .clipShape(Capsule())
                    }
                }
                .padding(.top, 2)
            }
            if notif.replyable {
                HStack(spacing: 10) {
                    TextField("Write a quick reply…", text: Binding(
                        get: { replyDrafts[notif.key] ?? "" },
                        set: { replyDrafts[notif.key] = $0 }
                    ))
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.45), in: Capsule())
                    .onSubmit { sendReply(for: notif) }

                    Button("Send") { sendReply(for: notif) }
                        .buttonStyle(.borderedProminent)
                        .clipShape(Capsule())
                        .disabled((replyDrafts[notif.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.top, 4)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassCard(cornerRadius: 18)
    }

    private func sendReply(for notif: PhoneNotification) {
        let text = (replyDrafts[notif.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        replyDrafts[notif.key] = ""
        Task { await client.replyToNotification(key: notif.key, text: text) }
    }
}

// MARK: - Phone as Webcam Tab

struct WebcamTab: View {
    @ObservedObject var client: DaemonClient

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 20) {
                    // Main Webcam Control Card
                    VStack(alignment: .leading, spacing: 18) {
                        HStack {
                            Image(systemName: "video.fill")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.pink)
                                .frame(width: 52, height: 52)
                                .background(Color.pink.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Spacer()
                            StatusPill(
                                text: client.webcamActive ? "Streaming" : (client.status.connected ? "Ready" : "Disconnected"),
                                color: client.webcamActive ? .green : (client.status.connected ? .blue : .secondary)
                            )
                        }

                        Text("Phone as Webcam")
                            .font(.system(size: 22, weight: .bold, design: .rounded))

                        Text("Stream your Motorola phone's camera over low-latency WebRTC H.264 (1280×720 @ 30 fps) with hardware VideoToolbox decoding. You can also start it directly from the Webcam tile on your phone.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 12) {
                            Text("Stream Quality")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Picker("", selection: $client.webcamQuality) {
                                ForEach(WebcamQuality.allCases) { q in
                                    Text(q.label).tag(q)
                                }
                            }
                            .pickerStyle(.menu)
                            .frame(width: 190)
                            .disabled(client.webcamActive)
                        }

                        HStack(spacing: 12) {
                            Button {
                                client.toggleWebcam()
                            } label: {
                                Label(client.webcamActive ? "Stop Webcam" : "Start Phone Webcam",
                                      systemImage: client.webcamActive ? "stop.fill" : "video.badge.plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(client.webcamActive ? .red : .accentColor)
                            .controlSize(.large)
                            .disabled(!client.status.connected && !client.webcamActive)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .liquidGlassCard(cornerRadius: 22)

                    // Live Camera Controls Card
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Camera Controls")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))

                        Text("Adjust the phone's camera while streaming.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button {
                                client.webcamSwitchCamera()
                            } label: {
                                Label("Flip Front / Back", systemImage: "arrow.triangle.2.circlepath.camera")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .disabled(!client.webcamActive)

                            Button {
                                client.webcamToggleTorch()
                            } label: {
                                Label("Flashlight", systemImage: "flashlight.on.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .disabled(!client.webcamActive)
                        }

                        Divider().opacity(0.4)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Zoom Level")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text(client.webcamZoom == 0 ? "1× (Default)" : "\(client.webcamZoom + 1)×")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                ForEach(0...4, id: \.self) { level in
                                    Button("\(level + 1)×") {
                                        client.webcamSetZoom(level)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(client.webcamZoom == level ? .accentColor : .secondary)
                                    .controlSize(.small)
                                    .disabled(!client.webcamActive)
                                }
                            }
                        }
                    }
                    .padding(24)
                    .frame(width: 340, alignment: .topLeading)
                    .liquidGlassCard(cornerRadius: 22)
                }

                // OBS Virtual Camera Tip Card
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: "sparkles.tv")
                        .font(.title2)
                        .foregroundStyle(.blue)
                        .frame(width: 36, height: 36)
                        .background(Color.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Using in Zoom, Meet, Teams, or FaceTime")
                            .font(.subheadline.weight(.semibold))
                        Text("macOS requires a paid Apple Developer System Extension certificate to register a standalone virtual camera. To use your phone camera in video calls without one, open OBS Studio → add a **Window Capture** of the Smart Connect Webcam window → click **Start Virtual Camera**, then pick **OBS Virtual Camera** in your call app.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }
                .padding(20)
                .liquidGlassCard(cornerRadius: 18)
            }
            .padding(28)
        }
    }
}

// MARK: - Messages (SMS) Tab

struct MessagesTab: View {
    @ObservedObject var client: DaemonClient
    @State private var selectedThread: SmsThread?
    @State private var draft = ""

    var body: some View {
        Group {
            if client.streamAndroidMessages {
                VStack(spacing: 22) {
                    VStack(spacing: 16) {
                        Image(systemName: "message.badge.filled.fill")
                            .font(.system(size: 46))
                            .foregroundStyle(.green)
                        Text("Android Messages (RCS)")
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                        Text("Opening this tab streams your phone's native Messages app in its own macOS window so you get full RCS, typing indicators, reactions, and read receipts.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 440)
                        HStack(spacing: 12) {
                            Button {
                                client.launchAndroidMessages()
                            } label: {
                                Label("Open Android Messages", systemImage: "macwindow.badge.plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!client.status.connected)

                            Button("Use Built-in SMS Only") {
                                client.streamAndroidMessages = false
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        }
                    }
                    .padding(36)
                    .liquidGlassCard(cornerRadius: 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(28)
                .onAppear {
                    if client.status.connected {
                        client.launchAndroidMessages()
                    }
                }
            } else {
                builtInSmsView
            }
        }
    }

    private var builtInSmsView: some View {
        HStack(spacing: 0) {
            // Left Conversations Column
            VStack(spacing: 0) {
                HStack {
                    Text("Conversations")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                    Spacer()
                    Button {
                        Task { await client.loadSmsThreads() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Sync SMS from phone")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                Divider().opacity(0.5)

                if client.smsThreads.isEmpty {
                    ContentUnavailableView(
                        "No Messages",
                        systemImage: "message",
                        description: Text("Connect your phone and click Refresh to sync SMS threads.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(client.smsThreads) { thread in
                                let isSelected = selectedThread?.id == thread.id
                                Button {
                                    selectedThread = thread
                                    client.selectedSmsThreadId = thread.id
                                    Task { await client.loadSmsThread(id: thread.id) }
                                } label: {
                                    HStack(spacing: 12) {
                                        Circle()
                                            .fill(isSelected ? Color.white.opacity(0.25) : Color.accentColor.opacity(0.18))
                                            .frame(width: 38, height: 38)
                                            .overlay(
                                                Text(String(thread.name.prefix(1)).uppercased())
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                                            )
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack {
                                                Text(thread.name)
                                                    .font(.system(size: 13, weight: thread.unread ? .bold : .semibold))
                                                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                                                    .lineLimit(1)
                                                Spacer()
                                                if thread.unread {
                                                    Circle()
                                                        .fill(isSelected ? Color.white : Color.accentColor)
                                                        .frame(width: 7, height: 7)
                                                }
                                            }
                                            Text(thread.snippet)
                                                .font(.caption)
                                                .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.clear),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .frame(width: 300)
            .frame(maxHeight: .infinity)

            Divider().opacity(0.5)

            // Right Chat Canvas
            VStack(spacing: 0) {
                if let thread = selectedThread {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(Color.accentColor.opacity(0.18))
                            .frame(width: 36, height: 36)
                            .overlay(
                                Text(String(thread.name.prefix(1)).uppercased())
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(thread.name)
                                .font(.system(size: 15, weight: .semibold))
                            if !thread.address.isEmpty && thread.address != thread.name {
                                Text(thread.address)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            Task { await client.loadSmsThread(id: thread.id) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)

                    Divider().opacity(0.5)

                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(client.smsMessages[thread.id] ?? []) { msg in
                                    HStack {
                                        if !msg.isIncoming { Spacer(minLength: 90) }
                                        Text(msg.body)
                                            .font(.system(size: 14))
                                            .textSelection(.enabled)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 10)
                                            .background(
                                                msg.isIncoming ? Color.secondary.opacity(0.18) : Color.accentColor,
                                                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            )
                                            .foregroundStyle(msg.isIncoming ? Color.primary : Color.white)
                                        if msg.isIncoming { Spacer(minLength: 90) }
                                    }
                                    .id(msg.id)
                                }
                            }
                            .padding(24)
                        }
                        .onChange(of: client.smsMessages[thread.id]?.count) { _, _ in
                            if let lastId = client.smsMessages[thread.id]?.last?.id {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(lastId, anchor: .bottom)
                                }
                            }
                        }
                        .onAppear {
                            if let lastId = client.smsMessages[thread.id]?.last?.id {
                                proxy.scrollTo(lastId, anchor: .bottom)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Floating Liquid Glass Composer Bar
                    HStack(spacing: 10) {
                        TextField("Message \(thread.name)…", text: $draft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 14))
                            .onSubmit { send(to: thread) }

                        Button {
                            send(to: thread)
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 24))
                                .foregroundStyle(draft.trimmingCharacters(in: .whitespaces).isEmpty ? Color.secondary.opacity(0.4) : Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .liquidGlassCapsule()
                    .padding(.horizontal, 22)
                    .padding(.bottom, 18)
                    .padding(.top, 8)
                } else {
                    ContentUnavailableView(
                        "Select a Conversation",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("Choose a thread on the left to read and reply to SMS messages.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if client.status.connected {
                Task {
                    await client.loadSmsThreads()
                    if let t = selectedThread {
                        await client.loadSmsThread(id: t.id)
                    }
                }
            }
        }
    }

    private func send(to thread: SmsThread) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !thread.address.isEmpty else { return }
        draft = ""
        Task {
            await client.sendSms(to: thread.address, body: text, threadId: thread.id)
        }
    }
}

// MARK: - Files Tab (2-Column Glass Cards)

struct FilesTab: View {
    @ObservedObject var client: DaemonClient
    @State private var isDropTargeted = false

    private let quickFolders: [(label: String, icon: String, relPath: String)] = [
        ("Camera", "camera.fill", "DCIM/Camera"),
        ("Screenshots", "photo.on.rectangle", "Pictures/Screenshots"),
        ("Downloads", "arrow.down.circle.fill", "Download"),
        ("Documents", "doc.fill", "Documents"),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Image(systemName: "externaldrive.connected.to.line.below")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.blue)
                                .frame(width: 52, height: 52)
                                .background(Color.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Spacer()
                            StatusPill(text: client.phoneMounted ? "Mounted" : (client.phoneMounting ? "Mounting…" : "Unmounted"), color: client.phoneMounted ? .green : .secondary)
                        }

                        Text("Phone Storage → Mac")
                            .font(.system(size: 20, weight: .bold, design: .rounded))

                        Text("Mounts your phone's /sdcard directly into Finder at ~/Phone using macOS's built-in NFSv3 client over mutual TLS — no macFUSE or kernel extensions required.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if client.phoneMounted {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Quick Access")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    ForEach(quickFolders, id: \.relPath) { folder in
                                        Button {
                                            client.openPhoneSubfolder(folder.relPath)
                                        } label: {
                                            Label(folder.label, systemImage: folder.icon)
                                                .font(.caption.weight(.medium))
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }

                        Spacer(minLength: 12)

                        HStack(spacing: 12) {
                            Button(client.phoneMounted ? "Unmount ~/Phone" : (client.phoneMounting ? "Mounting…" : "Mount Phone Storage")) {
                                client.toggleMountPhone()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled((!client.status.connected && !client.phoneMounted) || client.phoneMounting)

                            if client.phoneMounted {
                                Button("Open in Finder") {
                                    client.revealPhoneInFinder()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.large)
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: 260, alignment: .topLeading)
                    .liquidGlassCard(cornerRadius: 22)

                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Image(systemName: "folder.badge.person.crop")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.purple)
                                .frame(width: 52, height: 52)
                                .background(Color.purple.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Spacer()
                            StatusPill(text: client.sharingActive ? "Sharing" : "Idle", color: client.sharingActive ? .green : .secondary)
                        }

                        Text("Mac Folder → Phone")
                            .font(.system(size: 20, weight: .bold, design: .rounded))

                        Text("Share any local Mac directory so you can browse and download files directly from the Smart Connect app on your Motorola phone.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if let path = client.sharedFolderPath, client.sharingActive {
                            Label(path, systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: 12)

                        Button(client.sharingActive ? "Stop Sharing" : "Choose Folder to Share…") {
                            client.toggleShareFolder()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: 260, alignment: .topLeading)
                    .liquidGlassCard(cornerRadius: 22)
                }

                // Share Hub (Drag-and-Drop File Push → Phone via fex)
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Image(systemName: "paperplane.circle.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.teal)
                            .frame(width: 48, height: 48)
                            .background(Color.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Share Hub — Send to Phone")
                                .font(.system(size: 18, weight: .bold, design: .rounded))
                            Text("Drop photos, PDFs, or files here to send them directly to your phone over LAN.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(client.sendingFiles ? "Sending…" : "Choose Files…") {
                            client.chooseFilesToSend()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                        .disabled(!client.status.connected || client.sendingFiles)
                    }

                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                isDropTargeted ? Color.teal : Color.primary.opacity(0.16),
                                style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1.5, dash: [6, 5])
                            )
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(isDropTargeted ? Color.teal.opacity(0.10) : Color.primary.opacity(0.03))
                            )
                        VStack(spacing: 6) {
                            Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "tray.and.arrow.up")
                                .font(.system(size: 24, weight: .medium))
                                .foregroundStyle(isDropTargeted ? .teal : .secondary)
                            Text(isDropTargeted ? "Release to send to your phone" : "Drag and drop files or photos here")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(isDropTargeted ? .teal : .secondary)
                        }
                        .padding(.vertical, 24)
                    }
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        var urls: [URL] = []
                        let group = DispatchGroup()
                        for provider in providers {
                            group.enter()
                            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                                if let url { urls.append(url) }
                                group.leave()
                            }
                        }
                        group.notify(queue: .main) {
                            if !urls.isEmpty {
                                client.sendFilesToPhone(urls)
                            }
                        }
                        return true
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .liquidGlassCard(cornerRadius: 22)
            }
            .padding(28)
        }
    }
}

// MARK: - Clipboard Tab

struct ClipboardTab: View {
    @ObservedObject var client: DaemonClient

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 18) {
                HStack(spacing: 24) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 36, weight: .light))
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    Image(systemName: "iphone")
                        .font(.system(size: 36, weight: .light))
                }
                .padding(.bottom, 4)

                Text("Two-Way Clipboard Sync")
                    .font(.system(size: 24, weight: .bold, design: .rounded))

                Text("Text and images copied on your Mac or Motorola phone sync automatically in the background while connected.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)

                StatusPill(
                    text: client.status.connected ? "Syncing with \(client.status.displayName)" : "Waiting for connection",
                    color: client.status.connected ? .green : .secondary
                )
            }
            .padding(40)
            .liquidGlassCard(cornerRadius: 26)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
    }
}

// MARK: - Settings & Logs Tab

struct SettingsTab: View {
    @ObservedObject var client: DaemonClient

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Connection & Daemon")
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                        SettingRow(label: "Daemon Status", value: client.daemonRunning ? "Running" : "Stopped")
                        SettingRow(label: "Control Socket", value: client.socketPath)
                        SettingRow(label: "Mac LAN Address", value: client.status.pcAddress ?? "—")
                        SettingRow(label: "Phone LAN Address", value: client.status.phoneAddress ?? "—")
                        SettingRow(label: "Bluetooth Address", value: client.bluetooth.localAddress ?? "Unavailable")
                        SettingRow(label: "CoreBluetooth", value: client.bluetooth.stateDescription)
                        Divider().opacity(0.4)
                        Toggle(isOn: Binding(
                            get: { client.launchAtLogin },
                            set: { client.setLaunchAtLogin($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Start Smart Connect at Login")
                                    .font(.subheadline.weight(.medium))
                                Text("Automatically launch Smart Connect and reconnect to your paired phone when you log in to your Mac.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        Toggle(isOn: $client.startInMenuBar) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Start Quietly in Menu Bar")
                                    .font(.subheadline.weight(.medium))
                                Text("Launch directly into the macOS menu bar without opening the main window.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        Toggle(isOn: $client.hideDockWhenClosed) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Hide Dock Icon When Window Is Closed")
                                    .font(.subheadline.weight(.medium))
                                Text("Keep notifications, clipboard sync, and auto-reconnect running in the menu bar without a Dock icon when closed.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        Toggle(isOn: $client.autoMountPhone) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Auto-Mount ~/Phone on Connect")
                                    .font(.subheadline.weight(.medium))
                                Text("Automatically mount your phone's storage in Finder when connected and unmount on disconnect.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        Toggle(isOn: $client.syncFocusDND) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Sync macOS Focus / Do Not Disturb")
                                    .font(.subheadline.weight(.medium))
                                Text("Automatically pause forwarded phone notifications while macOS Focus or Do Not Disturb is active.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        Divider().opacity(0.4)
                        Toggle(isOn: $client.streamAndroidMessages) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Stream Android Messages for RCS")
                                    .font(.subheadline.weight(.medium))
                                Text("When enabled, opening the Messages tab streams Google Messages from your phone with full RCS support. When off, the tab uses SMS/MMS only and is labeled \"Messages (No RCS)\".")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        Divider().opacity(0.4)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Streamed App Scaling")
                                    .font(.subheadline.weight(.medium))
                                Text("Retina maps high-res phone streams 1:1 to physical Retina pixels; Compact lowers Android DPI to fit more content.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker("", selection: $client.streamScaleMode) {
                                Text("Compact").tag("compact")
                                Text("Retina").tag("retina")
                                Text("Balanced").tag("balanced")
                                Text("Standard").tag("standard")
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 290)
                        }
                        Divider().opacity(0.4)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Appearance")
                                    .font(.subheadline.weight(.medium))
                                Text("Choose light, dark, or match your Mac system appearance.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker("", selection: $client.appearanceMode) {
                                Text("System").tag("system")
                                Text("Light").tag("light")
                                Text("Dark").tag("dark")
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 210)
                        }
                        Divider().opacity(0.4)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("App Icon Cache")
                                    .font(.subheadline.weight(.medium))
                                Text(client.iconCacheSummary())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Clear Cache") {
                                client.clearIconCache()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(22)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .liquidGlassCard(cornerRadius: 20)

                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Muted Notification Apps")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                            if client.mutedPackages.isEmpty {
                                Text("No muted apps. Mute any noisy Android app from the Notifications tab or macOS notification menu.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(client.mutedPackages, id: \.self) { pkg in
                                    HStack {
                                        Text(pkg)
                                            .font(.callout.monospaced())
                                        Spacer()
                                        Button("Unmute") {
                                            Task { await client.setMuted(pkg: pkg, mute: false) }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                        .padding(22)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .liquidGlassCard(cornerRadius: 20)

                        SoftwareUpdateCard(client: client, updater: client.updater)

                        VStack(alignment: .leading, spacing: 10) {
                            Text("Keyboard Shortcuts")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                            SettingRow(label: "Command Palette", value: "⌘K")
                            SettingRow(label: "Settings", value: "⌘,")
                            SettingRow(label: "Pair New Phone", value: "⇧⌘P")
                            SettingRow(label: "Switch Tabs", value: "⌘1 – ⌘8")
                            SettingRow(label: "Release Cross Control", value: "⌃⌥⎋")
                            SettingRow(label: "Quit Smart Connect", value: "⌘Q")
                        }
                        .padding(22)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .liquidGlassCard(cornerRadius: 20)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("About Smart Connect")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                            Text("Native macOS port of smartconnect-Linux (v0.4.3).")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Text("Self-contained app bundle with native SwiftUI, CoreBluetooth, VideoToolbox H.264, and NFSv3 storage mount.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(22)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .liquidGlassCard(cornerRadius: 20)
                    }
                    .frame(width: 320, alignment: .topLeading)
                }

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Live Daemon Logs")
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(client.logs.joined(separator: "\n"), forType: .string)
                        } label: {
                            Label("Copy Logs", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(client.logs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                    }
                    .frame(minHeight: 240, maxHeight: 320)
                    .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .padding(22)
                .liquidGlassCard(cornerRadius: 20)
            }
            .padding(28)
        }
    }
}

struct SettingRow: View {
    let label: String
    let value: String
    var body: some View {
        HStack {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

struct SoftwareUpdateCard: View {
    @ObservedObject var client: DaemonClient
    @ObservedObject var updater: UpdateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Software Updates")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Spacer()
                Text("v\(updater.currentVersion)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Toggle(isOn: $updater.autoCheckEnabled) {
                Text("Automatically check on launch")
                    .font(.caption)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            switch updater.state {
            case .idle:
                Button {
                    Task { await updater.checkForUpdates() }
                } label: {
                    Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking GitHub releases…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .upToDate(let v):
                VStack(alignment: .leading, spacing: 8) {
                    Label("You're up to date (v\(v))", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                    Button("Check Again") {
                        Task { await updater.checkForUpdates() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

            case .available(let release):
                VStack(alignment: .leading, spacing: 10) {
                    Label("New version: \(release.tagName)", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.blue)
                    if !release.body.isEmpty {
                        Text(release.body)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                    }
                    HStack(spacing: 8) {
                        Button {
                            Task {
                                await updater.downloadAndInstall(release: release) {
                                    client.shutdown()
                                }
                            }
                        } label: {
                            Label("Install Update", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)

                        Button {
                            NSWorkspace.shared.open(release.htmlURL)
                        } label: {
                            Image(systemName: "safari")
                        }
                        .buttonStyle(.bordered)
                        .help("View release on GitHub")
                    }
                }

            case .downloading(let progress):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Downloading update…")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                }

            case .installing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Installing & relaunching…")
                        .font(.caption.weight(.medium))
                }

            case .error(let msg):
                VStack(alignment: .leading, spacing: 8) {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.red)
                    Button("Retry Check") {
                        Task { await updater.checkForUpdates() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .liquidGlassCard(cornerRadius: 20)
    }
}

// MARK: - QR Pairing Sheet

struct PairingSheetView: View {
    @ObservedObject var client: DaemonClient
    @State private var reloadToken = UUID()

    var body: some View {
        VStack(spacing: 20) {
            Text("Pair Motorola Phone")
                .font(.system(size: 22, weight: .bold, design: .rounded))
            Text("Open **Smart Connect** on your Motorola phone, tap **+**, choose **Scan QR code**, and point your camera here.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            if let path = client.pairingSVGPath, FileManager.default.fileExists(atPath: path) {
                SVGView(svgPath: path, reloadToken: reloadToken)
                    .frame(width: 260, height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            } else {
                ProgressView("Generating QR code…")
                    .frame(width: 260, height: 260)
            }

            HStack(spacing: 12) {
                Button("Refresh QR") {
                    Task {
                        await client.requestPairingQR()
                        reloadToken = UUID()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button("Close") {
                    client.showPairingSheet = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding(32)
        .frame(width: 420)
    }
}

// MARK: - Command Palette (⌘K)

struct CommandPaletteView: View {
    @ObservedObject var client: DaemonClient
    @Binding var selectedTab: SidebarTab
    @Binding var isPresented: Bool
    @State private var query = ""

    private var matchingApps: [PhoneApp] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return Array(client.apps.prefix(6)) }
        return client.apps.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.pkg.localizedCaseInsensitiveContains(q)
        }.prefix(12).map { $0 }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                TextField("Search commands, phone apps, or tabs…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
            }
            .padding(18)
            Divider()
            List {
                Section("Actions") {
                    if query.isEmpty || "mirror phone screen".localizedCaseInsensitiveContains(query) {
                        paletteRow("Mirror Phone Screen", icon: "iphone.gen3.radiowaves.left.and.right") {
                            isPresented = false
                            client.startMirror(desktop: false)
                        }
                    }
                    if query.isEmpty || "ready for desktop".localizedCaseInsensitiveContains(query) {
                        paletteRow("Launch Ready For Desktop", icon: "macwindow.on.rectangle") {
                            isPresented = false
                            client.startMirror(desktop: true)
                        }
                    }
                    if query.isEmpty || "cross control mouse keyboard".localizedCaseInsensitiveContains(query) {
                        paletteRow(client.crossControlActive ? "Disarm Cross Control" : "Arm Cross Control", icon: "cursorarrow.motionlines") {
                            isPresented = false
                            client.toggleCrossControl()
                        }
                    }
                    if query.isEmpty || "pair new phone qr code".localizedCaseInsensitiveContains(query) {
                        paletteRow("Pair New Phone (QR Code)", icon: "qrcode") {
                            isPresented = false
                            Task { await client.requestPairingQR() }
                        }
                    }
                    if query.isEmpty || "connect disconnect phone".localizedCaseInsensitiveContains(query) {
                        paletteRow(client.status.connected ? "Disconnect Phone" : "Connect Phone", icon: "bolt.horizontal") {
                            isPresented = false
                            Task {
                                if client.status.connected { await client.disconnectPhone() }
                                else { await client.connectPhone() }
                            }
                        }
                    }
                    if query.isEmpty || "mount phone storage finder".localizedCaseInsensitiveContains(query) {
                        paletteRow(client.phoneMounted ? "Open ~/Phone in Finder" : "Mount Phone Storage (~/Phone)", icon: "folder") {
                            isPresented = false
                            if client.phoneMounted { client.revealPhoneInFinder() }
                            else { client.mountPhone() }
                        }
                    }
                    if query.isEmpty || "share mac folder".localizedCaseInsensitiveContains(query) {
                        paletteRow(client.sharingActive ? "Stop Folder Sharing" : "Share Mac Folder with Phone", icon: "folder.badge.person.crop") {
                            isPresented = false
                            client.toggleShareFolder()
                        }
                    }
                }

                if !matchingApps.isEmpty {
                    Section("Stream Phone App") {
                        ForEach(matchingApps) { app in
                            paletteRow("Launch \(app.name)", icon: "app.dashed") {
                                isPresented = false
                                client.launchPhoneApp(app)
                            }
                        }
                    }
                }

                Section("Navigate") {
                    ForEach(SidebarTab.allCases) { tab in
                        if query.isEmpty || tab.rawValue.localizedCaseInsensitiveContains(query) {
                            paletteRow("Go to \(tab.rawValue)", icon: tab.systemImage) {
                                selectedTab = tab
                                isPresented = false
                            }
                        }
                    }
                }
            }
            .frame(height: 340)
        }
        .frame(width: 520)
    }

    private func paletteRow(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Control Center-Style Persistent Menu Bar Popover

struct MenuBarView: View {
    @ObservedObject var client: DaemonClient
    @Environment(\.openWindow) private var openWindow

    private func showMainWindow(tab: SidebarTab? = nil) {
        if let tab {
            client.selectedTab = tab
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "main")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header: Device + Status + Connect/Disconnect
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill((client.status.connected ? Color.green : Color.orange).opacity(0.18))
                        .frame(width: 34, height: 34)
                    Image(systemName: client.status.connected ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(client.status.connected ? .green : .orange)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(client.effectiveDeviceName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    if client.status.connected {
                        HStack(spacing: 8) {
                            if let bat = client.status.battery {
                                HStack(spacing: 3) {
                                    BatteryLevelIcon(level: bat, charging: client.status.charging, scale: 0.78)
                                    Text("\(bat)%")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            WifiSignalIcon(connected: client.status.wifi, level: client.status.wifiSignal, size: 11)
                            if let cell = client.status.cellSignal {
                                CellularSignalIcon(level: cell, height: 9)
                            }
                        }
                    } else {
                        Text(client.status.paired ? "Standby · Ready to connect" : "Not Paired")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if client.status.connected {
                    Button("Disconnect") {
                        Task { await client.disconnectPhone() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if client.status.paired {
                    Button("Connect") {
                        Task { await client.connectPhone() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button("Pair…") {
                        showMainWindow()
                        Task { await client.requestPairingQR() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            // 2x2 Control Center Grid
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ControlCenterTile(
                    title: "Mirror Phone",
                    subtitle: "WebRTC H.264",
                    icon: "iphone.gen3.radiowaves.left.and.right",
                    active: false,
                    tint: .cyan,
                    disabled: !client.status.connected
                ) {
                    client.startMirror(desktop: false)
                }

                ControlCenterTile(
                    title: "Desktop",
                    subtitle: "Ready For",
                    icon: "macwindow",
                    active: false,
                    tint: .blue,
                    disabled: !client.status.connected
                ) {
                    client.startMirror(desktop: true)
                }

                ControlCenterTile(
                    title: "Cross Control",
                    subtitle: client.crossControlActive ? "Armed" : "Off",
                    icon: "cursorarrow.motionlines",
                    active: client.crossControlActive,
                    tint: .indigo,
                    disabled: !client.status.connected && !client.crossControlActive
                ) {
                    client.toggleCrossControl()
                }

                ControlCenterTile(
                    title: client.phoneMounted ? "~/Phone" : (client.phoneMounting ? "Mounting…" : "Mount Files"),
                    subtitle: client.phoneMounted ? "Open Finder" : (client.phoneMounting ? "Connecting…" : "NFSv3"),
                    icon: "externaldrive.connected.to.line.below",
                    active: client.phoneMounted,
                    tint: .purple,
                    disabled: !client.status.connected && !client.phoneMounted
                ) {
                    if client.phoneMounted { client.revealPhoneInFinder() }
                    else { client.mountPhone(openInFinder: true) }
                }
            }

            // Secondary 2x2 quick buttons: Second Display, Webcam, Hotspot, Messages
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                Button {
                    client.toggleSecondDisplay()
                } label: {
                    Label(client.secondDisplayActive ? "Stop Display" : "2nd Display", systemImage: "display")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(client.secondDisplayActive ? .teal : .secondary)
                .controlSize(.regular)
                .disabled(!client.status.connected && !client.secondDisplayActive)

                Button {
                    client.toggleWebcam()
                } label: {
                    Label(client.webcamActive ? "Stop Webcam" : "Webcam", systemImage: "video")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(client.webcamActive ? .pink : .secondary)
                .controlSize(.regular)
                .disabled(!client.status.connected && !client.webcamActive)

                Button {
                    client.toggleHotspot()
                } label: {
                    Label(client.hotspotActive ? "Stop Hotspot" : "Hotspot", systemImage: "personalhotspot")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(client.hotspotActive ? .green : .secondary)
                .controlSize(.regular)
                .disabled(!client.status.connected && !client.hotspotActive)

                Button {
                    if client.streamAndroidMessages {
                        client.launchAndroidMessages()
                    } else {
                        showMainWindow(tab: .messages)
                    }
                } label: {
                    Label("Messages", systemImage: "message")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!client.status.connected)
            }

            // Recent notifications preview (top 2)
            if !client.visibleNotifications.isEmpty {
                Divider().opacity(0.4)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Notifications")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("View All") {
                            showMainWindow(tab: .notifications)
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    }
                    ForEach(client.visibleNotifications.prefix(2)) { notif in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(notif.title.isEmpty ? notif.app : notif.title)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                Text(notif.body)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                client.dismissNotification(key: notif.key)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }

            Divider().opacity(0.4)

            // Footer actions
            HStack(spacing: 8) {
                Button {
                    showMainWindow()
                } label: {
                    Label("Dashboard", systemImage: "macwindow")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let rel = client.updater.availableRelease {
                    Button {
                        showMainWindow(tab: .settings)
                    } label: {
                        Label(rel.tagName, systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Spacer()

                Button {
                    showMainWindow(tab: .settings)
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Settings (⌘,)")

                Button {
                    client.shutdown()
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Quit Smart Connect")
            }
        }
        .padding(14)
        .frame(width: 332)
    }
}

struct ControlCenterTile: View {
    let title: String
    let subtitle: String
    let icon: String
    let active: Bool
    let tint: Color
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(active ? .white : tint)
                    .frame(width: 30, height: 30)
                    .background(active ? tint : tint.opacity(0.16), in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                active ? tint.opacity(0.18) : Color.primary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(active ? tint.opacity(0.45) : Color.white.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1.0)
    }
}
