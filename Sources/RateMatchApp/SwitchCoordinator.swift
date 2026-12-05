import AppKit
import Foundation
import ImageIO
import RateMatchCore
import RateMatchSystem

/// Turns Music's notifications and format lines into rate switches:
/// track change → find the track's format → plan → (pause) → switch → settle → (restart or resume).
@MainActor
final class SwitchCoordinator {
    private unowned let model: AppModel
    private let resolver: TrackFormatResolver
    private var clock = PlayClock()
    /// Music's stream changed version mid-song, and the panel said so (to report when it is back).
    private var streamMovedAway = false
    private let music = MusicScripting()
    private var lastInfo: PlayerInfo?

    /// Bumped on every track change; a switch sequence stops when it sees a newer value.
    private var generation = 0
    /// RateMatch paused Music and owes it a play.
    private var pausedByUs = false
    /// Play and pause notifications until this time come from RateMatch's own commands.
    private var ownCommandsUntil = Date.distantPast
    private var windowTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    /// While a reload reads Music's log: the track it reloads, and the live lines held until it is done.
    private var reloadingTrack: String?
    private var heldLines: [LogLine] = []
    private var reloadTask: Task<Void, Never>?
    /// The last track a reload found playing: a switch for it keeps your place.
    private var reloadedTrack: String?
    /// The running reload is the one at launch.
    private var reloadIsLaunch = false
    /// Apple Music links by track ID, from notifications and lookups, kept between runs (the latest 500), so
    /// a song played before has its link at once after a restart.
    private lazy var savedLinks: [(id: String, link: String)] =
        (model.defaults.array(forKey: "appleMusicLinks") as? [[String]] ?? []).compactMap {
            $0.count == 2 ? ($0[0], $0[1]) : nil
        }
    /// The lookup in flight, by title and artist: a click while it runs waits for it.
    private var linkLookup: (key: String, task: Task<String?, Never>)?

    init(model: AppModel, config: ResolverConfig) {
        self.model = model
        self.resolver = TrackFormatResolver(config: config)
    }

    // MARK: inputs

    func playerInfo(_ info: PlayerInfo) {
        let now = Date()
        model.trace("notify \(info.state.rawValue) id=\(info.trackID ?? "-") len=\(info.totalTime.map { String(format: "%.1f", $0) } ?? "-") \"\(info.displayTitle)\"")
        if let reloading = reloadingTrack {
            // A pause or play of the track being reloaded: the reload reads the state again when it is done.
            if info.trackID == reloading { return }
            stopReload()
            model.log("Reload stopped: the track changed", .app)
        }
        let previousID = lastInfo?.trackID
        lastInfo = info
        model.trackName = info.name ?? ""
        model.trackArtist = info.artist ?? ""
        model.trackAlbum = info.album ?? ""
        let link = info.appleMusicLink(storefront: Self.storefront)
        if let link, let id = info.trackID { saveLink(link, for: id) }
        model.trackLink = link ?? info.trackID.flatMap(savedLink)
        guard let id = info.trackID else { return }
        if id != previousID {
            model.artwork = nil
            loadArtwork(for: id)
        }
        let isPlaying = info.state == .playing

        guard let change = clock.update(trackID: id, isPlaying: isPlaying, totalTime: info.totalTime, at: now) else {
            if isPlaying, pausedByUs, now > ownCommandsUntil {
                pausedByUs = false
                model.log("You resumed playback; RateMatch will not resume it again", .playback)
            }
            return
        }

        generation += 1
        if isPlaying { pausedByUs = false }  // Music is playing the new track: the user's choice wins.
        model.trackFormat = nil
        model.trackResolution = nil
        let outputs = resolver.trackChanged(id: id, name: info.name, at: now, endedNaturally: change.endedNaturally)
        streamMovedAway = false
        model.log("Track: \(info.displayTitle)" + (resolver.changeWasNatural ? " (previous one played to its end)" : ""), .track)
        handle(outputs)
        scheduleWindow()
    }

    func logLine(_ line: LogLine) {
        if reloadingTrack != nil { return heldLines.append(line) }
        if let event = FormatLogParser.formatEvent(from: line) {
            let format = event.format.sampleRate > 0 ? "\(event.format)" : "AAC"
            model.trace("line   \(event.kind.rawValue) \(format) \(event.isLossless ? "lossless" : "lossy") (\(event.source.rawValue))"
                        + (event.item.map { " item \($0)" } ?? ""), at: event.date)
            handle(resolver.formatSeen(event))
        } else if let event = FormatLogParser.playerEvent(from: line) {
            playerEvent(event)
        }
    }

    private func playerEvent(_ e: PlayerLogEvent) {
        let own = resolver.isSelfInduced(e.date)
        switch e.event {
        case .itemEnded: model.trace("music  played to its end", at: e.date)
        case .started: model.trace("music  starting playback", at: e.date)
        case .nextQueued: model.trace("music  queued the next track", at: e.date)
        case .currentQueued: model.trace("music  queued the starting track", at: e.date)
        case let .seek(ms):
            model.trace("music  seek to \(String(format: "%.1f", Double(ms) / 1000)) s\(own ? " (RateMatch)" : "")", at: e.date)
            // Keep the play clock right when the user scrubs, so a natural end is still seen as one.
            if !own { clock.seeked(to: Double(ms) / 1000, at: e.date) }
        }
        handle(resolver.playerEvent(e))
        scheduleWindow()  // a seek opens a window; Music queueing the next track closes one
    }

    func musicQuit() {
        stopReload()
        resolver.reset()
        clock = PlayClock()
        lastInfo = nil
        pausedByUs = false
        windowTask?.cancel()
        generation += 1
    }

    // MARK: resolver outputs

    private func handle(_ outputs: [ResolverOutput]) {
        for output in outputs {
            model.trace("decide \(describe(output))")
            switch output {
            case let .provisional(_, format):
                pauseEarlyIfNeeded(guess: format)
            case let .resolved(trackID, format, via):
                model.trackFormat = format
                model.trackResolution = via
                apply(format, trackID: trackID, via: via)
            case let .unresolved(trackID):
                askScript(trackID: trackID)
            case let .nextLoaded(format):
                model.log("Music loaded the next track: \(format)", .next)
            case .restarted:
                model.log("You restarted the track: reading its format again", .playback)
                scheduleWindow()
            case let .dropped(e, reason) where e.kind == .streamVariant && reason == .streamChanged:
                // The device itself: the panel's copy of its rate may not have caught up with a switch yet.
                let output = model.output.map { " at \(formatKHz(AudioDevices.nominalRate($0.id))) kHz" } ?? ""
                model.log("Music's stream changed to \(e.format) (bandwidth); the output stays\(output)", .format)
                streamMovedAway = true
            case let .dropped(e, reason) where e.kind == .streamVariant && reason == .confirmed && streamMovedAway:
                model.log("Music's stream is back at \(e.format)", .format)
                streamMovedAway = false
            case .dropped:
                break
            }
        }
        // Show only a preload that is still waiting; the resolver clears it once a track uses it.
        model.nextFormat = resolver.pendingNext?.format
    }

    private func describe(_ output: ResolverOutput) -> String {
        switch output {
        case let .provisional(_, f): return "provisional \(f)"
        case let .resolved(_, f, via): return "resolved \(f) via \(via.rawValue)"
        case .unresolved: return "unresolved"
        case let .nextLoaded(f): return "next loaded \(f)"
        case .restarted: return "restarted; re-reading"
        case let .dropped(e, reason):
            return "dropped \(e.kind.rawValue) \(e.format.sampleRate > 0 ? "\(e.format)" : "AAC"): \(reason.rawValue)"
        }
    }

    private func scheduleWindow() {
        windowTask?.cancel()
        guard let deadline = resolver.windowDeadline else { return }
        let delay = max(0, deadline.timeIntervalSinceNow) + 0.01
        windowTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.handle(self.resolver.windowExpired(at: Date()))
        }
    }

    // MARK: decisions

    private var isPlaying: Bool { lastInfo?.state == .playing }
    private var canRewind: Bool { lastInfo?.canRewind ?? false }

    private func pauseEarlyIfNeeded(guess: AudioFormat) {
        guard model.enabled, let device = model.targetDevice(), device.isSwitchable,
              let target = RateChooser.deviceRate(forTrackRate: guess.sampleRate, supported: device.availableRates)
        else { return }
        let depth = bitDepth(for: device, rate: target, trackBits: guess.bitDepth)
        guard SwitchPlanner.shouldPauseEarly(mode: model.mode, isPlaying: isPlaying, deviceRate: device.nominalRate,
                                             provisionalTargetRate: target, deviceBits: depth.deviceBits,
                                             targetBits: depth.matchesTrack ? depth.bits : nil)
        else { return }
        if pauseMusic() { model.log("Paused Music: the new track is probably \(guess)", .playback) }
    }

    private func apply(_ format: AudioFormat, trackID: String, via: Resolution) {
        guard trackID == resolver.currentTrackID else { return }
        // A newer decision (a late correction) supersedes a switch still in progress.
        generation += 1
        let gen = generation
        guard model.enabled else { return continueAfterPause(gen) }
        guard let device = model.targetDevice() else {
            model.log("Track is \(format); the output is not one RateMatch switches", .format)
            return continueAfterPause(gen)
        }
        guard device.isSwitchable,
              let target = RateChooser.deviceRate(forTrackRate: format.sampleRate, supported: device.availableRates)
        else {
            model.log("Track is \(format); \(device.name) cannot change its rate", .format)
            return continueAfterPause(gen)
        }

        // Say so when the device lacks the track's rate (e.g. 192 kHz on a 96 kHz device).
        let fit = abs(target - format.sampleRate) < 1 ? ""
            : " (\(device.name) has no \(formatKHz(format.sampleRate)) kHz; nearest is \(formatKHz(target)) kHz)"
        // A correction after a seek, or one from the stream player once the song is under way, keeps your place
        // instead of restarting the track.
        // So does any switch for a track that was reloaded.
        let underWay = clock.playedTime(at: Date()) > 3
        let keepPlace = via == .seek || ((via == .stream || trackID == reloadedTrack) && underWay)
        let mode: SwitchMode = keepPlace && model.mode == .restart ? .resume : model.mode
        let depth = bitDepth(for: device, rate: target, trackBits: format.bitDepth)
        let action = SwitchPlanner.plan(mode: mode, isPlaying: isPlaying || pausedByUs, canRewind: canRewind,
                                        deviceRate: device.nominalRate, targetRate: target,
                                        deviceBits: depth.deviceBits, targetBits: depth.matchesTrack ? depth.bits : nil)
        let depthNote = depth.matchesTrack ? (depth.bits.map { " at \($0)-bit" } ?? "") : ""
        switch action {
        case .none:
            model.log("Track is \(format) (\(via.rawValue))\(fit); \(device.name) is already at \(formatKHz(target)) kHz\(depthNote)", .format)
            continueAfterPause(gen)

        case let .switchOnly(rate):
            model.log("Track is \(format) (\(via.rawValue))\(fit); switching without pausing", .format)
            Task { await self.switchDevice(device, to: rate, bits: depth.bits) }

        case let .pauseAndSwitch(rate, then):
            model.log("Track is \(format) (\(via.rawValue))\(fit); pausing to switch", .format)
            if !pausedByUs, !pauseMusic() {
                // Without control of Music, fall back to switching while it plays.
                Task { await self.switchDevice(device, to: rate, bits: depth.bits) }
                return
            }
            Task {
                await self.switchDevice(device, to: rate, bits: depth.bits)
                guard gen == self.generation else { return }
                let settle = self.model.settleDelay(for: device.uid)
                try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
                guard gen == self.generation else { return }
                self.finish(then, gen: gen, settle: settle)
            }
        }
    }

    /// No format line came. Music reports `sample rate` for library files.
    private func askScript(trackID: String) {
        do {
            let details = try music.currentTrackDetails()
            if let rate = details.sampleRate {
                handle(resolver.resolvedByScript(trackID: trackID, format: AudioFormat(sampleRate: rate)))
                return
            }
            model.log("No format found for this track (\(details.trackClass)); rate left as it is", .format)
        } catch {
            report(error)
        }
        continueAfterPause(generation)
    }

    // MARK: reload

    /// Reads again what Music plays and the track's format: Music's log since the track started is replayed
    /// through the resolver, as if RateMatch had been running then. Then the output is switched if it is wrong,
    /// keeping your place. Reading the log takes about half a second per minute of it. At launch it says nothing
    /// when Music has no track.
    func reload(atLaunch: Bool = false) {
        guard reloadingTrack == nil else { return }
        model.refreshDevices()
        guard !pausedByUs else { return model.log("Reload: wait until the switch in progress is done", .app) }
        let track: MusicScripting.NowPlaying
        do {
            guard let playing = try music.nowPlaying() else {
                return atLaunch ? model.trace("launch: Music has no track") : model.log("Reload: Music has no track", .app)
            }
            track = playing
        } catch MusicScripting.ScriptError.notRunning {
            return atLaunch ? () : model.log("Reload: Music is not running", .app)
        } catch {
            return report(error)
        }
        reloadIsLaunch = atLaunch
        reloadingTrack = track.trackID
        model.reloading = true
        model.trackName = track.name
        model.trackArtist = track.artist
        model.trackAlbum = track.album
        // The link, while the log is read: saved, or looked up now, so a click finds it ready.
        if lastInfo?.trackID != track.trackID { model.trackLink = savedLink(for: track.trackID) }
        if model.trackLink == nil {
            Task { _ = await self.lookUpLink(name: track.name, artist: track.artist, album: track.album,
                                             duration: track.duration, id: track.trackID) }
        }
        reloadTask = Task { [weak self] in
            // From 30 s before the track's position. A track that started earlier (paused, or seeked back):
            // the last 30 minutes.
            var read = await Self.readHistory(seconds: track.position + 30)
            if case let .success(entries) = read, HistoryReplay.lastStart(in: entries) == nil, track.position + 30 < 1800 {
                read = await Self.readHistory(seconds: 1800)
            }
            guard !Task.isCancelled, let self, self.reloadingTrack == track.trackID else { return }
            self.finishReload(read, track: track.trackID)
        }
    }

    private nonisolated static func readHistory(seconds: Double) async -> Result<[HistoryReplay.Entry], Error> {
        let from = Date().addingTimeInterval(-seconds)
        return await Task.detached {
            Result { HistoryReplay.entries(from: try LogHistory.read(predicate: LogPredicates.app, from: from)) }
        }.value
    }

    /// Ends a reload without using it; the held lines go to the resolver as they would have.
    private func stopReload() {
        reloadTask?.cancel()
        reloadTask = nil
        guard reloadingTrack != nil else { return }
        reloadingTrack = nil
        model.reloading = false
        let held = heldLines
        heldLines = []
        held.forEach(logLine)
    }

    private func finishReload(_ read: Result<[HistoryReplay.Entry], Error>, track id: String) {
        let entries: [HistoryReplay.Entry]
        switch read {
        case let .success(e): entries = e
        case let .failure(error):
            stopReload()
            return model.log("Reload: could not read Music's log (\(error))", .problem)
        }
        // Music may have moved on meanwhile; a switch may have begun (the panel's own choices).
        guard !pausedByUs, let track = (try? music.nowPlaying()) ?? nil, track.trackID == id else { return stopReload() }
        let held = heldLines
        heldLines = []
        reloadTask = nil
        reloadingTrack = nil
        model.reloading = false

        // The lines that came while the log was read follow it.
        let readUpTo = entries.map(\.date).max() ?? .distantPast
        let all = entries + HistoryReplay.entries(from: held.filter { $0.date > readUpTo })
        let now = Date()
        generation += 1
        windowTask?.cancel()
        let replay = HistoryReplay.replay(all, into: resolver, trackID: id, name: track.name, now: now)
        if replay.trackStart == nil { resolver.adoptTrack(id: id, name: track.name) }
        reloadedTrack = id
        streamMovedAway = false

        var info = track.info
        if lastInfo?.trackID == id { info.storeURL = lastInfo?.storeURL }  // AppleScript does not give it.
        // At launch the artwork is already there (`loadNowPlaying`).
        if model.artwork == nil || (lastInfo.map { $0.trackID != id } ?? false) { loadArtwork(for: id) }
        lastInfo = info
        model.trackName = track.name
        model.trackArtist = track.artist
        model.trackAlbum = track.album
        clock = PlayClock()
        _ = clock.update(trackID: id, isPlaying: track.state == .playing, totalTime: track.duration, at: now)
        clock.seeked(to: track.position, at: now)
        model.trackFormat = resolver.currentFormat
        model.trackResolution = resolver.currentResolution
        model.nextFormat = resolver.pendingNext?.format

        let started = replay.trackStart.map { " (it started at \(Self.clockTime.string(from: $0)))" } ?? ""
        model.log((reloadIsLaunch ? "Playing: " : "Reloaded ") + info.displayTitle + started, .track)
        for output in replay.outputs { model.trace("reload \(describe(output))") }
        if let format = resolver.currentFormat, let via = resolver.currentResolution {
            apply(format, trackID: id, via: via)
        } else if resolver.windowDeadline != nil {
            scheduleWindow()  // The track has only just started: its lines are still coming.
        } else {
            if replay.trackStart == nil { model.log("Music's recent log does not reach back to the track's start", .format) }
            askScript(trackID: id)
        }
    }

    /// The song's Apple Music link: from Music's change notification, or, when none has come since RateMatch
    /// started, looked up by title and artist (and kept for the track).
    func songLink() async -> String? {
        if let link = model.trackLink { return link }
        let name = model.trackName
        guard !name.isEmpty else { return nil }
        let info = lastInfo?.name == name ? lastInfo : nil
        return await lookUpLink(name: name, artist: model.trackArtist, album: model.trackAlbum,
                                duration: info?.totalTime, id: info?.trackID)
    }

    /// Looks the song up once: a second call while the first runs waits for it. The link is shown (if the
    /// song is still the one in the panel) and saved for the track.
    private func lookUpLink(name: String, artist: String, album: String, duration: Double?, id: String?) async -> String? {
        let key = "\(name)\u{1F}\(artist)"
        if let running = linkLookup, running.key == key { return await running.task.value }
        let started = Date()
        let task = Task {
            await StoreLookup.link(name: name, artist: artist, album: album, duration: duration,
                                   storefront: Self.storefront)
        }
        linkLookup = (key, task)
        let link = await task.value
        if linkLookup?.key == key { linkLookup = nil }
        model.trace(String(format: "link lookup %.2f s: ", Date().timeIntervalSince(started)) + (link ?? "no match"))
        if let link {
            if let id { saveLink(link, for: id) }
            if model.trackLink == nil, model.trackName == name, model.trackArtist == artist { model.trackLink = link }
        }
        return link
    }

    private func savedLink(for id: String) -> String? { savedLinks.last { $0.id == id }?.link }

    private func saveLink(_ link: String, for id: String) {
        guard savedLink(for: id) != link else { return }
        savedLinks.removeAll { $0.id == id }
        savedLinks.append((id, link))
        if savedLinks.count > 500 { savedLinks.removeFirst(savedLinks.count - 500) }
        model.defaults.set(savedLinks.map { [$0.id, $0.link] }, forKey: "appleMusicLinks")
    }

    /// The country of Apple Music links: the Mac's region.
    private static let storefront: String = {
        let region = Locale.current.region?.identifier.lowercased() ?? ""
        return region.count == 2 && region.allSatisfy(\.isLetter) ? region : "us"
    }()

    private static let clockTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: artwork

    /// Fetches the current track's artwork a moment after the change, so it never delays a switch. Streamed
    /// tracks may get their artwork late, so a miss is retried once.
    private func loadArtwork(for id: String, attempt: Int = 0) {
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: attempt == 0 ? 1_200_000_000 : 3_000_000_000)
            guard !Task.isCancelled, let self, self.lastInfo?.trackID == id else { return }
            do {
                if let data = try self.music.currentArtwork(), let image = Self.thumbnail(from: data) {
                    self.model.artwork = image
                    self.model.trace("artwork \(data.count) bytes")
                } else if attempt == 0 {
                    self.loadArtwork(for: id, attempt: 1)
                } else {
                    self.model.trace("artwork none")
                }
            } catch {
                self.model.trace("artwork: \(error)")
            }
        }
    }

    /// When RateMatch starts while Music plays: show the track and its artwork before any notification.
    func loadNowPlaying() {
        guard lastInfo == nil, let title = try? music.currentTrackTitle(), !title.name.isEmpty else { return }
        model.trackName = title.name
        model.trackArtist = title.artist
        model.trackAlbum = title.album
        do {
            if let data = try music.currentArtwork(), let image = Self.thumbnail(from: data) {
                model.artwork = image
                model.trace("artwork \(data.count) bytes (at launch)")
            } else {
                model.trace("artwork none (at launch)")
            }
        } catch {
            model.trace("artwork: \(error)")
        }
    }

    /// Scales artwork down to 128 px, enough for the panel at 2x.
    private static func thumbnail(from data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 128,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 64, height: 64))
    }

    // MARK: actions

    /// The user chose a rate or a bit depth: switch now, without pausing. Without a rate, keep the track's
    /// rate while matching, otherwise the output's current rate.
    func manualFormatChanged(device: OutputDevice, rate: Double? = nil) {
        let target: Double
        if let rate {
            target = rate
        } else if model.enabled, let track = resolver.currentFormat,
                  let matched = RateChooser.deviceRate(forTrackRate: track.sampleRate, supported: device.availableRates) {
            target = matched
        } else {
            target = AudioDevices.nominalRate(device.id)
        }
        let bits = bitDepth(for: device, rate: target, trackBits: resolver.currentFormat?.bitDepth).bits
        Task { await self.switchDevice(device, to: target, bits: bits) }
    }

    /// The system output changed (in System Settings, Control Center or the panel) while Music plays on. Switch
    /// the new device to the track's rate at once, without pausing: the device change has already interrupted
    /// the sound, so the DAC's short mute falls in that gap instead of later in the song.
    func outputChanged(to device: OutputDevice) {
        let now = "Output is now \(device.name)"
        guard model.enabled else { return model.log(now + "; matching is off", .setting) }
        guard let info = lastInfo, info.state != .stopped else { return model.log(now + "; Music has no track playing", .setting) }
        guard model.targetDevice()?.uid == device.uid else {
            return model.log(now + "; RateMatch switches only \(model.onlyDeviceName)", .setting)
        }
        guard device.isSwitchable,
              let track = resolver.currentFormat,
              let target = RateChooser.deviceRate(forTrackRate: track.sampleRate, supported: device.availableRates)
        else {
            if !device.isSwitchable { return model.log(now + ", which cannot change its rate", .setting) }
            return model.log(now + "; the track's format is not known yet", .setting)
        }
        model.log(now + "; matching the track (\(track))", .setting)
        let bits = bitDepth(for: device, rate: target, trackBits: track.bitDepth).bits
        Task { await self.switchDevice(device, to: target, bits: bits) }
    }

    /// Matching was turned on: switch to the current track's rate now, if it is known.
    func matchingTurnedOn() {
        guard let device = model.targetDevice(), device.isSwitchable, let track = resolver.currentFormat,
              let target = RateChooser.deviceRate(forTrackRate: track.sampleRate, supported: device.availableRates)
        else { return }
        model.log("Matching on: the track is \(track)", .format)
        let bits = bitDepth(for: device, rate: target, trackBits: track.bitDepth).bits
        Task { await self.switchDevice(device, to: target, bits: bits) }
    }

    /// The bit depth to set on `device` at `rate` under its setting (`bits` nil: the most it offers), and,
    /// when it follows the track, the device's present depth to compare with.
    private func bitDepth(for device: OutputDevice, rate: Double, trackBits: Int?)
        -> (bits: Int?, matchesTrack: Bool, deviceBits: Int?) {
        let setting = model.bitDepthSetting(for: device.uid)
        guard setting == .matchTrack else { return (setting.stored, false, nil) }
        guard let choices = AudioDevices.formatChoices(device.id) else { return (nil, false, nil) }
        let bits = RateChooser.bits(for: setting, trackBits: trackBits, at: rate, among: choices.formats,
                                    channels: choices.channels)
        return (bits, true, AudioDevices.currentFormat(device.id).bitDepth)
    }

    private func switchDevice(_ device: OutputDevice, to rate: Double, bits: Int?) async {
        let id = device.id
        let result = await Task.detached { await RateSwitcher.switchDevice(id, to: rate, bits: bits) }.value
        let ms = Int((result.confirmTime * 1000).rounded())
        if result.method == "already set" {
            model.log("\(device.name) is already at \(result.format)", .switched)
        } else if result.succeeded {
            model.log("\(device.name) → \(formatKHz(rate)) kHz in \(ms) ms (\(result.method))", .switched)
        } else {
            model.log("\(device.name) did not confirm \(formatKHz(rate)) kHz after \(ms) ms (status \(result.status))", .problem)
        }
    }

    @discardableResult
    private func pauseMusic() -> Bool {
        guard isPlaying else { return false }
        do {
            ownCommandsUntil = Date().addingTimeInterval(1)
            try music.pause()
            pausedByUs = true
            return true
        } catch {
            report(error)
            return false
        }
    }

    /// After an early pause that needs no switch (or cannot switch): continue as the mode says.
    private func continueAfterPause(_ gen: Int) {
        guard pausedByUs else { return }
        finish(SwitchPlanner.afterEarlyPause(mode: model.mode, canRewind: canRewind), gen: gen, settle: nil)
    }

    private func finish(_ then: AfterSwitch, gen: Int, settle: Double?) {
        guard pausedByUs, gen == generation else { return }
        let now = Date()
        ownCommandsUntil = now.addingTimeInterval(1.5)
        var restarted = false
        if then == .restartTrack {
            // A rewind may make Music log the track's format again.
            resolver.ignoreLines(through: now.addingTimeInterval(1.5))
            do {
                try music.setPosition(0)
                clock.restarted(at: now, isPlaying: true)
                restarted = true
            } catch {
                report(error)  // Still play below, so Music is never left paused.
            }
        }
        do {
            try music.play()
            pausedByUs = false
            let after = settle.map { String(format: " after %.2f s settle", $0) } ?? ""
            model.log((restarted ? "Restarted the track from 0:00" : "Resumed") + after, .playback)
        } catch {
            report(error)
        }
    }

    private func report(_ error: Error) {
        if case MusicScripting.ScriptError.notPermitted = error {
            model.permissionProblem = "RateMatch may not control Music. Allow it in System Settings → Privacy & Security → Automation."
        }
        model.log("Music: \(error)", .problem)
    }
}
