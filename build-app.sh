#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/dist/SmartConnect.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

echo "==> Building Rust release binaries..."
PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig cargo build --offline --release --workspace --manifest-path "$ROOT/Cargo.toml"

echo "==> Building native SwiftUI macOS app & helpers..."
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache swift build -c release --disable-sandbox --package-path "$ROOT/macos-app" -Xswiftc -module-cache-path -Xswiftc /tmp/swift-module-cache

echo "==> Assembling $APP..."
rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"

cp "$ROOT/macos-app/.build/release/SmartConnectMac" "$MACOS/SmartConnectMac"
cp "$ROOT/macos-app/.build/release/smartconnect-ble" "$MACOS/smartconnect-ble"
cp "$ROOT/macos-app/.build/release/smartconnect-crosscontrol" "$MACOS/smartconnect-crosscontrol"
cp "$ROOT/target/release/smartconnectd" "$MACOS/smartconnectd"
cp "$ROOT/target/release/smartconnect-fex" "$MACOS/smartconnect-fex"
cp "$ROOT/target/release/smartconnect-files" "$MACOS/smartconnect-files"
cp "$ROOT/target/release/smartconnect-mirror" "$MACOS/smartconnect-mirror"
cp "$ROOT/target/release/smartconnect-webcam" "$MACOS/smartconnect-webcam"
cp "$ROOT/target/release/smartconnect-display" "$MACOS/smartconnect-display"

chmod +x "$MACOS/SmartConnectMac" "$MACOS/smartconnect-ble" "$MACOS/smartconnect-crosscontrol" "$MACOS/smartconnectd" "$MACOS/smartconnect-fex" "$MACOS/smartconnect-files" "$MACOS/smartconnect-mirror" "$MACOS/smartconnect-webcam" "$MACOS/smartconnect-display"

echo "==> Bundling self-contained GStreamer frameworks & plugins (zero Homebrew at runtime)..."
python3 "$ROOT/bundle-gstreamer.py" "$APP"

# Generate complete AppIcon.icns from assets/AppIcon.png (all standard macOS PNG-backed ICNS chunks)
if [[ -f "$ROOT/assets/AppIcon.png" ]]; then
  TMP_ICONS="$ROOT/dist/.icon-tmp"
  rm -rf "$TMP_ICONS"
  mkdir -p "$TMP_ICONS"
  for sz in 16 32 64 128 256 512 1024; do
    sips -s format png -z $sz $sz "$ROOT/assets/AppIcon.png" --out "$TMP_ICONS/${sz}.png" >/dev/null
  done
  python3 - "$TMP_ICONS" "$RESOURCES/AppIcon.icns" <<'PY'
import struct, sys, os
src_dir, out_path = sys.argv[1], sys.argv[2]
chunks = []
for tag, sz in [
    (b'icp4', 16), (b'icp5', 32), (b'icp6', 64),
    (b'ic07', 128), (b'ic08', 256), (b'ic09', 512), (b'ic10', 1024),
    (b'ic11', 32), (b'ic12', 64), (b'ic13', 256), (b'ic14', 512),
]:
    data = open(os.path.join(src_dir, f'{sz}.png'), 'rb').read()
    chunks.append(tag + struct.pack('>I', len(data) + 8) + data)
body = b''.join(chunks)
with open(out_path, 'wb') as f:
    f.write(b'icns' + struct.pack('>I', len(body) + 8) + body)
PY
  rm -rf "$TMP_ICONS"
fi

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Smart Connect</string>
    <key>CFBundleExecutable</key>
    <string>SmartConnectMac</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.smartconnect.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Smart Connect</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.4.1</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Smart Connect discovers and connects to your Motorola phone over your local Wi-Fi network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_readyformdns._tcp</string>
    </array>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>Smart Connect uses Bluetooth LE to pair with and wake your Motorola phone.</string>
</dict>
</plist>
PLIST

echo "==> Ad-hoc code signing $APP (bottom-up)..."
for dir in "$CONTENTS/Frameworks" "$CONTENTS/PlugIns" "$CONTENTS/Resources/gstreamer-1.0"; do
  if [[ -d "$dir" ]]; then
    find "$dir" -name '*.dylib' -print0 | xargs -0 -n1 /usr/bin/codesign --force --sign -
  fi
done
if [[ -d "$CONTENTS/Helpers" ]]; then
  for helper in "$CONTENTS/Helpers"/*; do
    [[ -f "$helper" ]] && /usr/bin/codesign --force --sign - "$helper"
  done
fi
for bin in "$MACOS"/*; do
  /usr/bin/codesign --force --sign - "$bin"
done
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"

echo "==> Built: $APP"
