import Foundation
@testable import RateMatchCore
import Testing

private let origin = Date(timeIntervalSinceReferenceDate: 790_000_000)
private func at(_ seconds: Double) -> Date { origin.addingTimeInterval(seconds) }

private func player(_ seconds: Double, _ event: PlayerEvent) -> HistoryReplay.Entry {
    .player(PlayerLogEvent(date: at(seconds), event: event))
}

private func variant(_ seconds: Double, _ item: String, _ rate: Double, bits: Int = 24) -> HistoryReplay.Entry {
    .format(FormatEvent(date: at(seconds), format: AudioFormat(sampleRate: rate, bitDepth: bits), isLossless: true,
                        source: .stream, kind: .streamVariant, item: item))
}

private let cd = AudioFormat(sampleRate: 44100, bitDepth: 16)
private let hiRes = AudioFormat(sampleRate: 96000, bitDepth: 24)
private let hiRes192 = AudioFormat(sampleRate: 192_000, bitDepth: 24)

@Suite("History replay")
struct HistoryReplayTests {
    /// Two picked tracks, then Music queues the next one: the last to start is the current track, with its
    /// version, and the queued track's version is the next.
    @Test func lastStartIsTheCurrentTrack() {
        let entries = [
            player(0, .started), player(0.2, .currentQueued), variant(0.5, "a", 44100, bits: 16),
            player(30, .started), player(30.2, .currentQueued), variant(30.6, "b", 96000),
            player(33, .nextQueued), variant(33.4, "c", 192_000),
        ]
        let r = TrackFormatResolver()
        let result = HistoryReplay.replay(entries.reversed(), into: r, trackID: "B", name: "Song", now: at(60))
        #expect(result.trackStart == at(30))
        #expect(result.lastEntry == at(33.4))
        #expect(r.currentTrackID == "B")
        #expect(r.currentFormat == hiRes && r.currentResolution == .stream)
        #expect(r.pendingNext?.format == hiRes192)
        #expect(result.outputs == [.resolved(trackID: "B", format: hiRes, via: .stream), .nextLoaded(format: hiRes192)])
    }

    /// Read back just after the track started: the window stays open for the live lines.
    @Test func windowStillOpenIsLeftOpen() {
        let r = TrackFormatResolver()
        let result = HistoryReplay.replay([player(0, .started), player(0.2, .currentQueued)], into: r, trackID: "B",
                                          name: nil, now: at(1))
        #expect(result.outputs.isEmpty)
        #expect(r.windowDeadline != nil && r.currentFormat == nil)
    }

    /// No format line in the window: the app then asks Music for a file's rate.
    @Test func noLineLeavesTheTrackUnresolved() {
        let r = TrackFormatResolver()
        let result = HistoryReplay.replay([player(0, .started)], into: r, trackID: "B", name: nil, now: at(20))
        #expect(result.outputs == [.unresolved(trackID: "B")])
    }

    /// No start in the log read back: no current track.
    @Test func noStartLeavesNoTrack() {
        let r = TrackFormatResolver()
        let result = HistoryReplay.replay([variant(1, "a", 44100, bits: 16)], into: r, trackID: "B", name: nil,
                                          now: at(20))
        #expect(result.trackStart == nil && result.outputs.isEmpty)
        #expect(r.currentTrackID == nil)
        r.adoptTrack(id: "B", name: nil)
        #expect(r.resolvedByScript(trackID: "B", format: cd) == [.resolved(trackID: "B", format: cd, via: .script)])
    }
}
