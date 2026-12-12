# Remote App Screen Control QA

Use this guide against one integrated Mac and iPhone candidate. It verifies the Near But Far app screen only; it does not test or claim to lock or unlock the macOS account. Run the remote cases with a physical iPhone. A simulator build can check compilation and layout, but cannot establish the required physical Bluetooth and Tailscale path and does not count as remote app QA.

## Prerequisites

- A Mac running macOS 14 or later, with Xcode and its command line tools installed, `rustup` installed, and network access for the first Rust bridge build.
- A physical iPhone running iOS 17 or later, connected to the Mac for installation and debugging. Have a signing team configured in Xcode and grant the app Bluetooth and camera access when prompted.
- Tailscale installed and signed in on both devices to the same tailnet. Confirm the Mac and iPhone appear connected in Tailscale. Keep the Mac awake and Near But Far running during remote cases; remote control does not wake a sleeping Mac.
- The paired iPhone and Mac, with Bluetooth enabled and within Bluetooth range for pairing and BLE cases.
- For the failed-peer-authentication case, a second test-owned physical iPhone and a separate test Mac. Pair that phone to the separate Mac so it has a valid but different Mac identity; both test devices must be on the same tailnet as the primary Mac. The second phone must never be paired to the primary Mac.
- A quiet test window where you can allow the presence countdown to run without interrupting the test.

Do not use a production pairing or alter a person's existing pairing. Use devices and app data created for this QA run. The app stores paired identity keys in Keychain; removing the app may not remove those keys.

## Build and record the candidate

From the repository root:

```sh
Rust/NearButFarSession/build-xcframework.sh
xcodebuild build -project NearButFar.xcodeproj -scheme NearButFarMac -destination 'platform=macOS'
xcodebuild -showBuildSettings -project NearButFar.xcodeproj -scheme NearButFarMac -destination 'platform=macOS' | rg 'PRODUCT_BUNDLE_IDENTIFIER|MARKETING_VERSION|CURRENT_PROJECT_VERSION'
xcodebuild -showBuildSettings -project NearButFar.xcodeproj -scheme NearButFarPhone -destination 'generic/platform=iOS' | rg 'PRODUCT_BUNDLE_IDENTIFIER|MARKETING_VERSION|CURRENT_PROJECT_VERSION'
```

Open `NearButFar.xcodeproj` in Xcode. Select the `NearButFarMac` scheme and run it on this Mac. Select the `NearButFarPhone` scheme, select the connected physical iPhone as the run destination, set the signing team if prompted, and run the app on the phone. Repeat for the second physical iPhone for the authentication case. Do not use a simulator as a substitute for the physical remote path.

Before testing, record in the evidence notes:

1. Candidate Git commit (`git rev-parse HEAD`) and whether the working tree has changes (`git status --short`).
2. Xcode version (`xcodebuild -version`), selected scheme, build configuration, and build result for each device.
3. Mac and iPhone model and OS versions. Record the bundle identifier, marketing version, and build number from the `-showBuildSettings` commands for each scheme. Record the actual build/run result for each physical device separately.
4. The Mac's displayed Tailscale IPv4 address and fixed port, and confirmation that both Tailscale clients show connected to the same tailnet. Do not record account credentials, pairing QR contents, keys, or other secrets.

If the commit, source tree, or built app changes during the run, stop, identify the new candidate, and restart the guide from the beginning.

## Pair and configure

1. Launch Near But Far on both primary devices. In the Mac menu, open Settings and choose **Pair iPhone**. Scan the short-lived QR code with the primary iPhone, then approve the pairing on the Mac. Confirm the existing status UI reports the paired/connected phone.
2. In Mac Settings, confirm Remote Control starts disabled. Enable it. Confirm the setting reports availability and displays the Mac Tailscale IPv4 endpoint on port `52743`. If the address is absent or ambiguous, stop: the listener must remain unavailable and must not use another interface.
3. In the primary iPhone's existing Status Details surface, enter the Mac's displayed Tailscale IPv4 address and port `52743`. Save it, leave the screen, return, and confirm the endpoint is still present. Force-quit the iPhone app, relaunch it, open Status Details, and confirm the endpoint is still present. The endpoint must contain only address and port, with no credentials.
4. Confirm the primary iPhone remains connected over Bluetooth and the signal line shows the Bluetooth RSSI while BLE is the active control path. Open Status Details and confirm its signal row shows the BLE RSSI as the active route.

## Visible app flows

Record each result and the visible status/action text. When an expected state is unavailable, the app must not present a prior state as current or show an action as confirmed.

1. **BLE preference:** Keep both links available: the primary phone is paired and connected over BLE, and Mac Remote Control is enabled with Tailscale connected. On the iPhone status screen, use the existing app-screen action once. Confirm the signal line shows the BLE RSSI (for example, `-67 dBm`), not `Tailscale`; the Mac app screen changes to the requested active/inactive state and the phone shows that Mac-reported state. Confirm there is one existing action and no extra route badge.
2. **Remote activation and dismissal:** Disable or disconnect Bluetooth on the primary iPhone while leaving Tailscale connected, the Mac awake, and both apps running. Return to the foreground status screen. Confirm the phone connects to the saved endpoint and the signal line reads exactly `Tailscale`. Use the existing action to activate the Near But Far Mac app screen; confirm it appears and the phone reports active. Use the action again to dismiss it; confirm the app screen disappears and the phone reports inactive. This is app-screen dismissal, not macOS account unlock.
   Open Status Details while remote control is active. Confirm its signal row reads exactly `Tailscale` and shows no BLE RSSI value from an earlier connection. Restore Bluetooth and verify the signal row returns to BLE RSSI when the authenticated BLE session is the active control path.
3. **Fresh state after reconnect:** While the phone is using remote control, interrupt its Tailscale connection or stop Near But Far on the Mac. Confirm the phone reports unavailable and does not treat a tap or send as success. Restore Tailscale or relaunch the Mac app. Return to the foreground status screen and wait for the new connection's Mac state snapshot. Confirm the action stays unavailable until that fresh state appears, then reflects the Mac's actual state. Confirm no command sent while disconnected is replayed.
4. **Drop immediately after send:** With remote control active and the phone reporting the current Mac state, tap the existing app-screen action to send an activate or dismiss command. Immediately interrupt the Tailscale path before the phone can receive confirmation. Confirm the phone shows unavailable or unconfirmed and does not show the requested change as confirmed from the send alone. While disconnected, change the Mac app-screen state locally using the Mac's normal app controls. Restore the Tailscale path and wait for the fresh state snapshot. Confirm the phone now displays the Mac's locally changed state and no command from the dropped connection was replayed.
5. **Unavailable and wrong endpoint:** With the Mac listener enabled, change the saved phone endpoint to an incorrect Tailscale IPv4 address (keep port `52743`). Return to the status screen. Confirm the Mac is shown unavailable, retry is possible, and no app-screen action is confirmed. Restore the exact endpoint displayed by Mac Settings and confirm the connection can recover. Separately, disable Remote Control on the Mac and confirm the phone reports unavailable; re-enable it after the observation.
6. **Failed peer authentication:** An entirely unpaired phone cannot start the reconnect flow, so use the second test-owned phone already paired to the separate test Mac with its different Mac identity. On that phone, disable Bluetooth so BLE is unavailable, while keeping Tailscale connected to the same tailnet. Enter the primary Mac's correct Tailscale endpoint and attempt the status screen connection. First confirm TCP reachability independently: the TCP connection reaches the primary Mac's endpoint. Then confirm the subsequent Noise peer-authentication step rejects the different paired identity, the app reports that the paired Mac could not be authenticated, and no app-screen command takes effect. This distinguishes a reachable TCP endpoint from rejection of the phone's Noise identity. Do not pair the second phone to the primary Mac. Confirm the primary paired phone still works afterward.
7. **Independent BLE presence countdown:** Re-enable Bluetooth on the primary phone and restore its authenticated BLE connection. In Mac Settings, enable presence monitoring and note its current countdown duration. Cause the paired phone to leave Bluetooth range or disconnect BLE while keeping the Mac app, Mac Tailscale, and phone Tailscale connected. Observe the Mac's visible away countdown and let it expire. Confirm the Mac app screen activates according to presence monitoring while the phone's remote session remains available. Use remote control to dismiss the app screen. Confirm that dismissing it does not stop or reset BLE presence monitoring or convert the presence countdown into remote state. Restore BLE range/connection and confirm the existing presence UI recovers.

## Evidence and cleanup

Store notes and any non-sensitive UI evidence under:

```text
$TMPDIR/near-but-far-remote-control-qa/<candidate-commit>/
```

Create this directory manually if needed. Keep evidence limited to candidate identity, versions, steps/results, and UI states. Do not capture QR codes, credentials, pairing material, private keys, or unrelated personal information. Do not put evidence in the repository or commit it.

When finished, disable Remote Control and presence monitoring, restore the phone's original Bluetooth and Tailscale settings, and quit the test app. Remove only the QA evidence directory and test-owned app data or pairing records created for this run, using the apps' normal controls where available. Do not remove existing Keychain entries, existing pairings, unrelated Tailscale configuration, or any data not created for this run. If test-owned Keychain identity cannot be distinguished safely from existing data, leave it intact and record that cleanup limitation.

## Execution boundary

This guide requires the integrated Mac listener, Mac Settings controls, iPhone endpoint editor/client, and remote state handling to exist. Before those changes are integrated, build and launch instructions can be prepared, but the visible remote flows cannot be executed or counted as passed. Simulator builds and unit tests do not replace this physical-device run.
