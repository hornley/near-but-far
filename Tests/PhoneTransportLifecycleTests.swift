import XCTest
import CryptoKit
import Network

@MainActor
final class PhoneTransportLifecycleTests: XCTestCase {
    func testRoutesSendOnceAndRequireFreshSnapshotAfterDrop() {
        let model = PhoneModel()
        let snapshot = LowPowerSnapshot(battery: .off, adapter: .off, availability: .available, requestID: nil, outcome: nil)
        var bluetooth: [UInt32] = []
        var remote: [UInt32] = []
        func send(_ id: UInt32) {
            PhoneLowPowerTransport.send(.on, model: model, routeAvailable: true, id: id,
                                        sendBluetooth: { id, _ in bluetooth.append(id); return true },
                                        sendRemote: { id, _ in remote.append(id); return true })
        }
        model.didUpdateRemoteSession(ready: true, appScreenState: nil)
        model.receiveLowPowerSnapshot(snapshot, route: .remote)
        send(1)
        send(2)
        XCTAssertEqual(remote, [1])
        model.didUpdateRemoteSession(ready: false, appScreenState: nil)
        model.didUpdateRemoteSession(ready: true, appScreenState: nil)
        send(3)
        XCTAssertEqual(remote, [1])
        model.receiveLowPowerSnapshot(snapshot, route: .remote)
        model.didAuthenticate(peerID: UUID())
        send(4)
        XCTAssertEqual(remote, [1])
        XCTAssertTrue(bluetooth.isEmpty)
        model.receiveLowPowerSnapshot(snapshot, route: .bluetooth)
        send(5)
        XCTAssertEqual(bluetooth, [5])
        model.didDisconnect(cause: .transportLost, at: .now)
        model.didAuthenticate(peerID: UUID())
        send(6)
        XCTAssertEqual(bluetooth, [5])
        model.receiveLowPowerSnapshot(snapshot, route: .bluetooth)
        XCTAssertEqual(bluetooth, [5])
    }

    func testRemoteAuthenticatedSendAndReconnectDoesNotReplay() async throws {
        let phoneKey = Curve25519.KeyAgreement.PrivateKey()
        let macKey = Curve25519.KeyAgreement.PrivateKey()
        let phone = try LocalIdentity(id: UUID(), publicKey: PeerPublicKey(validating: phoneKey.publicKey.rawRepresentation), privateKey: phoneKey.rawRepresentation)
        let mac = try LocalIdentity(id: UUID(), publicKey: PeerPublicKey(validating: macKey.publicKey.rawRepresentation), privateKey: macKey.rawRepresentation)
        let phoneStore = TransportTestStore(identity: phone, peer: mac)
        let macStore = TransportTestStore(identity: mac, peer: phone)
        let first = TransportTestConnection()
        let second = TransportTestConnection()
        var connections = [first, second]
        let client = PhoneRemoteControlClient(store: phoneStore, makeConnection: { _, _ in connections.removeFirst() })
        let macSession = PeerSession(role: .mac, store: macStore, intent: .reconnect)
        let macLink = LinkID(rawValue: UUID())
        _ = try macSession.start(on: macLink)
        client.connect(address: "127.0.0.1", port: 1234)
        first.onState?(.ready)
        await drain()
        let firstRecord = try unframe(XCTUnwrap(first.sent.first))
        let response = try XCTUnwrap(try macSession.receive(firstRecord, from: macLink).outbound.first)
        first.deliver(try TCPRecordFramer.frame(response.bytes))
        await drain()
        let thirdRecord = try unframe(XCTUnwrap(first.sent.last))
        _ = try macSession.receive(thirdRecord, from: macLink)
        let threshold = try XCTUnwrap(try macSession.send(.threshold(-70), on: macLink).outbound.first)
        first.deliver(try TCPRecordFramer.frame(threshold.bytes))
        await drain()
        let snapshot = LowPowerSnapshot(battery: .off, adapter: .off, availability: .available, requestID: nil, outcome: nil)
        let state = try XCTUnwrap(try macSession.send(.lowPowerSnapshot(snapshot), on: macLink).outbound.first)
        first.deliver(try TCPRecordFramer.frame(state.bytes))
        await drain()
        XCTAssertTrue(client.sendLowPower(id: 91, target: .on))
        let command = try unframe(XCTUnwrap(first.sent.last))
        let received = try macSession.receive(command, from: macLink)
        XCTAssertTrue(received.events.contains { if case let .received(value) = $0 { return value.message == .setLowPowerMode(requestID: 91, target: .on) }; return false })
        let oldReceive = try XCTUnwrap(first.receiver)
        client.disconnect()
        client.connect(address: "127.0.0.1", port: 1234)
        oldReceive(nil, true, nil)
        await drain()
        XCTAssertEqual(client.state, .connecting)
        XCTAssertTrue(second.sent.isEmpty)
        XCTAssertFalse(client.sendLowPower(id: 92, target: .off))
        XCTAssertTrue(second.sent.isEmpty)
        client.disconnect()
    }

    private func drain() async {
        for _ in 0..<10 { await Task.yield() }
    }

    private func unframe(_ data: Data) throws -> Data {
        var framer = TCPRecordFramer()
        return try XCTUnwrap(framer.append(data).first)
    }

    func testOldConnectionCallbackCannotAffectReconnectedClient() async throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let identity = try LocalIdentity(id: UUID(), publicKey: PeerPublicKey(validating: key.publicKey.rawRepresentation), privateKey: key.rawRepresentation)
        let store = TransportTestStore(identity: identity)
        let first = TransportTestConnection()
        let second = TransportTestConnection()
        var connections = [first, second]
        let client = PhoneRemoteControlClient(store: store, makeConnection: { _, _ in connections.removeFirst() })
        client.connect(address: "127.0.0.1", port: 1234)
        let oldCallback = try XCTUnwrap(first.onState)
        client.disconnect()
        client.connect(address: "127.0.0.1", port: 1234)
        oldCallback(.cancelled)
        await Task.yield()
        XCTAssertEqual(client.state, .connecting)
        XCTAssertFalse(second.cancelled)
        XCTAssertTrue(first.sent.isEmpty)
        XCTAssertTrue(second.sent.isEmpty)
        client.disconnect()
    }
}

@MainActor
private final class TransportTestConnection: PhoneRemoteConnection {
    var onState: (@Sendable (NWConnection.State) -> Void)?
    var sent: [Data] = []
    var cancelled = false
    var receiver: (@Sendable (Data?, Bool, Error?) -> Void)?
    func deliver(_ data: Data) { receiver?(data, false, nil) }
    func start() {}
    func cancel() { cancelled = true }
    func receive(_ completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) { receiver = completion }
    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) { sent.append(data); completion(nil) }
}

@MainActor
private final class TransportTestStore: PeerIdentityStore {
    let identity: LocalIdentity
    let peer: LocalIdentity
    init(identity: LocalIdentity, peer: LocalIdentity? = nil) { self.identity = identity; self.peer = peer ?? identity }
    func loadOrCreateLocalIdentity() throws -> LocalIdentity { identity }
    func pairedIdentity() throws -> PairedIdentity? { PairedIdentity(id: peer.id, publicKey: peer.publicKey) }
    func replacePairedIdentity(with candidate: PairedIdentity) throws {}
    func forgetPairedIdentity() throws {}
}
