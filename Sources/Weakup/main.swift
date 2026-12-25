import AppKit
import Darwin
import WeakupCore

// App Entry Point

@MainActor
struct WeakupApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

// A root-owned copy of this executable performs the narrow privileged power
// operations before any AppKit or window setup. A normal launch has no marker.
if let status = ClosedLidPrivilegedHelper.runIfRequested(
    arguments: Array(CommandLine.arguments.dropFirst())
) {
    exit(status)
}

// Entry point
WeakupApp.main()
