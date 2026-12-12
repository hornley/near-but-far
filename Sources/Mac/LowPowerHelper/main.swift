import Foundation

let delegate = LowPowerListener()
let listener = NSXPCListener(machServiceName: lowPowerServiceName)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
