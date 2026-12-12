import SwiftUI
import UIKit

@main
struct NearButFarPhoneApp: App {
    @StateObject private var central = PhoneCentral()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            PhoneContentView()
                .environmentObject(central)
                .environmentObject(central.model)
                .onChange(of: scenePhase) { _, phase in
                    central.setAppForegrounded(phase == .active)
                }
                .onAppear { central.setAppForegrounded(scenePhase == .active) }
        }
    }
}

private struct PhoneContentView: View {
    @EnvironmentObject private var central: PhoneCentral
    @EnvironmentObject private var model: PhoneModel
    @State private var showsActivityScreen = false
    @State private var showsStatusDetails = false
    @State private var showsPairing = false
    @State private var remoteAddress = ""
    @State private var remotePort = "52743"
    @ScaledMetric(relativeTo: .largeTitle) private var statusTitlePointSize = 60.0

    var body: some View {
        NavigationStack {
            homeScreen
            .navigationDestination(isPresented: $showsActivityScreen) {
                RecentActivityView(events: central.events)
            }
            .navigationDestination(isPresented: $showsStatusDetails) {
                statusDetailsScreen
                    .navigationTitle("Status details")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            remoteAddress = central.macAddress
            remotePort = central.macPort
            updateRemoteSurfaceVisibility()
        }
        .onChange(of: showsActivityScreen) { _, _ in updateRemoteSurfaceVisibility() }
        .onChange(of: showsStatusDetails) { _, _ in updateRemoteSurfaceVisibility() }
        .onChange(of: showsPairing) { _, _ in updateRemoteSurfaceVisibility() }
        .sheet(isPresented: $showsPairing, onDismiss: central.cancelPairing) {
            PairingScannerView(state: pairingPresentationState,
                               onPayload: central.acceptScannedPayload,
                               onCameraUnavailable: central.cameraUnavailable,
                               onRetry: central.retryPairing,
                               onCancel: { showsPairing = false })
        }
        .onChange(of: presencePresentation.announcementTitle) { _, title in
            UIAccessibility.post(notification: .announcement, argument: title)
        }
        .onChange(of: macMonitoringTitle) { _, title in
            UIAccessibility.post(notification: .announcement, argument: "Mac monitoring: \(title)")
        }
        .onChange(of: appScreenTitle) { _, title in
            UIAccessibility.post(notification: .announcement, argument: "App screen: \(title)")
        }
        .onChange(of: pairingTitle) { _, title in
            UIAccessibility.post(notification: .announcement, argument: "Pairing: \(title)")
        }
    }

    private var homeScreen: some View {
        GeometryReader { geometry in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    homeHeader
                    Spacer(minLength: 0)
                    presenceSummary
                    Spacer(minLength: 0)
                    lockAction
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, max(24, geometry.size.height * 0.13))
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
            .scrollIndicators(.hidden)
            .background(screenBackground.ignoresSafeArea())
        }
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(true)
    }

    private var homeHeader: some View {
        HStack {
            Text("Near But Far")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.66))

            Spacer()

            Menu {
                Button("Pair a Mac", systemImage: "qrcode.viewfinder") {
                    central.beginPairing()
                    showsPairing = true
                }
                Button("Scan again", systemImage: "arrow.clockwise") {
                    central.scanAgain()
                }
                Button("Status details", systemImage: "info.circle") {
                    showsStatusDetails = true
                }
                Button("Recent activity", systemImage: "clock") {
                    showsActivityScreen = true
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .frame(width: 44, height: 44)
                    .background(Color.white.opacity(0.075), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel("More options")
        }
        .frame(height: 44)
    }

    private var presenceSummary: some View {
        VStack(spacing: 4) {
            Text(statusTitle)
                .font(.system(size: statusTitlePointSize, weight: .bold))
                .tracking(-2.2)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
                .accessibilityAddTraits(.isHeader)

            if let countdownDisclosure {
                Text(countdownDisclosure)
                    .font(.caption)
                    .multilineTextAlignment(.center)
            }

            Text(homeSignalReading)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.64))
                .monospacedDigit()

            BatteryPercentageIcon(percentage: model.macBatteryLevel, size: 16,
                                  color: Color.white.opacity(0.64))
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(statusCardAccessibilityLabel)
    }

    private var statusDetailsScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                statusRows
                Text("The lock icon controls the app-owned Mac screen. It does not lock or unlock macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(screenBackground.ignoresSafeArea())
        .toolbar(.visible, for: .navigationBar)
        .statusBarHidden(false)
    }

    private var statusRows: some View {
        VStack(spacing: 0) {
            statusRow("Phone presence", value: statusDetailsTitle)
            Divider().overlay(.white.opacity(0.16))
            statusRow("Signal", value: signalSummary)
            Divider().overlay(.white.opacity(0.16))
            endpointEditor
            if let countdownSeconds {
                Divider().overlay(.white.opacity(0.16))
                statusRow("Time remaining", value: formatDuration(countdownSeconds))
            }
            if let statusContext {
                Divider().overlay(.white.opacity(0.16))
                statusRow("Presence detail", value: statusContext)
            }
            Divider().overlay(.white.opacity(0.16))
            pairingRow
            Divider().overlay(.white.opacity(0.16))
            statusRow("Mac monitoring", value: macMonitoringTitle)
            Divider().overlay(.white.opacity(0.16))
            statusRow("App screen", value: appScreenTitle)
            Divider().overlay(.white.opacity(0.16))
            lowPowerControl
        }
    }

    private var lowPowerControl: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Mac Low Power Mode", isOn: Binding(
                get: { model.lowPowerSnapshot?.battery == .on && model.lowPowerSnapshot?.adapter == .on },
                set: { central.setLowPower($0 ? .on : .off) }
            ))
            .font(.caption)
            .disabled(!central.canSetLowPower)
            .accessibilityValue(lowPowerTitle)
            if model.lowPowerPending || (model.lowPowerDisplay != .on && model.lowPowerDisplay != .off) {
                Text(lowPowerTitle).font(.caption.weight(.semibold))
            }
            if let snapshot = model.lowPowerSnapshot, model.lowPowerDisplay == .failed {
                Text("Battery: \(powerValue(snapshot.battery)) · Adapter: \(powerValue(snapshot.adapter))")
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private var lowPowerTitle: String {
        if model.lowPowerPending { return "Waiting for Mac" }
        switch model.lowPowerDisplay {
        case .on: return "On"
        case .off: return "Off"
        case .mixed: return "Mixed"
        case .setupRequired: return "Setup required on Mac"
        case .unavailable: return "Unavailable"
        case .failed: return "Change failed"
        case .unconfirmed: return "Change unconfirmed"
        }
    }

    private func powerValue(_ value: LowPowerValue) -> String {
        switch value {
        case .on: return "On"
        case .off: return "Off"
        case .unknown: return "Unknown"
        }
    }

    private var endpointEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Mac Tailscale endpoint")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("IPv4 address", text: $remoteAddress)
                    .keyboardType(.decimalPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Mac Tailscale IPv4 address")
                TextField("Port", text: $remotePort)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 88)
                    .accessibilityLabel("Mac Tailscale port")
            }
            Button("Save endpoint") {
                central.saveRemoteEndpoint(address: remoteAddress, port: remotePort)
            }
            .font(.caption.weight(.semibold))
            .frame(minHeight: 36)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private var pairingRow: some View {
        HStack(spacing: 8) {
            Text("Pairing")
                .font(.caption)
            Spacer(minLength: 8)
            Text(pairingTitle)
                .font(.caption.weight(.semibold))
                .multilineTextAlignment(.trailing)
                .accessibilityLabel("Pairing status: \(pairingTitle)")
            if central.canRetryConnection {
                Button("Retry", action: central.retryPairing)
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Retry connection")
                    .accessibilityHint("Reconnect to the saved Mac.")
            }
        }
        .frame(minHeight: 44)
    }

    private func statusRow(_ title: String, value: String, accessibilityValue: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.weight(.semibold))
                .multilineTextAlignment(.trailing)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(accessibilityValue ?? value)")
    }

    private var lockAction: some View {
        Button(action: toggleAppScreen) {
            Image(systemName: appScreenActionSymbol)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(appScreenActionForeground)
                .frame(width: 92, height: 92)
                .background(appScreenActionBackground, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(appScreenActionBorder, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .disabled(!central.canSendAppScreenCommand)
        .accessibilityLabel(appScreenActionTitle)
        .accessibilityHint(appScreenActionHint)
        .frame(width: 92, height: 92)
    }

    private var appScreenActionTitle: String {
        switch model.appScreenDisplayState {
        case .active: "Unlock"
        case .inactive: "Lock now"
        case .unavailable: "App screen unavailable"
        case .authenticationFailed: "Paired Mac could not be authenticated"
        }
    }

    private var appScreenActionBackground: Color {
        guard central.canSendAppScreenCommand else { return .clear }
        switch model.appScreenDisplayState {
        case .active: return Color(red: 0.96, green: 0.96, blue: 0.97)
        case .inactive, .unavailable, .authenticationFailed: return .clear
        }
    }

    private var appScreenActionForeground: Color {
        guard central.canSendAppScreenCommand else { return Color.white.opacity(0.34) }
        return model.appScreenDisplayState == .active ? Color.black : Color.white
    }

    private var appScreenActionBorder: Color {
        guard central.canSendAppScreenCommand else { return Color.white.opacity(0.16) }
        return model.appScreenDisplayState == .inactive ? Color.white.opacity(0.25) : .clear
    }

    private var appScreenActionSymbol: String {
        switch model.appScreenDisplayState {
        case .active: "lock"
        case .inactive: "lock.open"
        case .unavailable: "lock.slash"
        case .authenticationFailed: "lock.slash"
        }
    }

    private var appScreenActionHint: String {
        switch model.appScreenDisplayState {
        case .active: "Dismiss the app-owned Mac screen. This does not unlock macOS."
        case .inactive: "Show the app-owned Mac screen. This does not lock macOS."
        case .unavailable: "Connect to the paired Mac to control its app screen."
        case .authenticationFailed: "Paired Mac could not be authenticated. App screen controls are unavailable."
        }
    }

    private func toggleAppScreen() {
        guard central.canSendAppScreenCommand else { return }
        switch model.appScreenDisplayState {
        case .active: central.dismissAppScreen()
        case .inactive: central.activateAppScreen()
        case .unavailable: break
        case .authenticationFailed: break
        }
    }

    private var presencePresentation: PhonePresencePresentation {
        PhonePresencePresentation(state: model.presenceState)
    }

    private var statusTitle: String { presencePresentation.headline }
    private var statusDetailsTitle: String { presencePresentation.detailsHeadline }
    private var countdownDisclosure: String? { presencePresentation.countdownDisclosure }

    private var statusContext: String? {
        switch model.presenceState {
        case .waiting:
            return central.connectionState.isEmpty ? nil : central.connectionState
        case .nearby:
            return nil
        case .weakSignalCountdown(_):
            return "Signal is at or below threshold"
        case .connectionLostCountdown(_):
            return "No fresh response · local estimate"
        case .away:
            return "Phone appears away · local estimate"
        case .unavailable:
            let context = central.bluetoothState == "Bluetooth on" ? central.connectionState : central.bluetoothState
            return context.isEmpty ? nil : context
        }
    }

    private var countdownSeconds: Int? {
        switch model.presenceState {
        case .weakSignalCountdown(let seconds), .connectionLostCountdown(let seconds): seconds
        default: nil
        }
    }

    private var statusCardAccessibilityLabel: String {
        let disclosure = countdownDisclosure.map { "\($0). " } ?? ""
        let context = statusContext.map { "\($0). " } ?? ""
        let battery = model.macBatteryLevel.map { "Mac battery, \($0) percent." } ?? "Mac battery unavailable."
        return "Phone presence: \(presencePresentation.headline). \(disclosure)\(context)\(signalSummaryAccessibility) \(battery)"
    }

    private var pairingTitle: String {
        switch pairingPresentationState {
        case .unpaired: "Not paired"
        case .scanning: central.bluetoothIsAvailable ? "Scanning for Mac" : "Bluetooth unavailable"
        case .connecting: central.bluetoothIsAvailable ? "Connecting to Mac" : "Bluetooth unavailable"
        case .waitingForMacApproval: central.bluetoothIsAvailable ? "Waiting for Mac approval" : "Bluetooth unavailable"
        case .paired: model.sessionReady || model.remoteSessionReady ? "Paired" : "Reconnecting"
        case .expired: "Pairing expired"
        case .qrMismatch: "QR identity mismatch"
        case .untrustedMac: "Mac identity mismatch"
        case .cameraUnavailable: "Camera unavailable"
        case .storageUnavailable: "Secure storage unavailable"
        case .bluetoothUnavailable: "Bluetooth unavailable"
        }
    }

    private var macMonitoringTitle: String {
        guard let status = model.authenticatedMacStatus else { return "Unavailable" }
        switch status {
        case .unavailable: return "Off"
        case .waiting: return "Waiting for iPhone"
        case .nearby: return "Nearby"
        case .weakSignal: return "Weak signal"
        case .signalLost: return "Signal lost"
        }
    }

    private var appScreenTitle: String {
        switch model.appScreenDisplayState {
        case .active: "Active"
        case .inactive: "Inactive"
        case .authenticationFailed: "Paired Mac could not be authenticated"
        case .unavailable: "Unavailable"
        }
    }

    private var signalSummary: String {
        if central.usesRemoteControlRoute { return "Tailscale" }
        let signal = model.sessionReady ? (model.lastRSSI.map { "\($0) dBm" } ?? "— dBm") : "— dBm"
        if model.hasReceivedThresholdForSession, let threshold = model.signalThreshold {
            return "\(signal) · threshold \(threshold.rawValue) dBm"
        }
        if model.sessionReady {
            return "\(signal) · threshold syncing"
        }
        if let threshold = model.signalThreshold {
            return "\(signal) · threshold \(threshold.rawValue) dBm last synced"
        }
        return "\(signal) · threshold unavailable"
    }

    private var homeSignalReading: String {
        if central.usesRemoteControlRoute { return "Tailscale" }
        guard model.sessionReady else { return "— dBm" }
        return model.lastRSSI.map { "\($0) dBm" } ?? "— dBm"
    }

    private var signalSummaryAccessibility: String {
        if central.usesRemoteControlRoute { return "Control route, Tailscale." }
        let reading = model.sessionReady ? (model.lastRSSI.map { "\($0) dBm" } ?? "unavailable") : "unavailable"
        let signal = "Current signal, \(reading)"
        if model.hasReceivedThresholdForSession, let threshold = model.signalThreshold {
            return "\(signal). Current authenticated Mac signal threshold, \(threshold.rawValue) dBm. Read only."
        }
        if model.sessionReady {
            return "\(signal). Waiting for the authenticated Mac signal threshold."
        }
        if let threshold = model.signalThreshold {
            return "\(signal). Last synced Mac signal threshold, \(threshold.rawValue) dBm. Read only."
        }
        return "\(signal). Mac signal threshold unavailable. Waiting for an authenticated sync."
    }

    private var pairingPresentationState: PairingScannerState {
        guard !central.bluetoothIsAvailable else { return central.pairingState }
        switch central.pairingState {
        case .scanning, .connecting, .waitingForMacApproval, .qrMismatch, .untrustedMac: return .bluetoothUnavailable
        default: return central.pairingState
        }
    }

    private func formatDuration(_ seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func updateRemoteSurfaceVisibility() {
        central.setStatusScreenVisible(!showsActivityScreen && !showsPairing)
    }

    private var screenBackground: Color {
        Color(red: 0.04, green: 0.04, blue: 0.04)
    }
}
