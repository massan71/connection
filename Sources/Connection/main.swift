import Foundation
import FTPCore

// ssh runs this same program to ask for passwords; that must be handled before any window opens.
AskpassServer.answerIfLaunchedBySSH()
#if DEBUG
/// Reports whenever the interface stops responding, for finding freezes.
func watchMainThread() {
    let t = Thread {
        while true {
            let began = Date(), s = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { s.signal() }
            s.wait()
            let d = Date().timeIntervalSince(began)
            if d > 0.2 { FileHandle.standardError.write(Data(String(format: "STALL %.2f s at %@\n", d, "\(began)").utf8)) }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    t.qualityOfService = .userInteractive; t.start()
}
if ProcessInfo.processInfo.environment["CONNECTION_DATA_DIR"] != nil { watchMainThread() }
#endif
ConnectionApp.main()
