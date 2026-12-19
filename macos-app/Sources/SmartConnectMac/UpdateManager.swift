import Foundation
import AppKit

struct GitHubReleaseInfo: Equatable {
    let tagName: String
    let title: String
    let body: String
    let htmlURL: URL
    let dmgURL: URL?
    let dmgName: String?
    let dmgSize: Int64
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate(String)
    case available(GitHubReleaseInfo)
    case downloading(Double)
    case installing
    case error(String)
}

@MainActor
final class UpdateManager: ObservableObject {
    static let repo = "kaikunxp/smartconnect-mac"
    static let latestAPI = URL(string: "https://api.github.com/repos/kaikunxp/smartconnect-mac/releases/latest")!

    @Published var state: UpdateState = .idle
    @Published var lastChecked: Date?
    @Published var autoCheckEnabled: Bool = {
        if UserDefaults.standard.object(forKey: "autoCheckForUpdates") == nil { return true }
        return UserDefaults.standard.bool(forKey: "autoCheckForUpdates")
    }() {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: "autoCheckForUpdates")
        }
    }

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.3"
    }

    var availableRelease: GitHubReleaseInfo? {
        if case .available(let info) = state { return info }
        return nil
    }

    func checkOnLaunchIfNeeded() {
        guard autoCheckEnabled else { return }
        let lastTs = UserDefaults.standard.double(forKey: "lastUpdateCheckTimestamp")
        let now = Date().timeIntervalSince1970
        // Auto-check at most once every 6 hours on launch.
        if now - lastTs < 6 * 3600 { return }
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await checkForUpdates(silentIfUpToDate: true)
        }
    }

    func checkForUpdates(silentIfUpToDate: Bool = false) async {
        if case .downloading = state { return }
        if case .installing = state { return }

        state = .checking
        var req = URLRequest(url: Self.latestAPI)
        req.timeoutInterval = 15
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("SmartConnectMac/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                state = .error("GitHub returned HTTP \(http.statusCode)")
                return
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tagName = json["tag_name"] as? String,
                  let htmlStr = json["html_url"] as? String,
                  let htmlURL = URL(string: htmlStr) else {
                state = .error("Unexpected response from GitHub Releases API")
                return
            }

            let title = (json["name"] as? String) ?? tagName
            let body = (json["body"] as? String) ?? ""
            let assets = (json["assets"] as? [[String: Any]]) ?? []
            let dmgAsset = assets.first { a in
                let name = (a["name"] as? String)?.lowercased() ?? ""
                return name.hasSuffix(".dmg")
            }
            let dmgURL = (dmgAsset?["browser_download_url"] as? String).flatMap(URL.init(string:))
            let dmgName = dmgAsset?["name"] as? String
            let dmgSize = (dmgAsset?["size"] as? Int64) ?? (dmgAsset?["size"] as? Int).map(Int64.init) ?? 0

            lastChecked = Date()
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheckTimestamp")

            if Self.isNewerVersion(remote: tagName, current: currentVersion) {
                state = .available(GitHubReleaseInfo(
                    tagName: tagName,
                    title: title,
                    body: body,
                    htmlURL: htmlURL,
                    dmgURL: dmgURL,
                    dmgName: dmgName,
                    dmgSize: dmgSize
                ))
            } else {
                state = silentIfUpToDate ? .idle : .upToDate(currentVersion)
            }
        } catch {
            if !silentIfUpToDate {
                state = .error(error.localizedDescription)
            } else {
                state = .idle
            }
        }
    }

    func downloadAndInstall(release: GitHubReleaseInfo, onBeforeQuit: @escaping () -> Void) async {
        guard let dmgURL = release.dmgURL else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }

        state = .downloading(0.0)
        let tmpDMG = FileManager.default.temporaryDirectory
            .appendingPathComponent("SmartConnect-update-\(UUID().uuidString).dmg")

        do {
            var req = URLRequest(url: dmgURL)
            req.setValue("SmartConnectMac/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                state = .error("Download failed (HTTP \(http.statusCode))")
                return
            }
            let expected = max(release.dmgSize, resp.expectedContentLength)
            FileManager.default.createFile(atPath: tmpDMG.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tmpDMG)
            defer { try? handle.close() }

            var buffer = Data()
            buffer.reserveCapacity(65536)
            var downloaded: Int64 = 0
            var lastReport = Date()

            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 65536 {
                    try handle.write(contentsOf: buffer)
                    downloaded += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if expected > 0 && Date().timeIntervalSince(lastReport) >= 0.1 {
                        state = .downloading(min(1.0, Double(downloaded) / Double(expected)))
                        lastReport = Date()
                    }
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
            }
            try handle.close()
            state = .installing

            // Mount the DMG, verify SmartConnect.app inside, and swap + relaunch cleanly.
            let mountPoint = FileManager.default.temporaryDirectory
                .appendingPathComponent("SmartConnect-mnt-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

            let attach = Process()
            attach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            attach.arguments = ["attach", tmpDMG.path, "-nobrowse", "-readonly", "-mountpoint", mountPoint.path]
            try attach.run()
            attach.waitUntilExit()
            guard attach.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: tmpDMG)
                state = .error("Could not mount downloaded DMG")
                return
            }

            let srcApp = mountPoint.appendingPathComponent("SmartConnect.app")
            guard FileManager.default.fileExists(atPath: srcApp.path) else {
                detachDMG(mountPoint.path)
                try? FileManager.default.removeItem(at: tmpDMG)
                state = .error("SmartConnect.app not found inside DMG")
                return
            }

            let targetApp = Bundle.main.bundleURL.path.hasSuffix(".app")
                ? Bundle.main.bundleURL.path
                : "/Applications/SmartConnect.app"
            let pid = ProcessInfo.processInfo.processIdentifier

            let bundleID = Bundle.main.bundleIdentifier ?? "dev.smartconnect.mac"

            // Detached updater shell script waits for this app to quit, replaces the .app,
            // strips quarantine, clears stale ad-hoc TCC permissions (ScreenCapture & Accessibility)
            // so macOS System Settings cleanly accepts the new signature, detaches the DMG, and relaunches.
            let script = """
            PID=\(pid)
            SRC=\(shellQuote(srcApp.path))
            DST=\(shellQuote(targetApp))
            MNT=\(shellQuote(mountPoint.path))
            DMG=\(shellQuote(tmpDMG.path))
            BID=\(shellQuote(bundleID))
            while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
            rm -rf "$DST"
            ditto "$SRC" "$DST"
            xattr -dr com.apple.quarantine "$DST" 2>/dev/null || true
            /usr/bin/tccutil reset ScreenCapture "$BID" >/dev/null 2>&1 || true
            /usr/bin/tccutil reset Accessibility "$BID" >/dev/null 2>&1 || true
            hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
            rm -rf "$MNT" "$DMG"
            open -a "$DST"
            """
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", script]
            try helper.run()

            onBeforeQuit()
            NSApp.terminate(nil)
        } catch {
            try? FileManager.default.removeItem(at: tmpDMG)
            state = .error("Update failed: \(error.localizedDescription)")
        }
    }

    private func detachDMG(_ mountPoint: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["detach", mountPoint, "-force"]
        try? p.run()
        p.waitUntilExit()
    }

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Compares tags like `v0.3.001-hotfix`, `v0.3.1`, `v0.4.0` against `0.3.1`.
    /// Never recommends a downgrade or re-install of an older/equal release.
    static func isNewerVersion(remote: String, current: String) -> Bool {
        let parse = { (raw: String) -> (nums: [Int], suffix: String) in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let noV = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
            let parts = noV.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            var nums: [Int] = []
            for seg in parts[0].split(separator: ".") {
                let s = String(seg)
                // Treat zero-padded patch segments like "001" in "0.3.001" as sub-patch (0, 1)
                // so 0.3.0 < 0.3.001 < 0.3.1.
                if s.count > 1 && s.hasPrefix("0"), let val = Int(s) {
                    nums.append(0)
                    nums.append(val)
                } else {
                    nums.append(Int(s) ?? 0)
                }
            }
            let suffix = parts.count > 1 ? String(parts[1]).lowercased() : ""
            return (nums, suffix)
        }
        let r = parse(remote)
        let c = parse(current)
        let count = max(r.nums.count, c.nums.count)
        for i in 0..<count {
            let rv = i < r.nums.count ? r.nums[i] : 0
            let cv = i < c.nums.count ? c.nums[i] : 0
            if rv != cv { return rv > cv }
        }
        // Equal numeric version: only treat final release as newer than a pre-release (alpha/beta/rc).
        let isPre = { (s: String) in s.contains("alpha") || s.contains("beta") || s.contains("rc") }
        if r.suffix.isEmpty && isPre(c.suffix) {
            return true
        }
        return false
    }
}
