#!/usr/bin/env python3
"""
Bundles GStreamer dylibs, required WebRTC/VideoToolbox/OpenGL plugins, and gst-plugin-scanner
inside SmartConnect.app/Contents/{Frameworks,PlugIns,Helpers} and rewrites all Mach-O load
commands to @rpath so SmartConnect.app has ZERO runtime dependency on Homebrew.
"""

import os
import shutil
import stat
import subprocess
import sys
from collections import deque
from pathlib import Path

BREW_PREFIX = Path("/opt/homebrew")
GST_PLUGINS_SRC = BREW_PREFIX / "opt" / "gstreamer" / "lib" / "gstreamer-1.0"
GST_SCANNER_SRC = BREW_PREFIX / "opt" / "gstreamer" / "libexec" / "gstreamer-1.0" / "gst-plugin-scanner"

# Curated set of plugins needed for WebRTC H.264 + Opus + VideoToolbox + Cocoa/OpenGL + Audio
REQUIRED_PLUGINS = [
    "libgstcoreelements.dylib",
    "libgstdebug.dylib",
    "libgstapp.dylib",
    "libgstplayback.dylib",
    "libgsttypefindfunctions.dylib",
    "libgstvideoconvertscale.dylib",
    "libgstvideofilter.dylib",
    "libgstvideorate.dylib",
    "libgstaudioconvert.dylib",
    "libgstaudioresample.dylib",
    "libgstvolume.dylib",
    "libgstwebrtc.dylib",
    "libgstnice.dylib",
    "libgstrtp.dylib",
    "libgstrtpmanager.dylib",
    "libgstdtls.dylib",
    "libgstsrtp.dylib",
    "libgstsctp.dylib",
    "libgstopus.dylib",
    "libgstopusparse.dylib",
    "libgstvideoparsersbad.dylib",
    "libgstvideotestsrc.dylib",
    "libgstapplemedia.dylib",
    "libgstopengl.dylib",
    "libgstosxvideo.dylib",
    "libgstosxaudio.dylib",
    "libgstautodetect.dylib",
    "libgstvpx.dylib",
    "libgstx264.dylib",
]

SEARCH_DIRS = [
    BREW_PREFIX / "lib",
    BREW_PREFIX / "opt" / "gstreamer" / "lib",
]


def run(cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True)


def get_deps(binary: Path) -> list[str]:
    out = run(["otool", "-L", str(binary)]).stdout.splitlines()[1:]
    deps = []
    for line in out:
        line = line.strip()
        if not line:
            continue
        path = line.split(" (compatibility")[0].strip()
        if path.startswith("/System/") or path.startswith("/usr/lib/"):
            continue
        deps.append(path)
    return deps


def get_rpaths(binary: Path) -> list[str]:
    out = run(["otool", "-l", str(binary)]).stdout.splitlines()
    rpaths = []
    for i, line in enumerate(out):
        if "cmd LC_RPATH" in line and i + 2 < len(out):
            rp = out[i + 2].strip()
            if rp.startswith("path "):
                rpaths.append(rp.split("path ", 1)[1].split(" (offset")[0].strip())
    return rpaths


def resolve_dep(dep: str, source_binary: Path) -> Path | None:
    if dep.startswith("/opt/homebrew/") or dep.startswith("/usr/local/"):
        p = Path(dep)
        if p.exists():
            return p.resolve()
    if dep.startswith("@rpath/") or dep.startswith("@loader_path/"):
        name = Path(dep).name
        for d in [source_binary.parent] + SEARCH_DIRS:
            cand = d / name
            if cand.exists():
                return cand.resolve()
        # Broad search in /opt/homebrew/opt/*/lib
        for opt_lib in (BREW_PREFIX / "opt").glob("*/lib"):
            cand = opt_lib / name
            if cand.exists():
                return cand.resolve()
    return None


def make_writable(p: Path):
    mode = p.stat().st_mode
    os.chmod(p, mode | stat.S_IWUSR)


def ensure_rpath(binary: Path, rpath: str):
    existing = get_rpaths(binary)
    if rpath not in existing:
        subprocess.run(["install_name_tool", "-add_rpath", rpath, str(binary)], check=False, capture_output=True)


def main():
    if len(sys.argv) != 2:
        print("usage: bundle-gstreamer.py <path/to/SmartConnect.app>", file=sys.stderr)
        sys.exit(2)

    app = Path(sys.argv[1]).resolve()
    contents = app / "Contents"
    macos_dir = contents / "MacOS"
    frameworks_dir = contents / "Frameworks"
    plugins_dir = contents / "Resources" / "gstreamer-1.0"
    helpers_dir = contents / "Helpers"

    frameworks_dir.mkdir(parents=True, exist_ok=True)
    plugins_dir.mkdir(parents=True, exist_ok=True)
    helpers_dir.mkdir(parents=True, exist_ok=True)

    # 1. Copy gst-plugin-scanner
    scanner_dst = helpers_dir / "gst-plugin-scanner"
    if GST_SCANNER_SRC.exists():
        shutil.copy2(GST_SCANNER_SRC.resolve(), scanner_dst)
        make_writable(scanner_dst)
        os.chmod(scanner_dst, 0o755)
        ensure_rpath(scanner_dst, "@executable_path/../Frameworks")

    # 2. Copy curated plugins
    roots: list[tuple[Path, Path]] = []  # (bundled_path, original_source_path)
    for bin_name in ["smartconnect-mirror", "smartconnect-webcam", "smartconnect-display"]:
        bin_path = macos_dir / bin_name
        if bin_path.exists():
            make_writable(bin_path)
            ensure_rpath(bin_path, "@executable_path/../Frameworks")
            roots.append((bin_path, bin_path))

    if scanner_dst.exists():
        roots.append((scanner_dst, GST_SCANNER_SRC.resolve()))

    copied_plugins = 0
    for name in REQUIRED_PLUGINS:
        src = GST_PLUGINS_SRC / name
        if not src.exists():
            print(f"WARNING: missing GStreamer plugin {src}", file=sys.stderr)
            continue
        dst = plugins_dir / name
        shutil.copy2(src.resolve(), dst)
        make_writable(dst)
        subprocess.run(["install_name_tool", "-id", f"@loader_path/{name}", str(dst)], check=True, capture_output=True)
        ensure_rpath(dst, "@loader_path/../../Frameworks")
        roots.append((dst, src.resolve()))
        copied_plugins += 1

    print(f"    Copied {copied_plugins} GStreamer plugins into Contents/PlugIns/gstreamer-1.0/")

    # 3. Recursively copy all non-system dylibs into Contents/Frameworks/ and rewrite load commands
    queue = deque(roots)
    processed: set[Path] = set()
    copied_libs: dict[str, Path] = {}

    while queue:
        bundled, orig_src = queue.popleft()
        if bundled in processed:
            continue
        processed.add(bundled)

        deps = get_deps(bundled)
        for dep in deps:
            dep_name = Path(dep).name
            # Skip self-id
            if dep_name == bundled.name and bundled.parent == frameworks_dir:
                continue

            if dep_name not in copied_libs:
                resolved = resolve_dep(dep, orig_src)
                if resolved is None:
                    continue
                dst_lib = frameworks_dir / dep_name
                if not dst_lib.exists():
                    shutil.copy2(resolved, dst_lib)
                    make_writable(dst_lib)
                    subprocess.run(["install_name_tool", "-id", f"@rpath/{dep_name}", str(dst_lib)], check=True)
                    ensure_rpath(dst_lib, "@loader_path")
                copied_libs[dep_name] = dst_lib
                queue.append((dst_lib, resolved))

            new_ref = f"@rpath/{dep_name}"
            if dep != new_ref:
                subprocess.run(["install_name_tool", "-change", dep, new_ref, str(bundled)], check=True)

    # 4. Strip any remaining /opt/homebrew rpaths from bundled binaries/libs
    for target in list(processed):
        for rp in get_rpaths(target):
            if "/opt/homebrew" in rp or "/usr/local" in rp:
                subprocess.run(["install_name_tool", "-delete_rpath", rp, str(target)], check=False, capture_output=True)

    print(f"    Bundled {len(copied_libs)} self-contained frameworks into Contents/Frameworks/")

    # 5. Audit: verify zero /opt/homebrew references remain
    leaks = []
    for target in list(processed):
        for dep in get_deps(target):
            if "/opt/homebrew" in dep:
                leaks.append((target.name, dep))
    if leaks:
        print("ERROR: Found remaining /opt/homebrew references:", file=sys.stderr)
        for name, dep in leaks[:20]:
            print(f"  {name} -> {dep}", file=sys.stderr)
        sys.exit(1)
    print("    Verified: 0 Homebrew library dependencies remain inside SmartConnect.app!")

    # 6. Bottom-up ad-hoc code sign every dylib & helper (install_name_tool invalidates signatures,
    # and `codesign --deep` skips nested dylibs in PlugIns/gstreamer-1.0 & Resources/gstreamer-1.0).
    to_sign: list[Path] = []
    for sub in ("Frameworks", "PlugIns", "Resources/gstreamer-1.0"):
        d = contents / sub
        if d.exists():
            to_sign.extend(sorted(d.rglob("*.dylib")))
    helpers_dir = contents / "Helpers"
    if helpers_dir.exists():
        to_sign.extend(sorted(p for p in helpers_dir.iterdir() if p.is_file()))
    if macos_dir.exists():
        to_sign.extend(sorted(p for p in macos_dir.iterdir() if p.is_file()))

    for p in to_sign:
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(p)], check=True, capture_output=True)
    verify_targets = list(to_sign)
    if (contents / "Info.plist").exists():
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
        verify_targets.append(app)

    # 7. Audit: verify every single dylib & binary has a valid code signature.
    bad_sigs = []
    for p in verify_targets:
        res = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(p)], capture_output=True, text=True)
        if res.returncode != 0:
            bad_sigs.append((str(p), res.stderr.strip()))
    if bad_sigs:
        print("ERROR: Invalid code signatures found:", file=sys.stderr)
        for path_str, err in bad_sigs[:20]:
            print(f"  {path_str}: {err}", file=sys.stderr)
        sys.exit(1)
    print(f"    Verified: {len(to_sign)} bundled binaries/dylibs + app bundle have valid code signatures!")


if __name__ == "__main__":
    main()
