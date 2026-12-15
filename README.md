<div align="center">

<img src="assets/AppIcon.png" alt="Smart Connect for macOS app icon" width="96" height="96">

# Smart Connect for macOS

Unofficial native **macOS** companion for **Motorola Smart Connect** (formerly **Ready For**), forked from and powered by the reverse-engineered Rust protocol core of [**Smart Connect for Linux**](https://github.com/Lalitmukesh69/smartconnect-Linux).

Pair your Motorola phone directly with the stock Motorola Smart Connect Android app over local Wi-Fi and Bluetooth LE — no root, ADB, or third-party Android apps required — packaged as a **self-contained `SmartConnect.app` bundle** with zero Homebrew dependencies at runtime.

[![Upstream Project](https://img.shields.io/badge/Fork%20of-smartconnect--Linux-blue?style=flat-square&logo=github)](https://github.com/Lalitmukesh69/smartconnect-Linux)
[![License: GPL-3.0](https://img.shields.io/badge/License-GPL%20v3-blue.svg?style=flat-square)](LICENSE)
[![Platform: macOS](https://img.shields.io/badge/Platform-macOS%2014%2B%20(Apple%20Silicon)-informational?style=flat-square&logo=apple)](build-app.sh)
[![Built with: Rust & SwiftUI](https://img.shields.io/badge/Built%20with-Rust%20%7C%20SwiftUI%20%7C%20AppKit-orange.svg?style=flat-square)](Cargo.toml)

</div>

<p align="center">
  <img src="docs/screenshots/overview.png" width="860" alt="Smart Connect for macOS Overview dashboard with live phone telemetry, device preview, quick actions, and live link status">
</p>

> **Fork Notice:** This repository is a **macOS fork** of [`Lalitmukesh69/smartconnect-Linux`](https://github.com/Lalitmukesh69/smartconnect-Linux). Across **76 source/build files (25,221 lines)**, **59.7% (15,049 lines)** is unchanged upstream Rust protocol core from `smartconnect-Linux`, while **40.3% (10,172 lines)** is new or modified for macOS (**30.4% / 7,670 lines** brand-new SwiftUI, AppKit, Objective-C, and macOS crate code; **9.9% / 2,502 lines** macOS adaptations to shared Rust crates) — replacing all Linux-specific subsystems (GTK4, BlueZ, Avahi, Wayland/X11, FUSE3, PipeWire/v4l2) with native macOS frameworks (**SwiftUI + AppKit**, **CoreBluetooth**, **Bonjour**, **CoreGraphics / `CGVirtualDisplay`**, **Apple VideoToolbox**, **`UNUserNotificationCenter`**, and macOS's built-in **NFSv3** client).

---

## Features

### Native macOS Dashboard & Persistent Menu Bar
- **Native SwiftUI + AppKit interface** with macOS Liquid Glass styling, realistic phone frame preview with cached phone wallpaper, proportional color-coded battery indicator, visual Wi-Fi & cellular signal meters, clickable connection details popover, `⌘K` Command Palette (searches commands, tabs, and all phone apps), and `⌘1`–`⌘8` tab shortcuts.
- **Control Center-style macOS Menu Bar popover**: Closing the main window keeps Smart Connect running cleanly in the menu bar with live battery/signal telemetry, 2×2 quick-action tiles, one-click Second Display / Webcam / Hotspot / Messages buttons, and live notification previews.
- **Persistence, Focus/DND sync & GitHub auto-updater**: Automatically wakes and reconnects after sleep or Wi-Fi changes, syncs macOS Focus/Do Not Disturb to your phone, supports Start Quietly in Menu Bar & Hide Dock Icon When Closed, and checks GitHub Releases for one-click in-app updates.

### Individual Android App Streaming, Screen Mirroring & Ready For Desktop
<p align="center">
  <img src="docs/screenshots/streamed-app.png" width="820" alt="Individual Android app streamed natively in a hardware-accelerated macOS window">
</p>

<p align="center">
  <img src="docs/screenshots/apps.png" width="860" alt="Smart Connect Apps Launchpad grid displaying cached high-resolution Android app icons">
</p>

- **Full-screen mirroring, Ready For Desktop, and individual app windows** over low-latency WebRTC H.264 decoded with **Apple VideoToolbox** (`vtdec_hw`).
- **Streamed App Scaling**: Choose between **Compact** (`2×`, 180 DPI), **Retina** (`2×`, 240 DPI — 1:1 physical Retina pixels), **Balanced** (`1.5×`, 200 DPI), and **Standard** (`1×`, 160 DPI) in Settings, with aspect-fit pointer mapping and live window resize reflow.
- **Native macOS titlebar controls, dynamic Dock icon & clean lifecycle**: Streamed app windows feature native macOS titlebar buttons (**Back**, **Home**, **Recents**, **Always on Top**), per-app window size/position memory, dynamic Android app Dock icons, a floating **"Allow on Phone"** prompt that auto-dismisses when streaming begins, multi-session side-by-side app streaming, and immediate process exit when the last window closes.
- **Ready For Desktop** automatically opens fullscreen on launch.
- **Messages & RCS support**: Includes a built-in SMS/MMS viewer plus a **Stream Android Messages for RCS** toggle in Settings that launches Google Messages directly for full RCS support.

### Mirror & Cross Control
<p align="center">
  <img src="docs/screenshots/mirror-control.png" width="860" alt="Mirror & Control tab with Screen Mirror, Ready For Desktop, and Cross Control edge selector">
</p>

- **Wireless Second Display (`smartconnect-display`)**: Use your Motorola phone as a wireless second Mac monitor at its **native panel resolution** (e.g. `2484 × 2232` on Motorola Razr Fold 2026) over WebRTC H.264 with full touch, mouse, scroll, and keyboard control back to macOS — supporting both **Extend Mac Display** (creates a native HiDPI virtual monitor via `CGVirtualDisplay`) and **Mirror Mac**.
- **Cross Control (Mouse & Keyboard Sharing)**: Powered by a native Swift `CGEventTap` helper (`smartconnect-crosscontrol`). Push your Mac cursor past your chosen screen edge (`Left`, `Right`, `Top`, `Bottom`) to control and type directly on your phone; push back or press `⌃⌥⎋` (`Ctrl+Option+Esc`) to return.

### Native macOS Notifications with Quick Reply & Action Buttons
<p align="center">
  <img src="docs/screenshots/macos-notifications.png" width="540" alt="Native macOS Notification Center banner showing Reply, Mark as read, Remind 1 hr, and Mute App actions">
</p>

- **Full `UNUserNotificationCenter` integration**: Incoming phone alerts appear as native macOS banners with inline **Quick Reply**, dynamic Android action buttons (**Mark as read**, **Archive**, **Remind 1 hr**, etc.), and **Mute App** — all actionable directly from Notification Center without opening the main window.
- **Invisible background action runner**: Action buttons that Motorola executes via LAN app-streaming run headlessly (`smartconnect-mirror --action`) with zero Dock icon or window.
- **Active & Ongoing notifications**: Media playback, calls, and live progress bars are pinned in an **Active & Ongoing** section in the Notifications tab.

### Native Phone Storage Mount & Folder Sharing (Zero macFUSE)
<p align="center">
  <img src="docs/screenshots/files.png" width="860" alt="Files tab for mounting phone storage natively in Finder via NFSv3 and sharing Mac folders to the phone">
</p>

- **Browse `/sdcard` in Finder at `~/Phone` with Quick Access**: Uses a local loopback TCP-to-mTLS NFSv3 proxy paired with macOS's built-in `/sbin/mount_nfs` — **no macFUSE, kernel extensions, or SIP changes required** — with auto-mount on connect, clean unmount on quit/sleep/disconnect, and one-click **Camera**, **Screenshots**, **Downloads**, and **Documents** shortcuts.
- **Share Hub (Drag-and-Drop Send to Phone)**: Drag and drop photos, PDFs, or files directly into Smart Connect to send them to your phone over LAN (`fex`).
- **Share Mac folders to your phone**: Expose any local macOS folder so you can browse and download files from the Motorola Smart Connect app on your phone.

### Phone as Webcam, Instant Hotspot & Two-Way Clipboard Sync
- **Phone as Webcam (`smartconnect-webcam`)**: Streams your phone's camera over WebRTC H.264 (`1280×720 @ 30 fps`) with Apple VideoToolbox decoding, live **Front/Back camera flip**, **Flashlight/Torch**, **Zoom (`1×`–`5×`)**, and **Quality** presets (`Low` 1.5 Mbps → `Max` 15 Mbps). Works without a paid Apple Developer certificate and can be routed into Zoom, Meet, or Teams via **OBS Virtual Camera**.
- **Instant Hotspot**: Trigger your phone's SoftAP hotspot and auto-join your Mac's Wi-Fi with one click from the Menu Bar Control Center.
- **Zero-Subprocess Two-Way Text & Image Clipboard Sync**: Watches `NSPasteboard` natively (skipping concealed password-manager entries) to sync copied text and screenshots/images in both directions.

### Settings, Scaling & Live Diagnostics
<p align="center">
  <img src="docs/screenshots/settings.png" width="860" alt="Settings tab with connection diagnostics, Start at Login, RCS toggle, Streamed App Scaling, Appearance, Keyboard Shortcuts, and Live Daemon Logs">
</p>

---

## What Changed From `smartconnect-Linux`

| Subsystem | Upstream (`smartconnect-Linux`) | This Fork (`smartconnect-mac`) |
|---|---|---|
| **Desktop UI** | GTK4 / libadwaita (`smartconnect-gui`) | Native **SwiftUI + AppKit** macOS app (`SmartConnectMac`) with Liquid Glass styling, Control Center `MenuBarExtra` popover, `⌘K` palette, and in-app GitHub updater |
| **mDNS Discovery** | Avahi (`avahi-publish` / `avahi-browse`) | macOS built-in **Bonjour** (`dns-sd -R`, `dns-sd -B`, `dns-sd -L`) |
| **Bluetooth LE Wake** | BlueZ (`bluer` over D-Bus) | Native Swift **CoreBluetooth + CryptoKit** helper (`smartconnect-ble`) + `IOBluetoothHostController` |
| **Screen & App Streaming** | GStreamer `vah264dec` / XWayland | Apple **VideoToolbox** (`vtdec_hw`) + Cocoa `glimagesink`, native titlebar Back/Home/Recents/Pin buttons, Retina/Balanced/Compact scaling, dynamic Android app Dock icons, fullscreen Ready For Desktop |
| **Wireless Second Display** | PipeWire / virtual monitor (`vkms` / Mutter) | Native **`CGVirtualDisplay`** HiDPI virtual monitor + `avfvideosrc` + `x264enc` (`constrained-baseline`) + raw SCTP touch/mouse/keyboard injection (`smartconnect-display`) |
| **Cross Control** | Wayland layer-shell / GNOME InputCapture portal | Native Swift **CoreGraphics `CGEventTap`** helper (`smartconnect-crosscontrol`) |
| **Phone Storage & Share Hub** | `fuse3` (`smartconnect-files`) | Local loopback TCP-to-mTLS proxy + macOS built-in **`/sbin/mount_nfs`** (zero macFUSE / kexts), Quick Access shortcuts, and drag-and-drop **Share Hub** (`fex`) |
| **Notifications** | FreeDesktop `zbus` D-Bus notifications | Native **`UNUserNotificationCenter`** with Android app icons, silent call-timer updates, dynamic `UNNotificationCategory` actions, and invisible headless action runner |
| **Clipboard, Hotspot & Focus** | `wl-clipboard` / `nmcli` / `logind` | Zero-subprocess **`NSPasteboard`** two-way text & image sync, `networksetup` Instant Hotspot, Focus/DND sync, and `pmset displaysleepnow` |
| **Phone Webcam** | PipeWire camera node / `v4l2loopback` | Apple VideoToolbox native preview window (capturable via **OBS Virtual Camera** with no paid signing cert) |
| **Packaging** | System packages / Flatpak / AppImage | Self-contained **`SmartConnect.app`** bundling all 76 GStreamer/GLib frameworks & 29 plugins rewritten to `@rpath`, bottom-up code-signed across all 115 binaries/dylibs (**0 Homebrew dependencies at runtime**) |

---

## Feature Status & Compatibility

Key: ✅ verified on real hardware (Apple Silicon Mac + Motorola Razr Fold 2026) · 🟡 built & bundled, awaiting further device verification.

| Area | Capabilities | Status | Notes |
|---|---|---|---|
| **Pairing & Reconnect** | QR code pairing, auto-connect on launch, wake/Wi-Fi auto-reconnect, CoreBluetooth LE wake | ✅ | No root, ADB, or phone mods required |
| **Screen & App Streaming** | Full-screen mirror, Ready For Desktop (fullscreen), multi-session app windows, titlebar Back/Home/Recents/Pin, cached icons, dynamic Dock icons | ✅ | VideoToolbox H.264, Retina/Balanced/Compact/Standard scaling, aspect-fit cursor mapping, live resize reflow, "Allow on Phone" prompt |
| **Wireless Second Display** | Extend Mac desktop (virtual HiDPI monitor) & Mirror Mac at native phone resolution (`2484 × 2232`) with touch/mouse/keyboard input | ✅ | `CGVirtualDisplay` + `avfvideosrc` + `x264enc` + raw SCTP input tap; requires macOS Screen Recording permission |
| **Notifications & Quick Actions** | Native macOS banners with Android app icons, silent call updates, inline Quick Reply, Mark as read / Archive, Mute App, Ongoing/Progress section | ✅ | Background actions run headlessly with zero Dock icon |
| **Files, Quick Access & Share Hub** | Auto-mount `/sdcard` at `~/Phone` in Finder, clean unmount on quit/sleep/disconnect, Quick Access folders, drag-and-drop Share Hub send, share Mac folder to phone | ✅ | Native macOS NFSv3 over mutual TLS (no macFUSE) + `fex` Share Hub |
| **Clipboard Sync** | Zero-subprocess two-way text & image (`NSPasteboard`) clipboard sync | ✅ | Skips concealed password-manager entries |
| **Messages (SMS & RCS)** | Built-in SMS/MMS viewer + optional Google Messages RCS streaming | ✅ | Toggleable in Settings |
| **Instant Hotspot & Focus Sync** | 1-click Menu Bar Hotspot toggle (`networksetup`) & macOS Focus/DND sync to phone | ✅ | Built into Control Center Menu Bar & Settings |
| **In-App Updates** | GitHub Releases auto-check, download progress, DMG install & relaunch | ✅ | Never recommends downgrades |
| **Cross Control** | Edge-triggered Mac mouse & keyboard sharing onto phone | 🟡 | Native `CGEventTap` (`smartconnect-crosscontrol`); requires macOS Accessibility permission |
| **Phone Webcam** | WebRTC H.264 camera preview, flip camera, torch, zoom, quality | 🟡 | Preview window + OBS Virtual Camera workflow (no paid Apple Developer cert needed) |

---

## Build from Source

> **Runtime requirement:** The built `dist/SmartConnect.app` bundle is **100% self-contained** and requires **zero Homebrew packages** to run. Homebrew is only needed on the build machine to compile and bundle the GStreamer dylibs.

### Build Prerequisites
- **macOS 14+** (tested on Apple Silicon) with **Xcode / Swift 6+**
- **Rust 1.88+** (`rustup`)
- **Homebrew build dependencies** (bundled into `.app` automatically by `bundle-gstreamer.py`):
  ```bash
  brew install gstreamer libnice-gstreamer pkg-config
  ```

### Build & Assemble `SmartConnect.app`
```bash
git clone https://github.com/kaikunxp/smartconnect-mac.git
cd smartconnect-mac
./build-app.sh
```

`build-app.sh` compiles the Rust workspace (`smartconnectd`, `smartconnect-fex`, `smartconnect-files`, `smartconnect-mirror`, `smartconnect-webcam`, `smartconnect-display`), builds the SwiftUI app and native Swift helpers (`SmartConnectMac`, `smartconnect-ble`, `smartconnect-crosscontrol`), bundles all required GStreamer frameworks and plugins into `Contents/Frameworks/` and `Contents/Resources/gstreamer-1.0/` with `@rpath` rewriting, generates `AppIcon.icns`, and bottom-up ad-hoc code-signs and verifies all 115 binaries/dylibs at:

```text
dist/SmartConnect.app
```

Move `dist/SmartConnect.app` to `/Applications` (or run it directly from `dist/`) and launch it.

---

## Pair Your Phone

1. Open **Smart Connect** on your Mac and click **Pair New Phone…** (or press `⇧⌘P`) to show the QR code.
2. Open the stock **Smart Connect** app on your Motorola phone, tap **+**, choose **Scan QR code**, and scan the code on your Mac.
3. Grant **Local Network**, **Bluetooth**, and **Notifications** permissions when macOS prompts. (For **Cross Control**, also enable Smart Connect in **System Settings → Privacy & Security → Accessibility**.)
4. Once paired, Smart Connect reconnects automatically on launch whenever your Mac and phone are on the same Wi-Fi network (and wakes the phone via Bluetooth LE if needed).

---

## FAQ

- **Do I need Homebrew installed to run `SmartConnect.app`?**
  No. `build-app.sh` and `bundle-gstreamer.py` bundle all GStreamer frameworks and plugins directly inside `SmartConnect.app` and rewrite all Mach-O load paths to `@rpath`, verifying zero `/opt/homebrew` references remain.
- **Do I need macFUSE or kernel extensions to mount phone storage?**
  No. `smartconnect-files` runs a local loopback NFSv3-to-mTLS proxy and mounts `~/Phone` using macOS's built-in `/sbin/mount_nfs`.
- **How do I use the Phone Webcam in Zoom, Google Meet, or Microsoft Teams?**
  macOS requires a paid Apple Developer System Extension certificate to register a standalone `CMIOExtension` virtual camera. Without one, start **Webcam** in Smart Connect, open **OBS Studio**, add a **Window Capture** of the Smart Connect Webcam window, click **Start Virtual Camera**, and choose **OBS Virtual Camera** in your video call app.
- **Do I need root, an unlocked bootloader, or ADB?**
  No. Smart Connect for macOS talks directly to the unmodified Motorola Smart Connect Android app over your local network.

---

## Credits & Upstream

All protocol reverse-engineering, TLS pairing design, and the core Rust daemon architecture come from [**Lalit Mukesh's `smartconnect-Linux`**](https://github.com/Lalitmukesh69/smartconnect-Linux). See the upstream repository for full protocol documentation (`docs/protocol/`).

## Disclaimer

Smart Connect for macOS is an independent, unofficial open-source project. It is not affiliated with, endorsed by, or sponsored by Motorola Mobility LLC, Lenovo, or Apple Inc. Motorola, Smart Connect, Ready For, and macOS are trademarks of their respective owners and are used solely to identify compatibility.

## License

Licensed under the [GNU General Public License v3.0](LICENSE) (same license as upstream `smartconnect-Linux`).
