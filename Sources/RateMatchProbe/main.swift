import AppKit
import CoreAudio
import Foundation
import RateMatchCore
import RateMatchSystem

// ratematch-probe: measures what RateMatch depends on, before RateMatch relies on it.
//   devices                       list output devices, their rates and physical formats
//   timeline [--seconds N] [--raw FILE] [--no-script]
//                                 one timestamped timeline of Music's notifications, Music's format log
//                                 lines, the output device's rate and running state, and what RateMatch's
//                                 resolver would decide; Ctrl-C ends it
//   switch [--device UID|NAME] [--rates 44100,96000] [--repeat 3]
//                                 times rate changes on a device, then restores its format
//   replay --since "YYYY-MM-DD HH:MM:SS" [--until …] [--trace FILE]
//                                 feeds a past session through the resolver: Music's log, read again with
//                                 `log show`, and the change notifications in RateMatch's trace file; prints
//                                 its decisions next to what the app decided then

setvbuf(stdout, nil, _IOLBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())

func option(_ flag: String) -> String? {
    guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

func has(_ flag: String) -> Bool { arguments.contains(flag) }

let clockFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()

func stamp(_ date: Date = Date()) -> String { clockFormatter.string(from: date) }

func say(_ tag: String, _ text: String, at date: Date = Date()) {
    print("\(stamp(date))  [\(tag)]".padding(toLength: 24, withPad: " ", startingAt: 0) + text)
}

func warnIfLosslessSwitcherRuns() {
    if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.vincent-neo.LosslessSwitcher").isEmpty {
        print("Note: LosslessSwitcher is running and will change rates too. Quit it for clean measurements.\n")
    }
}

func describe(_ asbd: AudioStreamBasicDescription) -> String {
    let kind = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? "float" : "int"
    let mix = asbd.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 ? " non-mixable" : ""
    return "\(formatKHz(asbd.mSampleRate)) kHz \(asbd.mBitsPerChannel)-bit \(kind) \(asbd.mChannelsPerFrame) ch\(mix)"
}

// MARK: - devices

func listDevices() {
    let defaultID = AudioDevices.defaultOutputDeviceID()
    for d in AudioDevices.outputDevices() {
        let mark = d.id == defaultID ? "  (default output)" : ""
        print("\(d.name)\(mark)")
        print("  uid:       \(d.uid)")
        print("  transport: \(d.transportName), \(d.outputChannels) output channels, switchable: \(d.isSwitchable ? "yes" : "no")")
        print("  rate now:  \(formatKHz(d.nominalRate)) kHz")
        print("  rates:     \(d.availableRates.map(formatKHz).joined(separator: ", ")) kHz")
        if let stream = AudioDevices.firstOutputStream(d.id) {
            if let current = AudioDevices.physicalFormat(stream) {
                print("  format:    \(describe(current))")
            }
            var seen = Set<String>()
            for ranged in AudioDevices.availablePhysicalFormats(stream) {
                let f = ranged.mFormat
                let kind = f.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? "float" : "int"
                let key = "\(f.mBitsPerChannel)-bit \(kind) \(f.mChannelsPerFrame) ch"
                if seen.insert(key).inserted {
                    let rates = AudioDevices.availablePhysicalFormats(stream)
                        .filter { $0.mFormat.mBitsPerChannel == f.mBitsPerChannel
                            && $0.mFormat.mChannelsPerFrame == f.mChannelsPerFrame
                            && ($0.mFormat.mFormatFlags & kAudioFormatFlagIsFloat) == (f.mFormatFlags & kAudioFormatFlagIsFloat) }
                        .map { formatKHz($0.mSampleRateRange.mMinimum) }
                    print("  offers:    \(key) at \(rates.joined(separator: ", ")) kHz")
                }
            }
        }
        print("")
    }
}

// MARK: - timeline

final class Timeline {
    let streamer = LogStreamer(predicate: LogPredicates.probe)
    let resolver = TrackFormatResolver()
    let scripting = MusicScripting()
    let useScript: Bool
    var clock = PlayClock()
    var playerObserver: PlayerInfoObserver?
    var deviceID: AudioDeviceID?
    var deviceListeners: [PropertyListener] = []
    var defaultListener: PropertyListener?
    var rawFile: FileHandle?
    var printedKeys = false
    var counts: [String: Int] = [:]
    var windowTimer: Timer?

    init(useScript: Bool, rawPath: String?) {
        self.useScript = useScript
        if let rawPath {
            FileManager.default.createFile(atPath: rawPath, contents: nil)
            rawFile = FileHandle(forWritingAtPath: rawPath)
        }
    }

    func start() {
        print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("Resolver: fresh window \(resolver.config.freshWindow) s, late window \(resolver.config.lateWindow) s\n")
        warnIfLosslessSwitcherRuns()

        streamer.onRawLine = { [weak self] raw in
            guard let self, let file = self.rawFile else { return }
            file.write(Data((raw + "\n").utf8))
        }
        streamer.onLine = { [weak self] line in self?.handle(line) }
        streamer.onExit = { status in say("log", "log stream ended with status \(status)") }
        do {
            try streamer.start()
            say("log", "log stream started (pid \(streamer.pid ?? 0))")
        } catch {
            say("log", "could not start log stream: \(error)")
        }

        playerObserver = PlayerInfoObserver { [weak self] info, raw in self?.handle(info, raw: raw) }
        attachDevice()
        defaultListener = PropertyListener(object: AudioObjectID(kAudioObjectSystemObject),
                                           selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            self?.attachDevice()
        }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.reportCPU() }
        say("probe", "listening. Play music now; Ctrl-C ends.")
    }

    func attachDevice() {
        deviceListeners = []
        guard let id = AudioDevices.defaultOutputDeviceID(), let d = AudioDevices.device(id) else {
            say("device", "no default output device")
            return
        }
        deviceID = id
        say("device", "default output: \(d.name), \(AudioDevices.currentFormat(id)), running: \(AudioDevices.isRunningSomewhere(id) ? "yes" : "no")")
        deviceListeners.append(PropertyListener(object: id, selector: kAudioDevicePropertyNominalSampleRate) {
            say("device", "rate → \(formatKHz(AudioDevices.nominalRate(id))) kHz")
        })
        deviceListeners.append(PropertyListener(object: id, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) {
            say("device", "running: \(AudioDevices.isRunningSomewhere(id) ? "yes" : "no")")
        })
        if let stream = AudioDevices.firstOutputStream(id) {
            deviceListeners.append(PropertyListener(object: stream, selector: kAudioStreamPropertyPhysicalFormat) {
                if let f = AudioDevices.physicalFormat(stream) { say("device", "physical format → \(describe(f))") }
            })
        }
    }

    func handle(_ line: LogLine) {
        if let event = FormatLogParser.formatEvent(from: line) {
            counts[event.source.rawValue, default: 0] += 1
            let name = event.trackName.map { " name='\($0)'" } ?? ""
            say("format", "\(event.kind.rawValue) \(event.format) \(event.isLossless ? "lossless" : "lossy") (\(event.source.rawValue))\(name), logged \(stamp(line.date))")
            report(resolver.formatSeen(event))
            return
        }
        if let event = FormatLogParser.playerEvent(from: line) {
            say("player", "\(event.event)", at: line.date)
            report(resolver.playerEvent(event))
            scheduleWindow()
            return
        }
        if line.message.contains("lease>") { return }
        counts["other log lines", default: 0] += 1
        let text = line.message.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        say("log", String(text.prefix(220)), at: line.date)
    }

    func handle(_ info: PlayerInfo, raw: [AnyHashable: Any]) {
        if !printedKeys {
            printedKeys = true
            say("music", "notification keys: \(raw.keys.map { "\($0)" }.sorted().joined(separator: ", "))")
        }
        let total = info.totalTime.map { String(format: "%.1f s", $0) } ?? "none"
        say("music", "\(info.state.rawValue)  id=\(info.trackID ?? "-")  \"\(info.displayTitle)\"  length=\(total)"
            + (info.location.map { "  location=\($0)" } ?? ""))
        guard let id = info.trackID else { return }
        let now = Date()
        guard let change = clock.update(trackID: id, isPlaying: info.state == .playing,
                                        totalTime: info.totalTime, at: now) else { return }
        counts["track changes", default: 0] += 1
        say("music", "track change; previous one played to its end: \(change.endedNaturally ? "yes" : "no")")
        report(resolver.trackChanged(id: id, name: info.name, at: now, endedNaturally: change.endedNaturally))
        scheduleWindow()
        if useScript {
            do {
                let details = try scripting.currentTrackDetails()
                say("script", "class=\(details.trackClass)  sample rate=\(details.sampleRate.map { formatKHz($0) + " kHz" } ?? "none")")
            } catch {
                say("script", "\(error)")
            }
        }
    }

    func scheduleWindow() {
        windowTimer?.invalidate()
        guard let deadline = resolver.windowDeadline else { return }
        windowTimer = Timer.scheduledTimer(withTimeInterval: max(0, deadline.timeIntervalSinceNow) + 0.01,
                                           repeats: false) { [weak self] _ in
            guard let self else { return }
            self.report(self.resolver.windowExpired(at: Date()))
        }
    }

    func report(_ outputs: [ResolverOutput]) {
        for output in outputs {
            switch output {
            case let .provisional(_, format): say("resolver", "guess for the new track: \(format) (preloaded)")
            case let .resolved(_, format, via): say("resolver", "new track is \(format) (\(via.rawValue))")
            case .unresolved: say("resolver", "no format found for the new track")
            case let .nextLoaded(format): say("resolver", "Music loaded the next track: \(format)")
            case .restarted: say("resolver", "track restarted; reading its format again")
            case let .dropped(_, reason): say("resolver", "line ignored: \(reason.rawValue)")
            }
        }
    }

    func reportCPU() {
        var pids = ["probe": ProcessInfo.processInfo.processIdentifier]
        if let p = streamer.pid { pids["log"] = p }
        let list = pids.map { "\($0.value)" }.joined(separator: ",")
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "pid=,%cpu=,rss=", "-p", list]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try? ps.run()
        ps.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let parts = out.split(separator: "\n").map { line -> String in
            let f = line.split(separator: " ")
            guard f.count >= 3, let pid = Int32(f[0]) else { return String(line) }
            let name = pids.first { $0.value == pid }?.key ?? "\(pid)"
            return "\(name) \(f[1])% CPU, \(f[2]) KB"
        }
        say("cpu", parts.joined(separator: ";  "))
    }

    func finish() {
        streamer.stop()
        try? rawFile?.close()
        print("\nSummary")
        for (k, v) in counts.sorted(by: { $0.key < $1.key }) { print("  \(k): \(v)") }
        exit(0)
    }
}

func runTimeline() {
    let timeline = Timeline(useScript: !has("--no-script"), rawPath: option("--raw"))
    timeline.start()
    LogStreamer.killOrphans()
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { timeline.finish() }
        source.resume()
        sources.append(source)
    }
    if let s = option("--seconds"), let seconds = Double(s) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { timeline.finish() }
    }
    withExtendedLifetime(sources) { RunLoop.main.run() }
}

// MARK: - switch

func runSwitch() {
    warnIfLosslessSwitcherRuns()
    let devices = AudioDevices.outputDevices()
    let chosen: OutputDevice?
    if let key = option("--device") {
        chosen = devices.first { $0.uid == key } ?? devices.first { $0.name.localizedCaseInsensitiveContains(key) }
    } else {
        chosen = AudioDevices.defaultOutputDeviceID().flatMap(AudioDevices.device)
    }
    guard let device = chosen else {
        print("No such device. Run `ratematch-probe devices` for the list.")
        exit(1)
    }
    var rates = option("--rates")?.split(separator: ",").compactMap { Double($0) } ?? []
    if rates.isEmpty {
        rates = [44100, 96000].filter { device.availableRates.contains($0) }
        if rates.count < 2 { rates = Array(device.availableRates.prefix(2)) }
    }
    let unsupported = rates.filter { !device.availableRates.contains($0) }
    if !unsupported.isEmpty {
        print("\(device.name) does not offer \(unsupported.map(formatKHz).joined(separator: ", ")) kHz.")
        exit(1)
    }
    let repeats = Int(option("--repeat") ?? "") ?? 3
    let stream = AudioDevices.firstOutputStream(device.id)
    let originalFormat = stream.flatMap(AudioDevices.physicalFormat)
    let originalRate = device.nominalRate

    print("\(device.name): \(AudioDevices.currentFormat(device.id)) now; switching \(repeats)× through \(rates.map(formatKHz).joined(separator: " → ")) kHz")
    print("Times are from the request to CoreAudio reporting the new rate. The DAC may stay muted a little longer;")
    print("judge that part by ear and set RateMatch's settle time to cover it.\n")

    Task {
        var times: [Double: [Double]] = [:]
        for round in 1...repeats {
            for rate in rates {
                if abs(AudioDevices.nominalRate(device.id) - rate) < 1 {
                    // Start each measurement from a different rate.
                    continue
                }
                let result = await RateSwitcher.switchDevice(device.id, to: rate)
                times[rate, default: []].append(result.confirmTime)
                let ok = result.succeeded ? "confirmed" : "NOT confirmed"
                say("switch", "round \(round): → \(formatKHz(rate)) kHz \(ok) in \(String(format: "%.3f", result.confirmTime)) s via \(result.method) (status \(result.status)); now \(result.format)")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        if let stream, let originalFormat {
            AudioDevices.setPhysicalFormat(stream, originalFormat)
        } else {
            AudioDevices.setNominalRate(device.id, originalRate)
        }
        _ = await RateSwitcher.waitForRate(device.id, originalRate, timeout: 3)
        print("\nRestored \(device.name) to \(AudioDevices.currentFormat(device.id)).")
        print("Median time to confirm:")
        for rate in rates {
            let t = (times[rate] ?? []).sorted()
            guard !t.isEmpty else { continue }
            print("  → \(formatKHz(rate)) kHz: \(String(format: "%.3f", t[t.count / 2])) s over \(t.count) switches")
        }
        exit(0)
    }
    RunLoop.main.run()
}

// MARK: - replay

func runReplay() {
    guard let since = option("--since") else {
        print("replay needs --since \"YYYY-MM-DD HH:MM:SS\" (local time)")
        exit(1)
    }
    let until = option("--until")
    let tracePath = option("--trace") ?? NSString(string: "~/Library/Logs/RateMatch.log").expandingTildeInPath
    let traceStamp = DateFormatter()
    traceStamp.locale = Locale(identifier: "en_US_POSIX")
    traceStamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    func when(_ text: String) -> Date? {
        traceStamp.date(from: text) ?? traceStamp.date(from: text + ".000") ?? traceStamp.date(from: text + ":00.000")
    }
    guard let start = when(since) else { print("Cannot read the time \(since)"); exit(1) }
    let end = until.flatMap(when) ?? .distantFuture

    enum Input {
        case log(LogLine)
        case notify(id: String, playing: Bool, length: Double?, title: String)
        case ownRewind
        case app(String)
    }
    var inputs: [(date: Date, input: Input)] = []

    // RateMatch's trace: the change notifications, RateMatch's own rewinds, and what the app decided.
    let trace = (try? String(contentsOfFile: tracePath, encoding: .utf8)) ?? ""
    for raw in trace.split(separator: "\n") {
        let line = String(raw)
        guard line.count > 25, let date = traceStamp.date(from: String(line.prefix(23))), date >= start, date <= end
        else { continue }
        let rest = String(line.dropFirst(25))
        if let m = FormatLogParser.firstMatch(#"^notify (\w+) id=(\S+) len=(\S+) "(.*)"$"#, in: rest) {
            inputs.append((date, .notify(id: m[1], playing: m[0] == "Playing", length: Double(m[2]), title: m[3])))
        } else if rest.hasPrefix("event  Restarted the track") {
            inputs.append((date.addingTimeInterval(-0.3), .ownRewind))
        } else if rest.hasPrefix("event  Track is") || rest.hasPrefix("event  Music loaded the next track") {
            inputs.append((date, .app(String(rest.dropFirst(7)))))
        }
    }

    // Music's log, read again with the app's predicate.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    process.arguments = ["show", "--style", "ndjson", "--info", "--start", since, "--predicate", LogPredicates.app]
        + (until.map { ["--end", $0] } ?? [])
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch {
        print("Could not run log show: \(error)")
        exit(1)
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    for raw in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        if let line = FormatLogParser.parseJSONLine(String(raw)) { inputs.append((line.date, .log(line))) }
    }
    inputs.sort { $0.date < $1.date }

    let resolver = TrackFormatResolver()
    var clock = PlayClock()
    func show(_ date: Date, _ outputs: [ResolverOutput]) {
        for output in outputs {
            let text: String
            switch output {
            case .dropped: continue
            case let .provisional(_, f): text = "guess \(f)"
            case let .resolved(_, f, via): text = "Track is \(f) (\(via.rawValue))"
            case .unresolved: text = "no format line: the app asks AppleScript"
            case let .nextLoaded(f): text = "Music loaded the next track: \(f)"
            case .restarted: text = "restarted: reading the format again"
            }
            print("\(stamp(date))  replay  \(text)")
        }
    }
    for (date, input) in inputs {
        if let deadline = resolver.windowDeadline, date > deadline {
            show(deadline, resolver.windowExpired(at: deadline.addingTimeInterval(0.01)))
        }
        switch input {
        case let .log(line):
            if let e = FormatLogParser.formatEvent(from: line) {
                show(date, resolver.formatSeen(e))
            } else if let e = FormatLogParser.playerEvent(from: line) {
                if case let .seek(ms) = e.event, !resolver.isSelfInduced(e.date) {
                    clock.seeked(to: Double(ms) / 1000, at: e.date)
                }
                show(date, resolver.playerEvent(e))
            }
        case let .notify(id, playing, length, title):
            guard let change = clock.update(trackID: id, isPlaying: playing, totalTime: length, at: date) else { continue }
            print("\(stamp(date))  ------  \(title)")
            show(date, resolver.trackChanged(id: id, name: nil, at: date, endedNaturally: change.endedNaturally))
        case .ownRewind:
            resolver.ignoreLines(through: date.addingTimeInterval(1.8))
            clock.restarted(at: date, isPlaying: true)
        case let .app(text):
            print("\(stamp(date))  app     \(text)")
        }
    }
}

// MARK: - reload check

/// For every track that started in the given span, a reload some seconds into it (Music's log read back from
/// 30 s before the track's start, as the app does) against a replay of the whole span up to that moment.
func runReloadCheck() {
    let parse = DateFormatter()
    parse.locale = Locale(identifier: "en_US_POSIX")
    parse.dateFormat = "yyyy-MM-dd HH:mm:ss"
    guard let sinceText = option("--since"), let since = parse.date(from: sinceText) else {
        print("reload-check needs --since \"YYYY-MM-DD HH:MM:SS\" (local time)")
        exit(1)
    }
    let until = option("--until").flatMap { parse.date(from: $0) }
    let after = option("--after").flatMap(Double.init) ?? 20
    let lines: [LogLine]
    do { lines = try LogHistory.read(predicate: LogPredicates.app, from: since, to: until) } catch {
        print("Could not read the log: \(error)")
        exit(1)
    }
    let entries = HistoryReplay.entries(from: lines).sorted { $0.date < $1.date }
    let starts = entries.compactMap { e -> Date? in
        if case let .player(p) = e, p.event == .started { return p.date }
        return nil
    }
    func describe(_ r: TrackFormatResolver) -> String {
        guard let f = r.currentFormat, let via = r.currentResolution else { return "unknown" }
        return "\(f) (\(via.rawValue))"
    }
    var same = 0, differ = 0, unknown = 0
    for (i, start) in starts.enumerated() {
        let at = start.addingTimeInterval(after)
        if i + 1 < starts.count, at >= starts[i + 1] { continue }  // the track was over before the reload
        let full = TrackFormatResolver()
        _ = HistoryReplay.replay(entries.filter { $0.date <= at }, into: full, trackID: "T", name: nil, now: at)
        // The app reads back from 30 s before the track's position; to the second, as `log show` takes it.
        let from = Date(timeIntervalSinceReferenceDate: start.addingTimeInterval(-30).timeIntervalSinceReferenceDate.rounded(.down))
        let reload = TrackFormatResolver()
        _ = HistoryReplay.replay(entries.filter { $0.date >= from && $0.date <= at }, into: reload, trackID: "T",
                                 name: nil, now: at)
        let a = describe(full), b = describe(reload)
        let nextA = full.pendingNext.map { "\($0.format)" } ?? "-", nextB = reload.pendingNext.map { "\($0.format)" } ?? "-"
        let verdict: String
        if reload.currentFormat == nil { verdict = "UNKNOWN"; unknown += 1 }
        else if a == b, nextA == nextB { verdict = "same"; same += 1 }
        else { verdict = "DIFFERS"; differ += 1 }
        print("\(stamp(start))  \(verdict.padding(toLength: 8, withPad: " ", startingAt: 0)) full: \(a), next \(nextA)"
              + (verdict == "same" ? "" : "  |  reload: \(b), next \(nextB)"))
    }
    print("\(same) same, \(differ) differ, \(unknown) unknown (the app then asks Music for a file's rate)")
}

// MARK: - main

switch arguments.first {
case "devices":
    listDevices()
case "timeline":
    runTimeline()
case "switch":
    runSwitch()
case "replay":
    runReplay()
case "reload-check":
    runReloadCheck()
default:
    print("""
    usage:
      ratematch-probe devices
      ratematch-probe timeline [--seconds N] [--raw FILE] [--no-script]
      ratematch-probe switch [--device UID|NAME] [--rates 44100,96000] [--repeat 3]
      ratematch-probe replay --since "YYYY-MM-DD HH:MM:SS" [--until …] [--trace FILE]
      ratematch-probe reload-check --since "YYYY-MM-DD HH:MM:SS" [--until …] [--after SECONDS]
    """)
    exit(arguments.isEmpty ? 0 : 1)
}
