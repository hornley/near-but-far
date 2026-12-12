import XCTest
import ServiceManagement

@MainActor
final class MacLowPowerControllerTests: XCTestCase {
    final class Helper: NSObject, LowPowerControlling, LowPowerXPC {
        var status: SMAppService.Status = .enabled
        var readReply: ((Int, Int, Bool, Bool) -> Void)?
        var setReply: ((Int, Int, Bool, Bool) -> Void)?
        var writes = 0
        var reads = 0
        var registrations = 0
        var registrationError: Error?
        var registrationStatus: SMAppService.Status?
        var pendingRemovals = 0
        var enableReply: ((Bool) -> Void)?
        var autoEnable = true
        var disconnected = false
        func register() throws {
            registrations += 1
            if let registrationStatus { status = registrationStatus }
            if let registrationError { throw registrationError }
        }
        func unregisterAfterDisable() async throws { status = .notRegistered }
        func unregisterPending() async throws { pendingRemovals += 1; status = .notRegistered }
        func connect(onError: @escaping (Error) -> Void) -> LowPowerXPC { self }
        func disconnect() { disconnected = true }
        func enable(reply: @escaping (Bool) -> Void) { enableReply = reply; if autoEnable { reply(true) } }
        func disable(reply: @escaping () -> Void) { reply() }
        func read(reply: @escaping (Int, Int, Bool, Bool) -> Void) { reads += 1; readReply = reply }
        func set(_ enabled: Bool, reply: @escaping (Int, Int, Bool, Bool) -> Void) {
            writes += 1
            setReply = reply
        }
    }

    private func preferences() -> UserDefaults { UserDefaults(suiteName: UUID().uuidString)! }

    private func drain() async { for _ in 0..<10 { await Task.yield() } }

    func testSetupReportsServiceStatusesAndFailsClosed() async {
        for status: SMAppService.Status in [.notFound, .notRegistered, .requiresApproval, .enabled] {
            let helper = Helper()
            helper.status = status
            let controller = MacLowPowerController(client: helper, preferences: preferences())
            var snapshots: [LowPowerSnapshot] = []
            controller.onBroadcast = { snapshots.append($0) }
            controller.setupLowPower()
            await drain()
            XCTAssertEqual(helper.registrations, (status == .notRegistered || status == .notFound) ? 1 : 0)
            XCTAssertEqual(controller.lowPowerRemovable, status == .enabled || status == .requiresApproval)
            XCTAssertEqual(controller.lowPowerEnabled, status == .enabled)
            if status != .enabled {
                XCTAssertFalse(controller.lowPowerBusy)
                XCTAssertNil(helper.enableReply)
                XCTAssertEqual(snapshots.last?.availability, status == .requiresApproval ? .setupRequired : .unavailable)
                XCTAssertEqual(controller.lowPowerStatus.contains("Approve"), status == .requiresApproval)
                XCTAssertTrue(controller.lowPowerStatus.contains("try") || controller.lowPowerStatus.contains("Try"))
            }
            if status == .notFound { XCTAssertTrue(controller.lowPowerStatus.contains("could not be found")) }
            if status == .notRegistered { XCTAssertTrue(controller.lowPowerStatus.contains("could not be registered")) }
            controller.shutdown()
        }
    }

    func testRegistrationErrorReportsSafeDomainAndCode() {
        let helper = Helper()
        helper.status = .notRegistered
        helper.registrationError = NSError(domain: "private credential", code: 42, userInfo: [NSLocalizedDescriptionKey: "private secret"])
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        var snapshots: [LowPowerSnapshot] = []
        controller.onBroadcast = { snapshots.append($0) }
        controller.setupLowPower()
        XCTAssertEqual(helper.registrations, 1)
        XCTAssertFalse(controller.lowPowerEnabled)
        XCTAssertFalse(controller.lowPowerBusy)
        XCTAssertFalse(controller.lowPowerRemovable)
        XCTAssertNil(helper.enableReply)
        XCTAssertEqual(snapshots.last?.availability, .unavailable)
        XCTAssertTrue(controller.lowPowerStatus.contains("other, code 42"))
        XCTAssertFalse(controller.lowPowerStatus.contains("private"))
        XCTAssertTrue(controller.lowPowerStatus.contains("Try setup again"))
    }

    func testRegistrationErrorTransitionToApprovalReportsSetupRequired() {
        let helper = Helper()
        helper.status = .notFound
        helper.registrationStatus = .requiresApproval
        helper.registrationError = NSError(domain: NSCocoaErrorDomain, code: 1)
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        var snapshots: [LowPowerSnapshot] = []
        controller.onBroadcast = { snapshots.append($0) }
        controller.setupLowPower()
        XCTAssertEqual(helper.registrations, 1)
        XCTAssertFalse(controller.lowPowerBusy)
        XCTAssertFalse(controller.lowPowerEnabled)
        XCTAssertTrue(controller.lowPowerRemovable)
        XCTAssertTrue(controller.lowPowerStatus.contains("Approve"))
        XCTAssertEqual(snapshots.last?.availability, .setupRequired)
        XCTAssertNil(helper.enableReply)
        XCTAssertEqual(helper.reads, 0)
    }

    func testSuccessfulRegistrationTransitions() async {
        for status: SMAppService.Status in [.enabled, .requiresApproval] {
            let helper = Helper()
            helper.status = .notFound
            helper.registrationStatus = status
            let controller = MacLowPowerController(client: helper, preferences: preferences())
            var snapshots: [LowPowerSnapshot] = []
            controller.onBroadcast = { snapshots.append($0) }
            controller.setupLowPower()
            await drain()
            XCTAssertEqual(helper.registrations, 1)
            XCTAssertTrue(controller.lowPowerRemovable)
            XCTAssertFalse(controller.lowPowerBusy)
            XCTAssertEqual(controller.lowPowerEnabled, status == .enabled)
            if status == .enabled {
                XCTAssertNotNil(helper.enableReply)
                XCTAssertEqual(helper.reads, 1)
            } else {
                XCTAssertNil(helper.enableReply)
                XCTAssertEqual(helper.reads, 0)
                XCTAssertEqual(snapshots.last?.availability, .setupRequired)
            }
            controller.shutdown()
        }
    }

    func testRetryAfterRegistrationError() async {
        let helper = Helper()
        helper.status = .notRegistered
        helper.registrationError = NSError(domain: NSCocoaErrorDomain, code: 1)
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        controller.setupLowPower()
        XCTAssertFalse(controller.lowPowerBusy)
        helper.registrationError = nil
        helper.registrationStatus = .enabled
        controller.setupLowPower()
        await drain()
        XCTAssertEqual(helper.registrations, 2)
        XCTAssertTrue(controller.lowPowerEnabled)
        XCTAssertEqual(helper.reads, 1)
        controller.shutdown()
    }

    func testRestoreReportsMissingHelperClearly() {
        let defaults = preferences()
        defaults.set(true, forKey: "remoteLowPowerEnabled")
        let helper = Helper()
        helper.status = .notFound
        let controller = MacLowPowerController(client: helper, preferences: defaults)
        var snapshots: [LowPowerSnapshot] = []
        controller.onBroadcast = { snapshots.append($0) }
        controller.restoreLowPower()
        XCTAssertTrue(controller.lowPowerStatus.contains("could not be found"))
        XCTAssertEqual(helper.registrations, 0)
        XCTAssertFalse(controller.lowPowerRemovable)
        XCTAssertFalse(controller.lowPowerBusy)
        XCTAssertNil(helper.enableReply)
        XCTAssertEqual(helper.reads, 0)
        XCTAssertEqual(snapshots.last?.availability, .unavailable)
    }

    func testApprovalRetryEnablesOnlyAfterServiceIsApproved() async {
        let helper = Helper()
        helper.status = .notFound
        helper.registrationStatus = .requiresApproval
        helper.registrationError = NSError(domain: "SMAppServiceErrorDomain", code: 1)
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        controller.setupLowPower()
        XCTAssertNil(helper.enableReply)
        XCTAssertEqual(helper.reads, 0)
        controller.setupLowPower()
        XCTAssertNil(helper.enableReply)
        XCTAssertEqual(helper.registrations, 1)
        helper.status = .enabled
        controller.setupLowPower()
        await drain()
        XCTAssertEqual(helper.registrations, 1)
        XCTAssertTrue(controller.lowPowerEnabled)
        XCTAssertEqual(helper.reads, 1)
        controller.shutdown()
    }

    func testMissingRegistrationErrorRetainsDiagnosticAndCanRetry() async {
        let helper = Helper()
        helper.status = .notFound
        helper.registrationError = NSError(domain: "SMAppServiceErrorDomain", code: 7)
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        controller.setupLowPower()
        XCTAssertTrue(controller.lowPowerStatus.contains("SMAppServiceErrorDomain, code 7"))
        XCTAssertFalse(controller.lowPowerRemovable)
        XCTAssertNil(helper.enableReply)
        helper.registrationError = nil
        helper.registrationStatus = .enabled
        controller.setupLowPower()
        await drain()
        XCTAssertEqual(helper.registrations, 2)
        XCTAssertTrue(controller.lowPowerEnabled)
        controller.shutdown()
    }

    func testFreshReadAndPartialFailureBroadcastAndReply() async {
        let helper = Helper()
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        let link = LinkID(rawValue: UUID())
        var broadcasts: [LowPowerSnapshot] = []
        var replies: [LowPowerSnapshot] = []
        controller.onBroadcast = { broadcasts.append($0) }
        controller.onSend = { snapshot, _ in replies.append(snapshot) }
        controller.setupLowPower()
        await drain()
        helper.readReply?(0, 1, false, true)
        await drain()
        XCTAssertEqual(broadcasts.last?.battery, .off)
        XCTAssertEqual(broadcasts.last?.adapter, .on)
        controller.setLowPower(.on, requestID: 7, on: link)
        XCTAssertEqual(helper.writes, 1)
        helper.setReply?(1, 0, true, true)
        await drain()
        XCTAssertEqual(broadcasts.last?.battery, .on)
        XCTAssertEqual(broadcasts.last?.adapter, .off)
        XCTAssertEqual(replies.last?.outcome, .failed)
        XCTAssertEqual(replies.last?.requestID, 7)
    }

    func testDisabledAndUnavailableRejectWrites() async {
        let helper = Helper()
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        let link = LinkID(rawValue: UUID())
        var replies: [LowPowerSnapshot] = []
        controller.onSend = { snapshot, _ in replies.append(snapshot) }
        controller.setLowPower(.on, requestID: 1, on: link)
        controller.setupLowPower()
        await drain()
        helper.readReply?(2, 0, false, true)
        await drain()
        controller.setLowPower(.on, requestID: 2, on: link)
        XCTAssertEqual(helper.writes, 0)
        XCTAssertEqual(replies.map(\.outcome), [.failed, .failed])
        XCTAssertEqual(replies.last?.availability, .unavailable)
    }

    func testLostLeaseRequiresExplicitSetupBeforeFurtherWrites() async {
        let defaults = preferences()
        let helper = Helper()
        let controller = MacLowPowerController(client: helper, preferences: defaults)
        let link = LinkID(rawValue: UUID())
        var snapshots: [LowPowerSnapshot] = []
        var replies: [LowPowerSnapshot] = []
        controller.onBroadcast = { snapshots.append($0) }
        controller.onSend = { snapshot, _ in replies.append(snapshot) }
        controller.setupLowPower()
        await drain()
        helper.readReply?(0, 0, false, true)
        await drain()
        XCTAssertTrue(controller.lowPowerEnabled)

        helper.disconnect()
        controller.refreshLowPower()
        helper.readReply?(0, 0, false, false)
        await drain()
        XCTAssertFalse(controller.lowPowerEnabled)
        XCTAssertFalse(controller.lowPowerBusy)
        XCTAssertTrue(controller.lowPowerStatus.contains("Set it up again"))
        XCTAssertEqual(snapshots.last?.availability, .unavailable)
        controller.setLowPower(.on, requestID: 1, on: link)
        XCTAssertEqual(helper.writes, 0)
        XCTAssertEqual(replies.last?.outcome, .failed)

        let restoredHelper = Helper()
        let restored = MacLowPowerController(client: restoredHelper, preferences: defaults)
        restored.restoreLowPower()
        XCTAssertFalse(restored.lowPowerEnabled)
        XCTAssertNil(restoredHelper.enableReply)

        controller.setupLowPower()
        await drain()
        helper.readReply?(0, 0, false, true)
        await drain()
        controller.setLowPower(.on, requestID: 2, on: link)
        XCTAssertEqual(helper.writes, 1)
        controller.shutdown()
    }

    func testTimeoutRejectsLateWriteCallback() async throws {
        let helper = Helper()
        let controller = MacLowPowerController(client: helper, timeout: .milliseconds(30), preferences: preferences())
        let link = LinkID(rawValue: UUID())
        var broadcasts: [LowPowerSnapshot] = []
        var replies: [LowPowerSnapshot] = []
        controller.onBroadcast = { broadcasts.append($0) }
        controller.onSend = { snapshot, _ in replies.append(snapshot) }
        controller.setupLowPower()
        await drain()
        helper.readReply?(0, 0, false, true)
        await drain()
        controller.setLowPower(.on, requestID: 3, on: link)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(helper.disconnected)
        XCTAssertEqual(replies.last?.outcome, .failed)
        XCTAssertEqual(replies.last?.availability, .unavailable)
        let count = broadcasts.count
        helper.setReply?(1, 1, false, true)
        await drain()
        XCTAssertEqual(broadcasts.count, count)
        XCTAssertEqual(replies.count, 1)
    }

    func testRefreshDeliversSnapshotThroughBroadcast() async {
        let helper = Helper()
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        var recipients: [Int: LowPowerSnapshot] = [:]
        controller.hasActiveSessions = { true }
        controller.onBroadcast = { snapshot in
            for session in [1, 2] { recipients[session] = snapshot }
        }
        controller.setupLowPower()
        await drain()
        helper.readReply?(1, 1, false, true)
        await drain()
        XCTAssertEqual(recipients.count, 2)
        XCTAssertEqual(recipients[1]?.battery, .on)
        XCTAssertEqual(recipients[2]?.adapter, .on)
        controller.shutdown()
    }
    func testEnabledPreferenceRestoresApprovedHelperAndFailsClosedWhenMissing() async {
        let defaults = preferences()
        let first = Helper()
        let controller = MacLowPowerController(client: first, preferences: defaults)
        controller.setupLowPower()
        await drain()
        controller.shutdown()
        let second = Helper()
        let restored = MacLowPowerController(client: second, preferences: defaults)
        restored.restoreLowPower()
        await drain()
        XCTAssertTrue(restored.lowPowerEnabled)
        XCTAssertEqual(second.registrations, 0)
        XCTAssertEqual(second.reads, 1)
        restored.shutdown()
        let missing = Helper()
        missing.status = .notRegistered
        let unavailable = MacLowPowerController(client: missing, preferences: defaults)
        var snapshots: [LowPowerSnapshot] = []
        unavailable.onBroadcast = { snapshots.append($0) }
        unavailable.restoreLowPower()
        XCTAssertFalse(unavailable.lowPowerEnabled)
        XCTAssertEqual(missing.registrations, 0)
        XCTAssertEqual(snapshots.last?.availability, .unavailable)
    }

    func testPendingApprovalSurvivesRestartWithoutEnabling() {
        let defaults = preferences()
        let helper = Helper()
        helper.status = .requiresApproval
        let first = MacLowPowerController(client: helper, preferences: defaults)
        first.setupLowPower()
        first.shutdown()

        let restored = MacLowPowerController(client: helper, preferences: defaults)
        var snapshots: [LowPowerSnapshot] = []
        restored.onBroadcast = { snapshots.append($0) }
        restored.restoreLowPower()
        XCTAssertFalse(restored.lowPowerEnabled)
        XCTAssertTrue(restored.lowPowerRemovable)
        XCTAssertTrue(restored.lowPowerStatus.contains("Approve"))
        XCTAssertEqual(snapshots.last?.availability, .setupRequired)
        XCTAssertNil(helper.enableReply)
        XCTAssertEqual(helper.reads, 0)
    }

    func testDisabledPreferenceDoesNotEnableRegisteredOrUnregisteredHelper() {
        for status: SMAppService.Status in [.enabled, .notRegistered, .notFound] {
            let helper = Helper()
            helper.status = status
            let controller = MacLowPowerController(client: helper, preferences: preferences())
            var snapshots: [LowPowerSnapshot] = []
            controller.onBroadcast = { snapshots.append($0) }
            controller.restoreLowPower()
            controller.refreshLowPower()
            XCTAssertFalse(controller.lowPowerEnabled)
            XCTAssertEqual(controller.lowPowerRemovable, status == .enabled)
            XCTAssertEqual(snapshots.last?.availability, .disabled)
            XCTAssertEqual(helper.registrations, 0)
            XCTAssertNil(helper.enableReply)
            XCTAssertEqual(helper.reads, 0)
        }
    }

    func testPendingApprovalCanBeRemoved() async throws {
        let helper = Helper()
        helper.status = .requiresApproval
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        controller.setupLowPower()
        XCTAssertTrue(controller.lowPowerRemovable)
        XCTAssertFalse(controller.lowPowerEnabled)
        controller.disableLowPower()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(helper.pendingRemovals, 1)
        XCTAssertFalse(controller.lowPowerRemovable)
    }

    func testRefreshDuringWriteReadsAgainAndIgnoresStaleCallbackAfterDisable() async {
        let helper = Helper()
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        var snapshots: [LowPowerSnapshot] = []
        controller.onBroadcast = { snapshots.append($0) }
        controller.setupLowPower()
        await drain()
        helper.readReply?(0, 0, false, true)
        await drain()
        controller.setLowPower(.on, requestID: 8, on: LinkID(rawValue: UUID()))
        controller.refreshLowPower()
        XCTAssertEqual(helper.reads, 1)
        helper.setReply?(1, 1, false, true)
        await drain()
        XCTAssertEqual(helper.reads, 2)
        let staleRead = helper.readReply
        controller.disableLowPower()
        await drain()
        staleRead?(1, 1, false, true)
        await drain()
        XCTAssertEqual(snapshots.last?.availability, .disabled)
    }

    func testStaleEnableCallbackCannotUndoDisable() async {
        let helper = Helper()
        helper.autoEnable = false
        let controller = MacLowPowerController(client: helper, preferences: preferences())
        controller.setupLowPower()
        controller.disableLowPower()
        await drain()
        helper.enableReply?(true)
        await drain()
        XCTAssertFalse(controller.lowPowerEnabled)
        XCTAssertEqual(helper.reads, 0)
    }

}
