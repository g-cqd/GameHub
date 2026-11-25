// ble-bridge: gives Windows programs under Wine the Mac's Bluetooth LE (CoreBluetooth) as a line protocol on
// 127.0.0.1:47110. Made for GTBikeV (GTA V cycling mod), whose BLE_Receiver.dll uses Windows' WinRT Bluetooth API that
// Wine lacks; tools/gtbikev-mac/build.py rebuilds that DLL with a transport that talks to this bridge (see README.md).
//
// One client at a time; when it goes away every peripheral it connected is disconnected, so the trainer is free again.
// Addresses: CoreBluetooth hides MAC addresses, so a peripheral's address is 48 bits of a hash of its CoreBluetooth
// identifier (stable on this Mac). UUIDs are full 128-bit lowercase strings, data is hex.
//
// Client -> bridge (one per line; <req> is the client's request number, echoed in the reply "R <req> OK ..." / "R <req> ERR ..."):
//   SCAN 1|0
//   CONNECT <req> <addr>                connects, discovers every service and characteristic, then replies OK
//   DISCONNECT <addr>
//   SERVICES <req> <addr>               OK <svc> <svc> ...
//   CHARS <req> <addr> <svc>            OK <chr>:<properties> ...   (properties: the GATT property bits)
//   READ <req> <addr> <svc> <chr>       OK <hex>
//   WRITE <req> <addr> <svc> <chr> 0|1 <hex>    1 = with response; "-" for no data
//   NOTIFY <req> <addr> <svc> <chr> 0|1
//   SCREENSHOT <req> <output-path-hex>          captures the main display as JPEG via ScreenCaptureKit
//   SCREENCAP_STATUS <req>                      returns OK 1|0 (whether macOS Screen Recording is granted)
//   SCREENCAP_REQUEST <req>                     triggers macOS Screen Recording prompt if not yet granted
// Bridge -> client events:
//   ADV <addr> <rssi> <name hex or -> <svc,svc or -> <companyId=hex,... or ->
//   CONN <addr> 1|0
//   VAL <addr> <svc> <chr> <hex>
import CoreBluetooth
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

let port: UInt16 = UInt16(ProcessInfo.processInfo.environment["BLE_BRIDGE_PORT"] ?? "") ?? 47110
let verbose = ProcessInfo.processInfo.environment["BLE_BRIDGE_VERBOSE"] == "1"

func log(_ s: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write("[\(ts)] \(s)\n".data(using: .utf8)!)
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var d = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            d.append(b)
            i = j
        }
        self = d
    }
}

/// The full 128-bit form of a CBUUID, lowercase ("00001826-0000-1000-8000-00805f9b34fb").
func fullUUID(_ u: CBUUID) -> String {
    let s = u.uuidString.lowercased()
    switch s.count {
    case 4: return "0000\(s)-0000-1000-8000-00805f9b34fb"
    case 8: return "\(s)-0000-1000-8000-00805f9b34fb"
    default: return s
    }
}

func address(of id: UUID) -> UInt64 {
    var h: UInt64 = 0xcbf29ce484222325   // FNV-1a over the identifier's bytes
    withUnsafeBytes(of: id.uuid) { for b in $0 { h = (h ^ UInt64(b)) &* 0x100000001b3 } }
    var a = h & 0xFFFF_FFFF_FFFF
    a = (a & ~(UInt64(0xC0) << 40)) | (UInt64(0xC0) << 40)   // shaped like a BLE static random address
    return a
}

func addrString(_ a: UInt64) -> String { String(format: "%012llx", a) }

final class Bridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let queue = DispatchQueue(label: "ble-bridge")
    var central: CBCentralManager!
    var clientFD: Int32 = -1          // touched only on `queue`
    var clientGen = 0

    var wantScan = false
    var peripherals: [UInt64: CBPeripheral] = [:]
    var connected: Set<UInt64> = []
    var pendingConnect: [UInt64: [String]] = [:]          // addr -> request ids waiting for connect + discovery
    var discoveryLeft: [UInt64: Int] = [:]                // services whose characteristics are still being discovered
    var pendingRead: [String: [String]] = [:]             // key(addr,svc,chr) -> request ids
    var pendingWrite: [String: [String]] = [:]
    var pendingNotify: [String: [String]] = [:]

    func start() {
        central = CBCentralManager(delegate: self, queue: queue)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var sa = sockaddr_in()
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        sa.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0, listen(fd, 4) == 0 else { log("cannot listen on 127.0.0.1:\(port): \(String(cString: strerror(errno)))"); exit(1) }
        log("listening on 127.0.0.1:\(port)")
        startControlSocket()
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                var nosig: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &nosig, socklen_t(MemoryLayout<Int32>.size))
                var gen = 0
                queue.sync {
                    if self.clientFD >= 0 {
                        log("new client replaces the previous one")
                        shutdown(self.clientFD, SHUT_RDWR)
                        self.dropClientState()
                    }
                    self.clientFD = c
                    self.clientGen += 1
                    gen = self.clientGen
                    log("client connected")
                    self.send("HELLO ble-bridge 1 \(self.stateName(self.central.state))")
                }
                Thread.detachNewThread { self.readLoop(c, gen) }
            }
        }
    }

    /// Dedicated sideband control port (`port + 1`, default `127.0.0.1:47111`) for stateless
    /// status/permission/screenshot queries from GTBikeV Launcher or CLI tools. Never replaces
    /// or disturbs the active single-client BLE session on `port` (`47110`).
    private func startControlSocket() {
        let ctrlPort = port &+ 1
        let cfd = socket(AF_INET, SOCK_STREAM, 0)
        guard cfd >= 0 else { return }
        var one: Int32 = 1
        setsockopt(cfd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var sa = sockaddr_in()
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = ctrlPort.bigEndian
        sa.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(cfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0, listen(cfd, 8) == 0 else {
            close(cfd)
            log("control port 127.0.0.1:\(ctrlPort) unavailable: \(String(cString: strerror(errno)))")
            return
        }
        log("control port listening on 127.0.0.1:\(ctrlPort)")
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(cfd, nil, nil)
                if c < 0 { continue }
                var nosig: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self.handleControlClient(c) }
            }
        }
    }

    private func handleControlClient(_ fd: Int32) {
        defer { close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return }
        let line = String(decoding: buf[0..<n], as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let t = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let cmd = t.first else { return }
        let reqId = t.count >= 2 ? t[1] : "1"
        let replyLine: String
        switch cmd {
        case "SCREENCAP_STATUS":
            let granted = CGPreflightScreenCaptureAccess()
            replyLine = "R \(reqId) \(granted ? "OK 1" : "OK 0")\n"
        case "SCREENCAP_REQUEST":
            let granted = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
            replyLine = "R \(reqId) \(granted ? "OK 1" : "OK 0")\n"
        case "PING":
            replyLine = "PONG\n"
        default:
            replyLine = "R \(reqId) ERR unsupported\n"
        }
        let bytes = Array(replyLine.utf8)
        _ = bytes.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    }

    func readLoop(_ fd: Int32, _ gen: Int) {
        var buf = [UInt8](repeating: 0, count: 65536)
        var inbuf = Data()
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            inbuf.append(buf, count: n)
            while let nl = inbuf.firstIndex(of: 0x0A) {
                let line = String(decoding: inbuf[inbuf.startIndex..<nl], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                inbuf.removeSubrange(inbuf.startIndex...nl)
                if !line.isEmpty { queue.async { if self.clientGen == gen { self.handle(line) } } }
            }
        }
        close(fd)
        queue.async {
            if self.clientGen == gen && self.clientFD == fd {
                log("client gone")
                self.clientFD = -1
                self.dropClientState()
            }
        }
    }

    func dropClientState() {
        wantScan = false
        if central.isScanning { central.stopScan() }
        for (_, p) in peripherals where p.state != .disconnected { central.cancelPeripheralConnection(p) }
        pendingConnect.removeAll(); pendingRead.removeAll(); pendingWrite.removeAll(); pendingNotify.removeAll()
    }

    func send(_ line: String) {   // on `queue`
        if verbose && !line.hasPrefix("ADV") { log("-> \(line)") }
        guard clientFD >= 0 else { return }
        let bytes = Array((line + "\n").utf8)
        var off = 0
        while off < bytes.count {
            let n = bytes[off...].withUnsafeBufferPointer { write(clientFD, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            off += n
        }
    }

    func reply(_ req: String, _ rest: String) {
        if !verbose && rest.hasPrefix("ERR") { log("-> R \(req) \(rest)") }
        send("R \(req) \(rest)")
    }

    // notifications per characteristic since the last summary (logged every 10 s while any arrive)
    var valCounts: [String: Int] = [:]
    var lastPower: Int? = nil   // from Cycling Power Measurement (0x2A63), for the summary line
    var lastSummary = Date()

    func countValue(_ k: String, _ v: Data) {
        valCounts[k, default: 0] += 1
        if k.hasSuffix("00002a63-0000-1000-8000-00805f9b34fb"), v.count >= 4 {
            lastPower = Int(Int16(bitPattern: UInt16(v[v.startIndex + 2]) | UInt16(v[v.startIndex + 3]) << 8))
        }
        let now = Date()
        if now.timeIntervalSince(lastSummary) >= 10 {
            let secs = now.timeIntervalSince(lastSummary)
            log("notifications in \(Int(secs)) s: " + valCounts.sorted { $0.key < $1.key }.map { "\($0.key.split(separator: " ").last ?? "")=\($0.value)" }.joined(separator: " ") + (lastPower.map { " power=\($0)W" } ?? ""))
            valCounts.removeAll()
            lastSummary = now
        }
    }

    // MARK: commands

    func handle(_ line: String) {
        if verbose || !(line.hasPrefix("SCAN") || line.hasPrefix("PING")) { log("<- \(line)") }
        let t = line.split(separator: " ").map(String.init)
        guard let cmd = t.first else { return }
        func peripheral(_ i: Int) -> (UInt64, CBPeripheral)? {
            guard t.count > i, let a = UInt64(t[i], radix: 16), let p = peripherals[a] else { return nil }
            return (a, p)
        }
        switch cmd {
        case "SCAN":
            wantScan = t.count > 1 && t[1] == "1"
            updateScan()
        case "CONNECT":
            guard t.count >= 3 else { return }
            guard let (a, p) = peripheral(2) else { reply(t[1], "ERR unknown-device"); return }
            if connected.contains(a) && p.state == .connected { reply(t[1], "OK"); return }
            pendingConnect[a, default: []].append(t[1])
            if p.state == .disconnected { central.connect(p, options: nil) }
        case "DISCONNECT":
            if let (_, p) = peripheral(1) { central.cancelPeripheralConnection(p) }
        case "SERVICES":
            guard t.count >= 3 else { return }
            guard let (_, p) = peripheral(2) else { reply(t[1], "ERR unknown-device"); return }
            reply(t[1], (["OK"] + (p.services ?? []).map { fullUUID($0.uuid) }).joined(separator: " "))
        case "CHARS":
            guard t.count >= 4 else { return }
            guard let (_, p) = peripheral(2), let s = service(p, t[3]) else { reply(t[1], "ERR unknown-service"); return }
            reply(t[1], (["OK"] + (s.characteristics ?? []).map { "\(fullUUID($0.uuid)):\($0.properties.rawValue)" }).joined(separator: " "))
        case "READ":
            guard t.count >= 5 else { return }
            guard let (a, p) = peripheral(2), let c = characteristic(p, t[3], t[4]) else { reply(t[1], "ERR unknown-characteristic"); return }
            pendingRead[key(a, c), default: []].append(t[1])
            p.readValue(for: c)
        case "WRITE":
            guard t.count >= 7 else { return }
            guard let (a, p) = peripheral(2), let c = characteristic(p, t[3], t[4]) else { reply(t[1], "ERR unknown-characteristic"); return }
            guard let data = Data(hex: t[6] == "-" ? "" : t[6]) else { reply(t[1], "ERR bad-hex"); return }
            if t[5] == "1" {
                pendingWrite[key(a, c), default: []].append(t[1])
                p.writeValue(data, for: c, type: .withResponse)
            } else {
                p.writeValue(data, for: c, type: .withoutResponse)
                reply(t[1], "OK")
            }
        case "NOTIFY":
            guard t.count >= 6 else { return }
            guard let (a, p) = peripheral(2), let c = characteristic(p, t[3], t[4]) else { reply(t[1], "ERR unknown-characteristic"); return }
            let on = t[5] == "1"
            if c.isNotifying == on { reply(t[1], "OK"); return }
            pendingNotify[key(a, c), default: []].append(t[1])
            p.setNotifyValue(on, for: c)
        case "SCREENCAP_STATUS":
            guard t.count >= 2 else { return }
            let granted = CGPreflightScreenCaptureAccess()
            reply(t[1], granted ? "OK 1" : "OK 0")
        case "SCREENCAP_REQUEST":
            guard t.count >= 2 else { return }
            let granted = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
            reply(t[1], granted ? "OK 1" : "OK 0")
        case "SCREENSHOT":
            guard t.count >= 3 else { return }
            guard let pathData = Data(hex: t[2]),
                  let rawPath = String(data: pathData, encoding: .utf8),
                  !rawPath.isEmpty
            else {
                reply(t[1], "ERR bad-path")
                return
            }
            let reqId = t[1]
            let outputPath = Self.resolveWineOrPosixPath(rawPath)
            Task.detached { [weak self] in
                do {
                    try await Self.captureMainDisplayJPEG(to: outputPath)
                    self?.queue.async { self?.reply(reqId, "OK") }
                } catch {
                    let msg = error.localizedDescription.replacingOccurrences(of: " ", with: "_")
                    log("screenshot failed (\(outputPath)): \(error.localizedDescription)")
                    self?.queue.async { self?.reply(reqId, "ERR \(msg)") }
                }
            }
        case "PING":
            send("PONG")
        default:
            log("unknown command: \(line)")
        }
    }

    private static func resolveWineOrPosixPath(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        if normalized.count >= 2, normalized[normalized.index(normalized.startIndex, offsetBy: 1)] == ":" {
            let drive = String(normalized.prefix(1)).lowercased()
            let rest = String(normalized.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if drive == "z" {
                return "/" + rest
            }
            let prefix = ProcessInfo.processInfo.environment["HUB_PREFIX"] ?? "/Volumes/ExT2/GameHub/Prefix"
            return "\(prefix)/dosdevices/\(drive):/\(rest)"
        }
        return normalized
    }

    private static func captureMainDisplayJPEG(to outputPath: String) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(
                domain: "ble-bridge",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "screen-capture-permission-required"]
            )
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "ble-bridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "no-active-display"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.showsCursor = false
        config.capturesAudio = false

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

        let url = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "ble-bridge", code: 3, userInfo: [NSLocalizedDescriptionKey: "jpeg-dest-failed"])
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ble-bridge", code: 4, userInfo: [NSLocalizedDescriptionKey: "jpeg-write-failed"])
        }
        log("saved screenshot \(display.width)x\(display.height) -> \(outputPath)")
    }

    func service(_ p: CBPeripheral, _ uuid: String) -> CBService? {
        p.services?.first { fullUUID($0.uuid) == uuid.lowercased() }
    }

    func characteristic(_ p: CBPeripheral, _ svc: String, _ chr: String) -> CBCharacteristic? {
        service(p, svc)?.characteristics?.first { fullUUID($0.uuid) == chr.lowercased() }
    }

    func key(_ a: UInt64, _ c: CBCharacteristic) -> String {
        "\(addrString(a)) \(c.service.map { fullUUID($0.uuid) } ?? "-") \(fullUUID(c.uuid))"
    }

    func addr(_ p: CBPeripheral) -> UInt64 { address(of: p.identifier) }

    func updateScan() {
        guard central.state == .poweredOn else { return }
        if wantScan && !central.isScanning {
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            log("scanning")
        } else if !wantScan && central.isScanning {
            central.stopScan()
            log("scan stopped")
        }
    }

    func stateName(_ s: CBManagerState) -> String {
        switch s {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        log("bluetooth: \(stateName(c.state))")
        send("STATE \(stateName(c.state))")
        updateScan()
    }

    var lastAdv: [UInt64: Date] = [:]

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let a = addr(p)
        if peripherals[a] == nil { log("found \(p.name ?? "?") as \(addrString(a))") }
        peripherals[a] = p
        let now = Date()
        if let last = lastAdv[a], now.timeIntervalSince(last) < 1.0 { return }   // at most one ADV per device per second
        lastAdv[a] = now
        let name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name
        let svcs = ((ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []).map(fullUUID)
        var mfg = "-"
        if let m = ad[CBAdvertisementDataManufacturerDataKey] as? Data, m.count >= 2 {
            let cid = UInt16(m[m.startIndex]) | UInt16(m[m.startIndex + 1]) << 8
            mfg = "\(cid)=\(m.dropFirst(2).hex)"
        }
        let nameHex = name.map { Data($0.utf8).hex } ?? ""
        send("ADV \(addrString(a)) \(rssi) \(nameHex.isEmpty ? "-" : nameHex) \(svcs.isEmpty ? "-" : svcs.joined(separator: ",")) \(mfg)")
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        let a = addr(p)
        log("connected \(p.name ?? "?") \(addrString(a)); discovering services")
        p.delegate = self
        p.discoverServices(nil)
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        let a = addr(p)
        log("connect failed \(addrString(a)): \(error?.localizedDescription ?? "?")")
        for r in pendingConnect.removeValue(forKey: a) ?? [] { reply(r, "ERR connect-failed") }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        let a = addr(p)
        log("disconnected \(addrString(a)) \(error?.localizedDescription ?? "")")
        for r in pendingConnect.removeValue(forKey: a) ?? [] { reply(r, "ERR disconnected") }
        let prefix = addrString(a) + " "
        for dict in [\Bridge.pendingRead, \Bridge.pendingWrite, \Bridge.pendingNotify] {
            for k in self[keyPath: dict].keys where k.hasPrefix(prefix) {
                for r in self[keyPath: dict].removeValue(forKey: k) ?? [] { reply(r, "ERR disconnected") }
            }
        }
        if connected.remove(a) != nil { send("CONN \(addrString(a)) 0") }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let a = addr(p)
        let services = p.services ?? []
        if let error { log("service discovery failed \(addrString(a)): \(error.localizedDescription)") }
        discoveryLeft[a] = services.count
        if services.isEmpty { finishDiscovery(p) }
        for s in services { p.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let a = addr(p)
        log("  service \(fullUUID(s.uuid)): \((s.characteristics ?? []).map { "\(fullUUID($0.uuid)):\($0.properties.rawValue)" }.joined(separator: " "))")
        discoveryLeft[a, default: 1] -= 1
        if discoveryLeft[a, default: 0] <= 0 { finishDiscovery(p) }
    }

    func finishDiscovery(_ p: CBPeripheral) {
        let a = addr(p)
        discoveryLeft[a] = nil
        if !connected.contains(a) {
            connected.insert(a)
            send("CONN \(addrString(a)) 1")
        }
        for r in pendingConnect.removeValue(forKey: a) ?? [] { reply(r, "OK") }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        let a = addr(p)
        let k = key(a, c)
        if var reqs = pendingRead[k], !reqs.isEmpty {
            let r = reqs.removeFirst()
            pendingRead[k] = reqs.isEmpty ? nil : reqs
            reply(r, error == nil ? "OK \(c.value?.hex ?? "")" : "ERR \(error!.localizedDescription.replacingOccurrences(of: " ", with: "_"))")
            if !c.isNotifying { return }
        }
        guard error == nil, let v = c.value else { return }
        countValue(k, v)
        send("VAL \(k) \(v.hex)")
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        let k = key(addr(p), c)
        guard var reqs = pendingWrite[k], !reqs.isEmpty else { return }
        let r = reqs.removeFirst()
        pendingWrite[k] = reqs.isEmpty ? nil : reqs
        reply(r, error == nil ? "OK" : "ERR \(error!.localizedDescription.replacingOccurrences(of: " ", with: "_"))")
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        let k = key(addr(p), c)
        for r in pendingNotify.removeValue(forKey: k) ?? [] {
            reply(r, error == nil ? "OK" : "ERR \(error!.localizedDescription.replacingOccurrences(of: " ", with: "_"))")
        }
    }
}

setvbuf(stdout, nil, _IOLBF, 0)
let bridge = Bridge()
bridge.start()
signal(SIGTERM) { _ in exit(0) }
signal(SIGINT) { _ in exit(0) }
dispatchMain()
