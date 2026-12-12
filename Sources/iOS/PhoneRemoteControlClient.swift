import Foundation
import Network

@MainActor
protocol PhoneRemoteConnection: AnyObject, Sendable {
    var onState: (@Sendable (NWConnection.State) -> Void)? { get set }
    func start()
    func cancel()
    func receive(_ completion: @escaping @Sendable (Data?, Bool, Error?) -> Void)
    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void)
}

@MainActor
private final class PhoneNetworkConnection: PhoneRemoteConnection {
    private let connection: NWConnection
    var onState: (@Sendable (NWConnection.State) -> Void)? {
        didSet { connection.stateUpdateHandler = onState }
    }

    init(address: String, port: UInt16) {
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }

    func start() { connection.start(queue: .main) }
    func cancel() { connection.cancel() }
    func receive(_ completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            completion(data, complete, error)
        }
    }
    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        connection.send(content: data, completion: .contentProcessed(completion))
    }
}

@MainActor
final class PhoneRemoteControlClient {
    enum State: Equatable {
        case disconnected
        case connecting
        case authenticating
        case ready
        case awaitingResponse
        case unavailable
        case authenticationFailed
    }

    var onLowPowerSnapshot: ((LowPowerSnapshot) -> Void)?
    var onStateChange: ((State, AppScreenState?) -> Void)?

    private let store: PeerIdentityStore
    private var connection: PhoneRemoteConnection?
    private let makeConnection: (String, UInt16) -> PhoneRemoteConnection
    private var session: PeerSession?
    private var link: LinkID?
    private var framer = TCPRecordFramer()
    private var deadlineTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private(set) var state: State = .disconnected
    private(set) var appScreenState: AppScreenState?
    var hasActiveRoute: Bool { state == .ready || state == .awaitingResponse }

    init(store: PeerIdentityStore, makeConnection: ((String, UInt16) -> PhoneRemoteConnection)? = nil) {
        self.store = store
        self.makeConnection = makeConnection ?? { PhoneNetworkConnection(address: $0, port: $1) }
    }

    func connect(address: String, port: UInt16) {
        guard connection == nil, Self.isIPv4(address), port > 0 else { return }
        guard (try? store.pairedIdentity()) != nil else {
            update(.unavailable, state: nil)
            return
        }
        update(.connecting, state: nil)
        generation &+= 1
        let generation = self.generation
        framer = TCPRecordFramer()
        let link = LinkID(rawValue: UUID())
        let secure = PeerSession(role: .phone, store: store, intent: .reconnect)
        self.link = link
        session = secure
        secure.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in self?.handle(event, on: link) }
        }
        let connection = makeConnection(address, port)
        self.connection = connection
        scheduleDeadline(.connection, link: link, generation: generation)
        connection.onState = { [weak self] next in
            Task { @MainActor [weak self] in self?.handle(next, connection: connection, link: link) }
        }
        connection.start()
    }

    func disconnect() {
        deadlineTask?.cancel()
        deadlineTask = nil
        generation &+= 1
        if let link { session?.close(link) }
        session?.onEvent = nil
        session = nil
        link = nil
        connection?.onState = nil
        connection?.cancel()
        connection = nil
        framer = TCPRecordFramer()
        update(.disconnected, state: nil)
    }

    func send(_ command: AppScreenCommand) {
        guard state == .ready, let state = appScreenState, let link, let session else { return }
        let expected: AppScreenCommand = state == .active ? .dismiss : .activate
        guard command == expected else { return }
        do {
            process(try session.send(.appScreenCommand(command), on: link), link: link)
            guard self.link == link else { return }
            update(.awaitingResponse, state: nil)
            scheduleDeadline(.response, link: link, generation: generation)
        }
        catch { fail(link: link) }
    }

    var canSendLowPower: Bool {
        guard hasActiveRoute, let link, let session else { return false }
        return session.peerCapabilities(on: link) & PeerCapability.lowPowerReceive != 0
    }

    func sendLowPower(id: UInt32, target: LowPowerTarget) -> Bool {
        guard canSendLowPower, let link, let session else { return false }
        do {
            process(try session.send(.setLowPowerMode(requestID: id, target: target), on: link), link: link)
            return self.link == link
        } catch {
            fail(link: link)
            return false
        }
    }

    private func handle(_ next: NWConnection.State, connection: PhoneRemoteConnection, link: LinkID) {
        guard self.connection === connection, self.link == link else { return }
        switch next {
        case .ready:
            scheduleDeadline(.authentication, link: link, generation: generation)
            do {
                guard let session else { throw PeerSessionError.invalidState }
                process(try session.start(on: link), link: link)
                update(.authenticating, state: nil)
                receive(on: connection, link: link)
            } catch { fail(link: link, error: error as? PeerSessionError) }
        case .failed, .cancelled:
            fail(link: link)
        default:
            break
        }
    }

    private func receive(on connection: PhoneRemoteConnection, link: LinkID) {
        connection.receive { [weak self] data, complete, error in
            Task { @MainActor [weak self] in
                guard let self, self.connection === connection, self.link == link else { return }
                if let error { self.fail(link: link, error: error as? PeerSessionError); return }
                do {
                    if let data, !data.isEmpty {
                        for record in try self.framer.append(data) {
                            guard let session = self.session else { throw PeerSessionError.invalidState }
                            self.process(try session.receive(record, from: link), link: link)
                        }
                    }
                    if complete { self.fail(link: link) }
                    else { self.receive(on: connection, link: link) }
                } catch { self.fail(link: link, error: error as? PeerSessionError) }
            }
        }
    }

    private func process(_ effects: SessionEffects, link: LinkID) {
        guard self.link == link, let connection else { return }
        for event in effects.events { handle(event, on: link) }
        for record in effects.outbound {
            guard record.link == link, let framed = try? TCPRecordFramer.frame(record.bytes) else {
                fail(link: link)
                return
            }
            connection.send(framed) { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor [weak self] in self?.fail(link: link) }
            }
        }
    }

    private func handle(_ event: PeerSessionEvent, on link: LinkID) {
        guard self.link == link else { return }
        switch event {
        case .ready:
            scheduleDeadline(.snapshot, link: link, generation: generation)
            update(.ready, state: nil)
        case let .received(verified):
            switch verified.message {
            case let .appScreenState(value):
                deadlineTask?.cancel()
                deadlineTask = nil
                generation &+= 1
                update(.ready, state: value)
            case let .lowPowerSnapshot(snapshot):
                onLowPowerSnapshot?(snapshot)
            case .status, .threshold, .countdownDuration, .macBatteryLevel, .challenge:
                break
            case .pairingPrepared, .pairingAccepted, .pairingComplete, .acknowledgement, .appScreenCommand, .setLowPowerMode:
                fail(link: link)
            }
        case let .closed(error):
            fail(link: link, error: error)
        case .candidate, .pairingDisplayCleared:
            fail(link: link)
        }
    }

    private func fail(link: LinkID, error: PeerSessionError? = nil) {
        guard self.link == link else { return }
        deadlineTask?.cancel()
        deadlineTask = nil
        generation &+= 1
        if let connection { connection.onState = nil; connection.cancel() }
        connection = nil
        session?.onEvent = nil
        session?.close(link)
        session = nil
        self.link = nil
        framer = TCPRecordFramer()
        let state: State = error == .authenticationFailed || error == .wrongPeer ? .authenticationFailed : .unavailable
        update(state, state: nil)
    }

    private enum Deadline {
        case connection, authentication, snapshot, response

        var duration: Duration {
            switch self {
            case .connection: .seconds(10)
            case .authentication: .seconds(10)
            case .snapshot: .seconds(5)
            case .response: .seconds(5)
            }
        }
    }

    private func scheduleDeadline(_ deadline: Deadline, link: LinkID, generation: UInt64) {
        deadlineTask?.cancel()
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: deadline.duration)
            guard !Task.isCancelled, let self,
                  self.generation == generation, self.link == link else { return }
            self.fail(link: link)
        }
    }

    private func update(_ state: State, state appScreenState: AppScreenState?) {
        self.state = state
        self.appScreenState = appScreenState
        onStateChange?(state, appScreenState)
    }

    private static func isIPv4(_ value: String) -> Bool {
        let octets = value.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = Int(part) else { return false }
            return (0...255).contains(value)
        }
    }
}
