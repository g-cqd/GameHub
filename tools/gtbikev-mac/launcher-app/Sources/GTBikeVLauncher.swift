import AppKit
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Synchronization

// MARK: - Domain Types

enum SettingsMode: Equatable {
    case streaming(width: Int, height: Int, hz: Int)
    case normal(width: Int, height: Int, hz: Int)
    case missing

    var badgeText: String {
        switch self {
            case let .streaming(w, h, hz):
                return "Stream (\(w)×\(h) @ \(hz) Hz)"
            case let .normal(w, h, hz):
                return "Normal (\(w)×\(h) @ \(hz) Hz)"
            case .missing:
                return "settings.xml missing"
        }
    }

    var isStreaming: Bool {
        if case .streaming = self { return true }
        return false
    }
}

enum HostInterpOption: String, CaseIterable, Identifiable {
    case off
    case adaptive2x
    case always2x

    var id: String { rawValue }
    var label: String {
        switch self {
            case .off: return "Off"
            case .adaptive2x: return "Adaptive 2×"
            case .always2x: return "Always 2×"
        }
    }
}

enum ViewerFGOption: String, CaseIterable, Identifiable {
    case off
    case opticalFlowMetal

    var id: String { rawValue }
    var label: String {
        switch self {
            case .off: return "Off"
            case .opticalFlowMetal: return "Metal Optical Flow"
        }
    }
}

private struct ProcessResult: Sendable {
    let status: Int32
    let output: String
}

private enum CommandRunner {
    static func run(_ executable: String, arguments: [String]) async -> ProcessResult {
        await withCheckedContinuation { cont in
            let queue = DispatchQueue(label: "studio.aemi.gtavbike.exec", qos: .userInitiated)
            queue.async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                var env = ProcessInfo.processInfo.environment
                let extra = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin"
                env["PATH"] = extra + ":" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
                proc.environment = env

                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                } catch {
                    cont.resume(returning: ProcessResult(status: -1, output: "Failed to launch \(executable): \(error.localizedDescription)"))
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self)
                cont.resume(returning: ProcessResult(status: proc.terminationStatus, output: text))
            }
        }
    }
}

// MARK: - ViewModel

@MainActor
@Observable
final class BikeLauncherModel {
    static let streamScript = "/Users/gc/Developer/GameHub/tools/gtbikev-mac/gtav-bike-stream.sh"
    static let hubCLI = "/Users/gc/Developer/GameHub/launcher/hub"
    static let loomCtl = "/Users/gc/Developer/g-cqd/Loom/Scripts/loomctl.sh"
    static let settingsXML = "/Volumes/ExT2/GameHub/Prefix/drive_c/users/crossover/Documents/Rockstar Games/GTA V/settings.xml"
    static let backupXML = "/Volumes/ExT2/GameHub/Prefix/drive_c/users/crossover/Documents/Rockstar Games/GTA V/settings.xml.pre-stream.bak"
    static let activitiesDir = "/Volumes/ExT2/GameHub/Prefix/drive_c/users/crossover/Documents/Rockstar Games/GTA V/Activities"
    static let stravaEnvURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appendingPathComponent(".config/gtbikev/strava.env")

    // Live status
    var gtaRunning = false
    var bleBridgeRunning = false
    var bridgeScreenCaptureGranted = false
    var loomLifecycle = "offline"
    var loomSummary = "Checking…"
    var settingsMode: SettingsMode = .missing
    var hasBackup = false

    // Personal Strava ("olo GTA V") OAuth state
    var stravaClientId = "300854"
    var stravaClientSecret = ""
    var stravaConnected = false
    var stravaAthlete = ""
    var showStravaSetup = false
    var pendingFitFiles: [String] = []

    // User-configurable launch options (persisted)
    var remoteHost: String = UserDefaults.standard.string(forKey: "bike.remoteHost") ?? "mm18.local" {
        didSet { UserDefaults.standard.set(remoteHost, forKey: "bike.remoteHost") }
    }
    var streamWithLoom: Bool = UserDefaults.standard.object(forKey: "bike.streamWithLoom") as? Bool ?? true {
        didSet { UserDefaults.standard.set(streamWithLoom, forKey: "bike.streamWithLoom") }
    }
    var useVirtualPrimaryDisplay: Bool =
        UserDefaults.standard.object(forKey: "bike.useVirtualPrimaryDisplay") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useVirtualPrimaryDisplay, forKey: "bike.useVirtualPrimaryDisplay") }
    }
    var hostInterp: HostInterpOption = HostInterpOption(
        rawValue: UserDefaults.standard.string(forKey: "bike.hostInterp") ?? "off"
    ) ?? .off {
        didSet { UserDefaults.standard.set(hostInterp.rawValue, forKey: "bike.hostInterp") }
    }
    var viewerFG: ViewerFGOption = ViewerFGOption(
        rawValue: UserDefaults.standard.string(forKey: "bike.viewerFG") ?? "off"
    ) ?? .off {
        didSet { UserDefaults.standard.set(viewerFG.rawValue, forKey: "bike.viewerFG") }
    }

    // Activity & log
    private let busyToken = Atomic<UInt64>(0)
    var isBusy = false
    var statusMessage = "Ready"
    var lastError: String?
    var recentLog = ""

    private var refreshTask: Task<Void, Never>?

    init() {
        loadStravaConfig()
        startPolling()
    }

    private func runExclusive(_ body: () async -> Void) async {
        let token = busyToken.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        let claimed = busyToken.compareExchange(
            expected: token,
            desired: token,
            ordering: .acquiring
        ).exchanged
        guard claimed, !isBusy else { return }
        isBusy = true
        await body()
        if busyToken.load(ordering: .acquiring) == token {
            isBusy = false
        }
    }

    func startPolling() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func refresh() async {
        // 1. Check settings.xml & backup
        let fm = FileManager.default
        hasBackup = fm.fileExists(atPath: Self.backupXML)
        settingsMode = Self.inspectSettingsXML(path: Self.settingsXML)

        // 2. Check GTA5.exe & BLE Bridge processes
        let ps = await CommandRunner.run("/bin/ps", arguments: ["-axo", "command="])
        let lines = ps.output.split(separator: "\n")
        gtaRunning = lines.contains { $0.localizedCaseInsensitiveContains("GTA5.exe") }
        bleBridgeRunning = lines.contains {
            $0.localizedCaseInsensitiveContains("ble-bridge")
                || $0.localizedCaseInsensitiveContains("BLE Bridge")
        }

        // 2b. Probe BLE Bridge Screen Recording permission if running
        if bleBridgeRunning {
            bridgeScreenCaptureGranted = await Self.queryBridgeScreenCapture(requestAccess: false)
        } else {
            bridgeScreenCaptureGranted = false
        }

        // 2c. Reload local Strava OAuth state & recent FIT files
        loadStravaConfig()
        pendingFitFiles = Self.listSavedFitFiles()

        // 3. Query Loom live control server (non-blocking, short timeout)
        if let url = URL(string: "http://127.0.0.1:48080/api/state") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 1.0
            if let (data, resp) = try? await URLSession.shared.data(for: req),
                (resp as? HTTPURLResponse)?.statusCode == 200,
                let text = String(data: data, encoding: .utf8)
            {
                let parsed = Self.parseLoomSummary(text)
                loomLifecycle = parsed.lifecycle
                loomSummary = parsed.summary
            } else {
                loomLifecycle = "offline"
                loomSummary = "Loom not running"
            }
        }
    }

    func requestScreenCaptureAccess() async {
        await runExclusive {
            lastError = nil
            statusMessage = "Requesting Screen Recording access for screenshots…"
            _ = CGRequestScreenCaptureAccess()
            _ = await CommandRunner.run(Self.hubCLI, arguments: ["ble-bridge", "start"])
            let granted = await Self.queryBridgeScreenCapture(requestAccess: true)
            bridgeScreenCaptureGranted = granted
            if granted {
                statusMessage = "Screen Recording granted for BLE Bridge screenshots"
            } else {
                statusMessage = "Enable 'ble-bridge' in System Settings → Privacy & Security → Screen Recording"
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
            await refresh()
        }
    }

    func startBikeSession() async {
        await runExclusive {
            lastError = nil
            statusMessage = "Ensuring BLE Bridge & Screen Recording access…"

            // Pre-flight BLE Bridge and trigger macOS Screen Recording prompt BEFORE GTA V starts
            // so GTBikeV ride screenshots succeed without popping a permission dialog mid-game.
            _ = await CommandRunner.run(Self.hubCLI, arguments: ["ble-bridge", "start"])
            let screenCapOK = await Self.queryBridgeScreenCapture(requestAccess: true)
            bridgeScreenCaptureGranted = screenCapOK
            if !screenCapOK {
                recentLog =
                    "Note: Screen Recording permission is not yet granted to BLE Bridge.app.\n"
                    + "Approve 'ble-bridge' in System Settings → Privacy & Security → Screen Recording "
                    + "for GTBikeV ride screenshots (gameplay & FIT saving will still work).\n"
            }

            statusMessage = "Starting GTA V + GTBikeV…"

            var args = [Self.streamScript, "--host", remoteHost, "--windowed", "0"]
            if !streamWithLoom {
                args.append("--no-loom")
            } else {
                args.append(contentsOf: ["--virtual-primary", useVirtualPrimaryDisplay ? "on" : "off"])
                args.append(contentsOf: ["--host-interp", hostInterp.rawValue])
                args.append(contentsOf: ["--viewer-fg", viewerFG.rawValue])
            }

            let res = await CommandRunner.run("/usr/bin/env", arguments: ["bash"] + args)
            recentLog = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.status == 0 {
                statusMessage = "GTA V + GTBikeV launched (\(streamWithLoom ? "streaming to \(remoteHost)" : "local"))"
            } else {
                lastError = "Exit \(res.status) — check log below"
                statusMessage = "Launch reported an error"
            }
            await refresh()
        }
    }

    func restoreSettings(stopGameFirst: Bool = false) async {
        await runExclusive {
            lastError = nil

            if stopGameFirst && gtaRunning {
                statusMessage = "Stopping GTA V…"
                _ = await CommandRunner.run("/usr/bin/pkill", arguments: ["-f", "GTA5.exe"])
                try? await Task.sleep(for: .seconds(2))
            }

            statusMessage = "Restoring normal GTA V settings…"
            let res = await CommandRunner.run("/usr/bin/env", arguments: ["bash", Self.streamScript, "--restore"])
            recentLog = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.status == 0 {
                statusMessage = "Restored normal 4K settings.xml"
            } else {
                lastError = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
                statusMessage = "Restore failed"
            }
            await refresh()
        }
    }

    func stopSessionAndRestore() async {
        await runExclusive {
            lastError = nil
            statusMessage = "Stopping GTA V, remote viewer & restoring settings…"
            var logs: [String] = []

            if gtaRunning {
                _ = await CommandRunner.run("/usr/bin/pkill", arguments: ["-f", "GTA5.exe"])
                logs.append("Sent SIGTERM to GTA5.exe")
                try? await Task.sleep(for: .seconds(2))
            }

            if loomLifecycle != "offline" {
                let stopViewer = await CommandRunner.run(Self.loomCtl, arguments: ["viewer", "stop", remoteHost])
                if stopViewer.status == 0 { logs.append("Closed LoomViewer on \(remoteHost)") }
                let stopLoom = await CommandRunner.run(Self.loomCtl, arguments: ["stop"])
                if stopLoom.status == 0 { logs.append("Stopped Loom host stream") }
            }

            if FileManager.default.fileExists(atPath: Self.backupXML) {
                let res = await CommandRunner.run("/usr/bin/env", arguments: ["bash", Self.streamScript, "--restore"])
                logs.append(res.output.trimmingCharacters(in: .whitespacesAndNewlines))
                if res.status != 0 {
                    lastError = "Restore exited \(res.status)"
                }
            } else {
                logs.append("No pre-stream backup present (settings already normal)")
            }

            recentLog = logs.filter { !$0.isEmpty }.joined(separator: "\n")
            statusMessage = lastError == nil ? "Session stopped & normal settings restored" : "Stopped with warning"
            await refresh()
        }
    }

    func launchRemoteViewerOnly() async {
        await runExclusive {
            lastError = nil
            statusMessage = "Applying frame-gen & relaunching viewer on \(remoteHost)…"

            let patch = """
            {"preferWiredEthernet":true,"hostFrameInterpolation":"\(hostInterp.rawValue)","viewerFrameGeneration":"\(viewerFG.rawValue)"}
            """
            _ = await CommandRunner.run(Self.loomCtl, arguments: ["settings", patch])
            _ = await CommandRunner.run(Self.loomCtl, arguments: ["restart"])
            let res = await CommandRunner.run(Self.loomCtl, arguments: ["viewer", "launch", remoteHost])
            recentLog = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.status == 0 {
                statusMessage = "Viewer updated on \(remoteHost)"
            } else {
                lastError = "Viewer launch failed (exit \(res.status))"
                statusMessage = "Viewer update failed"
            }
            await refresh()
        }
    }

    func openLoomApp() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Loom.app"))
    }

    // MARK: - Personal Strava ("olo GTA V") Integration

    func loadStravaConfig() {
        guard let text = try? String(contentsOf: Self.stravaEnvURL, encoding: .utf8) else {
            stravaConnected = false
            stravaAthlete = ""
            return
        }
        var cid = stravaClientId
        var secret = ""
        var refresh = ""
        var athlete = ""
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "STRAVA_CLIENT_ID": if !val.isEmpty { cid = val }
            case "STRAVA_CLIENT_SECRET": secret = val
            case "STRAVA_REFRESH_TOKEN": refresh = val
            case "STRAVA_ATHLETE": athlete = val
            default: break
            }
        }
        stravaClientId = cid
        if stravaClientSecret.isEmpty { stravaClientSecret = secret }
        stravaConnected = !cid.isEmpty && !secret.isEmpty && !refresh.isEmpty
        stravaAthlete = athlete
    }

    func saveStravaCredentialsAndConnect() async {
        await runExclusive {
            lastError = nil
            let cid = stravaClientId.trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = stravaClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cid.isEmpty, !secret.isEmpty else {
                lastError = "Enter both Client ID and Client Secret first"
                statusMessage = "Missing Strava credentials"
                return
            }

            // Preserve any existing refresh/access tokens unless client_id changed.
            var existingRefresh = ""
            var existingAccess = ""
            var existingExpires = "0"
            var existingAthlete = ""
            var existingCid = ""
            if let text = try? String(contentsOf: Self.stravaEnvURL, encoding: .utf8) {
                for rawLine in text.split(whereSeparator: \.isNewline) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let eq = line.firstIndex(of: "=") else { continue }
                    let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                    let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    switch k {
                    case "STRAVA_CLIENT_ID": existingCid = v
                    case "STRAVA_REFRESH_TOKEN": existingRefresh = v
                    case "STRAVA_ACCESS_TOKEN": existingAccess = v
                    case "STRAVA_EXPIRES_AT": existingExpires = v
                    case "STRAVA_ATHLETE": existingAthlete = v
                    default: break
                    }
                }
            }
            if existingCid != cid {
                existingRefresh = ""
                existingAccess = ""
                existingExpires = "0"
                existingAthlete = ""
            }

            let dir = Self.stravaEnvURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let content = [
                "# olo GTA V / GTBikeV personal Strava OAuth credentials (mode 0600)",
                "STRAVA_CLIENT_ID=\(cid)",
                "STRAVA_CLIENT_SECRET=\(secret)",
                "STRAVA_ACCESS_TOKEN=\(existingAccess)",
                "STRAVA_REFRESH_TOKEN=\(existingRefresh)",
                "STRAVA_EXPIRES_AT=\(existingExpires)",
                "STRAVA_ATHLETE=\(existingAthlete)",
            ].joined(separator: "\n") + "\n"
            do {
                try content.write(to: Self.stravaEnvURL, atomically: true, encoding: .utf8)
                chmod(Self.stravaEnvURL.path, 0o600)
            } catch {
                lastError = "Could not save ~/.config/gtbikev/strava.env: \(error.localizedDescription)"
                statusMessage = "Strava config save failed"
                return
            }

            statusMessage = "Starting BLE Bridge Strava proxy & opening browser…"
            _ = await CommandRunner.run(Self.hubCLI, arguments: ["ble-bridge", "start"])
            try? await Task.sleep(for: .milliseconds(400))
            if let url = URL(string: "http://127.0.0.1:47112/connect") {
                NSWorkspace.shared.open(url)
            }
            statusMessage = "Approve 'olo GTA V' in your browser to finish Strava setup"
            await refresh()
        }
    }

    func uploadLatestFitToStrava() async {
        await runExclusive {
            lastError = nil
            guard let latest = Self.listSavedFitFiles().first else {
                statusMessage = "No .fit files found in Activities/"
                return
            }
            statusMessage = "Requesting fresh Strava token…"
            _ = await CommandRunner.run(Self.hubCLI, arguments: ["ble-bridge", "start"])
            try? await Task.sleep(for: .milliseconds(300))

            guard let tokenURL = URL(string: "http://127.0.0.1:47112/connected") else { return }
            var req = URLRequest(url: tokenURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{\"rockstarId\":\"launcher\"}".utf8)
            req.timeoutInterval = 15

            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let body = String(data: data, encoding: .utf8),
                  let token = Self.extractJSONString(body, key: "token"),
                  !token.isEmpty
            else {
                lastError = "Strava not authorized yet — click Connect Strava first"
                statusMessage = "Strava upload skipped"
                return
            }

            let filePath = (Self.activitiesDir as NSString).appendingPathComponent(latest)
            let rideName = "olo GTA V Ride (\(latest.replacingOccurrences(of: ".fit", with: "")))"
            statusMessage = "Uploading \(latest) to Strava…"
            let res = await CommandRunner.run(
                "/usr/bin/curl",
                arguments: [
                    "-sS", "-w", "\nHTTP %{http_code}",
                    "-X", "POST", "https://www.strava.com/api/v3/uploads",
                    "-H", "Authorization: Bearer \(token)",
                    "-F", "data_type=fit",
                    "-F", "sport_type=VirtualRide",
                    "-F", "name=\(rideName)",
                    "-F", "file=@\(filePath)",
                ]
            )
            recentLog = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.status == 0 && (res.output.contains("HTTP 201") || res.output.contains("HTTP 200")) {
                statusMessage = "Uploaded \(latest) to Strava"
            } else {
                lastError = "Strava upload returned an error — see Last Output"
                statusMessage = "Strava upload failed"
            }
            await refresh()
        }
    }

    private static func listSavedFitFiles() -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: activitiesDir) else { return [] }
        return items
            .filter { $0.lowercased().hasSuffix(".fit") }
            .sorted(by: >)
    }

    // MARK: - Lightweight Parsers (zero Foundation JSON dependency)

    private static func inspectSettingsXML(path: String) -> SettingsMode {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .missing
        }
        let w = extractXMLInt(text, tag: "ScreenWidth") ?? 0
        let h = extractXMLInt(text, tag: "ScreenHeight") ?? 0
        let hz = extractXMLInt(text, tag: "RefreshRate") ?? 60
        if w == 0 || h == 0 { return .missing }
        if w <= 1600 && h <= 900 {
            return .streaming(width: w, height: h, hz: hz)
        }
        return .normal(width: w, height: h, hz: hz)
    }

    private static func extractXMLInt(_ xml: String, tag: String) -> Int? {
        let needle = "<\(tag) value=\""
        guard let start = xml.range(of: needle)?.upperBound else { return nil }
        guard let end = xml[start...].firstIndex(of: "\"") else { return nil }
        return Int(xml[start..<end])
    }

    private static func parseLoomSummary(_ jsonText: String) -> (lifecycle: String, summary: String) {
        let lifecycle = extractJSONString(jsonText, key: "lifecycle") ?? "idle"
        let w = extractJSONNumber(jsonText, key: "activeWidth").map(Int.init)
            ?? extractJSONNumber(jsonText, key: "resolvedWidth").map(Int.init) ?? 0
        let h = extractJSONNumber(jsonText, key: "activeHeight").map(Int.init)
            ?? extractJSONNumber(jsonText, key: "resolvedHeight").map(Int.init) ?? 0
        let fps = extractJSONNumber(jsonText, key: "currentFps") ?? 0
        let viewers = extractJSONNumber(jsonText, key: "connectedViewers").map(Int.init) ?? 0
        if lifecycle == "live" {
            return (lifecycle, String(format: "Live %d×%d · %.0f fps · %d viewer", w, h, fps, viewers))
        }
        return (lifecycle, "Loom \(lifecycle) (\(w)×\(h))")
    }

    private static func extractJSONString(_ text: String, key: String) -> String? {
        let pattern = "\"\(key)\""
        guard let keyRange = text.range(of: pattern) else { return nil }
        guard let colon = text[keyRange.upperBound...].firstIndex(of: ":") else { return nil }
        let afterColon = text[text.index(after: colon)...].drop(while: { $0 == " " || $0 == "\n" || $0 == "\t" })
        guard afterColon.first == "\"" else { return nil }
        let bodyStart = afterColon.index(after: afterColon.startIndex)
        guard let bodyEnd = afterColon[bodyStart...].firstIndex(of: "\"") else { return nil }
        return String(afterColon[bodyStart..<bodyEnd])
    }

    private static func queryBridgeScreenCapture(requestAccess: Bool) async -> Bool {
        let cmd = requestAccess ? "SCREENCAP_REQUEST" : "SCREENCAP_STATUS"
        // Always query the dedicated stateless sideband port (47111) so we NEVER displace
        // GTA5.exe / GTBikeV's live single-client BLE session on port 47110.
        let script = """
            import socket
            s = socket.create_connection(("127.0.0.1", 47111), timeout=2.0)
            f = s.makefile("rwb", buffering=0)
            f.write(b"\(cmd) 1\\n")
            line = f.readline().decode("utf-8", "ignore").strip()
            s.close()
            print(line)
            """
        let res = await CommandRunner.run("/usr/bin/python3", arguments: ["-c", script])
        return res.status == 0 && res.output.contains("OK 1")
    }

    private static func extractJSONNumber(_ text: String, key: String) -> Double? {
        let pattern = "\"\(key)\""
        guard let keyRange = text.range(of: pattern) else { return nil }
        guard let colon = text[keyRange.upperBound...].firstIndex(of: ":") else { return nil }
        let afterColon = text[text.index(after: colon)...].drop(while: { $0 == " " || $0 == "\n" || $0 == "\t" })
        let numSlice = afterColon.prefix(while: { $0.isNumber || $0 == "." || $0 == "-" })
        return Double(numSlice)
    }
}

// MARK: - SwiftUI Views

struct StatusPill: View {
    let title: String
    let value: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct BikeLauncherWindow: View {
    @Bindable var model: BikeLauncherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "bicycle.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("GTBikeV Launcher")
                        .font(.headline)
                    Text(model.statusMessage)
                        .font(.caption)
                        .foregroundStyle(model.lastError == nil ? Color.secondary : Color.red)
                        .lineLimit(1)
                }
                Spacer()
                if model.isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        Task { await model.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh status")
                }
            }

            // Live status grid
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                StatusPill(
                    title: "GTA V",
                    value: model.gtaRunning ? "Running" : "Stopped",
                    color: model.gtaRunning ? .green : .secondary
                )
                StatusPill(
                    title: "BLE Bridge",
                    value: !model.bleBridgeRunning
                        ? "Idle"
                        : (model.bridgeScreenCaptureGranted ? "Active · Shots OK" : "Active · Grant Shots"),
                    color: !model.bleBridgeRunning
                        ? .secondary
                        : (model.bridgeScreenCaptureGranted ? .green : .orange)
                )
                StatusPill(
                    title: "settings.xml",
                    value: model.settingsMode.badgeText,
                    color: model.settingsMode.isStreaming ? .orange : .green
                )
                StatusPill(
                    title: "Loom Stream",
                    value: model.loomSummary,
                    color: model.loomLifecycle == "live" ? .green : .secondary
                )
            }

            // Personal Strava ("olo GTA V") bar
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.stravaConnected ? Color.orange : Color.secondary)
                        .frame(width: 8, height: 8)
                    Text(
                        model.stravaConnected
                            ? "Strava (olo GTA V): Connected\(model.stravaAthlete.isEmpty ? "" : " · \(model.stravaAthlete)")"
                            : "Strava (olo GTA V): Setup needed"
                    )
                    .font(.caption.weight(.medium))
                    Spacer()
                    if model.stravaConnected && !model.pendingFitFiles.isEmpty {
                        Button("Upload Last FIT") {
                            Task { await model.uploadLatestFitToStrava() }
                        }
                        .disabled(model.isBusy)
                        .help("Upload \(model.pendingFitFiles.first ?? "latest .fit") to Strava now")
                    }
                    Button(model.showStravaSetup ? "Hide" : (model.stravaConnected ? "Re-auth" : "Setup")) {
                        model.showStravaSetup.toggle()
                    }
                }
                .controlSize(.small)

                if model.showStravaSetup {
                    HStack {
                        Text("Client ID")
                            .frame(width: 90, alignment: .leading)
                        TextField("300854", text: $model.stravaClientId)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("Client Secret")
                            .frame(width: 90, alignment: .leading)
                        SecureField("Paste Strava Client Secret", text: $model.stravaClientSecret)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("Saved locally to ~/.config/gtbikev/strava.env (0600)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Save & Connect Strava") {
                            Task { await model.saveStravaCredentialsAndConnect() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(model.isBusy || model.stravaClientSecret.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .controlSize(.small)
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

            Divider()

            // Primary actions
            HStack(spacing: 10) {
                Button {
                    Task { await model.startBikeSession() }
                } label: {
                    Label(
                        model.gtaRunning ? "Restart Bike Session" : "Start GTBikeV (Fullscreen)",
                        systemImage: "play.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isBusy)

                Button {
                    Task { await model.stopSessionAndRestore() }
                } label: {
                    Label("Stop & Restore 4K", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(model.isBusy)
            }

            // Quick restore & Loom shortcuts
            HStack(spacing: 8) {
                Button {
                    Task { await model.restoreSettings(stopGameFirst: false) }
                } label: {
                    Label("Restore settings.xml Only", systemImage: "arrow.uturn.backward")
                }
                .disabled(model.isBusy || !model.hasBackup)
                .help(model.hasBackup ? "Restore settings.xml.pre-stream.bak" : "No pre-stream backup present")

                Spacer()

                if !model.bridgeScreenCaptureGranted {
                    Button("Grant Screenshots") {
                        Task { await model.requestScreenCaptureAccess() }
                    }
                    .disabled(model.isBusy)
                    .help("Request macOS Screen Recording permission for BLE Bridge so GTBikeV ride screenshots work")
                }

                Button("Apply FG & Viewer") {
                    Task { await model.launchRemoteViewerOnly() }
                }
                .disabled(model.isBusy || !model.streamWithLoom)

                Button("Open Loom") {
                    model.openLoomApp()
                }
            }
            .controlSize(.small)

            Divider()

            // Tunable streaming controls
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Stream to remote Mac via Loom (Exclusive Fullscreen)", isOn: $model.streamWithLoom)

                if model.streamWithLoom {
                    Toggle("Virtual Primary Display + Hardware Mirror (auto-match viewer)", isOn: $model.useVirtualPrimaryDisplay)
                    HStack {
                        Text("Receiver")
                            .frame(width: 90, alignment: .leading)
                        TextField("mm18.local", text: $model.remoteHost)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("Host ML FG")
                            .frame(width: 90, alignment: .leading)
                        Picker("", selection: $model.hostInterp) {
                            ForEach(HostInterpOption.allCases) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    HStack {
                        Text("Viewer FG")
                            .frame(width: 90, alignment: .leading)
                        Picker("", selection: $model.viewerFG) {
                            ForEach(ViewerFGOption.allCases) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                }
            }
            .font(.callout)

            if !model.recentLog.isEmpty {
                DisclosureGroup("Last Output") {
                    ScrollView {
                        Text(model.recentLog)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 90)
                }
                .font(.caption)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

struct BikeMenuBarView: View {
    @Bindable var model: BikeLauncherModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("GTA V: \(model.gtaRunning ? "Running" : "Stopped") · \(model.settingsMode.badgeText)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(model.loomSummary)
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            Button("Start GTBikeV (1600×900 + Loom)") {
                Task { await model.startBikeSession() }
            }
            .disabled(model.isBusy)

            Button("Stop Session & Restore 4K Settings") {
                Task { await model.stopSessionAndRestore() }
            }
            .disabled(model.isBusy)

            Button("Restore settings.xml Only") {
                Task { await model.restoreSettings(stopGameFirst: false) }
            }
            .disabled(model.isBusy || !model.hasBackup)

            Divider()

            Button("Open GTBikeV Launcher Window…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }

            Button("Open Loom…") {
                model.openLoomApp()
            }

            Divider()

            Button("Quit GTBikeV Launcher") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}

// MARK: - App Entry

@main
struct GTBikeVLauncherApp: App {
    private let model = BikeLauncherModel()

    var body: some Scene {
        Window("GTBikeV Launcher", id: "main") {
            BikeLauncherWindow(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        MenuBarExtra("GTBikeV", systemImage: model.gtaRunning ? "bicycle.circle.fill" : "bicycle") {
            BikeMenuBarView(model: model)
        }
    }
}
