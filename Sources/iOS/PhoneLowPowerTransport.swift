import Foundation

@MainActor
enum PhoneLowPowerTransport {
    static func send(_ target: LowPowerTarget, model: PhoneModel, routeAvailable: Bool,
                     id: UInt32 = UInt32.random(in: 1...UInt32.max),
                     sendBluetooth: (UInt32, LowPowerTarget) -> Bool,
                     sendRemote: (UInt32, LowPowerTarget) -> Bool) {
        guard routeAvailable else { return }
        let route: PhoneLowPowerRoute = model.sessionReady ? .bluetooth : .remote
        guard model.beginLowPowerRequest(id: id, target: target, route: route) else { return }
        let sent = route == .bluetooth ? sendBluetooth(id, target) : sendRemote(id, target)
        if !sent { model.expireLowPowerRequest(id: id) }
    }
}
