import XCTest

@MainActor
final class PhoneLowPowerTests: XCTestCase {
    private func snapshot(_ battery: LowPowerValue, _ adapter: LowPowerValue,
                          availability: LowPowerAvailability = .available,
                          id: UInt32? = nil, outcome: LowPowerRequestOutcome? = nil) -> LowPowerSnapshot {
        LowPowerSnapshot(battery: battery, adapter: adapter, availability: availability, requestID: id, outcome: outcome)
    }

    func testBluetoothMixedRequestRequiresCorrelatedOutcome() {
        let model = PhoneModel()
        model.didAuthenticate(peerID: UUID())
        model.receiveLowPowerSnapshot(snapshot(.on, .off), route: .bluetooth)
        XCTAssertEqual(model.lowPowerDisplay, .mixed)
        XCTAssertTrue(model.beginLowPowerRequest(id: 1, target: .on, route: .bluetooth))
        XCTAssertFalse(model.beginLowPowerRequest(id: 2, target: .on, route: .bluetooth))
        model.receiveLowPowerSnapshot(snapshot(.on, .on), route: .bluetooth)
        XCTAssertTrue(model.lowPowerPending)
        model.receiveLowPowerSnapshot(snapshot(.on, .off, id: 1, outcome: .failed), route: .bluetooth)
        XCTAssertFalse(model.lowPowerPending)
        XCTAssertEqual(model.lowPowerDisplay, .failed)
        XCTAssertEqual(model.lowPowerSnapshot?.adapter, .off)
        XCTAssertTrue(model.canSetLowPower)
        XCTAssertTrue(model.beginLowPowerRequest(id: 2, target: .on, route: .bluetooth))
        model.receiveLowPowerSnapshot(snapshot(.on, .on, id: 2, outcome: .confirmed), route: .bluetooth)
        XCTAssertEqual(model.lowPowerDisplay, .on)
    }

    func testRemoteDropReconnectAndTimeoutRequireFreshSnapshot() {
        let model = PhoneModel()
        model.didUpdateRemoteSession(ready: true, appScreenState: nil)
        model.receiveLowPowerSnapshot(snapshot(.off, .off), route: .remote)
        XCTAssertTrue(model.beginLowPowerRequest(id: 3, target: .on, route: .remote))
        model.didUpdateRemoteSession(ready: false, appScreenState: nil)
        XCTAssertEqual(model.lowPowerDisplay, .unconfirmed)
        model.receiveLowPowerSnapshot(snapshot(.on, .on, id: 3, outcome: .confirmed), route: .remote)
        model.didUpdateRemoteSession(ready: true, appScreenState: nil)
        XCTAssertFalse(model.canSetLowPower)
        model.receiveLowPowerSnapshot(snapshot(.on, .on), route: .remote)
        XCTAssertEqual(model.lowPowerDisplay, .on)
        XCTAssertTrue(model.beginLowPowerRequest(id: 4, target: .on, route: .remote))
        model.expireLowPowerRequest(id: 4)
        XCTAssertEqual(model.lowPowerDisplay, .unconfirmed)
        XCTAssertFalse(model.canSetLowPower)
    }

    func testBluetoothPriorityAndAvailability() {
        let model = PhoneModel()
        model.didUpdateRemoteSession(ready: true, appScreenState: nil)
        model.receiveLowPowerSnapshot(snapshot(.off, .off), route: .remote)
        model.didAuthenticate(peerID: UUID())
        model.receiveLowPowerSnapshot(snapshot(.on, .on), route: .remote)
        XCTAssertFalse(model.canSetLowPower)
        model.receiveLowPowerSnapshot(snapshot(.unknown, .unknown, availability: .setupRequired), route: .bluetooth)
        XCTAssertEqual(model.lowPowerDisplay, .setupRequired)
        XCTAssertFalse(model.canSetLowPower)
        model.receiveLowPowerSnapshot(snapshot(.off, .off), route: .bluetooth)
        XCTAssertEqual(model.lowPowerDisplay, .off)
        XCTAssertTrue(model.canSetLowPower)
    }

    func testConfirmedMismatchClearsOnNextAuthoritativeSnapshot() {
        let model = PhoneModel()
        model.didAuthenticate(peerID: UUID())
        model.receiveLowPowerSnapshot(snapshot(.off, .off), route: .bluetooth)
        XCTAssertTrue(model.beginLowPowerRequest(id: 5, target: .on, route: .bluetooth))
        model.receiveLowPowerSnapshot(snapshot(.off, .off, id: 5, outcome: .confirmed), route: .bluetooth)
        XCTAssertEqual(model.lowPowerDisplay, .failed)
        model.receiveLowPowerSnapshot(snapshot(.on, .off), route: .bluetooth)
        XCTAssertEqual(model.lowPowerDisplay, .mixed)
        XCTAssertFalse(model.lowPowerMismatch)
    }

    func testRouteSwitchRequiresFreshSnapshotAndDoesNotRestorePendingRequest() {
        let model = PhoneModel()
        model.didUpdateRemoteSession(ready: true, appScreenState: nil)
        model.receiveLowPowerSnapshot(snapshot(.off, .off), route: .remote)
        XCTAssertTrue(model.beginLowPowerRequest(id: 6, target: .on, route: .remote))
        model.didUpdateRemoteSession(ready: false, appScreenState: nil)
        model.didAuthenticate(peerID: UUID())
        model.receiveLowPowerSnapshot(snapshot(.on, .on, id: 6, outcome: .confirmed), route: .remote)
        XCTAssertFalse(model.canSetLowPower)
        XCTAssertFalse(model.lowPowerPending)
        model.receiveLowPowerSnapshot(snapshot(.off, .off), route: .bluetooth)
        XCTAssertEqual(model.lowPowerDisplay, .off)
        XCTAssertTrue(model.canSetLowPower)
        XCTAssertFalse(model.beginLowPowerRequest(id: 7, target: .on, route: .remote))
        XCTAssertTrue(model.beginLowPowerRequest(id: 7, target: .on, route: .bluetooth))
        model.didDisconnect(cause: .transportLost, at: .now)
        model.didAuthenticate(peerID: UUID())
        XCTAssertFalse(model.lowPowerPending)
        XCTAssertFalse(model.canSetLowPower)
        model.receiveLowPowerSnapshot(snapshot(.off, .off), route: .bluetooth)
        XCTAssertTrue(model.canSetLowPower)
    }
}
