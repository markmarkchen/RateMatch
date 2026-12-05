import Foundation

/// Rebuilds what RateMatch would know about the playing track had it been running when the track started:
/// Music's log, read back, is replayed through the resolver. Music's "starting playback" stands in for its
/// change notification, which followed it by about 15 ms in every recorded change.
public enum HistoryReplay {
    public enum Entry: Equatable, Sendable {
        case format(FormatEvent)
        case player(PlayerLogEvent)

        public var date: Date {
            switch self {
            case let .format(e): return e.date
            case let .player(e): return e.date
            }
        }
    }

    public struct Result: Sendable {
        /// When the current track started (Music's last "starting playback"), or nil when the log has none.
        public var trackStart: Date?
        /// The last entry replayed. Live lines logged up to it are already counted.
        public var lastEntry: Date?
        /// What the resolver decided from the current track's start on.
        public var outputs: [ResolverOutput]
    }

    /// The delay between Music's "starting playback" and its change notification.
    public static let notificationDelay: TimeInterval = 0.015

    public static func entries(from lines: [LogLine]) -> [Entry] {
        lines.compactMap { line in
            if let e = FormatLogParser.formatEvent(from: line) { return .format(e) }
            if let e = FormatLogParser.playerEvent(from: line) { return .player(e) }
            return nil
        }
    }

    /// Music's last "starting playback" among `entries`.
    public static func lastStart(in entries: [Entry]) -> Date? {
        entries.compactMap { entry -> Date? in
            if case let .player(e) = entry, e.event == .started { return e.date }
            return nil
        }.max()
    }

    /// Resets `resolver` and replays `entries`. The last track to start becomes `trackID`; earlier ones get
    /// stand-in IDs. Windows that closed by `now` are closed. With no start in `entries`, the resolver is
    /// left without a current track.
    public static func replay(_ entries: [Entry], into resolver: TrackFormatResolver, trackID: String,
                              name: String?, now: Date) -> Result {
        enum Step {
            case entry(Entry)
            case change(id: String, name: String?)
        }
        let ordered = entries.sorted { $0.date < $1.date }
        let last = lastStart(in: ordered)
        var steps: [(date: Date, step: Step)] = []
        var count = 0
        for entry in ordered {
            steps.append((entry.date, .entry(entry)))
            if case let .player(e) = entry, e.event == .started {
                count += 1
                let isCurrent = e.date == last
                steps.append((e.date.addingTimeInterval(notificationDelay),
                              .change(id: isCurrent ? trackID : "replayed track \(count)", name: isCurrent ? name : nil)))
            }
        }
        // A stable sort keeps the order of entries logged at the same moment.
        steps = steps.enumerated().sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }.map(\.element)

        resolver.reset()
        var outputs: [ResolverOutput] = []
        for (date, step) in steps {
            if let deadline = resolver.windowDeadline, date > deadline {
                outputs += resolver.windowExpired(at: deadline.addingTimeInterval(0.01))
            }
            switch step {
            case let .entry(.format(e)):
                outputs += resolver.formatSeen(e)
            case let .entry(.player(e)):
                outputs += resolver.playerEvent(e)
            case let .change(id, name):
                if id == trackID { outputs = [] }
                outputs += resolver.trackChanged(id: id, name: name, at: date, endedNaturally: false)
            }
        }
        if let deadline = resolver.windowDeadline, now > deadline {
            outputs += resolver.windowExpired(at: now)
        }
        return Result(trackStart: last, lastEntry: ordered.last?.date, outputs: last == nil ? [] : outputs)
    }
}
