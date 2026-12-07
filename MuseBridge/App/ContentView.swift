import SwiftUI

/// Deliberately minimal status screen: the bridge is driven entirely by the
/// gadget host over TCP; the human only needs to see that it is listening,
/// which name it advertises, and whether a central is connected.
struct ContentView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Muse Bridge")
                .font(.title2.bold())

            Group {
                row("TCP", coordinator.tcpStatus)
                row("Host", coordinator.hostConnected ? "connected" : "not connected")
                row("Bluetooth", coordinator.bluetoothStatus)
                row("Advertising", coordinator.advertisingName ?? "—")
                row("Central", coordinator.centralConnected ? "connected" : "—")
                row("Wi-Fi IP", coordinator.wifiIP ?? "—")
            }
            .font(.system(.body, design: .monospaced))

            Text("In iSH, point the gadget host at this phone:\nMUSE_BRIDGE_HOST = Wi-Fi IP above, port 47820.\nKeep this app in the foreground while pairing.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(coordinator.logLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .frame(width: 96, alignment: .leading)
                .foregroundStyle(.secondary)
            Text(value)
        }
    }
}
