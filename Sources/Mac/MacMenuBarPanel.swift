import AppKit
import SwiftUI

struct MacMenuBarPanel: View {
    @StateObject private var coordinator = MacCoordinator()
    @State private var menuState = MacMenuState()
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            pageHeader
            switch menuState.page {
            case .home:
                homeView
            case .settings:
                settingsView
            case .pairing:
                PairingView(
                    coordinator: coordinator,
                    menuState: $menuState,
                    onClose: closePairing,
                    onRequestPairing: requestPairing
                )
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    @ViewBuilder
    private var pageHeader: some View {
        HStack {
            Text(pageTitle)
                .font(.headline)
            Spacer()
            switch menuState.page {
            case .home:
                Button("Settings") { menuState.showSettings() }
                    .buttonStyle(.plain)
            case .settings:
                Button("Back") { menuState.showHome() }
                    .buttonStyle(.plain)
            case .pairing:
                Button("Back") { closePairing() }
                    .buttonStyle(.plain)
            }
            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Near But Far")
        }
    }

    private var pageTitle: String {
        switch menuState.page {
        case .home: return "Near But Far"
        case .settings: return "Settings"
        case .pairing: return "Pair iPhone"
        }
    }

    private var homeView: some View {
        VStack(spacing: 16) {
            Toggle("Presence monitoring", isOn: $coordinator.monitoringEnabled)
                .toggleStyle(.switch)

            VStack(spacing: 6) {
                Image(systemName: presenceSymbol)
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(coordinator.isSubscribed ? .green : .secondary)
                Text(statusTitle)
                    .font(.title3.weight(.semibold))
                if let statusDetail {
                    Text(statusDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if let lastRSSI = coordinator.lastRSSI {
                    Text("iPhone signal · \(lastRSSI) dBm")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)

            VStack(spacing: 8) {
                Button("Lock now", systemImage: "lock.fill") {
                    coordinator.activateAppScreen()
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(!coordinator.canLockNow)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Signal threshold")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(coordinator.signalThreshold.rawValue) dBm")
                        .font(.system(.subheadline, design: .monospaced))
                        .accessibilityLabel("Signal threshold \(coordinator.signalThreshold.rawValue) dBm")
                }
                Slider(value: thresholdBinding, in: -90 ... -50, step: 1)
                    .environment(\.layoutDirection, .leftToRight)
                    .accessibilityLabel("Signal threshold")
                    .accessibilityValue("\(coordinator.signalThreshold.rawValue) dBm")
                Text("This threshold controls presence detection and the app screen; it does not lock macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Time to lock")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(durationLabel(coordinator.countdownDuration.seconds))
                        .font(.system(.subheadline, design: .monospaced))
                }
                Slider(value: countdownDurationBinding, in: 15 ... 180, step: 5)
                    .accessibilityLabel("Time to lock")
                    .accessibilityValue(durationLabel(coordinator.countdownDuration.seconds))
                Text("This activates Near But Far’s app screen; it does not lock macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Remote Control", isOn: $coordinator.remoteControlEnabled)
                    .toggleStyle(.switch)
                Text(coordinator.remoteControlStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let endpoint = coordinator.remoteControlEndpoint {
                    Text(endpoint)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityLabel("Tailscale endpoint \(endpoint)")
                }
                Text("Controls Near But Far’s app screen over Tailscale; it does not lock macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Remote Low Power Mode")
                    .font(.subheadline.weight(.medium))
                Text("Setup installs a restricted helper and requires administrator approval. The paired iPhone can change Low Power Mode for battery and power adapter.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(coordinator.lowPowerStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !coordinator.lowPowerEnabled {
                    Button("Set up remote Low Power Mode") { coordinator.setupLowPower() }
                        .disabled(coordinator.lowPowerBusy)
                }
                if coordinator.lowPowerRemovable || coordinator.lowPowerEnabled {
                    Button("Disable and remove helper") { coordinator.disableLowPower() }
                        .disabled(coordinator.lowPowerBusy)
                }
            }

            Button("Pair iPhone", systemImage: "qrcode") {
                openPairing()
            }
            .buttonStyle(.bordered)
            .disabled(!coordinator.pairingCapability.isAvailable)
            .accessibilityHint(coordinator.pairingAvailabilityMessage)
        }
    }

    private var thresholdBinding: Binding<Double> {
        Binding(
            get: { -140 - Double(coordinator.signalThreshold.rawValue) },
            set: { coordinator.setSignalThreshold(Int16(-140 - $0)) }
        )
    }

    private var countdownDurationBinding: Binding<Double> {
        Binding(
            get: { Double(coordinator.countdownDuration.seconds) },
            set: { coordinator.setCountdownDuration(Int($0.rounded())) }
        )
    }

    private func durationLabel(_ seconds: Int) -> String {
        guard seconds >= 60 else { return "\(seconds) sec" }
        let minutes = seconds / 60
        let remainder = seconds % 60
        return remainder == 0 ? "\(minutes) min" : "\(minutes) min \(remainder) sec"
    }

    private func openPairing() {
        menuState.openPairing(returningTo: .settings)
        requestPairing()
    }

    private func requestPairing() {
        switch coordinator.requestPairing() {
        case .pairingStarted, .unavailable:
            break
        case .replacementConfirmationRequired:
            menuState.requestConfirmation(.replacePhone)
        }
    }

    private func closePairing() {
        coordinator.dismissPairingDetails()
        menuState.closePairing()
    }

    private var presenceSymbol: String {
        if !coordinator.monitoringEnabled { return "pause.circle" }
        if coordinator.isSubscribed { return "iphone.gen3.radiowaves.left.and.right" }
        return "iphone.slash"
    }

    private var statusTitle: String {
        if coordinator.bluetoothState != "Bluetooth on" {
            return coordinator.bluetoothState.hasPrefix("Starting") ? "Starting Bluetooth" : "Bluetooth unavailable"
        }
        if !coordinator.monitoringEnabled { return "Monitoring off" }
        if coordinator.appScreenState == .active { return "App screen active" }
        if coordinator.countdown != nil { return "Presence lost" }
        return coordinator.isSubscribed ? "iPhone nearby" : "Waiting for iPhone"
    }

    private var statusDetail: String? {
        if coordinator.bluetoothState != "Bluetooth on" { return "Turn on Bluetooth on this Mac to resume monitoring." }
        if !coordinator.monitoringEnabled { return nil }
        if let countdown = coordinator.countdown, countdown > 0 { return "\(countdown) seconds remaining" }
        if coordinator.isSubscribed { return "Authenticated phone presence received." }
        return "No authenticated phone presence yet."
    }
}
