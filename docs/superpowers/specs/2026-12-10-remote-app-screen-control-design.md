# Remote App Screen Control over Tailscale

**Status:** Design agreed in conversation on 2026-12-10; document review pending.

## Goal

Let the already-paired iPhone activate or dismiss Near But Far's app-owned Mac screen while the devices are away from Bluetooth range. Connect directly from the phone to the Mac's Tailscale IP and a fixed TCP port. Require Tailscale on both devices. Do not add a public service or cloud relay.

The feature controls only Near But Far's screen. It does not lock or unlock the macOS account.

## Current project context

Pairing uses a short-lived QR offer, approval on the Mac, and identity keys stored in Keychain. `PeerSession` supports authenticated reconnects using the pinned peer key and Noise. The existing app-screen command and state messages already exist. `MacPeripheral` and `PhoneCentral` carry complete session records over CoreBluetooth, while `BLEProtocol` fragments records for BLE characteristics.

The Mac coordinator owns app-screen policy and the overlay controller presents that state. A `PeerSession` instance owns one active link, so BLE presence and remote control need independent session instances while sharing the paired identity.

See `Sources/Shared/PeerSession.swift`, `Sources/Shared/BLEProtocol.swift`, `Sources/Mac/MacCoordinator.swift`, `Sources/Mac/MacPeripheral.swift`, and `Sources/iOS/PhoneCentral.swift`.

## Approaches considered

1. **Direct TCP over Tailscale (selected):** The phone connects to the Mac's tailnet IP and fixed port. Tailscale's WireGuard tunnel encrypts network traffic, so an HTTPS endpoint is unnecessary. The existing Noise-based paired identity authenticates the app session.
2. **HTTPS over Tailscale:** Familiar request/response interface, with certificate and server configuration on top of the encrypted tailnet path.
3. **Local Wi-Fi plus Tailscale fallback:** Adds local discovery and endpoint switching. It does not help when away from both the Mac's LAN and its tailnet.

## Selected design

### Mac listener and endpoint

- Add a Remote Control setting to the Mac app. It is off by default.
- When enabled and Tailscale is connected, run a TCP listener on one fixed port, bound only to the Mac's Tailscale address. Do not bind the listener to all interfaces.
- Show the current Tailscale IP and port in Mac Settings. The iPhone stores an editable endpoint for the paired Mac. If the Tailscale address changes, the user can update the saved endpoint.
- Stop accepting remote connections when Remote Control is disabled. If Tailscale is unavailable, the listener is unavailable.
- The Mac app must be running and the Mac awake. This feature does not wake a sleeping Mac.

### Authenticated TCP session

- A TCP connection starts a fresh `PeerSession` reconnect using the existing paired identity and pinned peer key. A remote session does not reuse the BLE session object.
- Add a TCP transport adapter on each platform. It must frame the stream into bounded complete session records before passing them to `PeerSession`, and length-prefix outbound records. Malformed or oversized records close the connection.
- When the authenticated remote session becomes ready, the Mac sends the current app-screen state on that link. It sends the resulting state to the requesting link after every activate or dismiss command, including when the command leaves state unchanged.
- When app-screen state changes from local authentication, automatic presence monitoring, BLE, or remote control, send the new state to every active authenticated session for the paired phone.
- The Tailscale tunnel encrypts traffic in transit. The app-level authenticated session remains mandatory; being able to reach the port from the tailnet does not authorize commands.
- The only remote commands in this release are the existing app-screen activate and dismiss commands. The Mac coordinator remains the authority for changing state.

### Phone interaction and state

- Keep the existing iPhone status screen and single app-screen action button. Add a saved, editable Tailscale IP-and-port endpoint for the paired Mac.
- Keep Bluetooth presence connected through its existing BLE session. When BLE is unavailable, open a TCP connection to the saved Tailscale endpoint on demand while the existing iPhone status screen is foregrounded. If both connections are available, prefer BLE for the existing nearby controls.
- Reuse the existing signal line as the active control-path indicator: show the Bluetooth RSSI (for example, `-67 dBm`) when the app-screen action uses BLE; show exactly `Tailscale` when the action uses the remote connection. Do not add a separate `Nearby · Bluetooth` or `Remote · Tailscale` label or another route badge. The Status Details signal row follows the same rule and does not show a stale RSSI as the active route.
- Show state reported by the Mac only. Use BLE while its authenticated session is available; otherwise use the remote session. If neither session is authenticated, display the state as unavailable rather than inferring it from an old response.
- Activate and dismiss are explicit, repeatable actions. Do not use a blind toggle command. After reconnect, wait for the Mac's fresh state snapshot before enabling another action.
- Existing local authentication on the Mac screen remains unchanged. A remote dismiss dismisses Near But Far's app screen; it does not unlock the macOS account.
- Bluetooth presence monitoring and its away countdown continue independently of remote control.

## Failure behavior

- **Remote Control disabled, Tailscale disconnected, Mac asleep, or app stopped:** The phone shows the Mac as unavailable. Do not queue commands for later.
- **Wrong endpoint or connection timeout:** Show an unavailable connection state and allow retry.
- **Peer authentication fails:** Close the connection, do not apply a command, and report that the paired Mac could not be authenticated.
- **Connection drops after sending a command:** Do not report success based on the send alone. Reconnect; the Mac sends a fresh state snapshot before the phone enables another action.
- **Malformed or oversized TCP record:** Close the remote connection without changing app-screen state.

## Security boundaries

- The Mac listener is opt-in and bound only to the Tailscale address.
- The paired identity and authenticated session are the authorization boundary for commands. Network reachability alone grants no app control.
- The remote protocol accepts only typed app-screen messages. It does not expose a shell, arbitrary process launch, or general RPC.
- Do not send credentials or pairing secrets as part of endpoint configuration. The endpoint contains only the Mac's Tailscale IP and port.
- Low Power Mode, sleep, screenshots, public internet listeners, and cloud relays are outside this release.

## Acceptance criteria

- With both devices connected to the same tailnet, an enabled Mac app accepts a fresh authenticated session from the paired iPhone at the configured IP and port.
- The paired iPhone can activate and dismiss the app screen remotely, and receives the Mac's current active/inactive state.
- The existing iPhone signal line shows an RSSI reading for BLE control and `Tailscale` for remote control. It does not show a separate transport badge or duplicate app-screen controls.
- Changes from automatic presence monitoring, BLE commands, remote commands, and local authentication are reflected over every active authenticated session.
- A client without the paired identity cannot change the app-screen state, even if it can reach the TCP port from the tailnet.
- Disabling Remote Control, disconnecting Tailscale, stopping the Mac app, or sleeping the Mac makes the phone show the Mac as unavailable.
- A connection loss never causes the phone to show an unconfirmed state or replay a queued command.
- Remote control continues to work independently of the BLE session, and enabling it does not alter existing Bluetooth presence monitoring.
- The TCP adapter rejects malformed and oversized records.

## Deferred follow-up

The Low Power Mode toggle is a separate follow-up design. It should set and report the desired state for both battery and power-adapter settings. The local `pmset` documentation says changing power settings requires root, so that feature needs a narrowly scoped, user-authorized helper. No privileged helper is part of this release.
