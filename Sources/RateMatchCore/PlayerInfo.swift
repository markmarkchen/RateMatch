import Foundation

/// The `com.apple.Music.playerInfo` notification that Music sends on every track change, play and pause.
public struct PlayerInfo: Equatable, Sendable {
    public enum State: String, Sendable {
        case playing = "Playing", paused = "Paused", stopped = "Stopped", unknown
    }

    public var state: State
    /// Music's persistent ID as a hex string (the form AppleScript uses), or name and artist when there is none.
    public var trackID: String?
    public var name: String?
    public var artist: String?
    public var album: String?
    /// Seconds. Missing for radio and live streams.
    public var totalTime: TimeInterval?
    public var location: String?
    /// The song in the store: `itmss://itunes.com/album?p=ALBUM&i=SONG`. Missing for files not from it.
    public var storeURL: String?

    public init(state: State, trackID: String?, name: String? = nil, artist: String? = nil, album: String? = nil,
                totalTime: TimeInterval? = nil, location: String? = nil, storeURL: String? = nil) {
        self.state = state
        self.trackID = trackID
        self.name = name
        self.artist = artist
        self.album = album
        self.totalTime = totalTime
        self.location = location
        self.storeURL = storeURL
    }

    public init(userInfo: [AnyHashable: Any]) {
        state = State(rawValue: userInfo["Player State"] as? String ?? "") ?? .unknown
        name = userInfo["Name"] as? String
        artist = userInfo["Artist"] as? String
        album = userInfo["Album"] as? String
        location = userInfo["Location"] as? String
        storeURL = userInfo["Store URL"] as? String
        if let ms = (userInfo["Total Time"] as? NSNumber)?.doubleValue, ms > 0 {
            totalTime = ms / 1000
        }
        if let pid = userInfo["PersistentID"] as? NSNumber {
            trackID = String(UInt64(bitPattern: pid.int64Value), radix: 16, uppercase: true)
        } else if let pid = userInfo["PersistentID"] as? String, !pid.isEmpty {
            trackID = pid
        } else if name != nil || artist != nil {
            trackID = "\(name ?? "")\u{1F}\(artist ?? "")"
        }
    }

    /// The song's Apple Music link, as Music's Share → Copy Link gives it (without the name in the path), in the
    /// `storefront` country (two letters, such as "us").
    public func appleMusicLink(storefront: String) -> String? {
        guard let raw = storeURL, let items = URLComponents(string: raw)?.queryItems else { return nil }
        func id(_ name: String) -> String? {
            guard let value = items.first(where: { $0.name == name })?.value, !value.isEmpty,
                  value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber) else { return nil }
            return value
        }
        guard let album = id("p") else { return nil }
        return "https://music.apple.com/\(storefront)/album/\(album)" + (id("i").map { "?i=\($0)" } ?? "")
    }

    /// A track that can be rewound to 0:00. Radio and live streams have no length and cannot.
    public var canRewind: Bool { (totalTime ?? 0) > 0 }

    public var displayTitle: String {
        [name, artist].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
    }
}

/// Keeps track of how long the current track has played, from play and pause notifications, to tell a
/// natural track change (the previous track played to its end) from a skip or a pick.
public struct PlayClock: Sendable {
    public struct Change: Equatable, Sendable {
        public var previousTrackID: String?
        public var endedNaturally: Bool
    }

    /// A track counts as played to its end when its play time reached its length minus this.
    public var endTolerance: TimeInterval = 4

    public private(set) var trackID: String?
    private var totalTime: TimeInterval?
    private var accumulated: TimeInterval = 0
    private var playingSince: Date?

    public init() {}

    /// Feeds one notification. Returns a `Change` when the track differs from the previous one.
    public mutating func update(trackID newID: String, isPlaying: Bool, totalTime newTotal: TimeInterval?,
                                at time: Date) -> Change? {
        if newID == trackID {
            if isPlaying, playingSince == nil { playingSince = time }
            if !isPlaying, let since = playingSince {
                accumulated += time.timeIntervalSince(since)
                playingSince = nil
            }
            return nil
        }
        var natural = false
        if trackID != nil, let since = playingSince, let total = totalTime {
            let played = accumulated + time.timeIntervalSince(since)
            natural = played >= total - endTolerance
        }
        let change = Change(previousTrackID: trackID, endedNaturally: natural)
        trackID = newID
        totalTime = newTotal
        accumulated = 0
        playingSince = isPlaying ? time : nil
        return change
    }

    /// The track was rewound to 0:00 by RateMatch.
    public mutating func restarted(at time: Date, isPlaying: Bool) {
        accumulated = 0
        playingSince = isPlaying ? time : nil
    }

    /// Music seeked to `position` seconds (from its log). The clock then counts the position, so a track the
    /// user scrubbed to its last seconds still counts as played to its end.
    public mutating func seeked(to position: TimeInterval, at time: Date) {
        accumulated = max(0, position)
        if playingSince != nil { playingSince = time }
    }

    /// Seconds the current track has played so far.
    public func playedTime(at time: Date) -> TimeInterval {
        accumulated + (playingSince.map { time.timeIntervalSince($0) } ?? 0)
    }
}
