import Foundation

/// One event from `log stream --style ndjson`.
public struct LogLine: Equatable, Sendable {
    public var date: Date
    public var message: String
    public var subsystem: String
    public var category: String
    public var messageType: String

    public init(date: Date, message: String, subsystem: String = "", category: String = "", messageType: String = "") {
        self.date = date
        self.message = message
        self.subsystem = subsystem
        self.category = category
        self.messageType = messageType
    }
}

/// Music's own record of its player, from the `cmplayer` category (macOS 15.6.1). It says exactly when a track
/// played to its end, when the user seeked or restarted, and when the next track was queued; the
/// `playerInfo` notification says none of this.
public enum PlayerEvent: Equatable, Sendable {
    /// `play> HandleItemDone - …`: the current track played to its end (logged twice per end).
    case itemEnded
    /// `play> cm> set positionInMS 156900 (156 seconds)`: a seek. 0 is a restart (the back button).
    case seek(milliseconds: Int)
    /// `play> cm> inserting into queue as next …`: Music queued the next track. Format lines after this one
    /// belong to that next track until another track starts.
    case nextQueued
    /// `play> cm> inserting into queue as current …`: Music loads a track it is about to play (a pick).
    case currentQueued
    /// `play> cm> starting playback "…", start=1`: a track starts.
    case started
}

public struct PlayerLogEvent: Equatable, Sendable {
    public var date: Date
    public var event: PlayerEvent

    public init(date: Date, event: PlayerEvent) {
        self.date = date
        self.event = event
    }
}

/// `log stream` predicates. The app's is narrow (format lines and Music's player events); the probe's also
/// shows Music's audio start and stop and its output-format changes, to build a timeline.
public enum LogPredicates {
    static let playerEvents = """
        (category == "cmplayer" AND (eventMessage CONTAINS "HandleItemDone" \
        OR eventMessage CONTAINS "set positionInMS" OR eventMessage CONTAINS "inserting into queue as" \
        OR eventMessage CONTAINS "starting playback"))
        """

    /// Music's stream player (CoreMedia), for Apple Music streams.
    static let streamLines = """
        (eventMessage CONTAINS "ReportVariantSwitchStart" OR eventMessage CONTAINS "ReportAudioPlaybackThroughFigLog")
        """

    public static let app = """
        process == "Music" AND ((category == "ampplay" AND eventMessage CONTAINS "asbdSampleRate") \
        OR eventMessage CONTAINS "ACAppleLosslessDecoder" OR \(playerEvents) OR \(streamLines))
        """

    public static let probe = """
        process == "Music" AND (category == "ampplay" \
        OR \(playerEvents) OR \(streamLines) \
        OR eventMessage CONTAINS "ACAppleLosslessDecoder" \
        OR eventMessage CONTAINS "Creating AudioQueue" \
        OR eventMessage CONTAINS "UpdateStreamFormats" \
        OR eventMessage CONTAINS "IOContext_StartIO" \
        OR eventMessage CONTAINS "IOContext_PauseIO" \
        OR eventMessage CONTAINS "IOContext_StopIO")
        """
}

/// Reads track formats out of Apple Music's log lines. The text is undocumented; these are real lines from
/// macOS 15.6.1 (Music 1.6):
/// - Music's `ampplay` line, in two forms:
///   `play> cm>> mediaFormatinfo '<private>' , songEnhanced, audioCapabilities: 0x0 -> 0x4, 0x0 -> 0x4,
///    asbdFormatID = qlac, sdFormatID = alac, lossless, asbdNumChannels = 2, sdNumChannels = 2,
///    sdBitDepth = 24 bit, asbdSampleRate = 48.0 kHz, is not rendering spatial audio`
///   `play> cm>> mediaFormatinfo '<private>' , audioCapabilities: 0x10, 0x10, asbdFormatID = qlac,
///    high res lossless, asbdNumChannels = 2, asbdSampleRate = 96.0 kHz, is not rendering spatial audio`
///   The quality word is `lossless`, `high res lossless` or (per LosslessSwitcher) `stereo (lossy)`.
/// - the ALAC decoder's line:
///   `ACAppleLosslessDecoder.cpp:680   (0x117a91d40) Input format:  2 ch,  44100 Hz, alac (0x00000001)
///    from 16-bit source, 4096 frames/packet`
/// - the stream player's lines, for Apple Music streams (on AirPlay too, where the lines above are missing):
///   `fpfs_ReportVariantSwitchStart: [0x112e798a0]: <0x14486d000>: (203): starting switch up from
///    [<FigAlternate( 0):[0x0] …>] to [<FigAlternate( 1):[0x117ad1640] … [AudioGroup audio-alac-stereo-192000-24]
///    [alac] …>]` (the version chosen for an item)
///   `fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x112e798a0|]: <0x14486d000|I/OV.104>: [AudioFormat
///    qlac is  decodable] … [Rendition Lossless] [SampleRate 192000] [BitDepth 24]` (an item starts playing)
public enum FormatLogParser {
    // MARK: ndjson

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        return f
    }()

    /// Parses one ndjson line. Returns nil for the header line, the closing `{"count":…}` line and anything
    /// else without a message.
    public static func parseJSONLine(_ line: String) -> LogLine? {
        guard line.first == "{", let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = object["eventMessage"] as? String else { return nil }
        let stamp = object["timestamp"] as? String ?? ""
        let date = timestampFormatter.date(from: stamp) ?? Date()
        return LogLine(date: date, message: message,
                       subsystem: object["subsystem"] as? String ?? "",
                       category: object["category"] as? String ?? "",
                       messageType: object["messageType"] as? String ?? "")
    }

    // MARK: messages

    public static func formatEvent(from line: LogLine) -> FormatEvent? {
        parseMessage(line.message, date: line.date)
    }

    public static func playerEvent(from line: LogLine) -> PlayerLogEvent? {
        parsePlayerMessage(line.message, date: line.date)
    }

    public static func parsePlayerMessage(_ message: String, date: Date) -> PlayerLogEvent? {
        guard message.hasPrefix("play>") else { return nil }
        let event: PlayerEvent
        if message.contains("HandleItemDone") {
            event = .itemEnded
        } else if let ms = firstMatch(#"set positionInMS\s+(-?[0-9]+)"#, in: message).flatMap({ Int($0[0]) }) {
            event = .seek(milliseconds: ms)
        } else if message.contains("inserting into queue as next") {
            event = .nextQueued
        } else if message.contains("inserting into queue as current") {
            event = .currentQueued
        } else if message.contains("starting playback") {
            event = .started
        } else {
            return nil
        }
        return PlayerLogEvent(date: date, event: event)
    }

    public static func parseMessage(_ message: String, date: Date) -> FormatEvent? {
        if message.contains("asbdSampleRate") { return parseMusicLine(message, date: date) }
        if message.contains("ACAppleLosslessDecoder"), message.contains("Input format") {
            return parseDecoderLine(message, date: date)
        }
        if message.contains("ReportVariantSwitchStart") { return parseVariantLine(message, date: date) }
        if message.contains("ReportAudioPlaybackThroughFigLog") { return parsePlayingLine(message, date: date) }
        return nil
    }

    /// The version the stream player chose for an item. Nil for video (animated cover art). A version that is
    /// not ALAC (`audio-stereo-256` is AAC) is lossy, with no rate.
    static func parseVariantLine(_ message: String, date: Date) -> FormatEvent? {
        guard let item = firstMatch(#"ReportVariantSwitchStart:\s*\[[^\]]*\]:\s*<(0x[0-9a-fA-F]+)>"#, in: message)?[0],
              let to = message.range(of: " to [") else { return nil }
        guard let group = firstMatch(#"AudioGroup ([^\]\s]+)"#, in: String(message[to.upperBound...]))?[0]
        else { return nil }
        if let alac = firstMatch(#"^audio-alac-[A-Za-z0-9]+-([0-9]+)-([0-9]+)$"#, in: group),
           let rate = Double(alac[0]), isPlausibleRate(rate) {
            return FormatEvent(date: date, format: AudioFormat(sampleRate: rate, bitDepth: Int(alac[1])),
                               isLossless: true, source: .stream, kind: .streamVariant, item: item)
        }
        return FormatEvent(date: date, format: AudioFormat(sampleRate: 0), isLossless: false, source: .stream,
                           kind: .streamVariant, item: item)
    }

    /// The format of an item the stream player starts playing.
    static func parsePlayingLine(_ message: String, date: Date) -> FormatEvent? {
        guard let item = firstMatch(#"<(0x[0-9a-fA-F]+)\|[^>]*>:\s*\[AudioFormat"#, in: message)?[0],
              let rate = firstMatch(#"\[SampleRate ([0-9]+)\]"#, in: message).flatMap({ Double($0[0]) }),
              isPlausibleRate(rate) else { return nil }
        let bits = firstMatch(#"\[BitDepth ([0-9]+)\]"#, in: message).flatMap { Int($0[0]) }.flatMap { $0 > 0 ? $0 : nil }
        let rendition = firstMatch(#"\[Rendition ([^\]]+)\]"#, in: message)?[0] ?? ""
        return FormatEvent(date: date, format: AudioFormat(sampleRate: rate, bitDepth: bits),
                           isLossless: rendition.contains("Lossless"), source: .stream, kind: .streamPlaying,
                           item: item)
    }

    static func parseMusicLine(_ message: String, date: Date) -> FormatEvent? {
        guard let rateMatch = firstMatch(#"asbdSampleRate\s*=\s*([0-9]+(?:\.[0-9]+)?)\s*(k?Hz)"#, in: message),
              let value = Double(rateMatch[0]) else { return nil }
        let rate = (rateMatch[1] == "kHz" ? value * 1000 : value).rounded()
        guard isPlausibleRate(rate) else { return nil }

        let bitDepth = firstMatch(#"sdBitDepth\s*=\s*([0-9]+)\s*bit"#, in: message).flatMap { Int($0[0]) }
        let formatID = firstMatch(#"sdFormatID\s*=\s*'?([A-Za-z0-9.]+)"#, in: message)?[0].lowercased()
        let asbdID = firstMatch(#"asbdFormatID\s*=\s*'?([A-Za-z0-9.]+)"#, in: message)?[0].lowercased()

        // Many lines carry no sdFormatID or sdBitDepth; the quality word is always there.
        let isLossless: Bool
        if message.contains("(lossy)") || message.contains("sdBitRate") {
            isLossless = false
        } else if message.contains("lossless") {
            isLossless = true
        } else if let id = formatID ?? asbdID {
            isLossless = ["alac", "qlac", "flac", "lpcm"].contains(id)
        } else {
            isLossless = bitDepth != nil
        }
        let isNew = message.range(of: #"audioCapabilities:\s*0x0\s*->"#, options: .regularExpression) != nil

        var name = firstMatch(#"mediaFormatinfo\s*'([^']*)'"#, in: message)?[0]
        if name == "<private>" || name?.isEmpty == true { name = nil }

        return FormatEvent(date: date, format: AudioFormat(sampleRate: rate, bitDepth: bitDepth),
                           isLossless: isLossless, trackName: name, source: .musicLog,
                           kind: isNew ? .newItem : .repeatReport)
    }

    static func parseDecoderLine(_ message: String, date: Date) -> FormatEvent? {
        guard let rateMatch = firstMatch(#"([0-9]+)\s*ch,\s*([0-9]+(?:\.[0-9]+)?)\s*Hz"#, in: message),
              let rate = Double(rateMatch[1]), isPlausibleRate(rate) else { return nil }
        let bitDepth = firstMatch(#"from\s+([0-9]+)-bit\s+source"#, in: message).flatMap { Int($0[0]) }
        return FormatEvent(date: date, format: AudioFormat(sampleRate: rate.rounded(), bitDepth: bitDepth),
                           isLossless: true, trackName: nil, source: .decoderLog, kind: .decoder)
    }

    static func isPlausibleRate(_ rate: Double) -> Bool { rate >= 8000 && rate <= 768_000 }

    /// The capture groups of the first match, or nil.
    public static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return (1..<match.numberOfRanges).map { i in
            Range(match.range(at: i), in: text).map { String(text[$0]) } ?? ""
        }
    }
}
