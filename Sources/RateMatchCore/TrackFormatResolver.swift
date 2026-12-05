import Foundation

/// Timing rules for matching Music's format lines to tracks. Set from Music's log on macOS 15.6.1:
/// a picked track's own lines come 0.2–1.2 s after its start and before Music queues the following track
/// (0.2–2.5 s after the start); Music logs the following track's format when it loads it, after that.
public struct ResolverConfig: Equatable, Sendable {
    /// After a track change that was not a natural end, a line within this time belongs to the new track.
    /// The window closes earlier when Music queues the following track.
    public var freshWindow: TimeInterval = 3.0
    /// A line logged this shortly before the change notification belongs to the new track: Music logs the
    /// starting track's decoder line, then notifies.
    public var raceWindow: TimeInterval = 0.5
    /// After such a line, a different line within this time overrides it (the line was a preload, and the
    /// track the user picked logs its own).
    public var overrideWindow: TimeInterval = 1.0
    /// After the fresh window, a line within this extra time corrects a guess. Off by default: Music's
    /// preload of the following track arrives in that time and would be taken for a correction.
    public var lateWindow: TimeInterval = 0
    /// A line with the same rate this soon after the line that gave the current track's format is the same
    /// load (the decoder's line and Music's line).
    public var duplicateWindow: TimeInterval = 1.0
    /// After a seek, the first decoder line within this time is the current track's (a far seek in a streamed
    /// track took 1.1 s).
    public var rereadWindow: TimeInterval = 2.0
    /// A seek to a position below this is a restart, after which the track's format is read again.
    public var restartPosition: TimeInterval = 2
    /// Music's "played to its end" line up to this long before a track change makes the change natural.
    public var endWindow: TimeInterval = 3
    /// The stream player's first line for a new item within this time after Music inserts a track into its
    /// queue belongs to that track (seen: 0.06–0.11 s).
    public var queueWindow: TimeInterval = 2
    /// A stream item that started up to this long before the change notification is the new track's (the
    /// preloaded item reports playing a few ms before Music's notification).
    public var notificationDelay: TimeInterval = 1
    /// While Apple Music streams play, how long to wait after Music queues the next track for the stream
    /// player to report the current one (it reported 0.4–0.5 s later when Music reused an item it had).
    public var streamGrace: TimeInterval = 1
    /// Music changes the version of a playing stream when the bandwidth changes (192 kHz down to 48 kHz and back
    /// within seconds). Such a change does not switch the output mid-song; only a better version this soon after
    /// the track started does (a stream that started low).
    public var streamUpgradeWindow: TimeInterval = 10

    public init(freshWindow: TimeInterval = 3.0, raceWindow: TimeInterval = 0.5, lateWindow: TimeInterval = 0,
                duplicateWindow: TimeInterval = 1.0, rereadWindow: TimeInterval = 2.0,
                restartPosition: TimeInterval = 2, endWindow: TimeInterval = 3) {
        self.freshWindow = freshWindow
        self.raceWindow = raceWindow
        self.lateWindow = lateWindow
        self.duplicateWindow = duplicateWindow
        self.rereadWindow = rereadWindow
        self.restartPosition = restartPosition
        self.endWindow = endWindow
    }
}

/// How a track's format was found.
public enum Resolution: String, Sendable {
    /// A line logged at the track change.
    case fresh
    /// The line Music logged earlier, when it loaded this track as the next one.
    case preloaded
    /// A line naming the track (only when private log data is unmasked).
    case named
    /// A line logged a little after the fresh window, correcting a guess (off by default).
    case late
    /// AppleScript's `sample rate of current track` (library files).
    case script
    /// The decoder line Music logged when the user restarted the track.
    case reread = "read again at restart"
    /// The decoder line Music logged when the user seeked, which differed from what was known.
    case seek = "corrected after a seek"
    /// Music's stream player, for Apple Music streams: the version it chose for this track's item, or what it
    /// reported playing.
    case stream = "stream player"
}

public enum DropReason: String, Sendable {
    case lossy
    case duplicate
    case selfInduced = "caused by RateMatch"
    case repeatReport = "repeat report"
    case decoderDuringPlayback = "decoder line during playback"
    case confirmed = "confirms the current format"
    /// Music's stream player already gave this track's (or the next track's) format.
    case streamKnown = "the stream player already gave it"
    /// A stream item of another track (the previous one, replayed for a moment after a pick).
    case otherItem = "an item of another track"
    /// A stream item Music did not just queue, which RateMatch cannot place.
    case unknownItem = "an item RateMatch cannot place"
    /// Music changed the version of the playing stream mid-song; the output stays.
    case streamChanged = "the stream changed version mid-song"
}

public enum ResolverOutput: Equatable, Sendable {
    /// At a track change: the preloaded format is the best guess until the fresh window closes.
    case provisional(trackID: String, format: AudioFormat)
    case resolved(trackID: String, format: AudioFormat, via: Resolution)
    /// No format line arrived for the track. The caller may ask AppleScript.
    case unresolved(trackID: String)
    /// Music preloaded the next track.
    case nextLoaded(format: AudioFormat)
    /// The user restarted the current track; its format is being read again until the window closes.
    case restarted(trackID: String)
    case dropped(FormatEvent, reason: DropReason)
}

/// Decides which track each format line belongs to. Music's lines rarely name the track, so the decision
/// rests on the line kind, on Music's player events and on timing:
/// - Repeat reports never mean a new track and are ignored.
/// - At a track change (or just before its notification), a new-item or decoder line is the new track's,
///   unless Music has already queued the following track: lines after that belong to the following track.
/// - Later, a new-item line is the next track, preloaded; a decoder line is ignored (decoders are
///   re-created on seeks and other events during playback).
/// - At a natural track change (Music logged that the track played to its end, or the play clock says so),
///   the preloaded format is the new track's. After a skip or a pick without a line of its own, the
///   preloaded format is used if there is one.
/// - After a restart, the first decoder line is the current track's: Music rebuilds the current track's
///   decoder first.
/// - For Apple Music streams, the stream player's lines name their item, so no timing is needed: an item that
///   Music inserts into its queue as current is the starting track's, one inserted as next is the next
///   track's, and when the next item starts playing it is the new current track's. These lines win over the
///   others.
public final class TrackFormatResolver {
    public var config: ResolverConfig

    public private(set) var currentTrackID: String?
    public private(set) var currentTrackName: String?
    public private(set) var currentFormat: AudioFormat?
    public private(set) var currentResolution: Resolution?
    public private(set) var pendingNext: FormatEvent?
    /// While set, a format line logged up to this time belongs to the current track.
    public private(set) var windowDeadline: Date?
    /// Whether the last track change was natural (the previous track played to its end).
    public private(set) var changeWasNatural = false
    /// The open window is a re-read after a seek or restart.
    public private(set) var rereading = false
    /// The re-read was a restart (it always reports), not a seek (it reports only a different format).
    private var rereadIsRestart = false

    private var changeTime: Date?
    /// The line that gave the current track's format.
    private var lastResolvingLine: FormatEvent?
    private var lastSeekAt: Date?
    /// The last accepted line outside a window, for a change notification that arrives just after it.
    private var recentLine: FormatEvent?
    private var ignoreUntil: Date?
    /// Music's player events.
    private var itemEndedAt: Date?
    private var lastItemEndedLine: Date?
    private var startedAt: Date?
    private var nextQueuedAt: Date?

    /// The stream player's items (Apple Music streams) of the current track and of the next one.
    public private(set) var currentItem: String?
    public private(set) var nextItem: String?
    /// When the next item was queued.
    private var nextItemSince: Date?
    /// Music's last "inserting into queue as current/next": the next new item takes that role.
    private var queueMarker: (isCurrent: Bool, date: Date)?
    /// A stream item that started for a track whose change notification has not come yet.
    private var streamStart: FormatEvent?
    /// The previous track's item, which Music may report playing for a moment after a pick.
    private var previousItem: String?
    /// The stream player's last line: Apple Music streams are in use.
    private var lastStreamLineAt: Date?

    public init(config: ResolverConfig = ResolverConfig()) {
        self.config = config
    }

    public func reset() {
        currentTrackID = nil
        currentTrackName = nil
        currentFormat = nil
        currentResolution = nil
        pendingNext = nil
        windowDeadline = nil
        changeWasNatural = false
        rereading = false
        rereadIsRestart = false
        changeTime = nil
        lastResolvingLine = nil
        lastSeekAt = nil
        recentLine = nil
        ignoreUntil = nil
        itemEndedAt = nil
        lastItemEndedLine = nil
        startedAt = nil
        nextQueuedAt = nil
        currentItem = nil
        nextItem = nil
        nextItemSince = nil
        queueMarker = nil
        streamStart = nil
        previousItem = nil
        lastStreamLineAt = nil
    }

    /// The current track, learned without a change (a reload that found no start in Music's log). No window
    /// opens, so the next track's lines are not taken for this one.
    public func adoptTrack(id: String, name: String?) {
        currentTrackID = id
        currentTrackName = name
        currentFormat = nil
        currentResolution = nil
        windowDeadline = nil
        rereading = false
    }

    /// Format lines and seeks logged up to `date` are caused by RateMatch (its rewind) and are ignored.
    public func ignoreLines(through date: Date) {
        ignoreUntil = max(ignoreUntil ?? date, date)
    }

    public func isSelfInduced(_ date: Date) -> Bool {
        guard let until = ignoreUntil else { return false }
        return date <= until
    }

    // MARK: track changes

    public func trackChanged(id: String, name: String?, at time: Date, endedNaturally: Bool) -> [ResolverOutput] {
        guard id != currentTrackID else { return [] }
        let musicSaysEnded = itemEndedAt.map {
            let age = time.timeIntervalSince($0)
            return age >= -config.raceWindow && age <= config.endWindow
        } ?? false
        itemEndedAt = nil
        currentTrackID = id
        currentTrackName = name
        currentFormat = nil
        currentResolution = nil
        changeTime = time
        changeWasNatural = endedNaturally || musicSaysEnded
        windowDeadline = nil
        rereading = false
        lastResolvingLine = nil

        // The stream player: the previous track's item is done. An item that started just before this
        // notification is the new track's.
        previousItem = currentItem
        currentItem = nil
        if let start = streamStart, let item = start.item,
           time.timeIntervalSince(start.date) <= config.notificationDelay,
           start.date.timeIntervalSince(time) <= config.raceWindow {
            streamStart = nil
            adoptCurrentItem(item)
            if start.isLossless { return resolve(start.format, via: .stream, clearingNext: true) }
        }
        streamStart = nil

        if let next = pendingNext, let nextName = next.trackName, let name {
            if nextName == name { return resolve(next.format, via: .named, clearingNext: true) }
            pendingNext = nil  // The preload names another track.
        }
        if changeWasNatural, let next = pendingNext {
            return resolve(next.format, via: .preloaded, clearingNext: true)
        }
        // Music logged the starting track's line just before it sent the notification.
        if let recent = recentLine, recent.trackName == nil,
           time.timeIntervalSince(recent.date) <= config.raceWindow,
           recent.date.timeIntervalSince(time) <= config.raceWindow {
            recentLine = nil
            lastResolvingLine = recent
            let out = resolve(recent.format, via: .fresh, clearingNext: true)
            // Keep the window open: if that line was a preload and the user picked another track, the
            // picked track's own line follows and overrides it.
            windowDeadline = time.addingTimeInterval(config.overrideWindow)
            return out
        }
        windowDeadline = time.addingTimeInterval(config.freshWindow)
        if let next = pendingNext { return [.provisional(trackID: id, format: next.format)] }
        return []
    }

    // MARK: Music's player events

    public func playerEvent(_ e: PlayerLogEvent) -> [ResolverOutput] {
        switch e.event {
        case .started:
            startedAt = e.date
            return []

        case .currentQueued:
            queueMarker = (true, e.date)
            return []

        case .nextQueued:
            queueMarker = (false, e.date)
            nextQueuedAt = e.date
            // Music queues the following track once the current one has loaded, so the current track's own
            // lines have come: close its window.
            if let deadline = windowDeadline, !rereading, e.date <= deadline, isForCurrentTrack(e.date) {
                if currentResolution != nil {
                    windowDeadline = nil
                    return []
                }
                // While streams play, the stream player may still report this track: wait a little for it.
                if let last = lastStreamLineAt, e.date.timeIntervalSince(last) < 600 {
                    windowDeadline = min(deadline, e.date.addingTimeInterval(config.streamGrace))
                    return []
                }
                return windowExpired(at: deadline)
            }
            return []

        case .itemEnded:
            // Music logs this twice per end.
            if let last = lastItemEndedLine, abs(e.date.timeIntervalSince(last)) < 1 { return [] }
            lastItemEndedLine = e.date
            // The change notification came first: the change was natural after all.
            if let change = changeTime, currentTrackID != nil, !changeWasNatural,
               change.timeIntervalSince(e.date) >= -config.raceWindow,
               change.timeIntervalSince(e.date) <= config.endWindow {
                changeWasNatural = true
                if currentResolution == nil, let next = pendingNext {
                    return resolve(next.format, via: .preloaded, clearingNext: true)
                }
                return []
            }
            itemEndedAt = e.date
            return []

        case let .seek(milliseconds):
            guard !isSelfInduced(e.date), let id = currentTrackID else { return [] }
            lastSeekAt = e.date
            // Right after a track change the format is being found anyway.
            if inWindow(e.date), !rereading { return [] }
            // Music rebuilds the current track's decoder first: read the format again from it.
            rereading = true
            rereadIsRestart = Double(milliseconds) / 1000 < config.restartPosition
            windowDeadline = e.date.addingTimeInterval(config.rereadWindow)
            return rereadIsRestart ? [.restarted(trackID: id)] : []
        }
    }

    // MARK: format lines

    public func formatSeen(_ event: FormatEvent) -> [ResolverOutput] {
        // Stream lines name their item, so RateMatch's own rewind cannot mislead them.
        if event.source == .stream { return streamLine(event) }
        // RateMatch's rewind makes Music rebuild decoders; it never loads a new item.
        if isSelfInduced(event.date), event.kind != .newItem { return [.dropped(event, reason: .selfInduced)] }
        guard event.isLossless else { return [.dropped(event, reason: .lossy)] }
        if event.kind == .repeatReport { return [.dropped(event, reason: .repeatReport)] }

        // After a seek or restart, Music rebuilds the current track's decoder first.
        if rereading, inWindow(event.date), event.kind == .decoder, currentTrackID != nil {
            lastResolvingLine = event
            if !rereadIsRestart, let known = currentFormat, known.sampleRate == event.format.sampleRate {
                rereading = false
                windowDeadline = nil
                return [.dropped(event, reason: .confirmed)]
            }
            return resolve(event.format, via: rereadIsRestart ? .reread : .seek, clearingNext: false)
        }

        let forNextTrack = isForNextTrack(event.date)

        // The stream player gave the current track's format. Until Music queues the next track, Music's own
        // lines are that track's (they come up to 2 s after the stream player's).
        if currentResolution == .stream, !forNextTrack { return [.dropped(event, reason: .streamKnown)] }

        // The same load as the line that gave the current track's format (its decoder line, then
        // Music's line). A line for the following track is never one.
        if !forNextTrack, let last = lastResolvingLine,
           abs(event.date.timeIntervalSince(last.date)) < config.duplicateWindow,
           last.format.sampleRate == event.format.sampleRate {
            return [.dropped(event, reason: .duplicate)]
        }

        // A named line settles it.
        if let name = event.trackName, let current = currentTrackName {
            if name == current { return resolve(event.format, via: .named, clearingNext: false) }
            pendingNext = event
            return [.nextLoaded(format: event.format)]
        }

        // Inside the fresh window: the new track's own line. Any earlier preload was for a track that
        // did not play, or for this one.
        if inWindow(event.date), !rereading, currentTrackID != nil, !forNextTrack {
            if currentResolution == .stream { return [.dropped(event, reason: .streamKnown)] }
            if currentResolution != nil, currentFormat?.sampleRate == event.format.sampleRate {
                return [.dropped(event, reason: .duplicate)]
            }
            lastResolvingLine = event
            return resolve(event.format, via: .fresh, clearingNext: true)
        }

        if event.kind == .decoder {
            // Decoder lines just after a seek are the rebuilt decoders of tracks already known.
            let afterSeek = lastSeekAt.map { abs(event.date.timeIntervalSince($0)) < 1 } ?? false
            if !afterSeek { recentLine = event }
            return [.dropped(event, reason: .decoderDuringPlayback)]
        }
        recentLine = event

        // The stream player already gave the next track's format, tied to its item.
        if pendingNext?.source == .stream { return [.dropped(event, reason: .streamKnown)] }

        // A late line when the current format was only a guess (or unknown) corrects it.
        if let change = changeTime, config.lateWindow > 0, currentResolution != .stream, !forNextTrack,
           event.date.timeIntervalSince(change) <= config.freshWindow + config.lateWindow,
           currentResolution == nil || (currentResolution == .preloaded && !changeWasNatural) {
            return resolve(event.format, via: .late, clearingNext: false)
        }

        pendingNext = event
        return [.nextLoaded(format: event.format)]
    }

    /// The window is open and the line was logged before it closes (the timer that closes it may run late).
    /// Whether a new version of the playing stream may switch the output: at a restart (the song is at 0:00
    /// anyway), or a better version early in the track. Otherwise the switch would interrupt the song, and
    /// macOS converts the other version for as long as Music plays it.
    private func streamChangeAllowed(_ e: FormatEvent, over known: AudioFormat) -> Bool {
        if rereading, rereadIsRestart, inWindow(e.date) { return true }
        guard let change = changeTime, e.date.timeIntervalSince(change) <= config.streamUpgradeWindow else {
            return false
        }
        if e.format.sampleRate != known.sampleRate { return e.format.sampleRate > known.sampleRate }
        return (e.format.bitDepth ?? 0) > (known.bitDepth ?? 0)
    }

    private func inWindow(_ date: Date) -> Bool {
        guard let deadline = windowDeadline else { return false }
        return date <= deadline
    }

    /// Music queued the following track after the current one started, and this line came after that.
    private func isForNextTrack(_ date: Date) -> Bool {
        guard let queued = nextQueuedAt, date > queued else { return false }
        return isForCurrentTrack(queued)
    }

    /// The event came after the current track started.
    private func isForCurrentTrack(_ date: Date) -> Bool {
        let notified = (changeTime ?? .distantPast).addingTimeInterval(-config.raceWindow)
        return date > max(startedAt ?? .distantPast, notified)
    }

    /// Call when the window's deadline has passed.
    public func windowExpired(at time: Date) -> [ResolverOutput] {
        guard let deadline = windowDeadline, time >= deadline.addingTimeInterval(-0.05),
              let id = currentTrackID else { return [] }
        windowDeadline = nil
        if rereading {
            rereading = false
            guard rereadIsRestart else { return [] }
            // No decoder line after the restart: check the device against what is known.
            if let format = currentFormat, let via = currentResolution {
                return [.resolved(trackID: id, format: format, via: via)]
            }
            return [.unresolved(trackID: id)]
        }
        if currentResolution != nil { return [] }
        // A preload logged for this track, not one logged after it for the track that follows. A stream
        // preload belongs to the queued item, which did not start (it would have reported playing).
        if let next = pendingNext, next.source != .stream, !isForNextTrack(next.date) {
            return resolve(next.format, via: .preloaded, clearingNext: true)
        }
        return [.unresolved(trackID: id)]
    }

    // MARK: Music's stream player

    private func streamLine(_ e: FormatEvent) -> [ResolverOutput] {
        lastStreamLineAt = e.date
        guard let item = e.item else { return [.dropped(e, reason: .unknownItem)] }
        if item != currentItem, item != nextItem, e.kind == .streamPlaying {
            // Music started the new track from an item it already had (no queue event for it): an item
            // other than the previous track's, playing soon after the change, is the new track's.
            guard currentItem == nil, item != previousItem, let change = changeTime, e.date >= change,
                  e.date.timeIntervalSince(change) <= config.freshWindow
            else {
                // Music reports a track it queued long before (or that RateMatch never saw queued, as after a
                // reload) playing a few ms before the change notification: the change adopts it.
                if item != previousItem,
                   streamStart.map({ e.date.timeIntervalSince($0.date) > config.notificationDelay }) ?? true {
                    streamStart = e
                    return []
                }
                return [.dropped(e, reason: .otherItem)]
            }
            adoptCurrentItem(item)
        } else if item != currentItem, item != nextItem {
            // Only a new item that Music has just inserted into its queue can be placed.
            guard let marker = queueMarker, e.date >= marker.date,
                  e.date.timeIntervalSince(marker.date) <= config.queueWindow
            else { return [.dropped(e, reason: .unknownItem)] }
            queueMarker = nil
            if !marker.isCurrent {
                nextItem = item
                nextItemSince = e.date
                if pendingNext?.source == .stream { pendingNext = nil }
            } else if notifiedOfLatestStart(), let change = changeTime,
                      e.date.timeIntervalSince(change) <= config.freshWindow {
                adoptCurrentItem(item)
            } else {
                // The starting track's change notification has not come yet.
                streamStart = e
                return []
            }
        } else if item == nextItem, e.kind == .streamPlaying {
            // The queued track started (at a natural end, or with the next button). Music reports it a few
            // ms before its change notification; with the next button, just after it.
            guard let change = changeTime, let since = nextItemSince, change > since, currentItem == nil,
                  e.date.timeIntervalSince(change) <= config.freshWindow
            else {
                streamStart = e
                return []
            }
            adoptCurrentItem(item)
        }

        guard e.isLossless else { return [.dropped(e, reason: .lossy)] }
        if item == currentItem {
            if let known = currentFormat, currentResolution != nil, known.sampleRate == e.format.sampleRate,
               e.format.bitDepth == nil || e.format.bitDepth == known.bitDepth {
                return [.dropped(e, reason: .confirmed)]
            }
            if currentResolution == .stream, let known = currentFormat, !streamChangeAllowed(e, over: known) {
                return [.dropped(e, reason: .streamChanged)]
            }
            return resolve(e.format, via: .stream, clearingNext: false)
        }
        if let known = pendingNext, known.item == item, known.format == e.format { return [] }
        pendingNext = e
        return [.nextLoaded(format: e.format)]
    }

    /// The change notification for Music's latest "starting playback" has come.
    private func notifiedOfLatestStart() -> Bool {
        guard let change = changeTime else { return false }
        guard let started = startedAt else { return true }
        return change >= started.addingTimeInterval(-config.raceWindow)
    }

    /// `item` is the current track's. The queued item is done if it is this one, or if it was queued for the
    /// previous track (a pick replaced it).
    private func adoptCurrentItem(_ item: String) {
        currentItem = item
        let queuedBefore = nextItemSince.flatMap { since in changeTime.map { since < $0 } } ?? false
        if nextItem != nil, item == nextItem || queuedBefore {
            nextItem = nil
            nextItemSince = nil
            if pendingNext?.source == .stream { pendingNext = nil }
        }
    }

    public func resolvedByScript(trackID: String, format: AudioFormat) -> [ResolverOutput] {
        guard trackID == currentTrackID else { return [] }
        return resolve(format, via: .script, clearingNext: false)
    }

    private func resolve(_ format: AudioFormat, via: Resolution, clearingNext: Bool) -> [ResolverOutput] {
        guard let id = currentTrackID else { return [] }
        if clearingNext { pendingNext = nil }
        windowDeadline = nil
        rereading = false
        currentFormat = format
        currentResolution = via
        return [.resolved(trackID: id, format: format, via: via)]
    }
}
