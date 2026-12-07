import Foundation

/// Glue between the TCP server and the BLE peripheral, plus the observable
/// state the UI shows.
///
/// Incoming host ops are dispatched to the main queue because the
/// CBPeripheralManager lives there; events produced by the peripheral are
/// handed straight to the TCP server (its `send` is queue-safe).
final class BridgeCoordinator: ObservableObject {
    @Published var tcpStatus = "starting…"
    @Published var hostConnected = false
    @Published var bluetoothStatus = "unknown"
    @Published var advertisingName: String?
    @Published var centralConnected = false
    @Published var wifiIP: String?
    @Published var logLines: [String] = []

    private let tcp = BridgeTCPServer()
    private let ble = BLEPeripheral()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        wifiIP = Self.wifiIPAddress()

        tcp.onListening = { [weak self] error in
            DispatchQueue.main.async {
                if let error {
                    self?.tcpStatus = "failed: \(error.localizedDescription)"
                    self?.log("tcp listen failed: \(error.localizedDescription)")
                } else {
                    self?.tcpStatus = "listening on port 47820"
                    self?.log("tcp listening on 47820")
                }
            }
        }
        tcp.onConnectionChange = { [weak self] connected in
            DispatchQueue.main.async {
                self?.hostConnected = connected
                self?.log(connected ? "host connected" : "host disconnected")
                if !connected {
                    // Host went away: do not keep advertising on its behalf.
                    self?.ble.stopAdvertising()
                    self?.advertisingName = nil
                }
            }
        }
        tcp.onMessage = { [weak self] message in
            DispatchQueue.main.async {
                self?.handleOp(message)
            }
        }

        ble.onStateChange = { [weak self] text in
            self?.bluetoothStatus = text
        }
        ble.onStarted = { [weak self] error in
            guard let self else { return }
            if let error {
                self.log("advertising failed: \(error.localizedDescription)")
                self.advertisingName = nil
                self.tcp.send(["ev": "error", "msg": error.localizedDescription])
            } else {
                self.log("advertising as \(self.advertisingName ?? "?")")
                self.tcp.send(["ev": "started"])
            }
        }
        ble.onWrite = { [weak self] data, mtu in
            self?.tcp.send([
                "ev": "write",
                "data": data.base64EncodedString(),
                "mtu": mtu,
            ])
        }
        ble.onMTU = { [weak self] mtu in
            self?.log("ATT MTU \(mtu)")
            self?.tcp.send(["ev": "mtu", "mtu": mtu])
        }
        ble.onConnected = { [weak self] in
            self?.centralConnected = true
            self?.log("central connected")
            self?.tcp.send(["ev": "connected"])
        }
        ble.onDisconnected = { [weak self] in
            self?.centralConnected = false
            self?.log("central disconnected")
            self?.tcp.send(["ev": "disconnected"])
        }

        tcp.start()
    }

    // MARK: Host ops (main queue)

    private func handleOp(_ message: [String: Any]) {
        guard let op = message["op"] as? String else { return }
        switch op {
        case "start":
            let name = (message["name"] as? String) ?? "MuseGadget"
            advertisingName = name
            log("op start: \(name)")
            ble.startAdvertising(name: name)
        case "notify":
            if let b64 = message["data"] as? String, let data = Data(base64Encoded: b64) {
                ble.sendNotify(data)
            }
        case "disconnect":
            log("op disconnect")
            ble.disconnectCentral()
        case "stop":
            log("op stop")
            advertisingName = nil
            ble.stopAdvertising()
        default:
            log("unknown op: \(op)")
        }
    }

    // MARK: Helpers

    private func log(_ line: String) {
        logLines.append(line)
        if logLines.count > 9 {
            logLines.removeFirst(logLines.count - 9)
        }
    }

    /// The phone's Wi-Fi IPv4 address — what the host puts in
    /// MUSE_BRIDGE_HOST. (iSH and this app share the phone, but the host
    /// reaches the listener through the LAN address.)
    static func wifiIPAddress() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            guard name == "en0" else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            address = String(cString: hostname)
        }
        return address
    }
}
