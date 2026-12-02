# Near But Far

Near But Far pairs a Mac with an iPhone over Bluetooth. If the phone moves out of range or disconnects, the Mac can show a full-screen deterrent after a countdown. It does not lock macOS or read its lock state.

![Near But Far on Mac and iPhone](docs/near-but-far-project-card.png)

## Tech stack and targets

| Platform | Target OS | Stack |
| --- | --- | --- |
| macOS | macOS 14 | Swift, SwiftUI, AppKit, CoreBluetooth |
| iOS | iOS 17 | Swift, SwiftUI, UIKit, AVFoundation, CoreBluetooth |
| Shared | n/a | Rust C ABI, Snow 0.10.0 |

Trail of Bits validated eight fixes included in the Snow tag. The exact Snow release was not fully audited.

## How it works

- Pair the iPhone by scanning a short-lived QR code and approving the request on the Mac. Both devices keep their identity in Keychain storage.
- The Mac and iPhone exchange encrypted messages over Bluetooth. The Mac watches signal strength. You can set its threshold from `-90` to `-50 dBm`; the default is `-70 dBm`. A signal reading does not tell you the distance.
- When the signal stays below your threshold or the connection is lost, the Mac starts a countdown. It defaults to 60 seconds and can be set from 15 to 180 seconds. When it ends, the app shows its full-screen deterrent.
- The iPhone can activate or dismiss that screen. On the Mac, the screen card opens macOS authentication. The app never collects your password.

## Build and run

1. Install Xcode command line tools and `rustup` as described in the [bridge build guide](Rust/NearButFarSession/README.md). From the repository root, run `Rust/NearButFarSession/build-xcframework.sh`. The first run needs internet access to download Rust targets and dependencies.
2. Open `NearButFar.xcodeproj` in Xcode and run `NearButFarMac` on your Mac.
3. Run `NearButFarPhone` on your iPhone. Set a signing team and allow Bluetooth and camera access.
4. In the Mac menu, open Settings and choose **Pair iPhone**. Scan the QR code, then approve the request on the Mac.
5. Turn on presence monitoring from the Mac menu. Change the countdown in Settings if needed.

## Limits

The full-screen view is an app screen, not the macOS lock screen. The app cannot detect or change macOS's lock state. Other system or physical actions can dismiss the app screen. iOS may pause screen updates while the app is suspended.

The Rust and Xcode test suites pass, and the Mac and iPhone simulator targets build. Physical pairing, Bluetooth recovery, and background behavior still need device testing.

## License

Licensed under the [MIT License](LICENSE).
