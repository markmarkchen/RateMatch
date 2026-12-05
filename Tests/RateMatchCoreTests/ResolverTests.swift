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

@Suite("Play clock")
struct PlayClockTests {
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
