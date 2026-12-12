import Foundation

enum LowPowerSource: CaseIterable {
    case battery
    case adapter
}

enum LowPowerReading: Equatable {
    case on
    case off
    case unavailable
}

struct LowPowerResult: Equatable {
    let battery: LowPowerReading
    let adapter: LowPowerReading
    let writeFailed: Bool
    let permitted: Bool
}

protocol LowPowerSystemOperations {
    func write(_ enabled: Bool, source: LowPowerSource) throws
    func read(source: LowPowerSource) throws -> Bool
}

final class LowPowerOperation {
    private let lock = NSLock()
    private let system: LowPowerSystemOperations
    private var lease: UUID?

    init(system: LowPowerSystemOperations) {
        self.system = system
    }

    func enable() -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard lease == nil else { return nil }
        let token = UUID()
        lease = token
        return token
    }

    func disable(_ token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if lease == token {
            lease = nil
        }
    }

    func isPermitted(_ token: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lease == token
    }

    func disableAll() {
        lock.lock()
        lease = nil
        lock.unlock()
    }

    func set(_ enabled: Bool, lease token: UUID) -> LowPowerResult {
        lock.lock()
        defer { lock.unlock() }
        guard lease == token else {
            return snapshot(writeFailed: false, permitted: false)
        }
        var failed = false
        for source in LowPowerSource.allCases {
            do {
                try system.write(enabled, source: source)
            } catch {
                failed = true
            }
        }
        return snapshot(writeFailed: failed, permitted: true)
    }

    func read(lease token: UUID?) -> LowPowerResult {
        lock.lock()
        defer { lock.unlock() }
        return snapshot(writeFailed: false, permitted: token != nil && lease == token)
    }

    private func snapshot(writeFailed: Bool, permitted: Bool) -> LowPowerResult {
        func reading(_ source: LowPowerSource) -> LowPowerReading {
            guard let value = try? system.read(source: source) else { return .unavailable }
            return value ? .on : .off
        }
        return LowPowerResult(battery: reading(.battery), adapter: reading(.adapter), writeFailed: writeFailed, permitted: permitted)
    }
}
