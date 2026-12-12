import XCTest
import CryptoKit

@MainActor
final class LowPowerProtocolTests: XCTestCase {
    func testAuthenticatedRoundTripsAndDirection() throws {
        let (phone, mac, phoneLink, macLink) = try sessions(confirmPhone: true)
        for target in [LowPowerTarget.off, .on] {
            let message = PeerMessage.setLowPowerMode(requestID: 0x12345678, target: target)
            let record = try XCTUnwrap(try phone.send(message, on: phoneLink).outbound.first).bytes
            let effects = try mac.receive(record, from: macLink)
            XCTAssertTrue(effects.events.contains { if case let .received(verified) = $0 { return verified.message == message }; return false })
            XCTAssertThrowsError(try mac.send(message, on: macLink))
        }
        let snapshots = [
            LowPowerSnapshot(battery: .on, adapter: .off, availability: .available, requestID: nil, outcome: nil),
            LowPowerSnapshot(battery: .on, adapter: .on, availability: .available, requestID: 42, outcome: .confirmed),
            LowPowerSnapshot(battery: .unknown, adapter: .off, availability: .unavailable, requestID: 43, outcome: .failed)
        ]
        for snapshot in snapshots {
            let message = PeerMessage.lowPowerSnapshot(snapshot)
            let record = try XCTUnwrap(try mac.send(message, on: macLink).outbound.first).bytes
            let effects = try phone.receive(record, from: phoneLink)
            XCTAssertTrue(effects.events.contains { if case let .received(verified) = $0 { return verified.message == message }; return false })
            XCTAssertThrowsError(try phone.send(message, on: phoneLink))
        }
    }

    func testMalformedPayloadsAndWrongReceiverAreRejected() {
        let invalid: [(UInt8, [UInt8], PeerRole)] = [
            (12, [], .mac), (12, [0, 0, 0, 1, 0], .mac), (12, [0, 0, 0, 1, 3], .mac),
            (12, [0, 0, 0, 1, 1, 0], .mac), (12, [0, 0, 0, 1, 1], .phone),
            (13, [], .phone), (13, [3, 1, 1, 0], .phone), (13, [1, 3, 1, 0], .phone),
            (13, [1, 1, 0, 0], .phone), (13, [1, 1, 1, 1], .phone),
            (13, [1, 1, 1, 0, 0, 0, 0, 1], .phone), (13, [1, 1, 1, 3, 0, 0, 0, 1], .phone),
            (13, [1, 2, 1, 1, 0, 0, 0, 1], .phone), (13, [1, 1, 2, 1, 0, 0, 0, 1], .phone),
            (13, [1, 1, 1, 0], .mac)
        ]
        for (tag, payload, receiver) in invalid {
            XCTAssertThrowsError(try PeerSession.decodeMessage(tag: tag, payload: payload, receiver: receiver))
        }
    }

    func testBeforeConfirmationAndInvalidSnapshotAreRejected() throws {
        let (phone, mac, phoneLink, macLink) = try sessions(confirmPhone: false)
        XCTAssertThrowsError(try phone.send(.setLowPowerMode(requestID: 1, target: .on), on: phoneLink))
        let invalid = LowPowerSnapshot(battery: .on, adapter: .off, availability: .available, requestID: 1, outcome: .confirmed)
        XCTAssertThrowsError(try mac.send(.lowPowerSnapshot(invalid), on: macLink))
        let valid = LowPowerSnapshot(battery: .on, adapter: .off, availability: .available, requestID: nil, outcome: nil)
        let record = try XCTUnwrap(try mac.send(.lowPowerSnapshot(valid), on: macLink).outbound.first).bytes
        XCTAssertThrowsError(try phone.receive(record, from: phoneLink))
    }

    func testPresenceAndScreenMessagesWorkWithLowPowerCapability() throws {
        let (phone, mac, phoneLink, macLink) = try sessions(confirmPhone: true)
        XCTAssertEqual(phone.peerCapabilities(on: phoneLink) & PeerCapability.lowPowerReceive, PeerCapability.lowPowerReceive)
        XCTAssertEqual(mac.peerCapabilities(on: macLink) & PeerCapability.lowPowerReceive, PeerCapability.lowPowerReceive)
        for message in [PeerMessage.challenge(sequence: 3), .appScreenState(.active)] {
            let record = try XCTUnwrap(try mac.send(message, on: macLink).outbound.first).bytes
            XCTAssertTrue(try phone.receive(record, from: phoneLink).events.contains { if case let .received(value) = $0 { return value.message == message }; return false })
        }
        let acknowledgement = PeerMessage.acknowledgement(sequence: 3, rssi: -60)
        let record = try XCTUnwrap(try phone.send(acknowledgement, on: phoneLink).outbound.first).bytes
        XCTAssertTrue(try mac.receive(record, from: macLink).events.contains { if case let .received(value) = $0 { return value.message == acknowledgement }; return false })
        phone.close(phoneLink)
        mac.close(macLink)
        XCTAssertEqual(phone.peerCapabilities(on: phoneLink), 0)
        XCTAssertEqual(mac.peerCapabilities(on: macLink), 0)
    }

    private func sessions(confirmPhone: Bool) throws -> (PeerSession, PeerSession, LinkID, LinkID) {
        let phoneKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 11, count: 32))
        let macKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 12, count: 32))
        let phoneID = UUID()
        let macID = UUID()
        let phoneIdentity = try LocalIdentity(id: phoneID, publicKey: PeerPublicKey(validating: phoneKey.publicKey.rawRepresentation), privateKey: phoneKey.rawRepresentation)
        let macIdentity = try LocalIdentity(id: macID, publicKey: PeerPublicKey(validating: macKey.publicKey.rawRepresentation), privateKey: macKey.rawRepresentation)
        let phoneStore = LowPowerTestStore(local: phoneIdentity, paired: PairedIdentity(id: macID, publicKey: macIdentity.publicKey))
        let macStore = LowPowerTestStore(local: macIdentity, paired: PairedIdentity(id: phoneID, publicKey: phoneIdentity.publicKey))
        let phone = PeerSession(role: .phone, store: phoneStore, intent: .reconnect)
        let mac = PeerSession(role: .mac, store: macStore, intent: .reconnect)
        let phoneLink = LinkID(rawValue: UUID())
        let macLink = LinkID(rawValue: UUID())
        _ = try mac.start(on: macLink)
        let first = try XCTUnwrap(try phone.start(on: phoneLink).outbound.first).bytes
        let second = try XCTUnwrap(try mac.receive(first, from: macLink).outbound.first).bytes
        let third = try XCTUnwrap(try phone.receive(second, from: phoneLink).outbound.first).bytes
        _ = try mac.receive(third, from: macLink)
        if confirmPhone {
            let threshold = try XCTUnwrap(try mac.send(.threshold(-70), on: macLink).outbound.first).bytes
            _ = try phone.receive(threshold, from: phoneLink)
        }
        return (phone, mac, phoneLink, macLink)
    }
}

@MainActor
private final class LowPowerTestStore: PeerIdentityStore {
    let local: LocalIdentity
    private var paired: PairedIdentity?

    init(local: LocalIdentity, paired: PairedIdentity) {
        self.local = local
        self.paired = paired
    }

    func loadOrCreateLocalIdentity() throws -> LocalIdentity { local }
    func pairedIdentity() throws -> PairedIdentity? { paired }
    func replacePairedIdentity(with candidate: PairedIdentity) throws { paired = candidate }
    func forgetPairedIdentity() throws { paired = nil }
}
