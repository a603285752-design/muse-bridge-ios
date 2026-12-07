# Muse Bridge for iOS

A BLE peripheral relay that lets the **musegadget host** pair with another
phone's Muse app, using an iPhone as the Bluetooth "mouth" — the iOS twin of
the existing Android Muse Bridge app.

Why it exists: the gadget host for agent D runs inside iSH on the iPhone.
iSH cannot touch Bluetooth, and iOS gives an app no BLE peripheral API that a
shell process could borrow. This app is that missing piece: it advertises the
gadget GATT service and relays bytes between the BLE central (the other
phone's Muse app) and the host, over a small TCP/JSON protocol — exactly the
protocol the Android bridge already speaks, so the host side
(`android_ble.py`) is used **unmodified**.

Bluetooth is only needed for the few minutes of pairing. After pairing, the
host and the Muse app talk through the cloud relay (`sdk_token` +
`pairing.json` in the host's state directory), so this app does not need to
stay alive afterwards.

## How it fits together

```
 other phone                 iPhone 13                        iPhone 13
┌─────────────┐   BLE      ┌──────────────────┐  TCP :47820  ┌──────────────┐
│  Muse app   │ ◄────────► │  Muse Bridge app │ ◄──────────► │ iSH: musegadget
│  (central)  │  GATT      │  (this project)  │  JSON lines  │ host (pair)  │
└─────────────┘            └──────────────────┘              └──────────────┘
                             CBPeripheralManager               android_ble.py
```

* The host connects **to** the app: `MUSE_BRIDGE_HOST` = the iPhone's Wi-Fi
  IP (shown in the app UI), `MUSE_BRIDGE_PORT` = 47820. The app listens on
  all interfaces because an iOS app's loopback is not reachable from another
  process; the Android build could listen on `127.0.0.1` because host and app
  shared the phone through Termux/adb forwarding.
* One host connection at a time; a new connection replaces the old one.
* The app is a dumb relay: it does not parse gadget frames, only moves bytes
  and connection events.

## Protocol mapping

One JSON object per line, UTF-8, `\n`-terminated — byte-for-byte the Android
bridge protocol (source of truth: `android_ble.py`, the host side).

### Host → Bridge (ops)

| Op | Fields | App behaviour |
|---|---|---|
| `start` | `name` | Publish the GATT service (once) and start advertising with this local name. Replies `started` once iOS confirms the advertisement is live, or `error`. |
| `notify` | `data` (base64) | Store as the TX value and send it as a BLE notification to subscribed centrals. Queued and retried if CoreBluetooth's transmit queue is full. |
| `disconnect` | — | Best effort on iOS: stop advertising and clear local central state. See *Platform caveats*. |
| `stop` | — | Stop advertising. The TCP listener stays up for the next `start`. |

### Bridge → Host (events)

| Event | Fields | When |
|---|---|---|
| `started` | — | Advertising is live. |
| `connected` | — | First sign of a central: it subscribed to TX, wrote RX, or read TX. |
| `disconnected` | — | The last subscribed central unsubscribed from TX (iOS peripheral has no true disconnect callback — see caveats), or a `disconnect` op was processed. |
| `write` | `data` (base64), `mtu` | A central wrote a packet to RX. `mtu` = the central's `maximumUpdateValueLength + 3`, mirroring the MTU BlueZ attaches to writes in the stock server. |
| `mtu` | `mtu` | Sent when a central subscribes and its MTU becomes known. The host starts from a default MTU of 23 and chunks at `min(mtu - 3, 160)` bytes, so an early, small MTU is safe. |
| `error` | `msg` | Fatal bridge error (e.g. Bluetooth off / permission denied / advertising failure). The host logs it and stops. |

### GATT layout

Identical to the stock musegadget `ble_server.py` (BlueZ) and the Android
bridge (UUIDs verified against the shipped Android APK):

| Object | UUID | Properties / flags |
|---|---|---|
| Service | `7fdd3d1c-38ea-46cf-8b46-314ecf5f240c` | primary |
| RX characteristic | `4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01` | write, write-without-response (central → host) |
| TX characteristic | `d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c` | read, notify (host → central); a read returns the last notified packet |

Advertisement contents:

* Local name: the `name` from the host's `start` op (e.g. `MuseGadgetXXXXXX`)
* Service UUIDs: the gadget service UUID above
* Manufacturer data: company id `0xFFFF` with payload `[0x00]` — the same
  "not paired" flag byte the stock BlueZ advertisement carries.

## Files

```
MuseBridge.xcodeproj/            hand-written project (no XcodeGen needed)
MuseBridge/
  App/MuseBridgeApp.swift        @main, keeps the screen awake
  App/ContentView.swift          minimal status UI (incl. the Wi-Fi IP)
  Bridge/BridgeCoordinator.swift op/event glue + UI state
  Bridge/BridgeServer.swift      NWListener TCP server, JSON lines
  Bridge/BLEPeripheral.swift     CBPeripheralManager GATT peripheral
  Info.plist                     bluetooth-peripheral background mode,
                                 Bluetooth + Local Network usage strings
.github/workflows/build.yml      builds the unsigned .ipa on a macOS runner
```

No third-party dependencies; Swift + SwiftUI + CoreBluetooth + Network only.
Deployment target iOS 17.

## Building the unsigned IPA

Push this directory to a GitHub repository (or run the workflow manually):
**Actions → Build unsigned IPA** produces `MuseBridge-unsigned.ipa` as a
build artifact. The workflow runs plain `xcodebuild` on a stock `macos-14`
runner with `CODE_SIGNING_ALLOWED=NO`, then zips the `.app` into
`Payload/` — no certificates, no provisioning, no Mac required locally.

Local equivalent (on any Mac with Xcode 15+):

```sh
xcodebuild build -project MuseBridge.xcodeproj -scheme MuseBridge \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath /tmp/DD \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
mkdir Payload && cp -R /tmp/DD/Build/Products/Release-iphoneos/MuseBridge.app Payload/
zip -qry MuseBridge-unsigned.ipa Payload
```

## Installing with SideInstaller

1. Download `MuseBridge-unsigned.ipa` from the GitHub Actions artifact.
2. In **SideInstaller**, pick the IPA and install it — it is signed with your
   own Apple ID at install time (free-account rules apply: 7-day expiry,
   3-app limit; that is fine, the bridge is only needed during pairing).
3. On the iPhone: Settings → General → VPN & Device Management → trust your
   developer certificate if prompted.
4. Open **Muse Bridge** once and allow the **Bluetooth** and **Local
   Network** prompts. Note the **Wi-Fi IP** shown on screen.

## Pairing runbook

1. iPhone and the other phone on the same Wi-Fi; open **Muse Bridge** on the
   iPhone and leave it in the foreground.
2. In iSH, run the existing pair launcher with the bridge address set, e.g.
   `MUSE_BRIDGE_HOST=<Wi-Fi IP from the app>` plus the usual
   `MUSEGADGET_STATE_DIR` / `MUSEGADGET_SOCKET` for agent D, then
   `python3 /root/gadget-d/pair-d.py` (`musegadget pair`, default 600 s
   window). `android_ble.py` needs no changes.
3. On the other phone, open the Muse app's gadget pairing flow; it scans for
   the advertised name, connects, and the user confirms the pairing there.
4. Success = `pairing.json` appears in the host's state directory. From then
   on the gadget runs over the cloud relay; this app can be closed (and may
   expire) without affecting the paired gadget.

## Platform caveats (iOS vs the Android/BlueZ bridges)

* **Foreground during pairing.** iOS throttles and anonymises background
  advertisements: in the background the local name is dropped and the service
  UUID moves to the overflow area, where Android centrals generally cannot
  see it. The `bluetooth-peripheral` background mode is declared, but the
  supported flow is: app in the foreground, screen on (the app disables the
  idle timer).
* **GAP name.** The stock server also sets the adapter alias because "the
  phone reads the GAP name as well as the advertised one". iOS does not let
  an app change the device's GAP name; the advertised local name is the only
  name available.
* **Advertisement size.** A 128-bit service UUID + a 16-character name +
  manufacturer data exceeds one legacy 31-byte advertisement packet; iOS
  places the local name in the scan response, which active scanners (the
  Muse app included, on Android) read. This is the platform's standard
  behaviour, but see *Unverified* below.
* **No forced disconnect.** A `CBPeripheralManager` cannot drop a central's
  connection (there is no peripheral-side equivalent of
  `cancelPeripheralConnection`). The `disconnect` op therefore only stops
  advertising; the central leaves on its own — in the pairing flow the Muse
  app disconnects once the handshake completes.
* **Disconnect detection is approximate.** iOS peripherals get no
  "central disconnected" callback. The bridge reports `disconnected` when
  the last central unsubscribes from TX, which is how centrals normally end
  a session; a central that vanishes silently (out of range, Bluetooth off)
  is only noticed when the host next fails to matter — harmless for pairing.
* **MTU reporting.** iOS does not expose the negotiated ATT MTU to a
  peripheral; the bridge reports `central.maximumUpdateValueLength + 3`,
  which is the same payload capacity the MTU governs, and is what the host's
  framing actually consumes.

## Unverified

This project was written without a Mac: **nothing here has been compiled or
run yet.** Specifically unverified:

* That `xcodebuild` accepts the hand-written `project.pbxproj` as-is
  (structure and IDs were hand-checked; first CI run is the real test).
* Swift compilation of the five sources (self-reviewed only).
* Whether the Muse app's scanner picks up the iOS advertisement (name in
  scan response) and completes a pairing end to end.
* The exact behaviour of the `disconnect` best-effort path with a live
  central connected.
