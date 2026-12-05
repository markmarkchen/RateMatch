import Foundation

/// A track's (or a device's) sample rate and, when known, its bit depth.
public struct AudioFormat: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var sampleRate: Double
    public var bitDepth: Int?

    public init(sampleRate: Double, bitDepth: Int? = nil) {
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
    }

    public var description: String {
        "\(formatKHz(sampleRate)) kHz" + (bitDepth.map { " / \($0)-bit" } ?? "")
    }
}

/// 44100 → "44.1", 96000 → "96", 11025 → "11.025".
public func formatKHz(_ hz: Double) -> String {
    var s = String(format: "%.3f", hz / 1000)
    while s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s
}

/// Which log line a format came from.
public enum FormatSource: String, Sendable {
    /// Music's own `ampplay` line (`asbdSampleRate = … kHz`).
    case musicLog = "Music log"
    /// The ALAC decoder's `Input format:` line, written when Music creates a decoder for a track.
    case decoderLog = "decoder log"
    /// Music's stream player (CoreMedia), for Apple Music streams: the version of a stream it chose, and what
    /// it plays. Its lines name the player item, so they never need guessing which track they belong to.
    case stream = "stream player"
}

/// What a format line says about Music's player items (seen in Music's log on macOS 15.6):
public enum LineKind: String, Sendable {
    /// Music's line with `audioCapabilities: 0x0 -> …`: a track was just loaded, either the one starting or
    /// the next one (Music preloads it 1–3 s after a track starts).
    case newItem = "new"
    /// Music's line without `0x0 ->`: a repeat report on a track already loaded. Says nothing new.
    case repeatReport = "repeat"
    /// The ALAC decoder's line: logged when a track starts playing, and again at other times during playback.
    case decoder
    /// The stream player chose a version of an item's stream (`AudioGroup audio-alac-stereo-96000-24`): when
    /// Music queues the item, and again if it switches versions (from AAC to lossless a moment after a start).
    case streamVariant = "variant"
    /// The stream player started, or restarted, playing an item (`[SampleRate 96000] [BitDepth 24]`).
    case streamPlaying = "playing"
}

/// A format that Music logged for some track. The log does not say which track unless private log data is
/// unmasked, so `trackName` is usually nil.
public struct FormatEvent: Equatable, Sendable {
    public var date: Date
    public var format: AudioFormat
    public var isLossless: Bool
    public var trackName: String?
    public var source: FormatSource
    public var kind: LineKind
    /// The stream player's item (`0x14486d000`), for stream lines.
    public var item: String?

    public init(date: Date, format: AudioFormat, isLossless: Bool, trackName: String? = nil, source: FormatSource,
                kind: LineKind? = nil, item: String? = nil) {
        self.date = date
        self.format = format
        self.isLossless = isLossless
        self.trackName = trackName
        self.source = source
        self.kind = kind ?? (source == .decoderLog ? .decoder : .newItem)
        self.item = item
    }
}

/// Sample rates a device may offer. Used to turn a continuous rate range into concrete rates.
public let standardSampleRates: [Double] = [
    8000, 11025, 16000, 22050, 32000, 44100, 48000, 88200, 96000,
    176400, 192000, 352800, 384000, 705600, 768000,
]

/// Expands CoreAudio's available-rate ranges into a sorted list of rates. A range whose ends are equal is
/// one rate; a wider range contributes the standard rates inside it.
public func expandRateRanges(_ ranges: [(min: Double, max: Double)]) -> [Double] {
    var rates = Set<Double>()
    for r in ranges {
        if abs(r.max - r.min) < 0.5 {
            rates.insert(r.min)
        } else {
            for s in standardSampleRates where s >= r.min - 0.5 && s <= r.max + 0.5 { rates.insert(s) }
        }
    }
    return rates.sorted()
}
