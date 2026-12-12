import Combine
import Foundation

enum PhonePresenceState: Equatable {
    case waiting
    case nearby
    case weakSignalCountdown(Int)
    case connectionLostCountdown(Int)
    case away
    case unavailable
}

struct PhonePresencePresentation {
    let state: PhonePresenceState
    var remoteRouteActive = false

    var isRemote: Bool { (state == .waiting || state == .unavailable) && remoteRouteActive }

    func unavailableContext(bluetoothState: String, connectionState: String) -> String? {
        guard !isRemote else { return nil }
        let context = bluetoothState == "Bluetooth on" ? connectionState : bluetoothState
        return context.isEmpty ? nil : context
    }

    var headline: String {
        switch state {
        case .waiting: isRemote ? "Remote" : "Waiting for Mac"
        case .nearby: "Nearby"
        case .weakSignalCountdown(let seconds): "Locks in \(seconds)s"
        case .connectionLostCountdown: "Signal lost"
        case .away: "Away"
        case .unavailable: isRemote ? "Remote" : "Unavailable"
        }
    }

    var detailsHeadline: String {
        switch state {
        case .weakSignalCountdown: "Weak signal"
        case .connectionLostCountdown: "Signal lost"
        default: headline
        }
    }

    var countdownDisclosure: String? {
        switch state {
        case .weakSignalCountdown:
            "Near But Far’s app screen only; macOS stays unlocked."
        case .connectionLostCountdown(let seconds):
            "Local estimate: app screen in \(seconds)s; macOS stays unlocked."
        default:
            nil
        }
    }

    var announcementTitle: String {
        switch state {
        case .weakSignalCountdown: "Weak signal countdown started"
        case .connectionLostCountdown: "Signal lost"
        default: headline
        }
    }
}

enum PhoneMacStatus: Equatable {
    case unavailable, waiting, nearby, weakSignal, signalLost
}

enum PhoneDisconnectCause {
    case transportLost, reconnectAttempt, pairingStarted, bluetoothUnavailable
}

enum PhoneAppScreenDisplayState: Equatable {
    case active, inactive, unavailable, authenticationFailed
}

enum PhoneAppScreenCommandReadiness {
    static func canSend(
        sessionReady: Bool,
        stateReceived: Bool,
        bluetoothAvailable: Bool,
        hasActiveLink: Bool,
        hasSession: Bool,
        hasPeripheral: Bool,
        hasCharacteristic: Bool
    ) -> Bool {
        sessionReady && stateReceived && bluetoothAvailable && hasActiveLink && hasSession &&
        hasPeripheral && hasCharacteristic
    }
}

enum PhoneLowPowerDisplay: Equatable {
    case on, off, mixed, setupRequired, unavailable, failed, unconfirmed
}

enum PhoneLowPowerRoute: Equatable {
    case bluetooth, remote
}

@MainActor
final class PhoneModel: ObservableObject {
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var macBatteryLevel: UInt8?
    @Published private(set) var presenceState: PhonePresenceState = .waiting
    @Published private(set) var macStatus: PhoneMacStatus = .unavailable
    @Published private(set) var hasReceivedMacStatus = false
    var authenticatedMacStatus: PhoneMacStatus? { hasReceivedMacStatus ? macStatus : nil }
    var presencePresentation: PhonePresencePresentation {
        PhonePresencePresentation(state: presenceState, remoteRouteActive: !sessionReady && remoteSessionReady && !remoteAuthenticationFailed)
    }
    @Published private(set) var appScreenState: AppScreenState = .inactive
    @Published private(set) var hasReceivedAppScreenStateForSession = false
    @Published private(set) var remoteSessionReady = false
    @Published private(set) var remoteAuthenticationFailed = false
    @Published private(set) var hasReceivedRemoteAppScreenState = false
    @Published private(set) var remoteAppScreenState: AppScreenState = .inactive
    var appScreenDisplayState: PhoneAppScreenDisplayState {
        let state: AppScreenState
        if sessionReady {
            guard hasReceivedAppScreenStateForSession else { return .unavailable }
            state = appScreenState
        } else {
            if remoteAuthenticationFailed { return .authenticationFailed }
            guard remoteSessionReady, hasReceivedRemoteAppScreenState else { return .unavailable }
            state = remoteAppScreenState
        }
        return state == .active ? .active : .inactive
    }
    var canSendAppScreenCommand: Bool {
        if sessionReady { return bluetoothAvailable && hasReceivedAppScreenStateForSession }
        return remoteSessionReady && hasReceivedRemoteAppScreenState
    }
    var localSignalThreshold: SignalThreshold { presenceTracker.threshold }
    @Published private(set) var authenticatedPeerID: UUID?
    @Published private(set) var sessionReady = false
    @Published private(set) var signalThreshold: SignalThreshold?
    @Published private(set) var countdownDuration: CountdownDuration
    @Published private(set) var hasReceivedThresholdForSession = false
    var canLockNow: Bool { canSendAppScreenCommand }
    var canUnlock: Bool { canSendAppScreenCommand }

    @Published private(set) var lowPowerSnapshot: LowPowerSnapshot?
    @Published private(set) var lowPowerPending = false
    @Published private(set) var lowPowerUnconfirmed = false
    private var lowPowerRoute: PhoneLowPowerRoute?
    private var pendingLowPowerID: UInt32?
    private var pendingLowPowerTarget: LowPowerTarget?
    @Published private(set) var lowPowerMismatch = false
    private var lowPowerTimeout: Task<Void, Never>?

    var lowPowerDisplay: PhoneLowPowerDisplay {
        if lowPowerUnconfirmed { return .unconfirmed }
        if lowPowerMismatch { return .failed }
        guard let snapshot = lowPowerSnapshot else { return .unavailable }
        if snapshot.outcome == .failed { return .failed }
        switch snapshot.availability {
        case .setupRequired: return .setupRequired
        case .disabled, .unavailable, .unsupported: return .unavailable
        case .available: break
        }
        switch (snapshot.battery, snapshot.adapter) {
        case (.on, .on): return .on
        case (.off, .off): return .off
        case (.on, .off), (.off, .on): return .mixed
        default: return .unavailable
        }
    }

    var canSetLowPower: Bool {
        guard !lowPowerPending, !lowPowerUnconfirmed, let snapshot = lowPowerSnapshot,
              snapshot.availability == .available,
              snapshot.battery != .unknown, snapshot.adapter != .unknown else { return false }
        return lowPowerRoute == (sessionReady ? .bluetooth : (remoteSessionReady ? .remote : nil))
    }

    func beginLowPowerRequest(id: UInt32, target: LowPowerTarget, route: PhoneLowPowerRoute) -> Bool {
        guard canSetLowPower, lowPowerRoute == route else { return false }
        pendingLowPowerID = id
        pendingLowPowerTarget = target
        lowPowerMismatch = false
        lowPowerPending = true
        lowPowerTimeout?.cancel()
        lowPowerTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.expireLowPowerRequest(id: id)
        }
        return true
    }

    func expireLowPowerRequest(id: UInt32) {
        guard pendingLowPowerID == id else { return }
        pendingLowPowerID = nil
        pendingLowPowerTarget = nil
        lowPowerPending = false
        lowPowerSnapshot = nil
        lowPowerUnconfirmed = true
        lowPowerTimeout?.cancel()
        lowPowerTimeout = nil
    }

    func receiveLowPowerSnapshot(_ snapshot: LowPowerSnapshot, route: PhoneLowPowerRoute) {
        guard snapshot.isValid, route == (sessionReady ? .bluetooth : (remoteSessionReady ? .remote : nil)) else { return }
        lowPowerRoute = route
        lowPowerSnapshot = snapshot
        lowPowerUnconfirmed = false
        if pendingLowPowerID == nil { lowPowerMismatch = false }
        if let id = pendingLowPowerID, snapshot.requestID == id, snapshot.outcome != nil {
            let expected: LowPowerValue = pendingLowPowerTarget == .on ? .on : .off
            lowPowerMismatch = snapshot.outcome == .confirmed && (snapshot.battery != expected || snapshot.adapter != expected)
            pendingLowPowerID = nil
            pendingLowPowerTarget = nil
            lowPowerPending = false
            lowPowerTimeout?.cancel()
            lowPowerTimeout = nil
        }
    }

    private func clearLowPower(route: PhoneLowPowerRoute) {
        guard lowPowerRoute == route else { return }
        let wasPending = lowPowerPending
        lowPowerTimeout?.cancel()
        lowPowerTimeout = nil
        pendingLowPowerID = nil
        pendingLowPowerTarget = nil
        lowPowerPending = false
        lowPowerSnapshot = nil
        lowPowerMismatch = false
        lowPowerRoute = nil
        lowPowerUnconfirmed = wasPending
    }

    private enum LossReason: Equatable {
        case weakSignal
        case connectionLost
    }

    private var presenceTracker: PresenceTracker
    private let userDefaults: UserDefaults
    private var lastChallengeAt: ContinuousClock.Instant?
    private var lastMacBatteryUpdateAt: ContinuousClock.Instant?
    private var lossReason: LossReason?
    private var bluetoothAvailable = true

    private static let thresholdPreferenceKey = "authenticatedMacSignalThresholdDBm"
    private static let countdownDurationPreferenceKey = "countdownDurationSeconds"

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let threshold = Self.loadSavedThreshold(from: userDefaults)
        signalThreshold = threshold
        let storedDuration = userDefaults.object(forKey: Self.countdownDurationPreferenceKey) as? Int
        let duration = storedDuration.flatMap(CountdownDuration.init(validating:)) ?? .defaultDuration
        countdownDuration = duration
        presenceTracker = PresenceTracker(threshold: threshold ?? .default, duration: duration)
    }

    func setBluetoothAvailable(_ available: Bool) {
        bluetoothAvailable = available
        refreshPresence()
    }

    func didDisconnect(cause: PhoneDisconnectCause, at now: ContinuousClock.Instant) {
        clearLowPower(route: .bluetooth)
        sessionReady = false
        hasReceivedThresholdForSession = false
        authenticatedPeerID = nil
        macBatteryLevel = nil
        lastMacBatteryUpdateAt = nil
        macStatus = .unavailable
        hasReceivedMacStatus = false
        hasReceivedAppScreenStateForSession = false
        lastChallengeAt = nil
        switch cause {
        case .transportLost:
            if presenceTracker.isArmed, presenceTracker.lossStartedAt == nil {
                presenceTracker.missedChallenge(at: now)
            }
            lossReason = .connectionLost
        case .reconnectAttempt:
            if presenceTracker.lossStartedAt == nil { lossReason = nil }
        case .pairingStarted, .bluetoothUnavailable:
            presenceTracker = PresenceTracker(threshold: signalThreshold ?? .default, duration: countdownDuration)
            lossReason = nil
        }
        refreshPresence(at: now)
    }

    func didReceiveAuthenticated(_ message: PeerMessage, at now: ContinuousClock.Instant) {
        switch message {
        case .pairingComplete:
            sessionReady = true
        case let .status(status):
            hasReceivedMacStatus = true
            switch status {
            case .unavailable: macStatus = .unavailable
            case .waiting: macStatus = .waiting
            case .nearby: macStatus = .nearby
            case .weakSignal: macStatus = .weakSignal
            case .signalLost: macStatus = .signalLost
            }
        case let .threshold(rawValue):
            guard let threshold = SignalThreshold(validating: rawValue) else { return }
            signalThreshold = threshold
            hasReceivedThresholdForSession = true
            presenceTracker.threshold = threshold
            userDefaults.set(Int(rawValue), forKey: Self.thresholdPreferenceKey)
        case let .countdownDuration(seconds):
            guard sessionReady,
                  let duration = CountdownDuration(validating: Int(seconds)) else { return }
            countdownDuration = duration
            userDefaults.set(duration.seconds, forKey: Self.countdownDurationPreferenceKey)
            presenceTracker.setConfiguredDuration(duration)
        case let .appScreenState(state):
            guard sessionReady else { return }
            appScreenState = state
            hasReceivedAppScreenStateForSession = true
        case let .macBatteryLevel(level):
            guard sessionReady else { return }
            macBatteryLevel = level
            lastMacBatteryUpdateAt = now
        case let .challenge(sequence):
            _ = sequence
            guard sessionReady else { return }
            lastChallengeAt = now
            if !presenceTracker.isArmed { presenceTracker.acknowledge(at: now) }
            refreshPresence(at: now)
        case let .lowPowerSnapshot(snapshot):
            receiveLowPowerSnapshot(snapshot, route: .bluetooth)
        case .pairingPrepared, .pairingAccepted, .acknowledgement, .appScreenCommand, .setLowPowerMode:
            break
        }
    }

    func didAuthenticate(peerID: UUID) {
        clearLowPower(route: .remote)
        clearLowPower(route: .bluetooth)
        authenticatedPeerID = peerID
        sessionReady = true
        hasReceivedAppScreenStateForSession = false
    }

    func didUpdateRemoteSession(ready: Bool, appScreenState: AppScreenState?, authenticationFailed: Bool = false) {
        if !ready { clearLowPower(route: .remote) }
        remoteSessionReady = ready
        remoteAuthenticationFailed = authenticationFailed
        if let appScreenState, ready {
            remoteAppScreenState = appScreenState
            hasReceivedRemoteAppScreenState = true
        } else if !ready {
            hasReceivedRemoteAppScreenState = false
        }
    }

    private func didReadRSSI(_ rssi: Int16?, at now: ContinuousClock.Instant) {
        lastRSSI = rssi.map(Int.init)
        let wasCountingDown = presenceTracker.lossStartedAt != nil
        presenceTracker.observeRSSI(rssi, at: now)

        if let rssi {
            if rssi <= presenceTracker.threshold.rawValue {
                if !wasCountingDown { lossReason = .weakSignal }
            } else {
                lossReason = nil
            }
        }
        refreshPresence(at: now)
    }

    func didReadAuthenticatedRSSI(_ rssi: Int16?, at now: ContinuousClock.Instant) {
        guard sessionReady else { return }
        didReadRSSI(rssi, at: now)
    }

    func refreshPresence(at now: ContinuousClock.Instant = ContinuousClock.now) {
        if let lastMacBatteryUpdateAt,
           lastMacBatteryUpdateAt.duration(to: now) >= .seconds(120) {
            macBatteryLevel = nil
            self.lastMacBatteryUpdateAt = nil
        }

        guard bluetoothAvailable else {
            presenceState = .unavailable
            return
        }

        if let lastChallengeAt,
           presenceTracker.isArmed,
           presenceTracker.lossStartedAt == nil,
           lastChallengeAt.duration(to: now) >= .seconds(10) {
            presenceTracker.missedChallenge(at: lastChallengeAt.advanced(by: .seconds(10)))
            lossReason = .connectionLost
        }

        _ = presenceTracker.takeWouldLock(at: now)
        guard presenceTracker.isArmed else {
            presenceState = .waiting
            return
        }

        if let remaining = presenceTracker.secondsRemaining(at: now) {
            if remaining == 0 {
                presenceState = .away
            } else if lossReason == .weakSignal {
                presenceState = .weakSignalCountdown(remaining)
            } else {
                presenceState = .connectionLostCountdown(remaining)
            }
        } else {
            lossReason = nil
            presenceState = .nearby
        }
    }

    private static func loadSavedThreshold(from userDefaults: UserDefaults) -> SignalThreshold? {
        guard let stored = userDefaults.object(forKey: thresholdPreferenceKey) as? Int,
              let value = Int16(exactly: stored) else { return nil }
        return SignalThreshold(validating: value)
    }
}
