import AppKit
import CoreAudio
import Foundation
import RateMatchCore
import RateMatchSystem
import ServiceManagement

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case icon, rate
    var id: String { rawValue }
    var title: String { self == .icon ? "Icon" : "Rate" }
}

/// What an event is about, for its symbol and colour in the event list.
enum EventKind {
    case track, format, next, switched, playback, setting, app, problem
}

struct EventLine: Identifiable {
    let id = UUID()
    let date: Date
    let text: String
    var kind: EventKind = .app
}

/// Settings, what the panel shows, and the system observers. The switching itself is in `SwitchCoordinator`.
@MainActor
final class AppModel: ObservableObject {
    nonisolated static let losslessSwitcherID = "com.vincent-neo.LosslessSwitcher"
    static let defaultSettleDelay = 0.5

    // MARK: settings

    /// Match the output's rate to each track. Turning it on switches to the current track's rate now.
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "enabled")
            if enabled, !oldValue { coordinator?.matchingTurnedOn() }
        }
    }
    @Published var mode: SwitchMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    /// Empty: act on whichever output Music plays to. Otherwise act only while this device is the output.
    @Published var onlyDeviceUID: String {
        didSet {
            defaults.set(onlyDeviceUID, forKey: "onlyDeviceUID")
            if let d = devices.first(where: { $0.uid == onlyDeviceUID }) { onlyDeviceName = d.name }
        }
    }
    /// The chosen device's name, kept so the picker can show it while it is unplugged.
    @Published var onlyDeviceName: String { didSet { defaults.set(onlyDeviceName, forKey: "onlyDeviceName") } }
    @Published var settleDelays: [String: Double] { didSet { defaults.set(settleDelays, forKey: "settleDelays") } }
    /// Device UID → the bit depth the user chose: absent = the most the device offers, 0 = match the track
    /// (see `BitDepthSetting`).
    @Published var bitDepths: [String: Int] { didSet { defaults.set(bitDepths, forKey: "bitDepths") } }
    @Published var menuBarStyle: MenuBarStyle { didSet { defaults.set(menuBarStyle.rawValue, forKey: "menuBarStyle") } }
    @Published var menuBarSymbol: String { didSet { defaults.set(menuBarSymbol, forKey: "menuBarSymbol") } }

    /// SF Symbols offered for the menu-bar icon.
    static let symbolChoices = ["waveform", "music.note", "music.quarternote.3", "hifispeaker", "headphones",
                                "dial.medium", "tuningfork", "slider.horizontal.3"]

    // MARK: state

    @Published var trackName = ""
    @Published var trackArtist = ""
    @Published var trackAlbum = ""
    /// The song's Apple Music link, from Music's change notification; nil for files not from the store.
    @Published var trackLink: String?
    /// The current track's artwork, scaled to a thumbnail.
    @Published var artwork: NSImage?
    @Published var trackFormat: AudioFormat?
    @Published var trackResolution: Resolution?
    @Published var nextFormat: AudioFormat?
    @Published var output: OutputDevice?
    @Published var outputFormat: AudioFormat?
    /// The bit depths the output offers at its current rate.
    @Published var outputDepths: [BitDepthChoice] = []
    /// Outputs that can change rate (for "Switch rates on").
    @Published var devices: [OutputDevice] = []
    /// Every output System Settings offers (for "Play through").
    @Published var allOutputs: [OutputDevice] = []
    @Published var events: [EventLine] = []
    /// A reload is reading Music's log.
    @Published var reloading = false
    @Published var permissionProblem: String?
    @Published var logProblem: String?
    @Published var losslessSwitcherRunning = false
    @Published var launchAtLogin = false

    /// The user's settings, or for a snapshot an empty domain of its own, so demo data never reaches them.
    let defaults: UserDefaults
    let isDemo: Bool
    private(set) var coordinator: SwitchCoordinator!
    private var streamer: LogStreamer?
    private var playerObserver: PlayerInfoObserver?
    private var musicObserver: MusicAppObserver?
    private var workspaceTokens: [NSObjectProtocol] = []
    private var systemListeners: [PropertyListener] = []
    private var outputListeners: [PropertyListener] = []
    private var restartAttempts = 0
    private var termSource: DispatchSourceSignal?

    /// `demo` fills the panel with made-up data for snapshots; `longNames` makes its names long enough to test
    /// wrapping.
    init(demo: Bool = false, longNames: Bool = false) {
        isDemo = demo
        if demo {
            UserDefaults.standard.removePersistentDomain(forName: Self.demoSuite)
            defaults = UserDefaults(suiteName: Self.demoSuite)!
        } else {
            defaults = .standard
        }
        enabled = defaults.object(forKey: "enabled") as? Bool ?? true
        mode = SwitchMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .restart
        onlyDeviceUID = defaults.string(forKey: "onlyDeviceUID") ?? ""
        onlyDeviceName = defaults.string(forKey: "onlyDeviceName") ?? ""
        settleDelays = defaults.dictionary(forKey: "settleDelays") as? [String: Double] ?? [:]
        bitDepths = defaults.dictionary(forKey: "bitDepths") as? [String: Int] ?? [:]
        menuBarStyle = MenuBarStyle(rawValue: defaults.string(forKey: "menuBarStyle") ?? "") ?? .icon
        let symbol = defaults.string(forKey: "menuBarSymbol") ?? ""
        menuBarSymbol = Self.symbolChoices.contains(symbol) ? symbol : "waveform"
        let config = ResolverConfig(
            freshWindow: defaults.object(forKey: "freshWindow") as? Double ?? 3.0,
            raceWindow: defaults.object(forKey: "raceWindow") as? Double ?? 0.5,
            lateWindow: defaults.object(forKey: "lateWindow") as? Double ?? 0)
        coordinator = SwitchCoordinator(model: self, config: config)
        if demo {
            fillDemo(longNames: longNames)
        } else {
            startObservers()
        }
    }

    // MARK: menu bar

    /// The icon while matching is off: the chosen symbol crossed out, or a crossed-out waveform.
    var menuBarSymbolOff: String {
        let slashed = menuBarSymbol + ".slash"
        return NSImage(systemSymbolName: slashed, accessibilityDescription: nil) != nil ? slashed : "waveform.slash"
    }

    /// The output's rate in short form ("96k", "44.1k"), for the Rate menu-bar style.
    var menuBarRate: String? {
        guard let rate = outputFormat?.sampleRate, rate > 0 else { return nil }
        return "\(formatKHz(rate))k"
    }

    // MARK: devices

    /// The output Music plays to (the system default), if RateMatch may act on it.
    func targetDevice() -> OutputDevice? {
        guard let id = AudioDevices.defaultOutputDeviceID(), let d = AudioDevices.device(id) else { return nil }
        if !onlyDeviceUID.isEmpty, d.uid != onlyDeviceUID { return nil }
        return d
    }

    func settleDelay(for uid: String) -> Double { settleDelays[uid] ?? Self.defaultSettleDelay }

    func setSettleDelay(_ value: Double, for uid: String) { settleDelays[uid] = (value * 20).rounded() / 20 }

    func bitDepthSetting(for uid: String) -> BitDepthSetting { BitDepthSetting(stored: bitDepths[uid]) }

    /// Whether the output's bit depth follows each track (the bit-depth checkbox).
    var matchesTrackBits: Bool {
        guard let d = output else { return false }
        return bitDepthSetting(for: d.uid) == .matchTrack
    }

    /// Checking matches each track's bits; unchecking goes back to the most the output offers.
    func setMatchesTrackBits(_ on: Bool) { chooseBitDepth(on ? .matchTrack : .highest) }

    /// The output's bit depth, as the bit-depth drop-down shows it while matching, if the output offers it here.
    var outputDepthChoice: Int? {
        guard let bits = outputFormat?.bitDepth, outputDepths.contains(where: { $0.bits == bits }) else { return nil }
        return bits
    }

    /// The output's rate, as the rate drop-down shows it: the nearest rate the output offers.
    var outputRateChoice: Double? {
        guard let d = output, let rate = outputFormat?.sampleRate, rate > 0 else { return nil }
        return d.availableRates.min { abs($0 - rate) < abs($1 - rate) }
    }

    /// Sets the output's rate by hand. Matching turns off, so the rate stays.
    func chooseRate(_ rate: Double) {
        guard let d = output else { return }
        if enabled {
            enabled = false
            log("Matching off: \(d.name) stays at the rate you chose", .setting)
        }
        coordinator.manualFormatChanged(device: d, rate: rate)
    }

    /// Sets how the output's bit depth is chosen, and switches now.
    func chooseBitDepth(_ setting: BitDepthSetting) {
        guard let d = output, setting != bitDepthSetting(for: d.uid) else { return }
        bitDepths[d.uid] = setting.stored
        switch setting {
        case .highest: log("Bit depth of \(d.name): the most it offers", .setting)
        case .matchTrack: log("Bit depth of \(d.name): matches each track", .setting)
        case let .fixed(bits): log("Bit depth of \(d.name) set to \(bits)-bit", .setting)
        }
        coordinator.manualFormatChanged(device: d)
    }

    /// Reads again what Music plays and the track's format (the panel's reload button).
    func reload() { coordinator.reload() }

    /// The song's Apple Music link, looked up if Music has not given it.
    func songLink() async -> String? { await coordinator.songLink() }

    func refreshDevices() {
        devices = AudioDevices.outputDevices().filter(\.isSwitchable)
        allOutputs = AudioDevices.selectableOutputs()
        attachOutput()
    }

    /// Makes a device the system output. Music follows it.
    func setSystemOutput(uid: String) {
        guard uid != output?.uid, let d = allOutputs.first(where: { $0.uid == uid }) else { return }
        let status = AudioDevices.setDefaultOutputDevice(d.id)
        log(status == noErr ? "System output → \(d.name)" : "Could not make \(d.name) the output (status \(status))",
            status == noErr ? .setting : .problem)
        refreshDevices()
    }

    private func attachOutput() {
        outputListeners = []
        guard let id = AudioDevices.defaultOutputDeviceID(), let d = AudioDevices.device(id) else {
            output = nil
            outputFormat = nil
            return
        }
        let previous = output
        output = d
        updateOutputFormat(id)
        // The device list and the panel's own choice also land here; act only when the output really changed.
        if let previous, previous.uid != d.uid {
            trace("output \(previous.name) → \(d.name) uid=\(d.uid) at \(formatKHz(d.nominalRate)) kHz")
            coordinator.outputChanged(to: d)
        }
        let refresh: () -> Void = { [weak self] in
            Task { @MainActor in self?.updateOutputFormat(id) }
        }
        outputListeners.append(PropertyListener(object: id, selector: kAudioDevicePropertyNominalSampleRate, handler: refresh))
        if let stream = AudioDevices.firstOutputStream(id) {
            outputListeners.append(PropertyListener(object: stream, selector: kAudioStreamPropertyPhysicalFormat, handler: refresh))
        }
    }

    private func updateOutputFormat(_ id: AudioDeviceID) {
        let format = AudioDevices.currentFormat(id)
        outputFormat = format
        if let choices = AudioDevices.formatChoices(id) {
            outputDepths = RateChooser.bitDepths(at: format.sampleRate, among: choices.formats, channels: choices.channels)
        } else {
            outputDepths = []
        }
    }

    // MARK: events

    func log(_ text: String, _ kind: EventKind = .app) {
        events.append(EventLine(date: Date(), text: text, kind: kind))
        if events.count > 40 { events.removeFirst(events.count - 40) }
        trace("event  " + text)
    }

    // MARK: trace file

    /// ~/Library/Logs/RateMatch.log: every notification, format line and decision with millisecond times,
    /// for tuning the timing rules from real listening. Rolls over to RateMatch.1.log at 5 MB.
    static let traceURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/RateMatch.log")
    private var traceHandle: FileHandle?
    private static let traceFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    func trace(_ text: String, at date: Date = Date()) {
        guard !isDemo else { return }
        if traceHandle == nil {
            let url = Self.traceURL
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 5_000_000 {
                let old = url.deletingLastPathComponent().appendingPathComponent("RateMatch.1.log")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            traceHandle = try? FileHandle(forWritingTo: url)
            _ = try? traceHandle?.seekToEnd()
        }
        traceHandle?.write(Data("\(Self.traceFormatter.string(from: date))  \(text)\n".utf8))
    }

    // MARK: observers

    private func startObservers() {
        let orphans = LogStreamer.killOrphans()
        if !orphans.isEmpty { log("Ended \(orphans.count) log stream(s) left by an earlier run") }
        // Stop the log stream on Quit and on SIGTERM, so it does not outlive the app.
        workspaceTokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.streamer?.stop() }
        })
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.streamer?.stop() }
            exit(0)
        }
        term.resume()
        termSource = term

        refreshDevices()
        let system = AudioObjectID(kAudioObjectSystemObject)
        let refresh: () -> Void = { [weak self] in Task { @MainActor in self?.refreshDevices() } }
        systemListeners = [
            PropertyListener(object: system, selector: kAudioHardwarePropertyDefaultOutputDevice, handler: refresh),
            PropertyListener(object: system, selector: kAudioHardwarePropertyDevices, handler: refresh),
        ]

        // Both observers deliver on the main queue.
        playerObserver = PlayerInfoObserver { [weak self] info, _ in
            MainActor.assumeIsolated { self?.coordinator.playerInfo(info) }
        }
        musicObserver = MusicAppObserver { [weak self] running in
            MainActor.assumeIsolated { self?.musicRunningChanged(running) }
        }
        if MusicAppObserver.isRunning {
            startLogStream()
            coordinator.loadNowPlaying()
        }

        losslessSwitcherRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.losslessSwitcherID).isEmpty
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceTokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == Self.losslessSwitcherID else { return }
                MainActor.assumeIsolated {
                    self?.losslessSwitcherRunning = !NSRunningApplication
                        .runningApplications(withBundleIdentifier: Self.losslessSwitcherID).isEmpty
                }
            })
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        log("Started. Mode: \(mode.title).")
        // Music was already playing: read the track's format from its log, as the reload button does.
        if MusicAppObserver.isRunning { coordinator.reload(atLaunch: true) }
    }

    private func musicRunningChanged(_ running: Bool) {
        if running {
            restartAttempts = 0
            startLogStream()
            log("Music opened")
        } else {
            streamer?.stop()
            streamer = nil
            coordinator.musicQuit()
            trackName = ""
            trackArtist = ""
            trackAlbum = ""
            trackLink = nil
            artwork = nil
            trackFormat = nil
            nextFormat = nil
            log("Music quit")
        }
    }

    private func startLogStream() {
        guard streamer == nil else { return }
        let s = LogStreamer(predicate: LogPredicates.app)
        // The streamer calls back on the main queue.
        s.onLine = { [weak self] line in MainActor.assumeIsolated { self?.coordinator.logLine(line) } }
        s.onExit = { [weak self] status in MainActor.assumeIsolated { self?.streamEnded(status) } }
        do {
            try s.start()
            streamer = s
            logProblem = nil
        } catch {
            logProblem = "Could not read Music's log: \(error.localizedDescription)"
            log("Could not start the log stream: \(error.localizedDescription)", .problem)
        }
    }

    private func streamEnded(_ status: Int32) {
        streamer = nil
        logProblem = "Music's log stream stopped (status \(status))."
        log("Log stream stopped (status \(status))", .problem)
        guard MusicAppObserver.isRunning, restartAttempts < 5 else { return }
        restartAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated { self?.startLogStream() }
        }
    }

    // MARK: login item

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log("Open at login: \(error.localizedDescription)", .problem)
        }
        refreshLaunchAtLogin()
    }

    /// Reads the setting again: `RateMatch --open-at-login` or System Settings may have changed it.
    func refreshLaunchAtLogin() {
        let on = SMAppService.mainApp.status == .enabled
        if on != launchAtLogin { launchAtLogin = on }
    }

    // MARK: demo (snapshots)

    /// The settings domain snapshots use; removed again when a snapshot is done.
    nonisolated static let demoSuite = "local.ratematch.snapshot"

    /// A stand-in cover for the snapshot: a moon in a night sky.
    private static func demoArtwork() -> NSImage {
        NSImage(size: NSSize(width: 128, height: 128), flipped: false) { rect in
            NSGradient(colors: [NSColor(red: 0.05, green: 0.07, blue: 0.20, alpha: 1),
                                NSColor(red: 0.22, green: 0.30, blue: 0.62, alpha: 1)])?.draw(in: rect, angle: 70)
            NSColor.white.withAlphaComponent(0.7).setFill()
            for (x, y, r) in [(22.0, 96.0, 1.6), (40, 70, 1.1), (58, 108, 1.3), (16, 50, 1.0), (104, 36, 1.2),
                              (70, 84, 0.9)] {
                NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)).fill()
            }
            let moon = NSRect(x: 66, y: 54, width: 40, height: 40)
            let glow = NSGradient(colors: [NSColor(red: 1, green: 0.95, blue: 0.80, alpha: 0.35),
                                           NSColor(red: 1, green: 0.95, blue: 0.80, alpha: 0)])
            glow?.draw(in: moon.insetBy(dx: -22, dy: -22), relativeCenterPosition: .zero)
            NSColor(red: 1, green: 0.96, blue: 0.86, alpha: 1).setFill()
            NSBezierPath(ovalIn: moon).fill()
            return true
        }
    }

    private func fillDemo(longNames: Bool) {
        if longNames {
            trackName = "Violin Concerto in D Major, Op. 35: I. Allegro moderato (Live at the Concert Hall, 2024)"
            trackArtist = "Soloist, Chamber Orchestra & Conductor"
            trackAlbum = "Violin Concertos and Other Works for Violin, Vol. 2: Live Recordings from the Concert Hall"
            losslessSwitcherRunning = true
        } else {
            trackName = "Suite bergamasque, L. 75: III. Clair de lune"
            trackArtist = "Claude Debussy"
            trackAlbum = "Debussy: Piano Works"
        }
        artwork = Self.demoArtwork()
        trackFormat = AudioFormat(sampleRate: 96000, bitDepth: 24)
        trackResolution = .preloaded
        nextFormat = AudioFormat(sampleRate: 44100, bitDepth: 16)
        let dac = OutputDevice(id: 1, uid: "demo-dac", name: "USB DAC", outputChannels: 2, nominalRate: 96000,
                              availableRates: [44100, 48000, 88200, 96000, 176_400, 192_000, 352_800, 384_000],
                              transport: kAudioDeviceTransportTypeUSB)
        let speakers = OutputDevice(id: 2, uid: "demo-speakers", name: "MacBook Pro Speakers", outputChannels: 2,
                                    nominalRate: 48000, availableRates: [44100, 48000, 88200, 96000],
                                    transport: kAudioDeviceTransportTypeBuiltIn)
        output = dac
        outputFormat = AudioFormat(sampleRate: 96000, bitDepth: 32)
        outputDepths = [BitDepthChoice(bits: 32, isFloat: false), BitDepthChoice(bits: 24, isFloat: false),
                        BitDepthChoice(bits: 16, isFloat: false)]
        devices = [dac, speakers]
        allOutputs = [dac, speakers]
        settleDelays = ["demo-dac": 0.6]
        // A fixed time of day, so the picture is the same each time it is made.
        let base = Calendar.current.date(bySettingHour: 21, minute: 14, second: 2, of: Date()) ?? Date()
        let lines: [(EventKind, String)] = [
            (.track, "Track: Gymnopédie No. 1 — Erik Satie"),
            (.format, "Track is 44.1 kHz / 16-bit (fresh); USB DAC is already at 44.1 kHz"),
            (.next, "Music loaded the next track: 96 kHz / 24-bit"),
            (.track, "Track: \(trackName) — \(trackArtist) (previous one played to its end)"),
            (.format, "Track is 96 kHz / 24-bit (preloaded); pausing to switch"),
            (.switched, "USB DAC → 96 kHz in 212 ms (physical format 32-bit)"),
            (.playback, "Restarted the track from 0:00 after 0.60 s settle"),
            (.next, "Music loaded the next track: 44.1 kHz / 16-bit"),
        ]
        events = lines.enumerated().map {
            EventLine(date: base.addingTimeInterval(Double($0.offset) * 3), text: $0.element.1, kind: $0.element.0)
        }
    }
}
