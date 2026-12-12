import Foundation

struct PhoneStatus: Codable, Equatable {
    var connected: Bool = false
    var paired: Bool = false
    var name: String? = nil
    var model: String? = nil
    var battery: Int? = nil
    var charging: Bool = false
    var wifi: Bool = false
    var wifiSignal: Int? = nil
    var cellSignal: Int? = nil
    var bluetooth: Bool = false
    var unread: Int? = nil
    var wallpaper: String? = nil
    var pairingQr: String? = nil
    var pcAddress: String? = nil
    var phoneAddress: String? = nil
    var notifications: [PhoneNotification] = []

    var displayName: String {
        if let name, !name.isEmpty { return name }
        if let model, !model.isEmpty { return model }
        return paired ? "Motorola Phone" : "No Phone Paired"
    }

    var wallpaperPath: String? {
        guard let wallpaper, !wallpaper.isEmpty else { return nil }
        return wallpaper.components(separatedBy: "?").first
    }
}

struct PhoneNotificationAction: Codable, Identifiable, Equatable {
    let id: Int
    let title: String
}

struct PhoneNotification: Codable, Identifiable, Equatable {
    let key: String
    let service: Int
    let app: String
    let pkg: String
    let title: String
    let body: String
    let kind: Int?
    let ongoing: Bool?
    let progressCurrent: Int?
    let progressMax: Int?
    let progressIndeterminate: Bool?
    let replyable: Bool
    let actions: [PhoneNotificationAction]?

    var id: String { key }
    var isOngoing: Bool { ongoing ?? false }
    var styleKind: Int { kind ?? 0 }
}

struct PhoneApp: Identifiable, Equatable, Hashable {
    let pkg: String
    let name: String
    let cmp: String
    let iconName: String
    let userId: Int

    var id: String { "\(userId):\(pkg):\(cmp)" }

    var cachedIconURL: URL? {
        let fm = FileManager.default
        let cacheBase: URL
        if let xdg = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"], !xdg.isEmpty {
            cacheBase = URL(fileURLWithPath: xdg)
        } else {
            cacheBase = fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
        }
        let iconDir = cacheBase.appendingPathComponent("smartconnect-linux/app-icons")
        let candidates = [
            iconName.isEmpty ? nil : iconDir.appendingPathComponent("\(iconName).png"),
            iconName.isEmpty ? nil : iconDir.appendingPathComponent(iconName),
            iconDir.appendingPathComponent("\(pkg).png")
        ].compactMap { $0 }
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }
}

struct SmsThread: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let address: String
    let snippet: String
    let unread: Bool
    let timestamp: Int64
}

struct SmsMessage: Identifiable, Equatable {
    let id: String
    let body: String
    let isIncoming: Bool
    let timestamp: Int64
}

struct LocalNotificationEvent {
    let key: String
    let service: Int
    let app: String
    let pkg: String
    let title: String
    let body: String
    let kind: Int
    let isUpdate: Bool
    let replyable: Bool
    let actions: [(id: String, title: String)]
    let iconPath: String?
}

enum SidebarTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case mirrorControl = "Mirror & Control"
    case webcam = "Webcam"
    case apps = "Apps"
    case notifications = "Notifications"
    case messages = "Messages"
    case files = "Files"
    case clipboard = "Clipboard"
    case settings = "Settings"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .overview: return "iphone.radiowaves.left.and.right"
        case .mirrorControl: return "macwindow.on.rectangle"
        case .webcam: return "video"
        case .apps: return "square.grid.2x2"
        case .notifications: return "bell.badge"
        case .messages: return "message"
        case .files: return "folder"
        case .clipboard: return "doc.on.clipboard"
        case .settings: return "gearshape"
        }
    }
}

enum WebcamQuality: String, CaseIterable, Identifiable {
    case low = "low"
    case medium = "medium"
    case high = "high"
    case max = "max"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .low: return "Low (1.5 Mbps)"
        case .medium: return "Medium (4 Mbps)"
        case .high: return "High (8 Mbps)"
        case .max: return "Max (15 Mbps)"
        }
    }
}

enum CrossControlEdge: String, CaseIterable, Identifiable {
    case left = "left"
    case right = "right"
    case top = "top"
    case bottom = "bottom"

    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}
