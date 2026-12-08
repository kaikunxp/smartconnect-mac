import Foundation
import CoreGraphics
import ApplicationServices
import Darwin

// smartconnect-crosscontrol: Native macOS CoreGraphics (CGEventTap) Cross Control helper (svc 26 + svc 16).
// Glide your Mac pointer past a screen edge to control and type on your Motorola phone.
// Push back past the shared edge or press Ctrl+Option+Esc to return control to your Mac.

enum Edge: String {
    case left, right, top, bottom
}

// macOS CGKeyCode -> PC Set-1 Scancode (flags: 0 or 0x100 for E0-extended)
let macKeyToScancode: [UInt16: (Int, Int)] = [
    0x35: (0x01, 0), // Esc
    0x12: (0x02, 0), 0x13: (0x03, 0), 0x14: (0x04, 0), 0x15: (0x05, 0), 0x17: (0x06, 0), // 1..5
    0x16: (0x07, 0), 0x1A: (0x08, 0), 0x1C: (0x09, 0), 0x19: (0x0A, 0), 0x1D: (0x0B, 0), // 6..0
    0x1B: (0x0C, 0), 0x18: (0x0D, 0), 0x33: (0x0E, 0), 0x30: (0x0F, 0), // - = Backspace Tab
    0x0C: (0x10, 0), 0x0D: (0x11, 0), 0x0E: (0x12, 0), 0x0F: (0x13, 0), 0x11: (0x14, 0), // Q W E R T
    0x10: (0x15, 0), 0x20: (0x16, 0), 0x22: (0x17, 0), 0x1F: (0x18, 0), 0x23: (0x19, 0), // Y U I O P
    0x21: (0x1A, 0), 0x1E: (0x1B, 0), 0x24: (0x1C, 0), // [ ] Return
    0x3B: (0x1D, 0), // Left Control
    0x00: (0x1E, 0), 0x01: (0x1F, 0), 0x02: (0x20, 0), 0x03: (0x21, 0), 0x05: (0x22, 0), // A S D F G
    0x04: (0x23, 0), 0x26: (0x24, 0), 0x28: (0x25, 0), 0x25: (0x26, 0), // H J K L
    0x29: (0x27, 0), 0x27: (0x28, 0), 0x32: (0x29, 0), // ; ' `
    0x38: (0x2A, 0), 0x2A: (0x2B, 0), // Left Shift, \
    0x06: (0x2C, 0), 0x07: (0x2D, 0), 0x08: (0x2E, 0), 0x09: (0x2F, 0), 0x0B: (0x30, 0), // Z X C V B
    0x2D: (0x31, 0), 0x2E: (0x32, 0), 0x2B: (0x33, 0), 0x2F: (0x34, 0), 0x2C: (0x35, 0), // N M , . /
    0x3C: (0x36, 0), // Right Shift
    0x3A: (0x38, 0), // Left Option/Alt
    0x31: (0x39, 0), // Space
    0x39: (0x3A, 0), // CapsLock
    0x7A: (0x3B, 0), 0x78: (0x3C, 0), 0x63: (0x3D, 0), 0x76: (0x3E, 0), 0x60: (0x3F, 0), // F1..F5
    0x61: (0x40, 0), 0x62: (0x41, 0), 0x64: (0x42, 0), 0x65: (0x43, 0), 0x6D: (0x44, 0), // F6..F10
    0x67: (0x57, 0), 0x6F: (0x58, 0), // F11 F12
    0x73: (0x47, 0x100), // Home
    0x7E: (0x48, 0x100), // Up
    0x74: (0x49, 0x100), // PageUp
    0x7B: (0x4B, 0x100), // Left
    0x7C: (0x4D, 0x100), // Right
    0x77: (0x4F, 0x100), // End
    0x7D: (0x50, 0x100), // Down
    0x79: (0x51, 0x100), // PageDown
    0x75: (0x53, 0x100), // Forward Delete
    0x37: (0x5B, 0x100), // Left Command -> Super
    0x36: (0x5C, 0x100), // Right Command -> Super
    0x3D: (0x38, 0x100), // Right Option
    0x3E: (0x1D, 0x100), // Right Control
]

func socketPath() -> String {
    if let xdg = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], !xdg.isEmpty {
        return (xdg as NSString).appendingPathComponent("smartconnectd.sock")
    }
    return (NSTemporaryDirectory() as NSString).appendingPathComponent("smartconnectd.sock")
}

func openUnixSocket(path: String) -> Int32? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    guard bytes.count <= maxLen else { Darwin.close(fd); return nil }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
            for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
            dst[bytes.count] = 0
        }
    }
    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if res != 0 { Darwin.close(fd); return nil }
    return fd
}

func writeAll(fd: Int32, text: String) {
    let bytes = Array(text.utf8)
    var off = 0
    while off < bytes.count {
        let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: off), bytes.count - off) }
        if n <= 0 { break }
        off += n
    }
}

final class CrossControl {
    let edge: Edge
    let gain: Double = 1.6
    let exitPx: Double = 14.0
    var acceptOnStart: Bool

    private let cmdFd: Int32
    private let sendLock = NSLock()
    private var cid: Int = Int(getpid() % 1000) * 100
    private var sessionConnected = false
    private var requesting = false
    private var pendingEnter = false
    private var captured = false

    private var phoneW: Double = 1080
    private var phoneH: Double = 2400
    private var vx: Double = 0
    private var vy: Double = 0
    private var edgePos: Double = 0.5
    private var overshoot: Double = 0
    private var cooldownUntil: Date = .distantPast
    private var lastMoveSent: Date = .distantPast
    private var heldButtons = Set<Int>()
    private var heldKeys = Set<UInt16>()
    private var anchorPoint = CGPoint.zero

    init(edge: Edge, acceptOnStart: Bool) {
        self.edge = edge
        self.acceptOnStart = acceptOnStart
        let path = socketPath()
        guard let fd = openUnixSocket(path: path) else {
            fputs("smartconnect-crosscontrol: cannot connect to \(path)\n", stderr)
            exit(1)
        }
        self.cmdFd = fd
        // Drain replies on cmdFd
        DispatchQueue.global(qos: .utility).async {
            var buf = [UInt8](repeating: 0, count: 1024)
            while Darwin.read(fd, &buf, buf.count) > 0 {}
        }
    }

    func send(service: Int, data: [String: Any]) {
        let obj: [String: Any] = ["cmd": "send", "service": service, "data": data]
        guard let raw = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: raw, encoding: .utf8) else { return }
        sendLock.lock()
        writeAll(fd: cmdFd, text: str + "\n")
        sendLock.unlock()
    }

    func sendInput(cmd: Int, data: [String: Any]) {
        send(service: 16, data: ["ver": "1", "cmd": cmd, "data": data])
    }

    func requestControl() {
        cid += 1
        requesting = true
        print("svc26 -> cmd 1 cid \(cid)")
        fflush(stdout)
        send(service: 26, data: ["ver": "1", "cmd": 1, "cid": cid, "code": 0, "trigger": 1, "controller": true])
    }

    func startWatch() {
        let path = socketPath()
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let fd = openUnixSocket(path: path) else { return }
            writeAll(fd: fd, text: "{\"cmd\":\"watch\",\"services\":[26]}\n")
            var leftover = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 { break }
                leftover.append(contentsOf: chunk[0..<n])
                while let nl = leftover.firstIndex(of: 0x0A) {
                    let lineData = leftover.subdata(in: 0..<nl)
                    leftover.removeSubrange(0...nl)
                    guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          let svc = obj["service"] as? Int, svc == 26,
                          let data = obj["data"] as? [String: Any] else { continue }
                    DispatchQueue.main.async { self?.onSvc26(data) }
                }
            }
            Darwin.close(fd)
        }
        if acceptOnStart {
            requestControl()
        }
    }

    private func onSvc26(_ data: [String: Any]) {
        let cmd = (data["cmd"] as? Int) ?? -1
        switch cmd {
        case 0:
            requestControl()
        case 2:
            let code = (data["code"] as? Int) ?? 0
            requesting = false
            if code == 1 {
                phoneW = Double(max(1, (data["width"] as? Int) ?? 1080))
                phoneH = Double(max(1, (data["height"] as? Int) ?? 2400))
                sessionConnected = true
                print("cross control accepted: phone \(Int(phoneW))x\(Int(phoneH))")
                fflush(stdout)
                send(service: 25, data: ["ver": "1", "cmd": 1, "cap": ["26": 9]])
                if pendingEnter {
                    pendingEnter = false
                    enterCapture()
                }
            } else {
                print("cross control denied by phone (code \(code))")
                fflush(stdout)
                sessionConnected = false
                pendingEnter = false
                cooldownUntil = Date().addingTimeInterval(3)
            }
        case 5:
            let c = (data["cid"] as? Int) ?? 0
            send(service: 26, data: ["ver": "1", "cmd": 6, "cid": c])
            sessionConnected = false
            pendingEnter = false
            leaveCapture("phone disconnect")
        case 6:
            sessionConnected = false
            pendingEnter = false
            leaveCapture("disconnect ack")
        case 7:
            let w = Double(max(1, (data["width"] as? Int) ?? Int(phoneW)))
            let h = Double(max(1, (data["height"] as? Int) ?? Int(phoneH)))
            vx = vx / phoneW * w
            vy = vy / phoneH * h
            phoneW = w
            phoneH = h
        default:
            break
        }
    }

    private func enterCapture() {
        guard !captured else { return }
        switch edge {
        case .right:  vx = 0; vy = edgePos * phoneH
        case .left:   vx = phoneW - 1; vy = edgePos * phoneH
        case .bottom: vx = edgePos * phoneW; vy = 0
        case .top:    vx = edgePos * phoneW; vy = phoneH - 1
        }
        vx = min(max(vx, 0), phoneW - 1)
        vy = min(max(vy, 0), phoneH - 1)
        overshoot = 0
        captured = true

        let bounds = CGDisplayBounds(CGMainDisplayID())
        anchorPoint = CGPoint(x: bounds.midX, y: bounds.midY)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
        CGDisplayHideCursor(CGMainDisplayID())
        CGWarpMouseCursorPosition(anchorPoint)

        print("→ phone at (\(Int(vx)),\(Int(vy)))")
        fflush(stdout)
        send(service: 26, data: ["ver": "1", "cmd": 4, "show": true])
        sendInput(cmd: 4, data: ["displayId": 0, "x": Int(vx), "y": Int(vy)])
    }

    func leaveCapture(_ reason: String) {
        guard captured else { return }
        captured = false
        for b in heldButtons {
            sendInput(cmd: 5, data: ["displayId": 0, "key": b, "x": Int(vx), "y": Int(vy), "down": false])
        }
        heldButtons.removeAll()
        for kc in heldKeys {
            if let (sc, fl) = macKeyToScancode[kc] {
                sendInput(cmd: 3, data: ["displayId": 0, "flags": fl, "key": sc, "down": false, "metaState": 0])
            }
        }
        heldKeys.removeAll()
        send(service: 26, data: ["ver": "1", "cmd": 4, "show": false])

        let bounds = CGDisplayBounds(CGMainDisplayID())
        let returnPt: CGPoint
        switch edge {
        case .right:  returnPt = CGPoint(x: bounds.maxX - 8, y: bounds.minY + (vy / phoneH) * bounds.height)
        case .left:   returnPt = CGPoint(x: bounds.minX + 8, y: bounds.minY + (vy / phoneH) * bounds.height)
        case .bottom: returnPt = CGPoint(x: bounds.minX + (vx / phoneW) * bounds.width, y: bounds.maxY - 8)
        case .top:    returnPt = CGPoint(x: bounds.minX + (vx / phoneW) * bounds.width, y: bounds.minY + 8)
        }
        CGWarpMouseCursorPosition(returnPt)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        CGDisplayShowCursor(CGMainDisplayID())

        cooldownUntil = Date().addingTimeInterval(0.35)
        print("← Mac (\(reason))")
        fflush(stdout)
    }

    func shutdown() {
        leaveCapture("exit")
        if sessionConnected {
            send(service: 26, data: ["ver": "1", "cmd": 5, "cid": cid])
        }
    }

    func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if !captured {
            if type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged {
                guard Date() >= cooldownUntil else { return Unmanaged.passUnretained(event) }
                let loc = event.location
                let bounds = CGDisplayBounds(CGMainDisplayID())
                let hit: Bool
                let along: Double
                switch edge {
                case .right:
                    hit = loc.x >= bounds.maxX - 1.5
                    along = (loc.y - bounds.minY) / max(1, bounds.height)
                case .left:
                    hit = loc.x <= bounds.minX + 1.5
                    along = (loc.y - bounds.minY) / max(1, bounds.height)
                case .bottom:
                    hit = loc.y >= bounds.maxY - 1.5
                    along = (loc.x - bounds.minX) / max(1, bounds.width)
                case .top:
                    hit = loc.y <= bounds.minY + 1.5
                    along = (loc.x - bounds.minX) / max(1, bounds.width)
                }
                if hit {
                    edgePos = min(max(along, 0), 1)
                    if sessionConnected {
                        enterCapture()
                        return nil
                    } else if !requesting {
                        pendingEnter = true
                        requestControl()
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Captured: swallow events on Mac and forward to phone.
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = event.getDoubleValueField(.mouseEventDeltaX) * gain
            let dy = event.getDoubleValueField(.mouseEventDeltaY) * gain
            let nx = vx + dx
            let ny = vy + dy
            let back: Double
            switch edge {
            case .right:  back = -nx
            case .left:   back = nx - (phoneW - 1)
            case .bottom: back = -ny
            case .top:    back = ny - (phoneH - 1)
            }
            overshoot = back > 0 ? overshoot + back : 0
            vx = min(max(nx, 0), phoneW - 1)
            vy = min(max(ny, 0), phoneH - 1)

            if overshoot > exitPx && heldButtons.isEmpty {
                leaveCapture("edge")
                return nil
            }
            let now = Date()
            if now.timeIntervalSince(lastMoveSent) >= 0.008 {
                lastMoveSent = now
                sendInput(cmd: 4, data: ["displayId": 0, "x": Int(vx), "y": Int(vy)])
            }
            return nil

        case .leftMouseDown, .leftMouseUp:
            let down = (type == .leftMouseDown)
            if down { heldButtons.insert(1) } else { heldButtons.remove(1) }
            sendInput(cmd: 5, data: ["displayId": 0, "key": 1, "x": Int(vx), "y": Int(vy), "down": down])
            return nil

        case .rightMouseDown, .rightMouseUp:
            let down = (type == .rightMouseDown)
            if down { heldButtons.insert(3) } else { heldButtons.remove(3) }
            sendInput(cmd: 5, data: ["displayId": 0, "key": 3, "x": Int(vx), "y": Int(vy), "down": down])
            return nil

        case .otherMouseDown, .otherMouseUp:
            let down = (type == .otherMouseDown)
            let btn = event.getIntegerValueField(.mouseEventButtonNumber)
            let key = (btn == 2) ? 2 : 1
            if down { heldButtons.insert(key) } else { heldButtons.remove(key) }
            sendInput(cmd: 5, data: ["displayId": 0, "key": key, "x": Int(vx), "y": Int(vy), "down": down])
            return nil

        case .scrollWheel:
            let dy = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            if dy != 0 {
                sendInput(cmd: 5, data: ["displayId": 0, "key": 4, "x": Int(vx), "y": Int(vy), "down": dy < 0])
            }
            return nil

        case .keyDown, .keyUp:
            let down = (type == .keyDown)
            let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            if down && kc == 0x35 && flags.contains(.maskControl) && flags.contains(.maskAlternate) {
                leaveCapture("Ctrl+Option+Esc")
                return nil
            }
            if let (sc, fl) = macKeyToScancode[kc] {
                if down { heldKeys.insert(kc) } else { heldKeys.remove(kc) }
                sendInput(cmd: 3, data: ["displayId": 0, "flags": fl, "key": sc, "down": down, "metaState": 0])
            }
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }
}

// Parse CLI flags: [--edge right|left|top|bottom] [--accept]
let args = CommandLine.arguments
var edge: Edge = .right
if let idx = args.firstIndex(of: "--edge"), idx + 1 < args.count, let parsed = Edge(rawValue: args[idx + 1].lowercased()) {
    edge = parsed
}
let accept = args.contains("--accept")

if !AXIsProcessTrusted() {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(opts)
    fputs("smartconnect-crosscontrol: Accessibility permission required (System Settings → Privacy & Security → Accessibility)\n", stderr)
    exit(1)
}

let cc = CrossControl(edge: edge, acceptOnStart: accept)
cc.startWatch()

let mask: CGEventMask =
    (1 << CGEventType.mouseMoved.rawValue) |
    (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue) |
    (1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.rightMouseUp.rawValue) | (1 << CGEventType.rightMouseDragged.rawValue) |
    (1 << CGEventType.otherMouseDown.rawValue) | (1 << CGEventType.otherMouseUp.rawValue) | (1 << CGEventType.otherMouseDragged.rawValue) |
    (1 << CGEventType.scrollWheel.rawValue) |
    (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)

let userInfo = Unmanaged.passUnretained(cc).toOpaque()
guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .headInsertEventTap,
    options: .defaultTap,
    eventsOfInterest: mask,
    callback: { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let inst = Unmanaged<CrossControl>.fromOpaque(refcon).takeUnretainedValue()
        return inst.handleEvent(type: type, event: event)
    },
    userInfo: userInfo
) else {
    fputs("smartconnect-crosscontrol: failed to create CGEventTap (grant Accessibility permission)\n", stderr)
    exit(1)
}

let runLoopSrc = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSrc, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

signal(SIGTERM) { _ in exit(0) }
signal(SIGINT) { _ in exit(0) }

print("Cross Control armed on \(edge.rawValue) edge (Ctrl+Option+Esc to release)")
fflush(stdout)
CFRunLoopRun()
