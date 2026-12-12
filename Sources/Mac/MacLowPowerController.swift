import Foundation
import ServiceManagement

protocol LowPowerControlling {
    var status: SMAppService.Status { get }
    func register() throws
    func unregisterAfterDisable() async throws
    func unregisterPending() async throws
    func connect(onError: @escaping (Error) -> Void) -> LowPowerXPC
    func disconnect()
}

extension LowPowerClient: LowPowerControlling {
    func unregisterPending() async throws {
        try await SMAppService.daemon(plistName: "com.nearbutfar.mac.lowpower.plist").unregister()
    }
}

@MainActor
final class MacLowPowerController {
    var onStateChange: ((String, Bool, Bool, Bool) -> Void)?
    var onBroadcast: ((LowPowerSnapshot) -> Void)?
    var onSend: ((LowPowerSnapshot, LinkID) -> Void)?
    var hasActiveSessions: () -> Bool = { false }
    private(set) var lowPowerStatus = "Remote Low Power Mode is off." { didSet { stateChanged() } }
    private(set) var lowPowerEnabled = false { didSet { stateChanged() } }
    private(set) var lowPowerBusy = false { didSet { stateChanged() } }
    private(set) var lowPowerRemovable = false { didSet { stateChanged() } }
    private let preferences: UserDefaults
    private static let preferenceKey = "remoteLowPowerEnabled"
    private let lowPowerClient: LowPowerControlling
    private var lowPowerGeneration = 0
    private var lowPowerReadGeneration = 0
    private var lowPowerRefreshPending = false
    private var lowPowerWritePending = false
    private var lowPowerWriteGeneration = 0
    private var lowPowerTimer: Timer?
    private var lowPowerSetupDeadline: Task<Void, Never>?
    private var lowPowerReadDeadline: Task<Void, Never>?
    private var lowPowerWriteDeadline: Task<Void, Never>?
    private let lowPowerTimeout: Duration
    private var lowPowerSnapshot = LowPowerSnapshot(battery: .unknown, adapter: .unknown, availability: .disabled, requestID: nil, outcome: nil)

    init(client: LowPowerControlling = LowPowerClient(), timeout: Duration = .seconds(5), preferences: UserDefaults = .standard) {
        lowPowerClient = client
        lowPowerTimeout = timeout
        self.preferences = preferences
        lowPowerRemovable = Self.isRegistered(client.status)
    }

    func restoreLowPower() {
        lowPowerRemovable = Self.isRegistered(lowPowerClient.status)
        if lowPowerClient.status == .requiresApproval {
            lowPowerStatus = "Approve Near But Far in System Settings > General > Login Items & Extensions, then try again."
            publishLowPowerAvailability(.setupRequired)
            return
        }
        guard preferences.bool(forKey: Self.preferenceKey) else { return }
        guard lowPowerClient.status == .enabled else {
            lowPowerStatus = lowPowerClient.status == .notFound
                ? "The Low Power Mode helper could not be found. Quit and reopen Near But Far, then try setup again."
                : "The Low Power Mode helper is unavailable. Try setup again."
            publishLowPowerAvailability(.unavailable)
            return
        }
        setupLowPower()
    }

    func setupLowPower() {
        guard !lowPowerBusy, !lowPowerEnabled else { return }
        lowPowerBusy = true
        lowPowerGeneration += 1
        var registrationError: Error?
        if lowPowerClient.status == .notRegistered || lowPowerClient.status == .notFound {
            do { try lowPowerClient.register() }
            catch { registrationError = error }
        }
        do {
            lowPowerRemovable = Self.isRegistered(lowPowerClient.status)
            switch lowPowerClient.status {
            case .enabled:
                break
            case .requiresApproval:
                lowPowerBusy = false
                lowPowerStatus = "Approve Near But Far in System Settings > General > Login Items & Extensions, then try again."
                publishLowPowerAvailability(.setupRequired)
                return
            case .notFound:
                if let registrationError { throw registrationError }
                lowPowerBusy = false
                lowPowerStatus = "The Low Power Mode helper could not be found. Quit and reopen Near But Far, then try setup again."
                publishLowPowerAvailability(.unavailable)
                return
            case .notRegistered:
                if let registrationError { throw registrationError }
                lowPowerBusy = false
                lowPowerStatus = "The Low Power Mode helper could not be registered. Try setup again."
                publishLowPowerAvailability(.unavailable)
                return
            @unknown default:
                if let registrationError { throw registrationError }
                lowPowerBusy = false
                lowPowerStatus = "The Low Power Mode helper is unavailable. Try setup again."
                publishLowPowerAvailability(.unavailable)
                return
            }
            let generation = lowPowerGeneration
            lowPowerSetupDeadline?.cancel()
            lowPowerSetupDeadline = Task { [weak self] in
                try? await Task.sleep(for: self?.lowPowerTimeout ?? .seconds(5))
                guard !Task.isCancelled else { return }
                self?.lowPowerConnectionFailed(generation)
            }
            lowPowerClient.connect(onError: { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.lowPowerBusy, !self.lowPowerEnabled else { return }
                    self.lowPowerConnectionFailed(generation)
                }
            }).enable { [weak self] accepted in
                Task { @MainActor in
                    guard let self, generation == self.lowPowerGeneration, self.lowPowerBusy, !self.lowPowerEnabled else { return }
                    self.lowPowerSetupDeadline?.cancel()
                    self.lowPowerSetupDeadline = nil
                    self.lowPowerBusy = false
                    self.lowPowerEnabled = accepted
                    if accepted { self.preferences.set(true, forKey: Self.preferenceKey) }
                    self.lowPowerStatus = accepted ? "Remote Low Power Mode is enabled." : "The helper could not enable remote control."
                    if accepted { self.refreshLowPower(); self.updateLowPowerObservation() }
                    else { self.publishLowPowerAvailability(.unavailable) }
                }
            }
        } catch {
            lowPowerBusy = false
            lowPowerRemovable = Self.isRegistered(lowPowerClient.status)
            if lowPowerClient.status == .requiresApproval {
                lowPowerStatus = "Approve Near But Far in System Settings > General > Login Items & Extensions, then try again."
                publishLowPowerAvailability(.setupRequired)
                return
            }
            let error = error as NSError
            let allowedDomains = [NSCocoaErrorDomain, NSPOSIXErrorDomain, "SMAppServiceErrorDomain"]
            let domain = allowedDomains.contains(error.domain) ? error.domain : "other"
            lowPowerStatus = "Helper registration failed (\(domain), code \(error.code)). Try setup again."
            publishLowPowerAvailability(.unavailable)
        }
    }

    private static func isRegistered(_ status: SMAppService.Status) -> Bool {
        status == .enabled || status == .requiresApproval
    }

    func disableLowPower() {
        lowPowerGeneration += 1
        let pendingApproval = lowPowerClient.status == .requiresApproval
        preferences.set(false, forKey: Self.preferenceKey)
        cancelLowPowerDeadlines()
        lowPowerEnabled = false
        lowPowerWritePending = false
        lowPowerRefreshPending = false
        lowPowerBusy = true
        lowPowerTimer?.invalidate()
        lowPowerTimer = nil
        lowPowerStatus = "Disabling remote Low Power Mode…"
        publishLowPowerAvailability(.disabled)
        Task {
            do {
                if pendingApproval {
                    lowPowerClient.disconnect()
                    try await lowPowerClient.unregisterPending()
                }
                else { try await lowPowerClient.unregisterAfterDisable() }
                lowPowerRemovable = Self.isRegistered(lowPowerClient.status)
                lowPowerStatus = "Remote Low Power Mode is off."
            } catch {
                lowPowerStatus = "Could not confirm helper removal. Remote control is disabled in this app; check Login Items & Extensions."
            }
            lowPowerBusy = false
        }
    }

    private func cancelLowPowerDeadlines() {
        lowPowerSetupDeadline?.cancel()
        lowPowerReadDeadline?.cancel()
        lowPowerWriteDeadline?.cancel()
        lowPowerSetupDeadline = nil
        lowPowerReadDeadline = nil
        lowPowerWriteDeadline = nil
    }

    private func lowPowerConnectionFailed(_ generation: Int) {
        guard generation == lowPowerGeneration else { return }
        lowPowerGeneration += 1
        preferences.set(false, forKey: Self.preferenceKey)
        cancelLowPowerDeadlines()
        lowPowerEnabled = false
        lowPowerWritePending = false
        lowPowerRefreshPending = false
        lowPowerBusy = false
        lowPowerRemovable = Self.isRegistered(lowPowerClient.status)
        lowPowerClient.disconnect()
        lowPowerTimer?.invalidate()
        lowPowerTimer = nil
        lowPowerStatus = "The Low Power Mode helper is unavailable. Set it up again."
        publishLowPowerAvailability(.unavailable)
    }

    private func publishLowPowerAvailability(_ availability: LowPowerAvailability) {
        lowPowerSnapshot = LowPowerSnapshot(battery: .unknown, adapter: .unknown, availability: availability, requestID: nil, outcome: nil)
        broadcastLowPower(lowPowerSnapshot)
    }

    func updateLowPowerObservation() {
        let active = hasActiveSessions()
        if lowPowerEnabled && active && lowPowerTimer == nil {
            lowPowerTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.updateLowPowerObservation()
                    if self.lowPowerTimer != nil { self.refreshLowPower() }
                }
            }
        } else if !lowPowerEnabled || !active {
            lowPowerTimer?.invalidate()
            lowPowerTimer = nil
        }
    }

    func refreshLowPower() {
        guard lowPowerEnabled else { broadcastLowPower(lowPowerSnapshot); return }
        guard !lowPowerWritePending, lowPowerReadDeadline == nil else {
            lowPowerRefreshPending = true
            return
        }
        lowPowerRefreshPending = false
        let generation = lowPowerGeneration
        lowPowerReadGeneration += 1
        let readGeneration = lowPowerReadGeneration
        lowPowerReadDeadline?.cancel()
        lowPowerReadDeadline = Task { [weak self] in
            try? await Task.sleep(for: self?.lowPowerTimeout ?? .seconds(5))
            guard !Task.isCancelled, let self, self.lowPowerReadGeneration == readGeneration else { return }
            self.lowPowerConnectionFailed(generation)
        }
        lowPowerClient.connect(onError: { [weak self] _ in
            Task { @MainActor in
                guard let self, generation == self.lowPowerGeneration, readGeneration == self.lowPowerReadGeneration else { return }
                self.lowPowerConnectionFailed(generation)
            }
        }).read { [weak self] battery, adapter, _, permitted in
            Task { @MainActor in
                guard let self, generation == self.lowPowerGeneration, readGeneration == self.lowPowerReadGeneration else { return }
                self.lowPowerReadDeadline?.cancel()
                self.lowPowerReadDeadline = nil
                self.lowPowerReadGeneration += 1
                self.receivedLowPower(battery, adapter, failed: false, permitted: permitted, generation: generation, requestID: nil, target: nil, link: nil)
                if self.lowPowerRefreshPending { self.refreshLowPower() }
            }
        }
    }

    func setLowPower(_ target: LowPowerTarget, requestID: UInt32, on link: LinkID) {
        guard lowPowerEnabled, !lowPowerBusy, !lowPowerWritePending, lowPowerReadDeadline == nil, lowPowerSnapshot.availability == .available else {
            let failed = LowPowerSnapshot(battery: lowPowerSnapshot.battery, adapter: lowPowerSnapshot.adapter, availability: lowPowerSnapshot.availability, requestID: requestID, outcome: .failed)
            sendLowPower(failed, on: link)
            return
        }
        lowPowerWritePending = true
        lowPowerWriteGeneration += 1
        let writeGeneration = lowPowerWriteGeneration
        lowPowerReadGeneration += 1
        lowPowerReadDeadline?.cancel()
        lowPowerReadDeadline = nil
        let generation = lowPowerGeneration
        lowPowerWriteDeadline = Task { [weak self] in
            try? await Task.sleep(for: self?.lowPowerTimeout ?? .seconds(5))
            guard !Task.isCancelled, let self, generation == self.lowPowerGeneration, writeGeneration == self.lowPowerWriteGeneration else { return }
            self.lowPowerConnectionFailed(generation)
            self.sendLowPower(LowPowerSnapshot(battery: .unknown, adapter: .unknown, availability: .unavailable, requestID: requestID, outcome: .failed), on: link)
        }
        lowPowerClient.connect(onError: { [weak self] _ in
            Task { @MainActor in
                guard let self, generation == self.lowPowerGeneration, writeGeneration == self.lowPowerWriteGeneration, self.lowPowerWritePending else { return }
                self.lowPowerConnectionFailed(generation)
                self.sendLowPower(LowPowerSnapshot(battery: .unknown, adapter: .unknown, availability: .unavailable, requestID: requestID, outcome: .failed), on: link)
            }
        }).set(target == .on) { [weak self] battery, adapter, failed, permitted in
            Task { @MainActor in
                guard let self, writeGeneration == self.lowPowerWriteGeneration, self.lowPowerWritePending else { return }
                self.receivedLowPower(battery, adapter, failed: failed, permitted: permitted, generation: generation, requestID: requestID, target: target, link: link)
            }
        }
    }

    private func receivedLowPower(_ battery: Int, _ adapter: Int, failed: Bool, permitted: Bool, generation: Int, requestID: UInt32?, target: LowPowerTarget?, link: LinkID?) {
        guard generation == lowPowerGeneration, lowPowerEnabled else { return }
        guard permitted else {
            lowPowerConnectionFailed(generation)
            if let requestID, let link {
                sendLowPower(LowPowerSnapshot(battery: .unknown, adapter: .unknown, availability: .unavailable, requestID: requestID, outcome: .failed), on: link)
            }
            return
        }
        if requestID != nil {
            guard lowPowerWritePending else { return }
            lowPowerWriteDeadline?.cancel()
            lowPowerWriteDeadline = nil
            lowPowerWritePending = false
        }
        func value(_ raw: Int) -> LowPowerValue {
            switch raw { case 0: return .off; case 1: return .on; default: return .unknown }
        }
        let batteryValue = value(battery)
        let adapterValue = value(adapter)
        let availability: LowPowerAvailability = batteryValue == .unknown || adapterValue == .unknown ? .unavailable : .available
        lowPowerSnapshot = LowPowerSnapshot(battery: batteryValue, adapter: adapterValue, availability: availability, requestID: nil, outcome: nil)
        broadcastLowPower(lowPowerSnapshot)
        if let requestID, let target, let link {
            let expected: LowPowerValue = target == .on ? .on : .off
            let confirmed = !failed && availability == .available && batteryValue == expected && adapterValue == expected
            sendLowPower(LowPowerSnapshot(battery: batteryValue, adapter: adapterValue, availability: availability, requestID: requestID, outcome: confirmed ? .confirmed : .failed), on: link)
            if lowPowerRefreshPending { refreshLowPower() }
        }
    }

    func shutdown() {
        lowPowerGeneration += 1
        cancelLowPowerDeadlines()
        lowPowerEnabled = false
        lowPowerRefreshPending = false
        lowPowerTimer?.invalidate()
        lowPowerTimer = nil
        lowPowerClient.disconnect()
    }

    private func stateChanged() {
        onStateChange?(lowPowerStatus, lowPowerEnabled, lowPowerBusy, lowPowerRemovable)
    }

    private func broadcastLowPower(_ snapshot: LowPowerSnapshot) { onBroadcast?(snapshot) }
    private func sendLowPower(_ snapshot: LowPowerSnapshot, on link: LinkID) { onSend?(snapshot, link) }
}
