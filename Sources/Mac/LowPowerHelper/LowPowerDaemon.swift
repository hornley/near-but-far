import Foundation

final class LowPowerConnection: NSObject, LowPowerXPC {
    private let operation: LowPowerOperation
    private let lock = NSLock()
    private var lease: UUID?
    private var closed = false

    init(operation: LowPowerOperation) { self.operation = operation }

    func enable(reply: @escaping (Bool) -> Void) {
        lock.lock()
        if let lease, !operation.isPermitted(lease) { self.lease = nil }
        if !closed && lease == nil { lease = operation.enable() }
        let accepted = !closed && lease != nil
        lock.unlock()
        reply(accepted)
    }

    func disable(reply: @escaping () -> Void) {
        lock.lock()
        operation.disableAll()
        lease = nil
        lock.unlock()
        reply()
    }

    func revoke(close: Bool = true) {
        lock.lock()
        if close { closed = true }
        if let lease { operation.disable(lease) }
        lease = nil
        lock.unlock()
    }

    func read(reply: @escaping (Int, Int, Bool, Bool) -> Void) {
        lock.lock()
        let result = operation.read(lease: lease)
        lock.unlock()
        reply(result.battery.wireValue, result.adapter.wireValue, result.writeFailed, result.permitted)
    }

    func set(_ enabled: Bool, reply: @escaping (Int, Int, Bool, Bool) -> Void) {
        lock.lock()
        let result = operation.set(enabled, lease: lease ?? UUID())
        lock.unlock()
        reply(result.battery.wireValue, result.adapter.wireValue, result.writeFailed, result.permitted)
    }
}

final class LowPowerListener: NSObject, NSXPCListenerDelegate {
    private let operation = LowPowerOperation(system: PmsetOperations())

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(lowPowerClientRequirement)
        let service = LowPowerConnection(operation: operation)
        connection.exportedInterface = NSXPCInterface(with: LowPowerXPC.self)
        connection.exportedObject = service
        connection.invalidationHandler = { service.revoke() }
        connection.interruptionHandler = { service.revoke() }
        connection.resume()
        return true
    }
}
