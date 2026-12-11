import Foundation
import Network
import Darwin

enum MacRemoteControlEvent {
    case opened(LinkID)
    case record(LinkID, Data)
    case closed(LinkID)
}

@MainActor
final class MacRemoteControlListener {
    static let port: UInt16 = 52743
    private static let maximumConnections = 4

    var onEvent: ((MacRemoteControlEvent) -> Void)?
    var onStateChange: (() -> Void)?
    private(set) var endpoint: String?
    private(set) var status = "Remote Control is off."
    private var listener: NWListener?
    private var connections: [LinkID: NWConnection] = [:]
    private var pathTimer: Timer?
    private var enabled = false
    private var paired = false
    private var listenerGeneration: UInt64 = 0
    private var failedEndpoint: String?

    func configure(enabled: Bool, paired: Bool) {
        self.enabled = enabled
        self.paired = paired
        guard enabled else {
            failedEndpoint = nil
            pathTimer?.invalidate()
            pathTimer = nil
            stop(status: "Remote Control is off.")
            return
        }
        guard paired else {
            failedEndpoint = nil
            pathTimer?.invalidate()
            pathTimer = nil
            stop(status: "Pair an iPhone to enable Remote Control.")
            return
        }
        if pathTimer == nil {
            pathTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshAddress() }
            }
        }
        refreshAddress()
        onStateChange?()
    }

    func send(_ records: [OutboundRecord], on link: LinkID) -> Bool {
        guard let connection = connections[link] else { return false }
        for record in records {
            guard record.link == link, let framed = try? TCPRecordFramer.frame(record.bytes) else { return false }
            connection.send(content: framed, completion: .contentProcessed { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor [weak self] in self?.close(link) }
            })
        }
        return true
    }

    func close(_ link: LinkID) {
        guard let connection = connections.removeValue(forKey: link) else { return }
        connection.cancel()
        onEvent?(.closed(link))
    }

    func stopForApplicationShutdown() {
        failedEndpoint = nil
        pathTimer?.invalidate()
        pathTimer = nil
        stop(status: "Remote Control is unavailable while the app is stopped.")
    }

    private func refreshAddress() {
        guard enabled else { return }
        guard paired else {
            failedEndpoint = nil
            stop(status: "Pair an iPhone to enable Remote Control.")
            return
        }
        let candidates = Self.tailscaleIPv4Addresses()
        guard candidates.count == 1, let address = candidates.first else {
            failedEndpoint = nil
            stop(status: candidates.isEmpty
                 ? "No Tailscale IPv4 address is available on a utun interface."
                 : "Multiple Tailscale IPv4 addresses are available; Remote Control is unavailable.")
            return
        }
        let newEndpoint = "\(address):\(Self.port)"
        if endpoint == newEndpoint, listener != nil { return }
        let endpointChanged = endpoint != newEndpoint && failedEndpoint != newEndpoint
        if endpointChanged {
            failedEndpoint = nil
            stop(status: "Tailscale address changed; restarting Remote Control.")
        }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(
                host: NWEndpoint.Host.ipv4(IPv4Address(address)!),
                port: NWEndpoint.Port(rawValue: Self.port)!
            )
            let newListener = try NWListener(using: parameters)
            failedEndpoint = nil
            let generation = listenerGeneration
            endpoint = newEndpoint
            newListener.newConnectionHandler = { [weak self, weak newListener] connection in
                Task { @MainActor [weak self, weak newListener] in
                    guard let self,
                          let newListener,
                          self.listenerGeneration == generation,
                          self.listener === newListener else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection, generation: generation, listener: newListener)
                }
            }
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                Task { @MainActor [weak self, weak newListener] in
                    guard let self,
                          let newListener,
                          self.listenerGeneration == generation,
                          self.listener === newListener else { return }
                    if case let .waiting(error) = state {
                        let waitingStatus = "Waiting for the Tailscale network path: \(error.localizedDescription)"
                        if self.status != waitingStatus {
                            self.status = waitingStatus
                            self.onStateChange?()
                        }
                    } else if case let .failed(error) = state {
                        self.failedEndpoint = newEndpoint
                        self.stop(status: "Could not listen on \(newEndpoint): \(error.localizedDescription)")
                    } else if case .ready = state {
                        self.status = "Listening for the paired iPhone."
                        self.onStateChange?()
                    }
                }
            }
            listener = newListener
            newListener.start(queue: .main)
        } catch {
            endpoint = nil
            failedEndpoint = newEndpoint
            status = "Could not start the Tailscale listener: \(error.localizedDescription)"
            onStateChange?()
        }
    }

    private func accept(_ connection: NWConnection, generation: UInt64, listener source: NWListener) {
        guard listenerGeneration == generation, listener === source, enabled, paired else {
            connection.cancel()
            return
        }
        guard connections.count < Self.maximumConnections else {
            connection.cancel()
            return
        }
        let link = LinkID(rawValue: UUID())
        connections[link] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor [weak self, weak connection] in
                guard let self, let connection, self.connections[link] === connection else { return }
                if case .ready = state {
                    self.onEvent?(.opened(link))
                    guard self.connections[link] === connection else { return }
                    self.receiveNext(on: link)
                }
                if case .failed = state { self.close(link) }
                if case .cancelled = state { self.close(link) }
            }
        }
        connection.start(queue: .main)
    }

    private func receiveNext(on link: LinkID) {
        guard let connection = connections[link] else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, self.connections[link] != nil else { return }
                if let data, !data.isEmpty { self.onEvent?(.record(link, data)) }
                if error != nil || complete { self.close(link) }
                else { self.receiveNext(on: link) }
            }
        }
    }

    private func stop(status: String) {
        listenerGeneration &+= 1
        listener?.cancel()
        listener = nil
        endpoint = nil
        self.status = status
        onStateChange?()
        for link in Array(connections.keys) { close(link) }
    }

    private static func tailscaleIPv4Addresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [String] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current {
            let interface = item.pointee
            if let name = interface.ifa_name, String(cString: name).hasPrefix("utun"),
               let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) {
                let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var copy = ipv4
                if inet_ntop(AF_INET, &copy, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let value = String(cString: buffer)
                    let octets = value.split(separator: ".").compactMap { UInt8($0) }
                    if octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]) {
                        addresses.append(value)
                    }
                }
            }
            current = interface.ifa_next
        }
        return addresses.sorted()
    }
}
