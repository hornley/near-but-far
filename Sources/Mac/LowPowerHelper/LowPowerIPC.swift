import Foundation

let lowPowerServiceName = "com.nearbutfar.mac.lowpower"
let lowPowerClientRequirement = "anchor apple generic and identifier \"com.nearbutfar.mac\" and certificate leaf[subject.OU] = \"BQ8ZQSTGXG\""
let lowPowerDaemonRequirement = "anchor apple generic and identifier \"com.nearbutfar.mac.lowpower\" and certificate leaf[subject.OU] = \"BQ8ZQSTGXG\""

@objc protocol LowPowerXPC {
    func enable(reply: @escaping (Bool) -> Void)
    func disable(reply: @escaping () -> Void)
    func read(reply: @escaping (Int, Int, Bool, Bool) -> Void)
    func set(_ enabled: Bool, reply: @escaping (Int, Int, Bool, Bool) -> Void)
}

extension LowPowerReading {
    var wireValue: Int {
        switch self {
        case .off: return 0
        case .on: return 1
        case .unavailable: return 2
        }
    }

    init?(wireValue: Int) {
        switch wireValue {
        case 0: self = .off
        case 1: self = .on
        case 2: self = .unavailable
        default: return nil
        }
    }
}
