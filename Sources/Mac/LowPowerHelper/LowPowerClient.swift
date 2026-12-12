import Foundation
import ServiceManagement

protocol LowPowerClientConnection: AnyObject {
    var interruptionHandler: (() -> Void)? { get set }
    var invalidationHandler: (() -> Void)? { get set }
    func resume()
    func invalidate()
    func proxy(onError: @escaping (Error) -> Void) -> LowPowerXPC
}

extension NSXPCConnection: LowPowerClientConnection {
    func proxy(onError: @escaping (Error) -> Void) -> LowPowerXPC {
        remoteObjectProxyWithErrorHandler(onError) as! LowPowerXPC
    }
}

enum LowPowerClientError: Error {
    case connectionLost
    case disableUnconfirmed
}

final class LowPowerClient {
    private let service = SMAppService.daemon(plistName: "com.nearbutfar.mac.lowpower.plist")
    private let makeConnection: () -> LowPowerClientConnection
    private let unregisterService: () async throws -> Void
    private let disableTimeout: TimeInterval
    private let lock = NSLock()
    private var connection: LowPowerClientConnection?
    private var pending: [UUID: (Error) -> Void] = [:]

    init(
        makeConnection: @escaping () -> LowPowerClientConnection = {
            let connection = NSXPCConnection(machServiceName: lowPowerServiceName, options: .privileged)
            connection.setCodeSigningRequirement(lowPowerDaemonRequirement)
            connection.remoteObjectInterface = NSXPCInterface(with: LowPowerXPC.self)
            return connection
        },
        unregisterService: (() async throws -> Void)? = nil,
        disableTimeout: TimeInterval = 5
    ) {
        self.makeConnection = makeConnection
        self.unregisterService = unregisterService ?? { try await SMAppService.daemon(plistName: "com.nearbutfar.mac.lowpower.plist").unregister() }
        self.disableTimeout = disableTimeout
    }

    var status: SMAppService.Status { service.status }

    func register() throws { try service.register() }

    func unregisterAfterDisable() async throws {
        defer { disconnect() }
        try await disable()
        try await unregisterService()
    }

    private func disable() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let id = UUID()
            let current = getConnection()
            let finish: (Error?) -> Void = { [weak self] error in
                guard let self else { return }
                self.lock.lock()
                let callback = self.pending.removeValue(forKey: id)
                self.lock.unlock()
                guard callback != nil else { return }
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
            lock.lock()
            guard connection === current else {
                lock.unlock()
                continuation.resume(throwing: LowPowerClientError.connectionLost)
                return
            }
            pending[id] = { finish($0) }
            lock.unlock()
            current.proxy(onError: { finish($0) }).disable { finish(nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + disableTimeout) {
                finish(LowPowerClientError.disableUnconfirmed)
            }
        }
    }

    func connect(onError: @escaping (Error) -> Void) -> LowPowerXPC {
        getConnection().proxy(onError: onError)
    }

    private func getConnection() -> LowPowerClientConnection {
        lock.lock()
        if let connection {
            lock.unlock()
            return connection
        }
        let current = makeConnection()
        current.interruptionHandler = { [weak self, weak current] in
            guard let current else { return }
            self?.discard(current)
        }
        current.invalidationHandler = { [weak self, weak current] in
            guard let current else { return }
            self?.discard(current)
        }
        connection = current
        lock.unlock()
        current.resume()
        return current
    }

    private func discard(_ current: LowPowerClientConnection) {
        lock.lock()
        guard connection === current else {
            lock.unlock()
            return
        }
        connection = nil
        let callbacks = Array(pending.values)
        lock.unlock()
        current.invalidate()
        callbacks.forEach { $0(LowPowerClientError.connectionLost) }
    }

    func disconnect() {
        lock.lock()
        let current = connection
        lock.unlock()
        if let current { discard(current) }
    }
}
