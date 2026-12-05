import AppKit
import SwiftUI

// `RateMatch --snapshot FILE.png [--dark]` renders the panel with demo data to a PNG and exits, to check the
// layout without opening the menu bar.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let path = CommandLine.arguments[i + 1]
    let dark = CommandLine.arguments.contains("--dark")
    MainActor.assumeIsolated {
        Snapshot.render(to: URL(fileURLWithPath: path), dark: dark)
    }
    exit(0)
}

/// Starts the menu-bar item once AppKit is ready. (An AppKit status item, not SwiftUI's MenuBarExtra, because
/// MenuBarExtra cannot tell a right click from a left click.)
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: StatusController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = StatusController(model: AppModel())
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}

@MainActor
enum Snapshot {
    static func render(to url: URL, dark: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        let model = AppModel(demo: true)
        let host = NSHostingView(rootView: PanelView(model: model)
            .background(Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = app.appearance
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
            print("Wrote \(url.path) (\(Int(size.width))×\(Int(size.height)) pt)")
        }
    }
}
