import Foundation
import Network

/// TCP server half of the Muse Bridge.
///
/// Listens on port 47820 on all interfaces and speaks the same JSON-lines
/// protocol as the Android Muse Bridge app: one JSON object per line in each
/// direction. The musegadget host (via the stock `android_ble.py`) connects
/// here — on this build it uses the phone's LAN address, because iOS gives an
/// app no loopback-only side channel another process could reach.
///
/// Host -> bridge ops:  start / notify / disconnect / stop
/// Bridge -> host evs:  started / connected / disconnected / write / mtu / error
///
/// A single host connection is served at a time; a new connection replaces
/// the previous one (the host's `run()` owns one socket for its lifetime).
final class BridgeTCPServer {
    static let port: NWEndpoint.Port = 47820

    /// A decoded JSON object arrived from the host. Called on the server queue.
    var onMessage: (([String: Any]) -> Void)?
    /// The listening socket came up (`nil` error) or failed.
    var onListening: ((Error?) -> Void)?
    /// Host connected / disconnected. Called on the server queue.
    var onConnectionChange: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "app.muse.bridge.tcp")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var receiveBuffer = Data()

    func start() {
        guard listener == nil else { return }
        let listener: NWListener
        do {
            listener = try NWListener(using: .tcp, on: Self.port)
        } catch {
            onListening?(error)
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onListening?(nil)
            case .failed(let error):
                self?.onListening?(error)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] newConnection in
            self?.adopt(newConnection)
        }
        listener.start(queue: queue)
    }

    /// Send one JSON object to the host, newline-terminated.
    func send(_ object: [String: Any]) {
        queue.async { [weak self] in
            guard let self, let connection = self.connection,
                  connection.state == .ready,
                  let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            var line = data
            line.append(0x0A)
            connection.send(content: line, completion: .contentProcessed { _ in })
        }
    }

    // MARK: Internals (server queue)

    private func adopt(_ newConnection: NWConnection) {
        connection?.cancel()
        connection = newConnection
        receiveBuffer.removeAll()
        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === newConnection else { return }
            switch state {
            case .ready:
                self.onConnectionChange?(true)
                self.receiveNext(newConnection)
            case .cancelled, .failed:
                self.connection = nil
                self.onConnectionChange?(false)
            default:
                break
            }
        }
        newConnection.start(queue: queue)
    }

    private func receiveNext(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainLines()
            }
            if isComplete || error != nil {
                self.connection = nil
                self.onConnectionChange?(false)
                return
            }
            self.receiveNext(connection)
        }
    }

    private func drainLines() {
        while let newline = receiveBuffer.firstIndex(of: 0x0A) {
            let line = receiveBuffer.subdata(in: receiveBuffer.startIndex..<newline)
            receiveBuffer.removeSubrange(receiveBuffer.startIndex...newline)
            guard !line.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: line),
                  let dict = object as? [String: Any] else { continue }
            onMessage?(dict)
        }
    }
}
