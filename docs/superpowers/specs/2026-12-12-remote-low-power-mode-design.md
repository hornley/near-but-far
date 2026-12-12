# Remote Mac Low Power Mode

**Status:** Design approved in conversation on 2026-12-12.

## Goal

Let the paired iPhone turn the Mac's Low Power Mode on or off while connected through the remote control introduced in [PR #28](https://github.com/hornley/near-but-far/pull/28). Each action sets the same requested value for both battery and power adapter. The phone reports what the Mac actually reads, not what the phone last requested.

## Dependency and scope

Build on the final implementation of PR #28. It is a draft at the time of this design; reconcile its final protocol and connection behavior before implementation. Its authenticated paired identity, opt-in Tailscale listener, BLE priority, and independent presence monitoring remain in force. The Mac must be awake and running the app. This feature does not wake it or queue requests.

## Authorization and Mac control

Offer an explicit one-time setup in the Mac app for remote Low Power Mode control. Explain that an administrator must approve installation of a narrowly scoped privileged helper. Report setup, approval, and helper availability clearly, and provide a way to disable the feature. Disabling it must prevent subsequent changes even if the helper remains installed; removal should follow the supported system lifecycle.

The helper accepts only a typed request to set Low Power Mode on or off for battery and power adapter. It must authenticate its local client as the genuine signed Mac app, enforce the operation at its own privilege boundary, and never accept arbitrary executables, arguments, shell commands, or power settings. Verify the supported helper registration, client authentication, signing and distribution requirements for this project's macOS 14 minimum before implementation; do not ship a weaker fallback if they cannot be met. Administrator credentials are never stored or sent to the phone.

The Mac reads each power-source setting independently. An action sets both to the requested value and then reads both back, including after an error. If one write fails, report the actual resulting values; do not claim success or silently restore an earlier value. External changes made in macOS must be reflected while a session is active and in the next fresh snapshot. Observe system changes where supported or refresh the settings while the control is visible; bound any polling and stop it when unnecessary.

## Phone and protocol

Extend the existing authenticated protocol with explicit set-on and set-off requests and a Mac-authoritative snapshot containing both settings and feature availability. Authorize remote messages only after the paired session is established, and update the remote command allowlist. Send a fresh snapshot after authentication, after each request, and after observed local changes. Publish updates to all eligible authenticated sessions, following PR #28's existing routing and BLE priority. The control is available over the active authenticated path; Tailscale is used when BLE is unavailable.

Present one Low Power Mode control on the phone. Show **On** when both settings are on, **Off** when both are off, and **Mixed** when they differ. A request from Mixed explicitly sets both settings to the user's chosen value. Show setup required, unavailable, or an error when applicable. Do not present a successful change until the Mac confirms the resulting state. Disable repeated actions while a request is pending; on timeout or connection loss, show an unconfirmed or unavailable state, do not replay the request, and require a fresh snapshot on reconnect before another action.

## Failure and security behavior

- Missing approval, disabled control, unavailable helper, unsupported settings, and read or write failures are visible without reporting success.
- Unpaired clients, malformed messages, and unauthenticated connections cannot change power settings. Network reachability alone is insufficient authorization.
- A dropped connection after a request has an unknown outcome until a fresh snapshot arrives. Never infer success or repeat the request automatically.
- Existing app-screen control and BLE presence countdown continue independently. No public listener, arbitrary remote administration, or changes to other power settings are introduced.

## Verification and acceptance

- Approve setup on a supported Mac, then enable and disable Low Power Mode from the paired phone over Tailscale with Bluetooth unavailable. Independently read both Mac settings after each action.
- Verify initial mixed settings, a partial write failure, missing helper approval, disabled control, unsupported or unreadable settings, and local changes. The phone accurately reports the resulting state or a clear failure.
- Verify reconnect freshness and a connection drop after send: no optimistic success and no replay. Confirm BLE priority and presence behavior are unchanged.
- Verify unpaired and unauthenticated peers cannot issue changes, and an unauthorized local client cannot invoke the helper. Verify the helper rejects operations outside its narrow interface.
- Exercise the helper registration and approval lifecycle, signed app/helper relationship, and disabling or removal on a physical Mac. Run the Mac build and test scheme and the iPhone build, plus focused protocol, state, and failure tests.
