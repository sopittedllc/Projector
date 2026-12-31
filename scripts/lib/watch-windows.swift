// Reports any window of the test copy that a person could see, and any moment it
// becomes the active app. Usage: watch-windows <executable name>; runs until killed.
import AppKit

let name = CommandLine.arguments[1]
var seen = Set<String>()
func report(_ line: String) {
    guard seen.insert(line).inserted else { return }
    print(line)
    fflush(stdout)
}
while true {
    // The frontmost app only refreshes while the run loop turns.
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    if NSWorkspace.shared.frontmostApplication?.executableURL?.lastPathComponent == name {
        report("became the active app")
    }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in windows {
        guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
              (window[kCGWindowAlpha as String] as? Double ?? 0) > 0,
              let app = NSRunningApplication(processIdentifier: pid),
              app.executableURL?.lastPathComponent == name else { continue }
        let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
        report("visible window \(bounds["Width"] ?? "?")x\(bounds["Height"] ?? "?") at layer \(window[kCGWindowLayer as String] ?? "?")")
    }
}
