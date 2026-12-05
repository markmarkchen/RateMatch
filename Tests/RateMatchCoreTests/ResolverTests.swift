import Foundation
@testable import RateMatchCore
import Testing

private func line(_ seconds: Double, _ rate: Double, bits: Int? = 24, lossless: Bool = true,
                  name: String? = nil, source: FormatSource = .musicLog, kind: LineKind? = nil) -> FormatEvent {
    FormatEvent(date: t0.addingTimeInterval(seconds), format: AudioFormat(sampleRate: rate, bitDepth: bits),
                isLossless: lossless, trackName: name, source: source, kind: kind)
}

private func decoder(_ seconds: Double, _ rate: Double, bits: Int? = 24) -> FormatEvent {
    line(seconds, rate, bits: bits, source: .decoderLog)
}

private func player(_ seconds: Double, _ event: PlayerEvent) -> PlayerLogEvent {
    PlayerLogEvent(date: t0.addingTimeInterval(seconds), event: event)
}

private func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

/// The stream player's version line for `item` (`rate` 0: AAC).
private func variant(_ seconds: Double, _ item: String, _ rate: Double, bits: Int? = 24) -> FormatEvent {
    FormatEvent(date: at(seconds), format: AudioFormat(sampleRate: rate, bitDepth: rate > 0 ? bits : nil),
                isLossless: rate > 0, source: .stream, kind: .streamVariant, item: item)
}

/// The stream player's "playing" line for `item`.
private func playing(_ seconds: Double, _ item: String, _ rate: Double, bits: Int? = 24,
                     lossless: Bool = true) -> FormatEvent {
    FormatEvent(date: at(seconds), format: AudioFormat(sampleRate: rate, bitDepth: bits), isLossless: lossless,
                source: .stream, kind: .streamPlaying, item: item)
}

private let hiRes = AudioFormat(sampleRate: 96000, bitDepth: 24)
private let cd = AudioFormat(sampleRate: 44100, bitDepth: 16)
private let cd24 = AudioFormat(sampleRate: 44100, bitDepth: 24)
private let r48 = AudioFormat(sampleRate: 48000, bitDepth: 24)

@Suite("Track/format resolver")
struct ResolverTests {
    // MARK: sequences from Music's log on this Mac

    /// 23:17:53–59: a decoder line just before each change notification is the new track's; Music's
    /// "new" line in between is the next track, preloaded.
    @Test(arguments: [59.65, 59.55])
    func decoderLineAtTheChangeWinsInEitherOrder(notifiedAt: Double) {
        let r = TrackFormatResolver()
        _ = r.formatSeen(decoder(53.930, 44100, bits: 16))
        #expect(r.trackChanged(id: "A", name: nil, at: at(54.0), endedNaturally: false)
            == [.resolved(trackID: "A", format: cd, via: .fresh)])
        #expect(r.formatSeen(line(55.587, 96000, bits: nil)) == [.nextLoaded(format: AudioFormat(sampleRate: 96000))])
        let start = decoder(59.603, 96000)
        if notifiedAt > 59.603 {
            _ = r.formatSeen(start)
            #expect(r.trackChanged(id: "B", name: nil, at: at(notifiedAt), endedNaturally: false)
                == [.resolved(trackID: "B", format: hiRes, via: .fresh)])
        } else {
            #expect(r.trackChanged(id: "B", name: nil, at: at(notifiedAt), endedNaturally: false)
                == [.provisional(trackID: "B", format: AudioFormat(sampleRate: 96000))])
            #expect(r.formatSeen(start) == [.resolved(trackID: "B", format: hiRes, via: .fresh)])
        }
        #expect(r.pendingNext == nil)
    }

    /// 23:25:28–23:26:10: the user scrubbed to the last seconds, so the play clock calls the change a skip;
    /// Music's "played to its end" line says it was natural, so the preload is used at once.
    @Test(arguments: [false, true])
    func musicsEndLineMakesTheChangeNatural(notificationFirst: Bool) {
        let r = TrackFormatResolver()
        _ = r.playerEvent(player(-0.1, .started))
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(decoder(0.2, 96000))
        _ = r.playerEvent(player(0.3, .nextQueued))
        #expect(r.playerEvent(player(37, .seek(milliseconds: 156_900))).isEmpty)
        #expect(r.formatSeen(line(40.1, 44100)) == [.nextLoaded(format: cd24)])
        #expect(r.playerEvent(player(72.3, .seek(milliseconds: 227_916))).isEmpty)
        // The seek rebuilds both decoders, the current track's first.
        _ = r.formatSeen(decoder(72.35, 96000))
        _ = r.formatSeen(decoder(72.36, 44100))
        #expect(r.pendingNext?.format == cd24)

        if notificationFirst {
            #expect(r.trackChanged(id: "B", name: nil, at: at(78.70), endedNaturally: false)
                == [.provisional(trackID: "B", format: cd24)])
            #expect(r.playerEvent(player(78.69, .itemEnded)) == [.resolved(trackID: "B", format: cd24, via: .preloaded)])
            #expect(r.playerEvent(player(78.691, .itemEnded)).isEmpty)  // logged twice
        } else {
            #expect(r.playerEvent(player(78.69, .itemEnded)).isEmpty)
            #expect(r.playerEvent(player(78.691, .itemEnded)).isEmpty)
            #expect(r.trackChanged(id: "B", name: nil, at: at(78.75), endedNaturally: false)
                == [.resolved(trackID: "B", format: cd24, via: .preloaded)])
        }
        #expect(r.changeWasNatural)
        #expect(r.windowDeadline == nil)
        #expect(r.pendingNext == nil)
    }

    @Test func staleEndLineDoesNotMakeALaterSkipNatural() {
        let r = TrackFormatResolver()
        _ = r.playerEvent(player(10, .itemEnded))
        _ = r.formatSeen(line(5, 96000))
        _ = r.trackChanged(id: "A", name: nil, at: at(10.05), endedNaturally: false)  // uses the end line
        _ = r.formatSeen(line(11.5, 44100, bits: 16))
        #expect(r.trackChanged(id: "B", name: nil, at: at(12.5), endedNaturally: false)
            == [.provisional(trackID: "B", format: cd)])
        #expect(!r.changeWasNatural)
    }

    /// 23:23:18.728: the user restarted the track; Music rebuilt its decoder 64 ms later.
    @Test func restartReadsTheFormatAgain() {
        let r = TrackFormatResolver()
        _ = r.formatSeen(line(-10, 44100, bits: 16))
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: true)
        #expect(r.currentFormat == cd)                                     // a wrong preload, say
        #expect(r.playerEvent(player(80.728, .seek(milliseconds: 0))) == [.restarted(trackID: "A")])
        #expect(r.rereading)
        #expect(r.formatSeen(decoder(80.792, 48000)) == [.resolved(trackID: "A", format: r48, via: .reread)])
        let second = decoder(80.793, 48000)
        #expect(r.formatSeen(second) == [.dropped(second, reason: .duplicate)])
        #expect(r.windowExpired(at: at(82)).isEmpty)
        #expect(r.currentFormat == r48)
    }

    @Test func restartTakesTheCurrentTracksDecoderNotTheNexts() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(decoder(0.1, 44100))
        _ = r.formatSeen(line(3, 96000))                                   // next preloaded
        _ = r.playerEvent(player(50, .seek(milliseconds: 0)))
        #expect(r.formatSeen(decoder(50.05, 44100)) == [.resolved(trackID: "A", format: cd24, via: .reread)])
        let next = decoder(50.06, 96000)
        #expect(r.formatSeen(next) == [.dropped(next, reason: .decoderDuringPlayback)])
        #expect(r.pendingNext?.format == hiRes)
    }

    @Test func restartWithoutALineRechecksTheKnownFormat() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.2, 96000))
        _ = r.playerEvent(player(30, .seek(milliseconds: 500)))
        #expect(r.windowExpired(at: at(32.1)) == [.resolved(trackID: "A", format: hiRes, via: .fresh)])
        #expect(!r.rereading)
    }

    @Test func seekChecksTheFormatQuietly() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        #expect(r.playerEvent(player(0.3, .seek(milliseconds: 0))).isEmpty)  // window still open
        _ = r.formatSeen(line(0.4, 96000))
        #expect(r.playerEvent(player(20, .seek(milliseconds: 60_000))).isEmpty)
        #expect(r.rereading)
        let same = decoder(20.05, 96000)
        #expect(r.formatSeen(same) == [.dropped(same, reason: .confirmed)])
        #expect(!r.rereading)
        _ = r.playerEvent(player(30, .seek(milliseconds: 2_000)))
        #expect(r.windowExpired(at: at(32.1)).isEmpty)                    // no line: nothing to say
    }

    /// 23:52:46: the track was taken for 96 kHz; a seek showed Music decoding it at 44.1 kHz.
    @Test func seekCorrectsAWrongFormat() {
        let r = TrackFormatResolver()
        _ = r.formatSeen(line(-30, 96000))
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: true)
        #expect(r.currentFormat == hiRes)
        _ = r.playerEvent(player(8.4, .seek(milliseconds: 160_400)))
        #expect(r.formatSeen(decoder(8.445, 44100, bits: 16)) == [.resolved(trackID: "A", format: cd, via: .seek)])
        let next = decoder(8.456, 96000)
        #expect(r.formatSeen(next) == [.dropped(next, reason: .decoderDuringPlayback)])
    }

    /// 23:53:23–23:54:58: a preload right after a seek has the same rate as the seek's decoder line and
    /// must still count; at the natural end it is used, and the next preload goes to the following track.
    @Test func preloadAfterASeekIsKept() {
        let r = TrackFormatResolver()
        _ = r.playerEvent(player(0, .started))
        _ = r.trackChanged(id: "A", name: nil, at: at(0.021), endedNaturally: false)
        #expect(r.formatSeen(decoder(0.486, 44100, bits: 16)) == [.resolved(trackID: "A", format: cd, via: .fresh)])
        let own = line(0.670, 44100, bits: 16)
        #expect(r.formatSeen(own) == [.dropped(own, reason: .duplicate)])
        _ = r.playerEvent(player(1.949, .seek(milliseconds: 191_200)))
        _ = r.formatSeen(decoder(2.096, 44100, bits: 16))
        _ = r.formatSeen(decoder(2.097, 44100, bits: 16))
        _ = r.playerEvent(player(2.326, .nextQueued))
        #expect(r.formatSeen(line(2.513, 44100, bits: 16)) == [.nextLoaded(format: cd)])
        #expect(r.pendingNext?.format == cd)

        _ = r.playerEvent(player(94.271, .itemEnded))
        _ = r.playerEvent(player(94.275, .started))
        #expect(r.trackChanged(id: "B", name: nil, at: at(94.301), endedNaturally: false)
            == [.resolved(trackID: "B", format: cd, via: .preloaded)])
        _ = r.playerEvent(player(94.545, .nextQueued))
        #expect(r.formatSeen(line(94.792, 96000, bits: nil)) == [.nextLoaded(format: AudioFormat(sampleRate: 96000))])
        #expect(r.currentFormat == cd)
    }

    /// 23:52:37: a natural change with no preload known. The 96 kHz line after Music queued the following
    /// track is that track's, not the starting one's.
    @Test func followingTracksPreloadIsNotUsedForTheStartingTrack() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(-100), endedNaturally: false)
        _ = r.formatSeen(decoder(-99.8, 44100, bits: 16))
        _ = r.playerEvent(player(0, .itemEnded))
        _ = r.playerEvent(player(0.004, .started))
        #expect(r.trackChanged(id: "B", name: nil, at: at(0.015), endedNaturally: false).isEmpty)
        #expect(r.playerEvent(player(0.201, .nextQueued)) == [.unresolved(trackID: "B")])
        #expect(r.formatSeen(line(0.726, 96000, bits: nil)) == [.nextLoaded(format: AudioFormat(sampleRate: 96000))])
        #expect(r.windowExpired(at: at(4)).isEmpty)
    }

    /// 23:53:17: a picked track logged its own line 1.19 s after it started, before Music queued the next.
    @Test func pickedTracksSlowLineStillCounts() {
        let r = TrackFormatResolver()
        _ = r.playerEvent(player(0, .started))
        _ = r.trackChanged(id: "A", name: nil, at: at(0.019), endedNaturally: false)
        #expect(r.formatSeen(line(1.191, 44100, bits: 16)) == [.resolved(trackID: "A", format: cd, via: .fresh)])
        let d = decoder(1.201, 44100, bits: 16)
        #expect(r.formatSeen(d) == [.dropped(d, reason: .duplicate)])
        #expect(r.playerEvent(player(2.834, .nextQueued)).isEmpty)
        #expect(r.pendingNext == nil)
    }

    /// RateMatch's own rewind (Restart mode) is not a restart, and its decoder lines are ignored, but a
    /// preload in that time is kept.
    @Test func ownRewindIsIgnoredButPreloadsAreKept() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.2, 96000))
        r.ignoreLines(through: at(2.5))
        #expect(r.playerEvent(player(1.0, .seek(milliseconds: 0))).isEmpty)
        let own = decoder(1.05, 96000)
        #expect(r.formatSeen(own) == [.dropped(own, reason: .selfInduced)])
        #expect(r.formatSeen(line(1.8, 44100, bits: 16)) == [.nextLoaded(format: cd)])
    }

    /// After a race resolution the window stays open for the picked track's own line, but lines after
    /// Music queued the following track are that track's.
    @Test func linesAfterTheNextIsQueuedBelongToIt() {
        let r = TrackFormatResolver()
        _ = r.playerEvent(player(-0.05, .started))
        _ = r.formatSeen(decoder(-0.1, 44100, bits: 16))
        #expect(r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
            == [.resolved(trackID: "A", format: cd, via: .fresh)])
        _ = r.playerEvent(player(0.28, .nextQueued))
        #expect(r.formatSeen(line(0.45, 96000)) == [.nextLoaded(format: hiRes)])
        #expect(r.currentFormat == cd)
    }

    @Test func pickedTrackOverridesARaceLineThatWasAPreload() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(decoder(0.1, 44100, bits: 16))
        _ = r.playerEvent(player(0.3, .nextQueued))
        _ = r.formatSeen(line(99.8, 96000))                                // A's next, preloaded late
        #expect(r.trackChanged(id: "C", name: nil, at: at(100), endedNaturally: false)
            == [.resolved(trackID: "C", format: hiRes, via: .fresh)])
        let own = AudioFormat(sampleRate: 192_000, bitDepth: 24)
        #expect(r.formatSeen(decoder(100.3, 192_000)) == [.resolved(trackID: "C", format: own, via: .fresh)])
    }

    // MARK: rules

    @Test func naturalChangeUsesThePreloadAtOnce() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.2, 44100, bits: 16))
        #expect(r.currentFormat == cd)
        #expect(r.formatSeen(line(200, 96000)) == [.nextLoaded(format: hiRes)])
        #expect(r.trackChanged(id: "B", name: nil, at: at(230), endedNaturally: true)
            == [.resolved(trackID: "B", format: hiRes, via: .preloaded)])
        #expect(r.windowDeadline == nil)
        #expect(r.pendingNext == nil)
        // The next line is the following track's load, even at the same rate.
        #expect(r.formatSeen(line(231.5, 96000)) == [.nextLoaded(format: hiRes)])
        #expect(r.currentFormat == hiRes)
    }

    @Test func pickedTrackUsesItsFreshLineNotTheStalePreload() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.2, 44100, bits: 16))
        _ = r.formatSeen(line(100, 96000))
        #expect(r.trackChanged(id: "C", name: nil, at: at(120), endedNaturally: false)
            == [.provisional(trackID: "C", format: hiRes)])
        let own = AudioFormat(sampleRate: 192_000, bitDepth: 24)
        #expect(r.formatSeen(line(120.6, 192_000)) == [.resolved(trackID: "C", format: own, via: .fresh)])
        #expect(r.pendingNext == nil)
        #expect(r.windowExpired(at: at(122)).isEmpty)
    }

    @Test func skipWithoutFreshLineFallsBackToThePreload() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.1, 44100, bits: 16))
        _ = r.formatSeen(line(60, 96000))
        #expect(r.trackChanged(id: "B", name: nil, at: at(70), endedNaturally: false)
            == [.provisional(trackID: "B", format: hiRes)])
        #expect(r.windowExpired(at: at(72.0)).isEmpty)                    // too early
        #expect(r.windowExpired(at: at(73.0)) == [.resolved(trackID: "B", format: hiRes, via: .preloaded)])
    }

    @Test func nothingKnownIsUnresolved() {
        let r = TrackFormatResolver()
        #expect(r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false).isEmpty)
        #expect(r.windowExpired(at: at(3)) == [.unresolved(trackID: "A")])
        #expect(r.resolvedByScript(trackID: "A", format: cd) == [.resolved(trackID: "A", format: cd, via: .script)])
        #expect(r.resolvedByScript(trackID: "other", format: cd).isEmpty)
    }

    @Test func secondSourceIsADuplicate() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        #expect(r.formatSeen(decoder(0.20, 96000)) == [.resolved(trackID: "A", format: hiRes, via: .fresh)])
        let dup = line(0.45, 96000)
        #expect(r.formatSeen(dup) == [.dropped(dup, reason: .duplicate)])
        #expect(r.pendingNext == nil)
    }

    @Test func lossyAndRepeatLinesAreIgnored() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        let lossy = line(0.2, 44100, bits: nil, lossless: false)
        #expect(r.formatSeen(lossy) == [.dropped(lossy, reason: .lossy)])
        let again = line(0.3, 96000, kind: .repeatReport)
        #expect(r.formatSeen(again) == [.dropped(again, reason: .repeatReport)])
        #expect(r.currentFormat == nil)
    }

    @Test func decoderLinesDuringPlaybackAreNotPreloads() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.2, 96000))
        let d = decoder(40, 44100)
        #expect(r.formatSeen(d) == [.dropped(d, reason: .decoderDuringPlayback)])
        #expect(r.pendingNext == nil)
    }

    @Test func lateLineCorrectsAGuessWhenTurnedOn() {
        let r = TrackFormatResolver(config: ResolverConfig(freshWindow: 1.0, lateWindow: 3))
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.1, 44100, bits: 16))
        _ = r.formatSeen(line(60, 96000))
        _ = r.trackChanged(id: "C", name: nil, at: at(70), endedNaturally: false)
        _ = r.windowExpired(at: at(71.0))                                 // guessed 96k
        let own = AudioFormat(sampleRate: 192_000, bitDepth: 24)
        #expect(r.formatSeen(line(73, 192_000)) == [.resolved(trackID: "C", format: own, via: .late)])
    }

    @Test func lateCorrectionIsOffByDefault() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.windowExpired(at: at(3.0))
        #expect(r.formatSeen(line(4.5, 96000)) == [.nextLoaded(format: hiRes)])
    }

    @Test func namedLinesMatchByName() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: "First", at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.1, 44100, bits: 16, name: "First"))
        #expect(r.formatSeen(line(5, 96000, name: "Second")) == [.nextLoaded(format: hiRes)])
        // The user picks a third track: the preload names another track, so there is no guess.
        #expect(r.trackChanged(id: "C", name: "Third", at: at(10), endedNaturally: false).isEmpty)
        _ = r.formatSeen(line(30, 96000, name: "Fourth"))
        #expect(r.trackChanged(id: "D", name: "Fourth", at: at(200), endedNaturally: true)
            == [.resolved(trackID: "D", format: hiRes, via: .named)])
    }

    @Test func sameTrackNotificationsChangeNothing() {
        let r = TrackFormatResolver()
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.formatSeen(line(0.1, 96000))
        #expect(r.trackChanged(id: "A", name: nil, at: at(5), endedNaturally: false).isEmpty)
        #expect(r.currentFormat == hiRes)
    }
}

@Suite("Stream player")
struct StreamPlayerTests {
    private let hiRes192 = AudioFormat(sampleRate: 192_000, bitDepth: 24)

    /// A track playing from item "a" at 44.1/16, picked at 0.
    private func playingTrackA() -> TrackFormatResolver {
        let r = TrackFormatResolver()
        _ = r.playerEvent(player(-0.02, .started))
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        _ = r.playerEvent(player(0.18, .currentQueued))
        #expect(r.formatSeen(variant(0.25, "a", 44100, bits: 16)) == [.resolved(trackID: "A", format: cd, via: .stream)])
        return r
    }

    /// 00:05:26.9: a picked 192 kHz track whose Music line came 2.1 s late, after the next track was queued.
    /// RateMatch took 44.1 kHz from AppleScript and called the 192 kHz line the next track's. The stream
    /// player named the track's version 0.28 s after its start.
    @Test func pickedTrackTakesItsStreamVersion() {
        let r = playingTrackA()
        _ = r.playerEvent(player(20.0, .started))
        _ = r.trackChanged(id: "B", name: nil, at: at(20.02), endedNaturally: false)
        _ = r.playerEvent(player(20.2, .currentQueued))
        #expect(r.formatSeen(variant(20.28, "b", 192_000)) == [.resolved(trackID: "B", format: hiRes192, via: .stream)])
        _ = r.playerEvent(player(20.72, .nextQueued))
        #expect(r.formatSeen(variant(20.81, "c", 44100, bits: 16)) == [.nextLoaded(format: cd)])
        // Music's own line for the picked track, late: the stream player has spoken.
        #expect(r.formatSeen(line(22.09, 192_000)).first.map { if case .dropped = $0 { true } else { false } } == true)
        #expect(r.pendingNext?.format == cd)
        #expect(r.formatSeen(playing(22.35, "b", 192_000)) == [.dropped(playing(22.35, "b", 192_000), reason: .confirmed)])
        #expect(r.currentFormat == hiRes192)
    }

    /// 2026-12-05 01:11:03 (a 192 kHz stream): Music started the 192 kHz version, dropped to 48 kHz when the
    /// bandwidth fell, went back up 2 s later, and played the 48 kHz audio it had buffered for 17 s more. The
    /// output stays at 192 kHz instead of switching four times mid-song.
    @Test func streamVersionChangesMidSongDoNotSwitch() {
        let r = playingTrackA()
        _ = r.playerEvent(player(20.0, .started))
        _ = r.trackChanged(id: "B", name: nil, at: at(20.03), endedNaturally: false)
        _ = r.playerEvent(player(20.17, .currentQueued))
        #expect(r.formatSeen(variant(20.82, "b", 192_000)) == [.resolved(trackID: "B", format: hiRes192, via: .stream)])
        let down = variant(22.48, "b", 48000)
        #expect(r.formatSeen(down) == [.dropped(down, reason: .streamChanged)])
        let playing48 = playing(24.11, "b", 48000)
        #expect(r.formatSeen(playing48) == [.dropped(playing48, reason: .streamChanged)])
        let up = variant(24.41, "b", 192_000)
        #expect(r.formatSeen(up) == [.dropped(up, reason: .confirmed)])
        let buffered48 = playing(25.94, "b", 48000)
        #expect(r.formatSeen(buffered48) == [.dropped(buffered48, reason: .streamChanged)])
        let playing192 = playing(41.1, "b", 192_000)
        #expect(r.formatSeen(playing192) == [.dropped(playing192, reason: .confirmed)])
        #expect(r.currentFormat == hiRes192)
    }

    /// A stream that starts on a lower version switches up once, early in the track; later changes do not
    /// switch.
    @Test func streamThatStartsLowSwitchesUpOnlyEarly() {
        let r = playingTrackA()
        _ = r.playerEvent(player(20.0, .started))
        _ = r.trackChanged(id: "B", name: nil, at: at(20.03), endedNaturally: false)
        _ = r.playerEvent(player(20.17, .currentQueued))
        let low = AudioFormat(sampleRate: 48000, bitDepth: 24)
        #expect(r.formatSeen(variant(20.82, "b", 48000)) == [.resolved(trackID: "B", format: low, via: .stream)])
        #expect(r.formatSeen(variant(24.4, "b", 192_000)) == [.resolved(trackID: "B", format: hiRes192, via: .stream)])
        let down = variant(27.0, "b", 48000)
        #expect(r.formatSeen(down) == [.dropped(down, reason: .streamChanged)])
        #expect(r.currentFormat == hiRes192)

        let s = playingTrackA()
        _ = s.playerEvent(player(20.0, .started))
        _ = s.trackChanged(id: "B", name: nil, at: at(20.03), endedNaturally: false)
        _ = s.playerEvent(player(20.17, .currentQueued))
        _ = s.formatSeen(variant(20.82, "b", 48000))
        let lateUp = variant(45.0, "b", 192_000)
        #expect(s.formatSeen(lateUp) == [.dropped(lateUp, reason: .streamChanged)])
        #expect(s.currentFormat == low)
    }

    /// 23:17:23.8: at a natural end the preloaded item reports playing a few ms before Music's notification
    /// (and after it, with the next button).
    @Test(arguments: [false, true])
    func queuedItemThatStartsIsTheNewTrack(notificationFirst: Bool) {
        let r = playingTrackA()
        _ = r.playerEvent(player(1.0, .nextQueued))
        #expect(r.formatSeen(variant(1.08, "n", 96000)) == [.nextLoaded(format: hiRes)])
        if notificationFirst {
            _ = r.playerEvent(player(99.99, .started))
            _ = r.trackChanged(id: "B", name: nil, at: at(100.0), endedNaturally: false)
            #expect(r.formatSeen(playing(100.04, "n", 96000)) == [.resolved(trackID: "B", format: hiRes, via: .stream)])
        } else {
            #expect(r.formatSeen(playing(99.995, "n", 96000)).isEmpty)
            _ = r.playerEvent(player(99.998, .itemEnded))
            _ = r.playerEvent(player(100.003, .started))
            #expect(r.trackChanged(id: "B", name: nil, at: at(100.01), endedNaturally: false)
                == [.resolved(trackID: "B", format: hiRes, via: .stream)])
        }
        #expect(r.currentItem == "n")
        #expect(r.nextItem == nil)
        #expect(r.pendingNext == nil)
    }

    /// 23:20:58: after a pick, Music reports the previous track's item playing for a moment.
    @Test func previousItemAfterAPickIsIgnored() {
        let r = playingTrackA()
        _ = r.playerEvent(player(50.0, .started))
        _ = r.trackChanged(id: "B", name: nil, at: at(50.01), endedNaturally: false)
        let old = playing(50.04, "a", 48000)
        #expect(r.formatSeen(old) == [.dropped(old, reason: .otherItem)])
        _ = r.playerEvent(player(50.22, .currentQueued))
        #expect(r.formatSeen(variant(50.28, "b", 44100, bits: 16)) == [.resolved(trackID: "B", format: cd, via: .stream)])
    }

    /// 23:49:00.9: a picked track starts as AAC, and the stream player switches to lossless 0.3 s later.
    @Test func aacStartThenLossless() {
        let r = playingTrackA()
        _ = r.playerEvent(player(30.0, .started))
        _ = r.trackChanged(id: "B", name: nil, at: at(30.01), endedNaturally: false)
        _ = r.playerEvent(player(30.2, .currentQueued))
        let aac = variant(30.3, "b", 0)
        #expect(r.formatSeen(aac) == [.dropped(aac, reason: .lossy)])
        #expect(r.formatSeen(line(30.47, 44100, bits: nil)) == [.resolved(trackID: "B", format: AudioFormat(sampleRate: 44100), via: .fresh)])
        #expect(r.formatSeen(variant(30.61, "b", 44100)) == [.resolved(trackID: "B", format: cd24, via: .stream)])
        #expect(r.currentFormat == cd24)
    }

    /// The version line came before Music's change notification: it waits for it.
    @Test func versionBeforeTheNotificationWaitsForIt() {
        let r = playingTrackA()
        _ = r.playerEvent(player(40.0, .started))
        _ = r.playerEvent(player(40.2, .currentQueued))
        #expect(r.formatSeen(variant(40.3, "b", 96000)).isEmpty)
        #expect(r.currentFormat == cd)  // still track A's
        #expect(r.trackChanged(id: "B", name: nil, at: at(40.6), endedNaturally: false)
            == [.resolved(trackID: "B", format: hiRes, via: .stream)])
    }

    @Test func itemsThatCannotBePlacedAreIgnored() {
        let r = playingTrackA()
        let stray = variant(10, "x", 48000)  // no queue event before it
        #expect(r.formatSeen(stray) == [.dropped(stray, reason: .unknownItem)])
        // An unknown item that reports playing waits for a change notification; none comes in a moment.
        #expect(r.formatSeen(playing(11, "y", 48000)).isEmpty)
        #expect(r.currentFormat == cd)
        #expect(r.trackChanged(id: "B", name: nil, at: at(15), endedNaturally: false).isEmpty)
        #expect(r.currentFormat == nil)
    }

    /// 00:25:42.3: at a natural end, Music reported the next track's item playing 5 ms before "starting
    /// playback". After a reload RateMatch had not seen that item queued (7 minutes earlier): the change
    /// takes it.
    @Test func unknownItemPlayingJustBeforeTheChangeIsTheNewTracks() {
        let r = TrackFormatResolver()
        _ = r.formatSeen(playing(42.331, "b", 44100, bits: 16))
        _ = r.playerEvent(player(42.333, .itemEnded))
        _ = r.playerEvent(player(42.336, .started))
        #expect(r.trackChanged(id: "B", name: nil, at: at(42.351), endedNaturally: false)
            == [.resolved(trackID: "B", format: cd, via: .stream)])
    }

    /// RateMatch's own rewind makes Music rebuild decoders; the stream player's lines name their item and
    /// still count.
    @Test func streamLinesCountDuringRateMatchsRewind() {
        let r = playingTrackA()
        r.ignoreLines(through: at(2))
        _ = r.playerEvent(player(1.0, .nextQueued))
        #expect(r.formatSeen(variant(1.1, "n", 96000)) == [.nextLoaded(format: hiRes)])
    }

    /// 23:52:05 and 00:05:13: Music started a track from an item it already had (no queue event), and reported
    /// it playing 0.4–0.5 s after it queued the following track. The resolver waits for it.
    @Test func trackStartedFromAnItemMusicHadIsTaken() {
        let r = playingTrackA()
        _ = r.playerEvent(player(13.0, .started))
        _ = r.trackChanged(id: "B", name: nil, at: at(13.03), endedNaturally: false)
        #expect(r.playerEvent(player(13.37, .nextQueued)).isEmpty)  // waits, instead of giving up
        #expect(r.formatSeen(variant(13.58, "n", 48000)) == [.nextLoaded(format: r48)])
        #expect(r.formatSeen(playing(13.83, "u", 44100, bits: 16)) == [.resolved(trackID: "B", format: cd, via: .stream)])
        #expect(r.currentItem == "u")
        #expect(r.pendingNext?.format == r48)
    }

    /// Without streams, Music queueing the next track still ends the wait at once.
    @Test func withoutStreamsTheQueueEndsTheWait() {
        let r = TrackFormatResolver()
        _ = r.playerEvent(player(-0.02, .started))
        _ = r.trackChanged(id: "A", name: nil, at: at(0), endedNaturally: false)
        #expect(r.playerEvent(player(0.4, .nextQueued)) == [.unresolved(trackID: "A")])
    }

    /// A stream preload belongs to the queued item; a picked track without lines of its own does not take it.
    @Test func streamPreloadIsNotGuessedForAPickedTrack() {
        let r = playingTrackA()
        _ = r.playerEvent(player(1.0, .nextQueued))
        _ = r.formatSeen(variant(1.1, "n", 96000))
        #expect(r.trackChanged(id: "B", name: nil, at: at(60), endedNaturally: false)
            == [.provisional(trackID: "B", format: hiRes)])
        #expect(r.windowExpired(at: at(63.1)) == [.unresolved(trackID: "B")])
    }
}

@Suite("Play clock")
struct PlayClockTests {
    /// The notification's store link becomes the song's Apple Music link; a file not from the store has none.
    @Test func appleMusicLink() {
        let song = PlayerInfo(userInfo: ["Name": "Song", "Store URL": "itmss://itunes.com/album?p=295832758&i=295832771"])
        #expect(song.appleMusicLink(storefront: "us") == "https://music.apple.com/us/album/295832758?i=295832771")
        let album = PlayerInfo(userInfo: ["Name": "Song", "Store URL": "itmss://itunes.com/album?p=295832758"])
        #expect(album.appleMusicLink(storefront: "tw") == "https://music.apple.com/tw/album/295832758")
        #expect(PlayerInfo(userInfo: ["Name": "Song"]).appleMusicLink(storefront: "us") == nil)
        let odd = PlayerInfo(userInfo: ["Name": "Song", "Store URL": "itmss://itunes.com/link?n=Song&an=Artist"])
        #expect(odd.appleMusicLink(storefront: "us") == nil)
    }

    @Test func naturalEndAndSkip() {
        var c = PlayClock()
        #expect(c.update(trackID: "A", isPlaying: true, totalTime: 200, at: at(0))
            == PlayClock.Change(previousTrackID: nil, endedNaturally: false))
        #expect(c.update(trackID: "A", isPlaying: false, totalTime: 200, at: at(100)) == nil)  // pause
        #expect(c.update(trackID: "A", isPlaying: true, totalTime: 200, at: at(160)) == nil)   // resume
        // 100 s + 98 s = 198 s of a 200 s track: played to its end.
        #expect(c.update(trackID: "B", isPlaying: true, totalTime: 300, at: at(258))?.endedNaturally == true)
        // Skipped after 30 s.
        #expect(c.update(trackID: "C", isPlaying: true, totalTime: 300, at: at(288))?.endedNaturally == false)
    }

    @Test func restartResetsPlayedTime() {
        var c = PlayClock()
        _ = c.update(trackID: "A", isPlaying: true, totalTime: 10, at: at(0))
        c.restarted(at: at(8), isPlaying: true)
        #expect(c.playedTime(at: at(9)) == 1)
        #expect(c.update(trackID: "B", isPlaying: true, totalTime: 10, at: at(9))?.endedNaturally == false)
    }

    @Test func seekMovesTheClock() {
        var c = PlayClock()
        _ = c.update(trackID: "A", isPlaying: true, totalTime: 240, at: at(0))
        c.seeked(to: 228, at: at(30))                                       // scrubbed near the end
        #expect(c.playedTime(at: at(40)) == 238)
        #expect(c.update(trackID: "B", isPlaying: true, totalTime: 200, at: at(42))?.endedNaturally == true)
    }

    @Test func pausedTrackChangeIsNotNatural() {
        var c = PlayClock()
        _ = c.update(trackID: "A", isPlaying: true, totalTime: 10, at: at(0))
        _ = c.update(trackID: "A", isPlaying: false, totalTime: 10, at: at(9.9))
        #expect(c.update(trackID: "B", isPlaying: false, totalTime: 10, at: at(30))?.endedNaturally == false)
    }
}

@Suite("Rate choice and planning")
struct ChooserTests {
    let usbDac: [Double] = [44100, 48000, 88200, 96000, 176_400, 192_000, 352_800, 384_000]

    @Test func exactFamilyAndNearest() {
        #expect(RateChooser.deviceRate(forTrackRate: 96000, supported: usbDac) == 96000)
        #expect(RateChooser.deviceRate(forTrackRate: 192_000, supported: [44100, 48000, 88200, 96000]) == 96000)
        #expect(RateChooser.deviceRate(forTrackRate: 352_800, supported: [44100, 48000, 88200, 96000, 176_400, 192_000]) == 176_400)
        #expect(RateChooser.deviceRate(forTrackRate: 22050, supported: [44100, 48000]) == 44100)
        #expect(RateChooser.deviceRate(forTrackRate: 44100, supported: [48000, 96000]) == 48000)
        #expect(RateChooser.deviceRate(forTrackRate: 44100, supported: []) == nil)
    }

    @Test func bestFormatPrefersMostBitsAndInteger() {
        let formats = [
            DeviceFormat(minRate: 44100, maxRate: 44100, bitsPerChannel: 16, channels: 2),
            DeviceFormat(minRate: 44100, maxRate: 44100, bitsPerChannel: 24, channels: 2),
            DeviceFormat(minRate: 96000, maxRate: 96000, bitsPerChannel: 32, channels: 2),
            DeviceFormat(minRate: 44100, maxRate: 44100, bitsPerChannel: 24, channels: 2, isFloat: true),
            DeviceFormat(minRate: 44100, maxRate: 44100, bitsPerChannel: 32, channels: 2, isMixable: false),
            DeviceFormat(minRate: 44100, maxRate: 44100, bitsPerChannel: 32, channels: 8),
        ]
        let best = RateChooser.bestFormat(at: 44100, among: formats, channels: 2)
        #expect(best == DeviceFormat(minRate: 44100, maxRate: 44100, bitsPerChannel: 24, channels: 2))
        #expect(RateChooser.bestFormat(at: 96000, among: formats, channels: 2)?.bitsPerChannel == 32)
        #expect(RateChooser.bestFormat(at: 48000, among: formats, channels: 2) == nil)
    }

    @Test func chosenBitDepth() {
        let formats = [
            DeviceFormat(minRate: 44100, maxRate: 192_000, bitsPerChannel: 16, channels: 2),
            DeviceFormat(minRate: 44100, maxRate: 192_000, bitsPerChannel: 24, channels: 2),
            DeviceFormat(minRate: 44100, maxRate: 384_000, bitsPerChannel: 32, channels: 2),
            DeviceFormat(minRate: 44100, maxRate: 384_000, bitsPerChannel: 32, channels: 2, isFloat: true),
        ]
        #expect(RateChooser.format(at: 96000, bits: 24, among: formats, channels: 2)?.bitsPerChannel == 24)
        #expect(RateChooser.format(at: 96000, bits: nil, among: formats, channels: 2)
            == DeviceFormat(minRate: 44100, maxRate: 384_000, bitsPerChannel: 32, channels: 2))
        // 24-bit is not offered at 384 kHz: the most bits there.
        #expect(RateChooser.format(at: 384_000, bits: 24, among: formats, channels: 2)?.bitsPerChannel == 32)
        #expect(RateChooser.bitDepths(at: 96000, among: formats, channels: 2).map(\.label) == ["32-bit", "24-bit", "16-bit"])
        let speakers = [DeviceFormat(minRate: 48000, maxRate: 48000, bitsPerChannel: 32, channels: 2, isFloat: true)]
        #expect(RateChooser.bitDepths(at: 48000, among: speakers, channels: 2).map(\.label) == ["32-bit float"])
    }

    @Test func matchingTheTracksBitDepth() {
        // A DAC that offers only 16- and 32-bit (24-bit tracks travel in 32 bits).
        let dac = [DeviceFormat(minRate: 44100, maxRate: 768_000, bitsPerChannel: 32, channels: 2),
                   DeviceFormat(minRate: 44100, maxRate: 768_000, bitsPerChannel: 16, channels: 2)]
        func bits(_ setting: BitDepthSetting, _ track: Int?, _ formats: [DeviceFormat] = dac) -> Int? {
            RateChooser.bits(for: setting, trackBits: track, at: 96000, among: formats, channels: 2)
        }
        #expect(bits(.matchTrack, 16) == 16)
        #expect(bits(.matchTrack, 24) == 32)
        #expect(bits(.matchTrack, nil) == nil)  // unknown: the most it offers
        #expect(bits(.matchTrack, 24, dac + [DeviceFormat(minRate: 44100, maxRate: 192_000, bitsPerChannel: 24, channels: 2)]) == 24)
        #expect(bits(.highest, 16) == nil)
        #expect(bits(.fixed(16), 24) == 16)
        #expect(BitDepthSetting(stored: nil) == .highest)
        #expect(BitDepthSetting(stored: 0) == .matchTrack)
        #expect(BitDepthSetting(stored: 24) == .fixed(24))
        #expect(BitDepthSetting.matchTrack.stored == 0)
    }

    @Test func depthAloneNeedsASwitchOnlyWhenMatching() {
        #expect(SwitchPlanner.plan(mode: .restart, isPlaying: true, canRewind: true, deviceRate: 44100,
                                   targetRate: 44100, deviceBits: 32, targetBits: 16)
            == .pauseAndSwitch(rate: 44100, then: .restartTrack))
        #expect(SwitchPlanner.plan(mode: .restart, isPlaying: true, canRewind: true, deviceRate: 44100,
                                   targetRate: 44100, deviceBits: 16, targetBits: 16) == .none)
        #expect(SwitchPlanner.plan(mode: .restart, isPlaying: true, canRewind: true, deviceRate: 44100,
                                   targetRate: 44100, deviceBits: 32, targetBits: nil) == .none)
        #expect(SwitchPlanner.shouldPauseEarly(mode: .resume, isPlaying: true, deviceRate: 44100,
                                               provisionalTargetRate: 44100, deviceBits: 32, targetBits: 16))
    }

    @Test func planPerMode() {
        func plan(_ mode: SwitchMode, playing: Bool = true, rewind: Bool = true, device: Double = 44100,
                  target: Double = 96000) -> SwitchAction {
            SwitchPlanner.plan(mode: mode, isPlaying: playing, canRewind: rewind, deviceRate: device, targetRate: target)
        }
        #expect(plan(.restart) == .pauseAndSwitch(rate: 96000, then: .restartTrack))
        #expect(plan(.restart, rewind: false) == .pauseAndSwitch(rate: 96000, then: .resumeTrack))
        #expect(plan(.resume) == .pauseAndSwitch(rate: 96000, then: .resumeTrack))
        #expect(plan(.immediate) == .switchOnly(rate: 96000))
        #expect(plan(.restart, playing: false) == .switchOnly(rate: 96000))
        #expect(plan(.restart, device: 96000) == .none)
    }

    @Test func earlyPause() {
        #expect(SwitchPlanner.shouldPauseEarly(mode: .restart, isPlaying: true, deviceRate: 44100, provisionalTargetRate: 96000))
        #expect(!SwitchPlanner.shouldPauseEarly(mode: .immediate, isPlaying: true, deviceRate: 44100, provisionalTargetRate: 96000))
        #expect(!SwitchPlanner.shouldPauseEarly(mode: .resume, isPlaying: true, deviceRate: 96000, provisionalTargetRate: 96000))
        #expect(!SwitchPlanner.shouldPauseEarly(mode: .resume, isPlaying: false, deviceRate: 44100, provisionalTargetRate: 96000))
        #expect(!SwitchPlanner.shouldPauseEarly(mode: .resume, isPlaying: true, deviceRate: 44100, provisionalTargetRate: nil))
        #expect(SwitchPlanner.afterEarlyPause(mode: .restart, canRewind: true) == .restartTrack)
        #expect(SwitchPlanner.afterEarlyPause(mode: .restart, canRewind: false) == .resumeTrack)
        #expect(SwitchPlanner.afterEarlyPause(mode: .resume, canRewind: true) == .resumeTrack)
    }
}
