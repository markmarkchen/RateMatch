import AppKit
import Combine
import RateMatchCore
import RateMatchSystem
import SwiftUI

/// The menu-bar item. A left click opens the panel; a right click (or Control-click) opens a menu of options
/// ending in Quit.
@MainActor
final class StatusController: NSObject {
    let model: AppModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var changes: AnyCancellable?

    init(model: AppModel) {
        self.model = model
        super.init()

        let host = NSHostingController(rootView: PanelView(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient

        if let button = item.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateButton()
        // objectWillChange fires before the change; the run-loop hop reads the new values.
        changes = model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButton() }
    }

    // MARK: button

    private func updateButton() {
        guard let button = item.button else { return }
        if model.enabled, model.menuBarStyle == .rate, let rate = model.menuBarRate {
            button.image = nil
            button.title = rate
        } else {
            let name = model.enabled ? model.menuBarSymbol : model.menuBarSymbolOff
            let image = NSImage(systemSymbolName: name, accessibilityDescription: "RateMatch")
            image?.isTemplate = true
            button.image = image
            button.title = ""
        }
        button.toolTip = "RateMatch — " + outputLine
    }

    private var outputLine: String {
        guard let output = model.output else { return "no output" }
        return output.name + (model.outputFormat.map { " · \($0)" } ?? "")
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            togglePanel()
        }
    }

    // MARK: panel

    @objc private func togglePanel() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.refreshLaunchAtLogin()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: right-click menu

    private func showMenu() {
        if popover.isShown { popover.performClose(nil) }
        model.refreshDevices()
        model.refreshLaunchAtLogin()
        item.menu = buildMenu()
        item.button?.performClick(nil)  // Opens the menu and returns when it closes.
        item.menu = nil
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let status = NSMenuItem(title: outputLine, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        menu.addItem(entry("Match the Track's Sample Rate", #selector(toggleEnabled), on: model.enabled))
        if model.output != nil, !model.outputDepths.isEmpty {
            menu.addItem(entry("Match the Track's Bit Depth", #selector(toggleBitDepthMatch), on: model.matchesTrackBits))
        }
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "When the Rate Changes"))
        for mode in SwitchMode.allCases {
            menu.addItem(entry(mode.title, #selector(chooseMode(_:)), on: mode == model.mode, value: mode.rawValue))
        }
        menu.addItem(.separator())

        let outputs = NSMenu()
        for d in model.allOutputs {
            outputs.addItem(entry(d.name, #selector(chooseOutput(_:)), on: d.uid == model.output?.uid, value: d.uid))
        }
        menu.addItem(submenu("Play Through", outputs))

        if let d = model.output {
            if d.availableRates.count > 1 {
                let current = model.outputRateChoice
                let rates = NSMenu()
                for rate in d.availableRates {
                    rates.addItem(entry("\(formatKHz(rate)) kHz", #selector(chooseFixedRate(_:)),
                                        on: current.map { abs($0 - rate) < 1 } ?? false, value: String(rate)))
                }
                rates.addItem(.separator())
                let note = NSMenuItem(title: "Choosing a rate turns matching off", action: nil, keyEquivalent: "")
                note.isEnabled = false
                rates.addItem(note)
                menu.addItem(submenu("Sample Rate", rates))
            }
            if !model.outputDepths.isEmpty {
                // Like the Sample Rate submenu: while matching, the output's depth is checked.
                let chosen = model.bitDepthSetting(for: d.uid)
                let matching = chosen == .matchTrack
                let depths = NSMenu()
                depths.addItem(entry("Highest", #selector(chooseBitDepth(_:)), on: chosen == .highest, value: ""))
                depths.addItem(.separator())
                for depth in model.outputDepths {
                    let on = matching ? model.outputDepthChoice == depth.bits : chosen == .fixed(depth.bits)
                    depths.addItem(entry(depth.label, #selector(chooseBitDepth(_:)), on: on, value: String(depth.bits)))
                }
                depths.addItem(.separator())
                let note = NSMenuItem(title: "Choosing a depth turns matching off", action: nil, keyEquivalent: "")
                note.isEnabled = false
                depths.addItem(note)
                menu.addItem(submenu("Bit Depth", depths))
            }
        }

        let icons = NSMenu()
        for symbol in AppModel.symbolChoices {
            let e = entry(symbol, #selector(chooseIcon(_:)),
                          on: model.menuBarStyle == .icon && model.menuBarSymbol == symbol, value: symbol)
            e.image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)
            icons.addItem(e)
        }
        icons.addItem(.separator())
        icons.addItem(entry("Sample Rate (\(model.menuBarRate ?? "96k"))", #selector(chooseRateLabel),
                            on: model.menuBarStyle == .rate))
        menu.addItem(submenu("Menu Bar Icon", icons))
        menu.addItem(.separator())

        menu.addItem(entry("Show Panel", #selector(togglePanel)))
        menu.addItem(entry("Open at Login", #selector(toggleLaunchAtLogin), on: model.launchAtLogin))
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit RateMatch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        return menu
    }

    private func entry(_ title: String, _ action: Selector, on: Bool = false, value: String? = nil) -> NSMenuItem {
        let e = NSMenuItem(title: title, action: action, keyEquivalent: "")
        e.target = self
        e.state = on ? .on : .off
        e.representedObject = value
        return e
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let e = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        e.submenu = menu
        return e
    }

    // MARK: actions

    @objc private func toggleEnabled() { model.enabled.toggle() }

    @objc private func chooseMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = SwitchMode(rawValue: raw) { model.mode = mode }
    }

    @objc private func chooseOutput(_ sender: NSMenuItem) {
        if let uid = sender.representedObject as? String { model.setSystemOutput(uid: uid) }
    }

    @objc private func chooseFixedRate(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let rate = Double(raw) else { return }
        model.chooseRate(rate)
    }

    @objc private func toggleBitDepthMatch() { model.setMatchesTrackBits(!model.matchesTrackBits) }

    @objc private func chooseBitDepth(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        model.chooseBitDepth(Int(raw).map { .fixed($0) } ?? .highest)
    }

    @objc private func chooseIcon(_ sender: NSMenuItem) {
        guard let symbol = sender.representedObject as? String else { return }
        model.menuBarSymbol = symbol
        model.menuBarStyle = .icon
    }

    @objc private func chooseRateLabel() { model.menuBarStyle = .rate }

    @objc private func toggleLaunchAtLogin() { model.setLaunchAtLogin(!model.launchAtLogin) }
}
