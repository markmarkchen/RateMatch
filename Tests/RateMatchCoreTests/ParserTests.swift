import Foundation
@testable import RateMatchCore
import Testing

// Music and decoder lines below were captured on this Mac (macOS 15.6.1) unless marked otherwise.

let t0 = Date(timeIntervalSince1970: 1_800_000_000)

@Suite("Log parsing")
struct ParserTests {
    @Test func ndjsonLineFromThisMac() throws {
        // Captured on this Mac with `log show --style ndjson` (a Music audio line without a format).
        let raw = #"{"timezoneName":"","messageType":"Default","eventType":"logEvent","source":null,"formatString":"%25s:%-5d  HALC_IOContext_PauseIO(%lu)","userID":501,"activityIdentifier":0,"subsystem":"","category":"","threadID":19023794,"bootUUID":"00000000-0000-0000-0000-000000000000","processImagePath":"\/System\/Applications\/Music.app\/Contents\/MacOS\/Music","timestamp":"2026-12-04 21:33:55.865412-0500","machTimestamp":4278783434886,"eventMessage":"  HALC_ProxyIOContext.cpp:3375   HALC_IOContext_PauseIO(479)","processID":567,"parentActivityIdentifier":0}"#
        let line = try #require(FormatLogParser.parseJSONLine(raw))
        #expect(line.message.contains("HALC_IOContext_PauseIO"))
        #expect(line.messageType == "Default")
        let expected = ISO8601DateFormatter().date(from: "2026-12-05T02:33:55Z")!.addingTimeInterval(0.865)
        #expect(abs(line.date.timeIntervalSince(expected)) < 0.001)
        #expect(FormatLogParser.formatEvent(from: line) == nil)
    }

    @Test func headerAndCountLinesAreSkipped() {
        #expect(FormatLogParser.parseJSONLine(#"Filtering the log data using "process == "Music"""#) == nil)
        #expect(FormatLogParser.parseJSONLine(#"{"count":0,"finished":1}"#) == nil)
        #expect(FormatLogParser.parseJSONLine("{not json") == nil)
    }

    // Captured: a newly loaded track, with sdFormatID and sdBitDepth.
    static let newWithDepth = "play> cm>> mediaFormatinfo '<private>' , songEnhanced, audioCapabilities: 0x0 -> 0x4, 0x0 -> 0x4, asbdFormatID = qlac, sdFormatID = alac, lossless, asbdNumChannels = 2, sdNumChannels = 2, sdBitDepth = 24 bit, asbdSampleRate = 48.0 kHz, is not rendering spatial audio"
    // Captured: a newly loaded hi-res track without sdFormatID or sdBitDepth (the form RateMatch first misread as lossy).
    static let newHiRes = "play> cm>> mediaFormatinfo '<private>' , audioCapabilities: 0x0 -> 0x10, 0x0 -> 0x10, asbdFormatID = qlac, high res lossless, asbdNumChannels = 2, asbdSampleRate = 96.0 kHz, is not rendering spatial audio"
    // Captured: a repeat report for a track already loaded.
    static let repeatLine = "play> cm>> mediaFormatinfo '<private>' , audioCapabilities: 0x4, 0x4, asbdFormatID = qlac, lossless, asbdNumChannels = 2, asbdSampleRate = 44.1 kHz, is not rendering spatial audio"
    // Captured: the ALAC decoder's input and output lines.
    static let decoderInput = "ACAppleLosslessDecoder.cpp:680   (0x117a91d40) Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet"
    static let decoderOutput = "ACAppleLosslessDecoder.cpp:683   (0x117a91d40) Output format:  2 ch,  44100 Hz, Int16, interleaved"

    @Test func newLineWithDepth() throws {
        let e = try #require(FormatLogParser.parseMessage(Self.newWithDepth, date: t0))
        #expect(e.format == AudioFormat(sampleRate: 48000, bitDepth: 24))
        #expect(e.isLossless)
        #expect(e.kind == .newItem)
        #expect(e.trackName == nil)
        #expect(e.source == .musicLog)
    }

    @Test func newHiResLineWithoutDepthIsLossless() throws {
        let e = try #require(FormatLogParser.parseMessage(Self.newHiRes, date: t0))
        #expect(e.format == AudioFormat(sampleRate: 96000, bitDepth: nil))
        #expect(e.isLossless)
        #expect(e.kind == .newItem)
    }

    @Test func repeatLine() throws {
        let e = try #require(FormatLogParser.parseMessage(Self.repeatLine, date: t0))
        #expect(e.format.sampleRate == 44100)
        #expect(e.isLossless)
        #expect(e.kind == .repeatReport)
    }

    @Test func decoderLines() throws {
        let e = try #require(FormatLogParser.parseMessage(Self.decoderInput, date: t0))
        #expect(e.format == AudioFormat(sampleRate: 44100, bitDepth: 16))
        #expect(e.source == .decoderLog)
        #expect(e.kind == .decoder)
        #expect(FormatLogParser.parseMessage(Self.decoderOutput, date: t0) == nil)
    }

    @Test func rate176400IsExact() throws {
        let msg = Self.newHiRes.replacingOccurrences(of: "96.0 kHz", with: "176.4 kHz")
        #expect(try #require(FormatLogParser.parseMessage(msg, date: t0)).format.sampleRate == 176_400)
    }

    @Test func lossyLine() throws {
        // Not captured: the "(lossy)" wording comes from LosslessSwitcher's notes.
        let msg = "play> cm>> mediaFormatinfo '<private>' , audioCapabilities: 0x0 -> 0x2, 0x0 -> 0x2, asbdFormatID = aach, stereo (lossy), asbdNumChannels = 2, asbdSampleRate = 44.1 kHz"
        #expect(try #require(FormatLogParser.parseMessage(msg, date: t0)).isLossless == false)
    }

    @Test func namedLine() throws {
        let msg = Self.newHiRes.replacingOccurrences(of: "'<private>'", with: "'So What'")
        #expect(try #require(FormatLogParser.parseMessage(msg, date: t0)).trackName == "So What")
    }

    @Test func playerEvents() {
        func parse(_ m: String) -> PlayerEvent? { FormatLogParser.parsePlayerMessage(m, date: t0)?.event }
        // Captured.
        #expect(parse("play> HandleItemDone - '<private>', current '<private>', inDelay=1") == .itemEnded)
        #expect(parse("play> cm> set positionInMS 0 (0 seconds)") == .seek(milliseconds: 0))
        #expect(parse("play> cm> set positionInMS 156900 (156 seconds)") == .seek(milliseconds: 156_900))
        #expect(parse("play> cm> inserting into queue as next 0x132eb53f0 '<private>', err 0") == .nextQueued)
        #expect(parse(#"play> cm> starting playback "<private>", start=1"#) == .started)
        #expect(parse("play> cm> set target play rate 1.00") == nil)
        #expect(parse(Self.newHiRes) == nil)
    }

    @Test func unrelatedLinesGiveNothing() {
        #expect(FormatLogParser.parseMessage("play> lease> offline> timer already set to fire", date: t0) == nil)
        #expect(FormatLogParser.parseMessage("asbdSampleRate = 3.0 kHz", date: t0) == nil)  // implausible
    }
}

@Suite("Line buffer")
struct LineBufferTests {
    @Test func splitsAndJoinsChunks() {
        var b = LineBuffer()
        #expect(b.append(Data("{\"a\":1}\n{\"b\"".utf8)) == ["{\"a\":1}"])
        #expect(b.append(Data(":2}\r\n\n{\"c\":3}\n".utf8)) == ["{\"b\":2}", "", "{\"c\":3}"])
        #expect(b.append(Data("tail".utf8)).isEmpty)
        #expect(b.flush() == "tail")
        #expect(b.flush() == nil)
    }
}

@Suite("Formats")
struct FormatTests {
    @Test func kHzLabels() {
        #expect(formatKHz(44100) == "44.1")
        #expect(formatKHz(96000) == "96")
        #expect(formatKHz(11025) == "11.025")
        #expect(formatKHz(352_800) == "352.8")
        #expect(AudioFormat(sampleRate: 88200, bitDepth: 24).description == "88.2 kHz / 24-bit")
    }

    @Test func rateRanges() {
        #expect(expandRateRanges([(44100, 44100), (48000, 48000)]) == [44100, 48000])
        #expect(expandRateRanges([(44100, 96000)]) == [44100, 48000, 88200, 96000])
    }

    @Test func playerInfoFromNotification() {
        let info = PlayerInfo(userInfo: [
            "Player State": "Playing", "Name": "Blue in Green", "Artist": "Miles Davis",
            "Total Time": NSNumber(value: 337_000), "PersistentID": NSNumber(value: Int64(-2)),
        ])
        #expect(info.state == .playing)
        #expect(info.totalTime == 337)
        #expect(info.trackID == "FFFFFFFFFFFFFFFE")
        #expect(info.canRewind)
        #expect(info.displayTitle == "Blue in Green — Miles Davis")

        let radio = PlayerInfo(userInfo: ["Player State": "Playing", "Name": "Live"])
        #expect(!radio.canRewind)
        #expect(radio.trackID != nil)
    }
}
