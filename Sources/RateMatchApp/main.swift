import AppKit
import ServiceManagement
import SwiftUI

// The panel's "Open at login" from a shell (over SSH, too); prints the setting and exits:
//   RateMatch --open-at-login on|off|status
if let i = CommandLine.arguments.firstIndex(of: "--open-at-login") {
    let args = CommandLine.arguments
    exit(LoginItemCommand.run(i + 1 < args.count ? args[i + 1] : nil))
}

// Pictures of the panel with demo data, made without opening the menu bar. Each writes a PNG and exits:
//   RateMatch --snapshot FILE.png [--dark] [--long-names]   the panel, to check the layout
//   RateMatch --showcase FILE.png                            light and dark side by side, for the README
let snapshotArgs = CommandLine.arguments
func snapshotPath(_ flag: String) -> URL? {
    guard let i = snapshotArgs.firstIndex(of: flag), i + 1 < snapshotArgs.count else { return nil }
    return URL(fileURLWithPath: snapshotArgs[i + 1])
}
if let url = snapshotPath("--showcase") {
    MainActor.assumeIsolated { Snapshot.showcase(to: url) }
    UserDefaults.standard.removePersistentDomain(forName: AppModel.demoSuite)
    exit(0)
}
if let url = snapshotPath("--snapshot") {
    MainActor.assumeIsolated {
        Snapshot.render(to: url, dark: snapshotArgs.contains("--dark"),
                        longNames: snapshotArgs.contains("--long-names"))
    }
    UserDefaults.standard.removePersistentDomain(forName: AppModel.demoSuite)
    exit(0)
}

/// Turns the app's login item on or off, the one the panel's checkbox sets (`SMAppService.mainApp`, which only
/// the app itself may register). Exits 0 when the setting is what was asked.
enum LoginItemCommand {
    static func run(_ value: String?) -> Int32 {
        let service = SMAppService.mainApp
        do {
            switch value {
            case "on":
                if service.status != .enabled { try service.register() }
            case "off":
                if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
            case "status":
                break
            default:
                print("Usage: RateMatch --open-at-login on|off|status")
                return 2
            }
        } catch {
            print("Open at login: could not turn it \(value ?? ""): \(error.localizedDescription)")
            return 1
        }
        let status = service.status
        switch status {
        case .enabled: print("Open at login: on")
        case .requiresApproval: print("Open at login: waiting for approval in System Settings → General → Login Items")
        default: print("Open at login: off")
        }
        switch value {
        case "on": return status == .enabled ? 0 : 1
        case "off": return status == .enabled ? 1 : 0
        default: return 0
        }
    }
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
    static func render(to url: URL, dark: Bool, longNames: Bool) {
        guard let (rep, size) = panel(dark: dark, longNames: longNames) else { return }
        write(rep, to: url, size: size)
    }

    /// The light and dark panels side by side, with the popover's rounded corners and a shadow, on a clear
    /// background (so it suits light and dark pages).
    static func showcase(to url: URL) {
        guard let (light, size) = panel(dark: false), let (dark, _) = panel(dark: true, copied: "Link copied"),
              let lightImage = light.cgImage, let darkImage = dark.cgImage else { return }
        let scale = CGFloat(light.pixelsWide) / size.width
        let margin: CGFloat = 32, gap: CGFloat = 32, radius: CGFloat = 12
        let canvas = NSSize(width: 2 * size.width + gap + 2 * margin, height: size.height + 2 * margin)
        guard let ctx = CGContext(data: nil, width: Int(canvas.width * scale), height: Int(canvas.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.scaleBy(x: scale, y: scale)
        for (i, (image, isDark)) in [(lightImage, false), (darkImage, true)].enumerated() {
            let frame = CGRect(x: margin + CGFloat(i) * (size.width + gap), y: margin,
                               width: size.width, height: size.height)
            let shape = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.saveGState()  // Shadow offsets and blur are in pixels, not points.
            ctx.setShadow(offset: CGSize(width: 0, height: -6 * scale), blur: 22 * scale,
                          color: CGColor(gray: 0, alpha: 0.32))
            ctx.addPath(shape)
            ctx.setFillColor(CGColor(gray: isDark ? 0.17 : 0.93, alpha: 1))
            ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.addPath(shape)
            ctx.clip()
            ctx.draw(image, in: frame)
            ctx.restoreGState()
            ctx.addPath(shape)
            ctx.setStrokeColor(isDark ? CGColor(gray: 1, alpha: 0.16) : CGColor(gray: 0, alpha: 0.12))
            ctx.setLineWidth(1)
            ctx.strokePath()
        }
        guard let image = ctx.makeImage() else { return }
        write(NSBitmapImageRep(cgImage: image), to: url, size: canvas)
    }

    /// The panel drawn with demo data, at the screen's scale; `copied` shows the badge a click on the song gives.
    private static func panel(dark: Bool, longNames: Bool = false, copied: String? = nil) -> (NSBitmapImageRep, NSSize)? {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        app.appearance = appearance

        let model = AppModel(demo: true, longNames: longNames)
        let host = NSHostingView(rootView: PanelView(model: model, copied: copied)
            .background(Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return (rep, size)
    }

    private static func write(_ rep: NSBitmapImageRep, to url: URL, size: NSSize) {
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        do {
            try data.write(to: url)
            print("Wrote \(url.path) (\(Int(size.width))×\(Int(size.height)) pt)")
        } catch {
            print("Could not write \(url.path): \(error.localizedDescription)")
        }
    }
}
