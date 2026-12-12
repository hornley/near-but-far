import Combine
import CryptoKit
import Foundation
import AppKit
import LocalAuthentication
import ServiceManagement

enum PairingCapability: Equatable {
    case unavailable(String)
    case available

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

@MainActor
final class MacCoordinator: ObservableObject {
    @Published private(set) var bluetoothState = "Starting Bluetooth…"
    @Published private(set) var isSubscribed = false
    @Published private(set) var lastRSSI: Int16?
    @Published private(set) var countdown: Int?
    @Published private(set) var logPath = ""
    @Published private(set) var pairingOffer: PairingOffer?
    @Published private(set) var pairingCodeImage: NSImage?
    @Published private(set) var pairingSecondsRemaining = 0
    @Published private(set) var pairedPhoneFingerprint: String?
    @Published private(set) var pendingPhoneFingerprint: String?
    @Published private(set) var pairingStatus = ""
    @Published private(set) var pairingCapability: PairingCapability
    @Published private(set) var appScreenState: AppScreenState = .inactive
    @Published var remoteControlEnabled: Bool {
        didSet {
            UserDefaults.standard.set(remoteControlEnabled, forKey: Self.remoteControlPreferenceKey)
            refreshRemoteControl()
        }
    }
    @Published private(set) var remoteControlStatus = "Remote Control is off."
    @Published private(set) var remoteControlEndpoint: String?
    @Published private(set) var macBatteryPercentage: UInt8?
    @Published private(set) var lowPowerStatus = "Remote Low Power Mode is off."
    @Published private(set) var lowPowerEnabled = false
    @Published private(set) var lowPowerBusy = false
    @Published private(set) var lowPowerRemovable = false
    private let lowPowerController = MacLowPowerController()
    @Published var monitoringEnabled: Bool {
        didSet {
            UserDefaults.standard.set(monitoringEnabled, forKey: Self.monitoringPreferenceKey)
            monitoringEnabled ? beginMonitoringEpoch() : pauseMonitoring()
        }
    }
    @Published var signalThreshold: SignalThreshold {
        didSet {
            UserDefaults.standard.set(Int(signalThreshold.rawValue), forKey: Self.thresholdPreferenceKey)
            tracker.threshold = signalThreshold
            if let link = pairingLink, securePeerID != nil { sendThreshold(on: link) }
        }
    }
    @Published private(set) var countdownDuration: CountdownDuration {
        didSet {
            UserDefaults.standard.set(countdownDuration.seconds, forKey: Self.countdownDurationPreferenceKey)
            tracker.setConfiguredDuration(countdownDuration)
            if let link = pairingLink, securePeerID != nil { sendCountdownDuration(on: link) }
        }
    }
    private let peripheral: MacPeripheral
    private let logger: CSVLogger?
    private let identityStore: MacPairedIdentityStore
    private var pairingSession: PeerSession?
    private var pairingLink: LinkID?
    private var candidateID: CandidateID?
    private var securePeerID: UUID?
    private struct RemoteSession {
        let session: PeerSession
        let link: LinkID
        var framer = TCPRecordFramer()
        var authenticated = false
        var authenticationDeadline: Task<Void, Never>?
    }
    private let remoteListener = MacRemoteControlListener()
    private var remoteSessions: [LinkID: RemoteSession] = [:]
    private var terminationObserver: NSObjectProtocol?
    private var pairingExpiryTask: Task<Void, Never>?
    private var schedule = ChallengeSchedule()
    private var tracker: PresenceTracker
    private let batteryMonitor = MacBatteryMonitor()
    private var outstandingSequence: UInt32?
    private var displayTimer: Timer?
    private var monitoringTask: Task<Void, Never>?
    private var responseWasMissed = false
    private var appScreenPolicy = AppScreenPolicy()
    private var appScreenActivationID: UUID?
    private var lastKnownAway = false
    private lazy var appScreenOverlayController = AppScreenOverlayController(
        onAuthenticate: { [weak self] in self?.authenticateForAppScreenDismissal() },
        batteryMonitor: batteryMonitor
    )

    private static let monitoringPreferenceKey = "monitoringEnabled"
    private static let thresholdPreferenceKey = "signalThresholdDBm"
    private static let countdownDurationPreferenceKey = "countdownDurationSeconds"
    private static let remoteControlPreferenceKey = "remoteControlEnabled"

    var pairingAvailabilityMessage: String {
        if case let .unavailable(reason) = pairingCapability { return reason }
        return "Secure QR pairing is available on this Mac."
    }

    var canLockNow: Bool { true }
    var canUnlock: Bool { appScreenState == .active }

    func activateAppScreen() {
        let phoneIsDisconnected = AppScreenPolicy.pairedPhoneIsDisconnected(
            hasPairedPhone: pairedPhoneFingerprint != nil,
            hasSecureSession: securePeerID != nil,
            bluetoothIsPoweredOn: bluetoothState == "Bluetooth on"
        )
        let away = tracker.lossStartedAt != nil || lastKnownAway || phoneIsDisconnected
        let wasActive = appScreenPolicy.state == .active
        appScreenPolicy.activateManually(whileAway: away)
        guard !wasActive else { return }
        appScreenActivationID = UUID()
        updateAppScreenState()
    }

    func setSignalThreshold(_ value: Int16) {
        guard let threshold = SignalThreshold(validating: value) else { return }
        signalThreshold = threshold
    }

    func setCountdownDuration(_ seconds: Int) {
        guard let duration = CountdownDuration(validating: seconds) else { return }
        countdownDuration = duration
    }

    init(
        peripheral: MacPeripheral? = nil,
        identityStore: MacPairedIdentityStore? = nil,
        pairingCapability: PairingCapability = .available
    ) {
        self.peripheral = peripheral ?? MacPeripheral()
        self.identityStore = identityStore ?? MacPairedIdentityStore()
        self.pairingCapability = pairingCapability
        remoteControlEnabled = UserDefaults.standard.bool(forKey: Self.remoteControlPreferenceKey)
        monitoringEnabled = UserDefaults.standard.bool(forKey: Self.monitoringPreferenceKey)
        let storedThreshold = UserDefaults.standard.object(forKey: Self.thresholdPreferenceKey) as? Int
        let initialThreshold = storedThreshold.flatMap { SignalThreshold(validating: Int16(clamping: $0)) } ?? .default
        let storedDuration = UserDefaults.standard.object(forKey: Self.countdownDurationPreferenceKey) as? Int
        let initialDuration = storedDuration.flatMap { CountdownDuration(validating: $0) } ?? .defaultDuration
        signalThreshold = initialThreshold
        countdownDuration = initialDuration
        tracker = PresenceTracker(threshold: initialThreshold, duration: initialDuration)
        do {
            logger = try CSVLogger()
            logPath = logger?.fileURL.path ?? ""
        } catch {
            logger = nil
            bluetoothState = "Log unavailable: \(error.localizedDescription)"
        }
        do {
            pairedPhoneFingerprint = Self.fingerprint(try self.identityStore.pairedIdentity()?.publicKey)
        } catch {
            self.pairingStatus = "Secure identity storage is unavailable."
            self.pairingCapability = .unavailable(self.pairingStatus)
        }
        lowPowerController.onStateChange = { [weak self] status, enabled, busy, removable in
            self?.lowPowerStatus = status
            self?.lowPowerEnabled = enabled
            self?.lowPowerBusy = busy
            self?.lowPowerRemovable = removable
        }
        lowPowerController.onBroadcast = { [weak self] snapshot in self?.broadcastLowPower(snapshot) }
        lowPowerController.onSend = { [weak self] snapshot, link in self?.sendLowPower(snapshot, on: link) }
        lowPowerController.hasActiveSessions = { [weak self] in
            guard let self else { return false }
            return self.securePeerID != nil || self.remoteSessions.values.contains { $0.authenticated }
        }
        lowPowerController.restoreLowPower()
        self.peripheral.onEvent = { [weak self] event in self?.handle(event) }
        remoteListener.onEvent = { [weak self] event in self?.handleRemote(event) }
        remoteListener.onStateChange = { [weak self] in
            guard let self else { return }
            self.remoteControlStatus = self.remoteListener.status
            self.remoteControlEndpoint = self.remoteListener.endpoint
        }
        batteryMonitor.onRefresh = { [weak self] value in
            guard let self else { return }
            self.macBatteryPercentage = value
            guard self.pairingSession != nil,
                  let link = self.pairingLink,
                  self.securePeerID != nil else { return }
            self.sendMacBatteryLevel(value, on: link)
        }
        macBatteryPercentage = batteryMonitor.percentage
        if monitoringEnabled { beginMonitoringEpoch() }
        refreshRemoteControl()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.stopRemoteControlForShutdown() }
        }
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshDisplay() }
        }
    }

    func setupLowPower() { lowPowerController.setupLowPower() }
    func disableLowPower() { lowPowerController.disableLowPower() }
    private func refreshLowPower() { lowPowerController.refreshLowPower() }
    private func updateLowPowerObservation() { lowPowerController.updateLowPowerObservation() }
    private func setLowPower(_ target: LowPowerTarget, requestID: UInt32, on link: LinkID) {
        let session = pairingLink == link ? pairingSession : remoteSessions[link]?.session
        guard let session, session.peerCapabilities(on: link) & PeerCapability.lowPowerReceive != 0 else { return }
        lowPowerController.setLowPower(target, requestID: requestID, on: link)
    }

    private func broadcastLowPower(_ snapshot: LowPowerSnapshot) {
        if let link = pairingLink, securePeerID != nil { sendLowPower(snapshot, on: link) }
        for link in Array(remoteSessions.keys) where remoteSessions[link]?.authenticated == true { sendLowPower(snapshot, on: link) }
    }

    private func sendLowPower(_ snapshot: LowPowerSnapshot, on link: LinkID) {
        if pairingLink == link, securePeerID != nil, let session = pairingSession,
           session.peerCapabilities(on: link) & PeerCapability.lowPowerReceive != 0 {
            do { process(try session.send(.lowPowerSnapshot(snapshot), on: link), on: link) }
            catch { closePairingSession() }
        } else if let remote = remoteSessions[link], remote.authenticated,
                  remote.session.peerCapabilities(on: link) & PeerCapability.lowPowerReceive != 0 {
            do { sendRemote(try remote.session.send(.lowPowerSnapshot(snapshot), on: link), on: link) }
            catch { closeRemoteSession(link) }
        }
    }

    func requestPairing() -> PairingRequestResult {
        guard pairingCapability.isAvailable else {
            pairingStatus = pairingAvailabilityMessage
            return .unavailable
        }
        do {
            if try identityStore.pairedIdentity() != nil {
                return .replacementConfirmationRequired
            }
            return beginPairing() ? .pairingStarted : .unavailable
        } catch {
            pairingStatus = "Could not read the paired phone from Keychain."
            pairingCapability = .unavailable("Secure identity storage is unavailable.")
            return .unavailable
        }
    }

    func updatePairingCapability(_ capability: PairingCapability) {
        pairingCapability = capability
        guard !capability.isAvailable else { return }
        closePairingSession()
        cancelPairingOffer(status: pairingAvailabilityMessage)
    }

    func confirmReplacementAndPair() {
        guard pairingCapability.isAvailable else {
            pairingStatus = pairingAvailabilityMessage
            return
        }
        do {
            closePairingSession()
            try identityStore.forgetPairedIdentity()
            pairedPhoneFingerprint = nil
            closeRemoteSessions()
            refreshRemoteControl()
            _ = beginPairing()
        } catch {
            pairingStatus = "Could not replace the paired phone. Check Keychain access and try again."
        }
    }

    func dismissPairingDetails() {
        if pairingOffer != nil || candidateID != nil { cancelPairing() }
    }

    func forgetPhone() {
        closePairingSession()
        cancelPairingOffer(status: "Phone forgotten.")
        do {
            try identityStore.forgetPairedIdentity()
            pairedPhoneFingerprint = nil
            closeRemoteSessions()
            pairingStatus = "No phone is paired."
        } catch {
            pairingStatus = "Could not remove the paired phone from Keychain."
        }
        clearOperationalState(resetPresence: true)
        refreshRemoteControl()
    }

    func cancelPairing() {
        closePairingSession()
        cancelPairingOffer(status: "Pairing cancelled.")
    }

    func approvePhone() throws {
        guard let session = pairingSession, let candidateID, let pairingLink else {
            throw PeerSessionError.invalidState
        }
        let effects: SessionEffects
        do { effects = try session.approvePairing(candidateID) }
        catch {
            if error as? PeerSessionError == .keychainUnavailable {
                pairingCapability = .unavailable("Secure identity storage is unavailable.")
            }
            throw error
        }
        self.candidateID = nil
        pendingPhoneFingerprint = nil
        pairingStatus = "Approval sent. Waiting for the phone to confirm pairing."
        process(effects, on: pairingLink)
    }

    private func beginSession(on link: LinkID) {
        guard pairingCapability.isAvailable, pairingSession == nil else {
            peripheral.closeSecureLink(link)
            return
        }

        let intent: SessionIntent
        if let pairingOffer {
            intent = .enrollMac(pairingOffer)
        } else {
            do {
                guard try identityStore.pairedIdentity() != nil else {
                    peripheral.closeSecureLink(link)
                    return
                }
                intent = .reconnect
            } catch {
                pairingCapability = .unavailable("Secure identity storage is unavailable.")
                peripheral.closeSecureLink(link)
                return
            }
        }

        switch intent {
        case .reconnect:
            peripheral.armAuthenticationDeadline(for: link, after: .seconds(20))
        case let .enrollMac(offer):
            let remaining = ContinuousClock.now.duration(to: offer.expiresAt)
            if remaining > .zero {
                peripheral.armAuthenticationDeadline(for: link, after: remaining)
            }
        case .enrollPhone(_):
            peripheral.closeSecureLink(link)
            return
        }

        let session = PeerSession(role: .mac, store: identityStore, intent: intent)
        pairingSession = session
        pairingLink = link
        do {
            process(try session.start(on: link), on: link)
        } catch {
            if error as? PeerSessionError == .keychainUnavailable {
                pairingCapability = .unavailable("Secure identity storage is unavailable.")
            }
            closePairingSession()
        }
    }

    private func refreshRemoteControl() {
        let paired = pairedPhoneFingerprint != nil
        remoteListener.configure(enabled: remoteControlEnabled, paired: paired)
        remoteControlStatus = remoteListener.status
        remoteControlEndpoint = remoteListener.endpoint
    }

    private func stopRemoteControlForShutdown() {
        lowPowerController.shutdown()
        remoteListener.stopForApplicationShutdown()
        closeRemoteSessions()
        remoteControlStatus = remoteListener.status
        remoteControlEndpoint = nil
    }

    private func handleRemote(_ event: MacRemoteControlEvent) {
        switch event {
        case let .opened(link):
            guard remoteControlEnabled, pairedPhoneFingerprint != nil else {
                remoteListener.close(link)
                return
            }
            let session = PeerSession(role: .mac, store: identityStore, intent: .reconnect)
            let authenticationDeadline = Task { @MainActor [weak self, weak session] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled,
                      let self,
                      let session,
                      let remote = self.remoteSessions[link],
                      remote.session === session,
                      !remote.authenticated else { return }
                self.closeRemoteSession(link)
            }
            remoteSessions[link] = RemoteSession(
                session: session,
                link: link,
                authenticationDeadline: authenticationDeadline
            )
            do { sendRemote(try session.start(on: link), on: link) }
            catch { closeRemoteSession(link) }
        case let .record(link, bytes):
            guard var remote = remoteSessions[link] else { remoteListener.close(link); return }
            do {
                let records = try remote.framer.append(bytes)
                remoteSessions[link] = remote
                for record in records {
                    guard let active = remoteSessions[link] else { return }
                    sendRemote(try active.session.receive(record, from: link), on: link)
                }
            } catch { closeRemoteSession(link) }
        case let .closed(link):
            closeRemoteSession(link)
        }
    }

    private func sendRemote(_ effects: SessionEffects, on link: LinkID) {
        guard remoteSessions[link] != nil else { remoteListener.close(link); return }
        if !effects.outbound.isEmpty, !remoteListener.send(effects.outbound, on: link) {
            closeRemoteSession(link)
            return
        }
        for event in effects.events {
            guard var remote = remoteSessions[link] else { return }
            switch event {
            case .ready:
                remote.authenticated = true
                remote.authenticationDeadline?.cancel()
                remote.authenticationDeadline = nil
                remoteSessions[link] = remote
                sendThreshold(onRemote: link)
                sendAppScreenState(onRemote: link)
                refreshLowPower()
                updateLowPowerObservation()
            case let .received(verified):
                guard remote.authenticated else {
                    closeRemoteSession(link)
                    return
                }
                switch verified.message {
                case let .appScreenCommand(command):
                    let priorState = appScreenPolicy.state
                    switch command {
                    case .activate: activateAppScreen()
                    case .dismiss: dismissAppScreen()
                    }
                    if priorState == appScreenPolicy.state { sendAppScreenState(onRemote: link) }
                case let .setLowPowerMode(requestID, target):
                    setLowPower(target, requestID: requestID, on: link)
                default:
                    closeRemoteSession(link)
                    return
                }
            case .closed:
                closeRemoteSession(link)
                return
            case .candidate, .pairingDisplayCleared:
                closeRemoteSession(link)
                return
            }
        }
        refreshRemoteControl()
    }

    private func closeRemoteSession(_ link: LinkID) {
        guard let remote = remoteSessions.removeValue(forKey: link) else {
            remoteListener.close(link)
            return
        }
        remote.authenticationDeadline?.cancel()
        remote.session.close(link)
        remoteListener.close(link)
        updateLowPowerObservation()
    }

    private func closeRemoteSessions() {
        for link in Array(remoteSessions.keys) { closeRemoteSession(link) }
    }

    private func broadcastAppScreenState() {
        if let link = pairingLink, securePeerID != nil { sendAppScreenState(on: link) }
        for link in remoteSessions.keys where remoteSessions[link]?.authenticated == true {
            sendAppScreenState(onRemote: link)
        }
    }

    private func sendAppScreenState(onRemote link: LinkID) {
        guard let remote = remoteSessions[link], remote.authenticated else { return }
        do { sendRemote(try remote.session.send(.appScreenState(appScreenState), on: link), on: link) }
        catch { closeRemoteSession(link) }
    }

    private func sendThreshold(onRemote link: LinkID) {
        guard let remote = remoteSessions[link], remote.authenticated else { return }
        do { sendRemote(try remote.session.send(.threshold(signalThreshold.rawValue), on: link), on: link) }
        catch { closeRemoteSession(link) }
    }

    private func receiveSecureRecord(_ record: Data, on link: LinkID) {
        guard let session = pairingSession, pairingLink == link else {
            peripheral.closeSecureLink(link)
            return
        }
        do {
            process(try session.receive(record, from: link), on: link)
        } catch {
            if error as? PeerSessionError == .keychainUnavailable {
                pairingCapability = .unavailable("Secure identity storage is unavailable.")
            }
            closePairingSession()
        }
    }

    private func process(_ effects: SessionEffects, on link: LinkID) {
        guard pairingLink == link else {
            peripheral.closeSecureLink(link)
            return
        }
        if !effects.outbound.isEmpty, !peripheral.send(effects.outbound, on: link) {
            closePairingSession()
            return
        }

        for event in effects.events {
            switch event {
            case let .candidate(candidate, peerStaticKey):
                candidateID = candidate
                pendingPhoneFingerprint = Self.fingerprint(peerStaticKey)
                pairingStatus = "A phone is requesting to pair."
            case let .ready(peerID, _):
                guard peripheral.markAuthenticated(link) else {
                    closePairingSession()
                    return
                }
                securePeerID = peerID
                pairedPhoneFingerprint = Self.fingerprint(try? identityStore.pairedIdentity()?.publicKey)
                refreshRemoteControl()
                pairingStatus = "The phone authenticated. Waiting for a fresh verified presence message."
                sendThreshold(on: link)
                sendCountdownDuration(on: link)
                sendMacBatteryLevel(macBatteryPercentage, on: link)
                sendAppScreenState(on: link)
                refreshLowPower()
                updateLowPowerObservation()
                if monitoringEnabled { beginMonitoringEpoch() }
                else { pauseMonitoring() }
                pairingExpiryTask?.cancel()
                pairingExpiryTask = nil
                pairingOffer?.invalidate()
                pairingOffer = nil
                pairingCodeImage = nil
                pairingSecondsRemaining = 0
                logger?.log("authenticated_session_ready")
            case let .received(verified):
                handleVerifiedMessage(verified, on: link)
            case let .closed(error):
                pairingStatus = error == .pairingExpired
                    ? "The pairing code expired. Start again to create a new one."
                    : "Pairing could not be completed. Start again to try again."
                closePairingSession()
                if pairingOffer != nil { cancelPairingOffer(status: pairingStatus) }
                return
            case .pairingDisplayCleared:
                pairingExpiryTask?.cancel()
                pairingExpiryTask = nil
                pairingOffer?.invalidate()
                pairingOffer = nil
                pairingCodeImage = nil
                pairingSecondsRemaining = 0
            }
        }
    }

    private func handleVerifiedMessage(_ verified: VerifiedMessage, on link: LinkID) {
        guard pairingLink == link, securePeerID == verified.peerID else { return }
        switch verified.message {
        case let .appScreenCommand(command):
            let priorState = appScreenPolicy.state
            switch command {
            case .activate:
                activateAppScreen()
            case .dismiss:
                dismissAppScreen()
            }
            if priorState == appScreenPolicy.state { sendAppScreenState(on: link) }
        case let .setLowPowerMode(requestID, target):
            setLowPower(target, requestID: requestID, on: link)
        case let .acknowledgement(sequence, rssi):
            if receive(BLEProtocol.Acknowledgement(sequence: sequence, rssi: rssi)) {
                isSubscribed = true
                responseWasMissed = false
                if monitoringEnabled {
                    sendStatus(tracker.lossStartedAt == nil ? .nearby : .weakSignal, on: link)
                }
            }
        default:
            break
        }
    }

    private func beginPairing() -> Bool {
        closePairingSession()
        cancelPairingOffer(status: "")
        do {
            let local = try identityStore.loadOrCreateLocalIdentity()
            let offer = PairingOffer(
                id: UUID(),
                macIdentityID: local.id,
                macPublicKey: local.publicKey,
                expiresAt: ContinuousClock.now.advanced(by: PairingOffer.lifetime),
                secret: try identityStore.makePairingSecret()
            )
            pairingCodeImage = try PairingQRCode.makeImage(for: offer)
            pairingOffer = offer
            pairingSecondsRemaining = 120
            pairingStatus = "Scan this one-use code with the phone. Pairing expires in two minutes."
            pairingExpiryTask = Task { [weak self] in
                try? await ContinuousClock().sleep(until: offer.expiresAt)
                guard !Task.isCancelled, let self, self.pairingOffer?.id == offer.id else { return }
                self.closePairingSession()
                self.cancelPairingOffer(status: "The pairing code expired. Start again to create a new one.")
            }
            return true
        } catch {
            pairingStatus = "Could not create a secure pairing code. Check Keychain access and try again."
            pairingCapability = .unavailable("Secure identity storage is unavailable.")
            return false
        }
    }

    private func closePairingSession() {
        let oldLink = pairingLink
        if let oldLink { pairingSession?.close(oldLink) }
        pairingSession = nil
        pairingLink = nil
        candidateID = nil
        securePeerID = nil
        pendingPhoneFingerprint = nil
        if let oldLink {
            peripheral.closeSecureLink(oldLink)
        } else {
            peripheral.closeCurrentLink()
        }
        if pairingOffer != nil {
            cancelPairingOffer(status: "The pairing connection ended. Create a fresh code to try again.")
        }
        clearOperationalState(resetPresence: true)
    }

    private func cancelPairingOffer(status: String) {
        pairingExpiryTask?.cancel()
        pairingExpiryTask = nil
        pairingOffer?.invalidate()
        pairingOffer = nil
        pairingCodeImage = nil
        pairingSecondsRemaining = 0
        pendingPhoneFingerprint = nil
        pairingStatus = status
    }

    private static func fingerprint(_ key: PeerPublicKey?) -> String? {
        guard let key else { return nil }
        return fingerprint(key.data)
    }

    private static func fingerprint(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).prefix(6).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private func handle(_ event: MacTransportEvent) {
        switch event {
        case let .bluetoothState(state):
            bluetoothState = state
            logger?.log("bluetooth_state", details: state)
            if state != "Bluetooth on" {
                closePairingSession()
                clearOperationalState(resetPresence: true)
            } else if monitoringEnabled {
                beginMonitoringEpoch()
            } else if appScreenPolicy.state == .active {
                startReturnOnlySampling()
            }
        case let .secureLinkOpened(link):
            beginSession(on: link)
        case let .secureRecord(link, record):
            receiveSecureRecord(record, on: link)
        case let .secureLinkClosed(link):
            guard pairingLink == link else { return }
            if bluetoothState == "Bluetooth on" {
                recordAwayEvidence(at: .now)
            }
            pairingSession?.close(link)
            pairingSession = nil
            pairingLink = nil
            candidateID = nil
            securePeerID = nil
            pendingPhoneFingerprint = nil
            if pairingOffer != nil {
                cancelPairingOffer(status: "The pairing connection ended. Create a fresh code to try again.")
            }
            clearOperationalState(resetPresence: tracker.lossStartedAt == nil)
        case let .log(event, details):
            logger?.log(event, details: details)
        }
    }

    private func receive(_ acknowledgement: BLEProtocol.Acknowledgement) -> Bool {
        guard let expected = outstandingSequence, acknowledgement.sequence == expected else {
            logger?.log("invalid_acknowledgement")
            return false
        }
        let now = ContinuousClock.now
        let wasCountingDown = tracker.lossStartedAt != nil
        schedule.acknowledge(acknowledgement.sequence, at: now)
        let wasAway = tracker.lossStartedAt != nil
        tracker.observeRSSI(acknowledgement.rssi, at: now)
        if !wasAway, tracker.lossStartedAt != nil {
            recordAwayEvidence(at: now)
        }
        if let rssi = acknowledgement.rssi {
            if rssi > tracker.threshold.rawValue { lastKnownAway = false }
            if rssi > tracker.threshold.rawValue, appScreenPolicy.observeFreshStrongPresence() {
                updateAppScreenState()
            }
        }
        lastRSSI = acknowledgement.rssi
        if !wasCountingDown, tracker.lossStartedAt != nil, let rssi = acknowledgement.rssi {
            logger?.log("weak_signal", sequence: acknowledgement.sequence, rssi: rssi,
                        details: "threshold_dbm=\(tracker.threshold.rawValue)")
        } else if wasCountingDown, tracker.lossStartedAt == nil, let rssi = acknowledgement.rssi {
            logger?.log("signal_recovered", sequence: acknowledgement.sequence, rssi: rssi)
        }
        logger?.log("acknowledgement", sequence: acknowledgement.sequence, rssi: acknowledgement.rssi,
                    details: acknowledgement.rssi == nil ? "rssi_unavailable" : "")
        outstandingSequence = nil
        refreshDisplay(at: now)
        return true
    }

    private func refreshDisplay(at now: ContinuousClock.Instant = .now) {
        countdown = tracker.secondsRemaining(at: now)
        if let offer = pairingOffer {
            let remaining = now.duration(to: offer.expiresAt).components
            pairingSecondsRemaining = max(0, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
        }
        guard monitoringEnabled || appScreenPolicy.state == .active else { return }
        if let link = pairingLink, securePeerID != nil,
           schedule.responseTimedOut(at: now), !responseWasMissed {
            responseWasMissed = true
            let wasAway = tracker.lossStartedAt != nil
            tracker.missedChallenge(at: now)
            if !wasAway, tracker.lossStartedAt != nil {
                recordAwayEvidence(at: now)
            }
            if monitoringEnabled { sendStatus(.signalLost, on: link) }
        }
        if monitoringEnabled, tracker.takeWouldLock(at: now), let started = tracker.lossStartedAt {
            logger?.log("app_screen_activated", sequence: outstandingSequence,
                        details: "elapsed_seconds=\(started.duration(to: now).components.seconds)")
            if appScreenPolicy.activateAutomatically() {
                appScreenActivationID = UUID()
                updateAppScreenState()
            }
        }
    }

    private func beginMonitoringEpoch() {
        monitoringTask?.cancel()
        monitoringTask = nil
        clearOperationalState(resetPresence: true)
        guard monitoringEnabled || appScreenPolicy.state == .active,
              bluetoothState == "Bluetooth on",
              let session = pairingSession, let link = pairingLink, securePeerID != nil else { return }
        if monitoringEnabled {
            pairingStatus = "Waiting for authenticated iPhone."
            sendStatus(.waiting, on: link)
        }
        monitoringTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await ContinuousClock().sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled,
                      self.monitoringEnabled || self.appScreenPolicy.state == .active,
                      self.pairingSession === session, self.pairingLink == link else { return }
                let now = ContinuousClock.now
                if let action = self.schedule.nextAction(at: now) {
                    do {
                        let effects = try session.send(.challenge(sequence: action.sequence), on: link)
                        self.process(effects, on: link)
                        self.schedule.didQueue(action, at: now)
                        self.outstandingSequence = action.sequence
                    } catch {
                        self.closePairingSession()
                        return
                    }
                }
                self.refreshDisplay(at: now)
            }
        }
    }

    private func pauseMonitoring() {
        monitoringTask?.cancel()
        monitoringTask = nil
        clearOperationalState(resetPresence: true)
        startReturnOnlySampling()
        if monitoringTask != nil { return }
        if let link = pairingLink, securePeerID != nil { sendStatus(.unavailable, on: link) }
    }

    private func startReturnOnlySampling() {
        guard appScreenPolicy.state == .active,
              !monitoringEnabled,
              bluetoothState == "Bluetooth on",
              let session = pairingSession, let link = pairingLink, securePeerID != nil else {
            return
        }
        guard monitoringTask == nil else { return }
        monitoringTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await ContinuousClock().sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled, self.appScreenPolicy.state == .active,
                      !self.monitoringEnabled, self.pairingSession === session,
                      self.pairingLink == link else { return }
                let now = ContinuousClock.now
                if let action = self.schedule.nextAction(at: now) {
                    do {
                        let effects = try session.send(.challenge(sequence: action.sequence), on: link)
                        self.process(effects, on: link)
                        self.schedule.didQueue(action, at: now)
                        self.outstandingSequence = action.sequence
                    } catch {
                        self.closePairingSession()
                        return
                    }
                }
                self.refreshDisplay(at: now)
            }
        }
    }

    private func recordAwayEvidence(at time: ContinuousClock.Instant) {
        lastKnownAway = true
        tracker.missedChallenge(at: time)
        appScreenPolicy.observeAway()
        if appScreenPolicy.state == .active { updateAppScreenState() }
    }

    private func clearOperationalState(resetPresence: Bool) {
        monitoringTask?.cancel()
        monitoringTask = nil
        responseWasMissed = false
        isSubscribed = false
        lastRSSI = nil
        outstandingSequence = nil
        schedule.clearPendingChallenge()
        if resetPresence { tracker = PresenceTracker(threshold: signalThreshold, duration: countdownDuration) }
        countdown = nil
    }

    private func dismissAppScreen() {
        guard appScreenPolicy.state == .active else { return }
        appScreenPolicy.dismiss()
        appScreenActivationID = nil
        updateAppScreenState()
    }

    private func updateAppScreenState() {
        let newState = appScreenPolicy.state
        guard appScreenState != newState else { return }
        appScreenState = newState
        if newState == .active {
            appScreenOverlayController.present()
            startReturnOnlySampling()
        } else {
            appScreenOverlayController.dismiss()
            if !monitoringEnabled {
                monitoringTask?.cancel()
                monitoringTask = nil
                schedule.clearPendingChallenge()
                outstandingSequence = nil
            }
        }
        broadcastAppScreenState()
    }

    private func sendAppScreenState(on link: LinkID) {
        guard pairingLink == link, let session = pairingSession, securePeerID != nil else { return }
        do { process(try session.send(.appScreenState(appScreenState), on: link), on: link) }
        catch { closePairingSession() }
    }

    private func authenticateForAppScreenDismissal() {
        guard appScreenPolicy.state == .active, let activationID = appScreenActivationID else { return }
        let context = LAContext()
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: "Authenticate to return to your Mac") { [weak self] success, _ in
            guard success else { return }
            Task { @MainActor [weak self] in
                guard let self, self.appScreenActivationID == activationID,
                      self.appScreenPolicy.state == .active else { return }
                self.dismissAppScreen()
            }
        }
    }

    private func sendStatus(_ status: MacStatus, on link: LinkID) {
        guard pairingLink == link, let session = pairingSession, securePeerID != nil else { return }
        do { process(try session.send(.status(status), on: link), on: link) }
        catch { closePairingSession() }
    }

    private func sendThreshold(on link: LinkID) {
        guard pairingLink == link, let session = pairingSession, securePeerID != nil else { return }
        do { process(try session.send(.threshold(signalThreshold.rawValue), on: link), on: link) }
        catch { closePairingSession() }
    }

    private func sendCountdownDuration(on link: LinkID) {
        guard pairingLink == link, let session = pairingSession, securePeerID != nil else { return }
        do { process(try session.send(.countdownDuration(UInt16(countdownDuration.seconds)), on: link), on: link) }
        catch { closePairingSession() }
    }

    private func sendMacBatteryLevel(_ percentage: UInt8?, on link: LinkID) {
        guard pairingLink == link, let session = pairingSession, securePeerID != nil else { return }
        do { process(try session.send(.macBatteryLevel(percentage), on: link), on: link) }
        catch { closePairingSession() }
    }
}
