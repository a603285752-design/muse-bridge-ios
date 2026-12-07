import CoreBluetooth
import Foundation

/// BLE peripheral side of the Muse Bridge.
///
/// Mirrors the GATT layout of the stock musegadget `ble_server.py` (BlueZ) and
/// of the Android Muse Bridge app:
///
///   Service  7fdd3d1c-38ea-46cf-8b46-314ecf5f240c
///   RX char  4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01  write / write-without-response
///            (central -> gadget host; every write request is one packet)
///   TX char  d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c  read / notify
///            (gadget host -> central; a read returns the last notified packet)
///
/// The advertisement carries the local name handed over by the host, the
/// service UUID, and manufacturer data for company id 0xFFFF with payload
/// [0x00] — the "not paired yet" flag byte the stock server advertises.
///
/// All delegate callbacks arrive on the main queue (the peripheral manager is
/// created with it), so no extra synchronisation is needed.
final class BLEPeripheral: NSObject {
    static let serviceUUID = CBUUID(string: "7fdd3d1c-38ea-46cf-8b46-314ecf5f240c")
    static let rxUUID = CBUUID(string: "4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01")
    static let txUUID = CBUUID(string: "d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c")

    // MARK: Callbacks (wired up by BridgeCoordinator)

    /// Advertising started (`error == nil`) or failed to start.
    var onStarted: ((Error?) -> Void)?
    /// A central wrote a packet to RX. `attMTU` mirrors the value BlueZ hands
    /// to the stock server with each write (payload capacity + 3).
    var onWrite: ((Data, Int) -> Void)?
    /// First sign of life from a central (subscribe / write / read).
    var onConnected: (() -> Void)?
    /// The last subscribed central unsubscribed from TX.
    var onDisconnected: (() -> Void)?
    /// A central's usable ATT MTU became known (on subscribe).
    var onMTU: ((Int) -> Void)?
    /// Human-readable Bluetooth state for the UI.
    var onStateChange: ((String) -> Void)?

    // MARK: State

    private var manager: CBPeripheralManager!
    private var service: CBMutableService!
    private var txCharacteristic: CBMutableCharacteristic!
    private var serviceAdded = false
    private var pendingName: String?
    private(set) var isAdvertising = false
    private var subscribedCentrals: [UUID: CBCentral] = [:]
    private var connectedAnnounced = false
    /// Last packet handed to `sendNotify`, served back on TX reads.
    private var txValue = Data()
    /// Notifications that did not fit the transmit queue yet.
    private var notifyBacklog: [Data] = []

    override init() {
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: .main)
    }

    // MARK: Public API (call on the main queue)

    /// Begin advertising under `name`. If Bluetooth is not ready yet the
    /// request is remembered and honoured once it is.
    func startAdvertising(name: String) {
        pendingName = name
        guard manager.state == .poweredOn else {
            switch manager.state {
            case .poweredOff:
                onStarted?(BridgeError.bluetoothOff)
            case .unauthorized:
                onStarted?(BridgeError.bluetoothUnauthorized)
            case .unsupported:
                onStarted?(BridgeError.bluetoothUnsupported)
            default:
                break // .unknown / .resetting: DidUpdateState will retry.
            }
            return
        }
        if serviceAdded {
            beginAdvertising(name: name)
        }
        // Otherwise DidAddService picks the pending name up.
    }

    func stopAdvertising() {
        pendingName = nil
        if manager.isAdvertising {
            manager.stopAdvertising()
        }
        isAdvertising = false
    }

    /// Best-effort equivalent of the Android bridge's disconnect op.
    ///
    /// CoreBluetooth gives a peripheral no way to drop a central's connection,
    /// so this stops advertising (no new centrals) and clears local state;
    /// an already-connected central leaves on its own — the Muse app does so
    /// once pairing finishes. See README "Platform caveats".
    func disconnectCentral() {
        stopAdvertising()
        subscribedCentrals.removeAll()
        notifyBacklog.removeAll()
        if connectedAnnounced {
            connectedAnnounced = false
            onDisconnected?()
        }
    }

    /// Queue one packet for notification on TX.
    func sendNotify(_ data: Data) {
        txValue = data
        guard !subscribedCentrals.isEmpty else { return }
        if !manager.updateValue(data, for: txCharacteristic, onSubscribedCentrals: nil) {
            notifyBacklog.append(data)
        }
    }

    // MARK: Internals

    private func buildService() {
        let rx = CBMutableCharacteristic(
            type: Self.rxUUID,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        txCharacteristic = CBMutableCharacteristic(
            type: Self.txUUID,
            properties: [.read, .notify],
            value: nil,
            permissions: [.readable]
        )
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [rx, txCharacteristic]
        self.service = service
        manager.add(service)
    }

    private func beginAdvertising(name: String) {
        // Manufacturer data: company id 0xFFFF (little-endian on the wire)
        // followed by the single flag byte 0x00, exactly as the stock
        // BlueZ advertisement does it.
        let manufacturerData = Data([0xFF, 0xFF, 0x00])
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: name,
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataManufacturerDataKey: manufacturerData,
        ])
    }

    private func markConnected(_ central: CBCentral) {
        if !connectedAnnounced {
            connectedAnnounced = true
            onConnected?()
        }
        _ = central
    }

    private func attMTU(for central: CBCentral) -> Int {
        // maximumUpdateValueLength is the largest notification payload the
        // central can receive; the ATT MTU the host protocol speaks in is
        // that payload plus the 3-byte ATT header.
        central.maximumUpdateValueLength + 3
    }
}

enum BridgeError: LocalizedError {
    case bluetoothOff
    case bluetoothUnauthorized
    case bluetoothUnsupported

    var errorDescription: String? {
        switch self {
        case .bluetoothOff: return "bluetooth is off"
        case .bluetoothUnauthorized: return "bluetooth permission denied"
        case .bluetoothUnsupported: return "this phone cannot advertise BLE"
        }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BLEPeripheral: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let text: String
        switch peripheral.state {
        case .poweredOn: text = "on"
        case .poweredOff: text = "off"
        case .unauthorized: text = "permission denied"
        case .unsupported: text = "unsupported"
        case .resetting: text = "resetting"
        case .unknown: text = "unknown"
        @unknown default: text = "unknown"
        }
        onStateChange?(text)
        guard peripheral.state == .poweredOn else { return }
        if !serviceAdded, service == nil {
            buildService()
        } else if let name = pendingName, serviceAdded, !isAdvertising {
            beginAdvertising(name: name)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            // Drop the service so a later power-on rebuilds and re-adds it.
            service = nil
            onStarted?(error)
            return
        }
        serviceAdded = true
        if let name = pendingName, !isAdvertising {
            beginAdvertising(name: name)
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        isAdvertising = (error == nil)
        onStarted?(error)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.txUUID else { return }
        subscribedCentrals[central.identifier] = central
        markConnected(central)
        onMTU?(attMTU(for: central))
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.txUUID else { return }
        subscribedCentrals.removeValue(forKey: central.identifier)
        if subscribedCentrals.isEmpty, connectedAnnounced {
            connectedAnnounced = false
            onDisconnected?()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager,
                           didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            defer { peripheral.respond(to: request, withResult: .success) }
            guard request.characteristic.uuid == Self.rxUUID else { continue }
            markConnected(request.central)
            // Packets are small (<= 163 bytes framed) and arrive as single
            // writes; forward each request's value as one packet, like the
            // BlueZ WriteValue handler does.
            if request.offset == 0, let value = request.value, !value.isEmpty {
                onWrite?(value, attMTU(for: request.central))
            }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager,
                           didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == Self.txUUID else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        markConnected(request.central)
        if request.offset > txValue.count {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = txValue.subdata(in: request.offset..<txValue.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        while !notifyBacklog.isEmpty {
            let next = notifyBacklog[0]
            guard manager.updateValue(next, for: txCharacteristic, onSubscribedCentrals: nil) else { return }
            notifyBacklog.removeFirst()
        }
    }
}
