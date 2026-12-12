import XCTest
import Security

final class LowPowerOperationTests: XCTestCase {
    func testSigningRequirementsPinVerifiedTeamAndIdentifiers() {
        let expected = [
            (lowPowerClientRequirement, "com.nearbutfar.mac"),
            (lowPowerDaemonRequirement, "com.nearbutfar.mac.lowpower")
        ]
        for (requirement, identifier) in expected {
            XCTAssertEqual(requirement, "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"L4J95GK2UU\"")
            var compiled: SecRequirement?
            XCTAssertEqual(SecRequirementCreateWithString(requirement as CFString, [], &compiled), errSecSuccess)
            XCTAssertNotNil(compiled)
        }
    }

    final class System: LowPowerSystemOperations {
        enum Failure: Error { case failed }
        var values: [LowPowerSource: Bool] = [.battery: false, .adapter: false]
        var failingWrites: Set<LowPowerSource> = []
        var failingReads: Set<LowPowerSource> = []
        var writes: [LowPowerSource] = []
        var onWrite: (() -> Void)?

        func write(_ enabled: Bool, source: LowPowerSource) throws {
            writes.append(source)
            onWrite?()
            if failingWrites.contains(source) { throw Failure.failed }
            values[source] = enabled
        }

        func read(source: LowPowerSource) throws -> Bool {
            if failingReads.contains(source) { throw Failure.failed }
            guard let value = values[source] else { throw Failure.failed }
            return value
        }
    }

    func testDisabledAndRevokedLeasesCannotWrite() {
        let system = System()
        let operation = LowPowerOperation(system: system)
        XCTAssertFalse(operation.set(true, lease: UUID()).permitted)
        let lease = operation.enable()!
        operation.disable(lease)
        XCTAssertFalse(operation.set(true, lease: lease).permitted)
        XCTAssertTrue(system.writes.isEmpty)
    }

    func testBothSourcesAreWrittenAndReadBack() {
        let system = System()
        let operation = LowPowerOperation(system: system)
        let result = operation.set(true, lease: operation.enable()!)
        XCTAssertEqual(result, LowPowerResult(battery: .on, adapter: .on, writeFailed: false, permitted: true))
        XCTAssertEqual(system.writes, [.battery, .adapter])
    }

    func testPartialWriteAndIndependentReadFailures() {
        let system = System()
        system.failingWrites = [.battery]
        system.failingReads = [.adapter]
        let operation = LowPowerOperation(system: system)
        let result = operation.set(true, lease: operation.enable()!)
        XCTAssertEqual(result, LowPowerResult(battery: .off, adapter: .unavailable, writeFailed: true, permitted: true))
        XCTAssertEqual(system.values[.adapter], true)
    }

    func testOnlyOneLeaseCanBeActive() {
        let system = System()
        let operation = LowPowerOperation(system: system)
        let lease = operation.enable()!
        XCTAssertNil(operation.enable())
        operation.disable(lease)
        XCTAssertNotNil(operation.enable())
    }

    func testDisableWaitsForInFlightWriteAndPreventsLaterWrites() {
        let system = System()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        system.onWrite = {
            entered.signal()
            release.wait()
        }
        let operation = LowPowerOperation(system: system)
        let lease = operation.enable()!
        let writeFinished = expectation(description: "write finished")
        let disableFinished = expectation(description: "disable finished")
        DispatchQueue.global().async {
            _ = operation.set(true, lease: lease)
            writeFinished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async {
            operation.disable(lease)
            disableFinished.fulfill()
        }
        release.signal()
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        release.signal()
        wait(for: [writeFinished, disableFinished], timeout: 2)
        system.onWrite = nil
        XCTAssertFalse(operation.set(false, lease: lease).permitted)
        XCTAssertEqual(system.writes.count, 2)
    }

}

extension LowPowerOperationTests {
    func testConnectionRevocationAndReplacement() {
        let system = System()
        let operation = LowPowerOperation(system: system)
        let first = LowPowerConnection(operation: operation)
        let second = LowPowerConnection(operation: operation)
        first.enable { XCTAssertTrue($0) }
        second.enable { XCTAssertFalse($0) }
        first.revoke()
        second.enable { XCTAssertTrue($0) }
        first.enable { XCTAssertFalse($0) }
        second.set(true) { battery, adapter, failed, permitted in
            XCTAssertEqual(battery, 1)
            XCTAssertEqual(adapter, 1)
            XCTAssertFalse(failed)
            XCTAssertTrue(permitted)
        }
        second.disable {}
        second.set(false) { _, _, _, permitted in XCTAssertFalse(permitted) }
        XCTAssertEqual(system.writes.count, 2)
    }

    func testPmsetParsingIsIndependentAndRejectsInvalidOutput() throws {
        let output = """
        Battery Power:
         lowpowermode 1
        AC Power:
         lowpowermode 0
        """
        XCTAssertTrue(try PmsetOperations.parse(output, source: .battery))
        XCTAssertFalse(try PmsetOperations.parse(output, source: .adapter))
        XCTAssertThrowsError(try PmsetOperations.parse("Battery Power:\n lowpowermode 2", source: .battery))
        XCTAssertThrowsError(try PmsetOperations.parse("Battery Power:\n lowpowermode 1", source: .adapter))
        XCTAssertThrowsError(try PmsetOperations.parse("Battery Power:\n lowpowermode 1\n lowpowermode 0", source: .battery))
    }

    func testWireValuesRejectUnknownReadings() {
        XCTAssertEqual(LowPowerReading(wireValue: 0), .off)
        XCTAssertEqual(LowPowerReading(wireValue: 1), .on)
        XCTAssertEqual(LowPowerReading(wireValue: 2), .unavailable)
        XCTAssertNil(LowPowerReading(wireValue: 3))
    }
}

private final class ClientTestConnection: LowPowerClientConnection, LowPowerXPC {
    var interruptionHandler: (() -> Void)?
    var invalidationHandler: (() -> Void)?
    var errorHandler: ((Error) -> Void)?
    var disableReply: (() -> Void)?
    var invalidated = false
    var enableCount = 0

    func resume() {}
    func invalidate() { invalidated = true }
    func proxy(onError: @escaping (Error) -> Void) -> LowPowerXPC {
        errorHandler = onError
        return self
    }
    func enable(reply: @escaping (Bool) -> Void) { enableCount += 1; reply(true) }
    func disable(reply: @escaping () -> Void) { disableReply = reply }
    func read(reply: @escaping (Int, Int, Bool, Bool) -> Void) { reply(0, 0, false, false) }
    func set(_ enabled: Bool, reply: @escaping (Int, Int, Bool, Bool) -> Void) { reply(0, 0, false, false) }
}

extension LowPowerOperationTests {
    @MainActor
    func testUnregisterWaitsForDisableAndInvalidatesOnUnregisterFailure() async {
        let connection = ClientTestConnection()
        var unregisterCalled = false
        let client = LowPowerClient(makeConnection: { connection }, unregisterService: {
            unregisterCalled = true
            throw System.Failure.failed
        })
        let task = Task { try await client.unregisterAfterDisable() }
        while connection.disableReply == nil { await Task.yield() }
        XCTAssertFalse(unregisterCalled)
        connection.disableReply?()
        do {
            try await task.value
            XCTFail("Expected unregister failure")
        } catch {}
        XCTAssertTrue(unregisterCalled)
        XCTAssertTrue(connection.invalidated)
    }

    @MainActor
    func testDisableFailureAndMissingAcknowledgementDoNotUnregister() async {
        for shouldReplyWithError in [true, false] {
            let connection = ClientTestConnection()
            var unregisterCalled = false
            let client = LowPowerClient(makeConnection: { connection }, unregisterService: {
                unregisterCalled = true
            }, disableTimeout: 0.05)
            let task = Task { try await client.unregisterAfterDisable() }
            while connection.disableReply == nil { await Task.yield() }
            if shouldReplyWithError { connection.errorHandler?(System.Failure.failed) }
            do {
                try await task.value
                XCTFail("Expected disable failure")
            } catch {}
            XCTAssertFalse(unregisterCalled)
            XCTAssertTrue(connection.invalidated)
        }
    }

    func testInterruptedOrInvalidatedConnectionsAreReplacedWithoutEnabling() {
        for interrupt in [true, false] {
            let first = ClientTestConnection()
            let second = ClientTestConnection()
            var connections = [first, second]
            let client = LowPowerClient(makeConnection: { connections.removeFirst() }, unregisterService: {})
            client.connect(onError: { _ in }).enable { XCTAssertTrue($0) }
            if interrupt { first.interruptionHandler?() } else { first.invalidationHandler?() }
            _ = client.connect(onError: { _ in })
            XCTAssertTrue(first.invalidated)
            XCTAssertEqual(second.enableCount, 0)
            first.invalidationHandler?()
            client.connect(onError: { _ in }).enable { XCTAssertTrue($0) }
            XCTAssertEqual(second.enableCount, 1)
            XCTAssertFalse(second.invalidated)
        }
    }
}

extension LowPowerOperationTests {
    func testTimedCommandReturnsOutputAndRejectsFailure() throws {
        let output = try TimedCommand.run(executable: "/bin/echo", arguments: ["ready"], timeout: 2)
        XCTAssertEqual(String(data: output, encoding: .utf8), "ready\n")
        XCTAssertThrowsError(try TimedCommand.run(executable: "/usr/bin/false", arguments: [], timeout: 2))
    }

    func testTimedCommandStopsAndReapsTimedOutChild() {
        let start = Date()
        XCTAssertThrowsError(try TimedCommand.run(executable: "/bin/sleep", arguments: ["10"], timeout: 0.05))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}
