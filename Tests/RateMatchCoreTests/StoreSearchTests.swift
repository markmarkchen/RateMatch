import Foundation
@testable import RateMatchCore
import Testing

@Suite("Apple Music link lookup")
struct StoreSearchTests {
    private func song(_ name: String, _ artist: String, _ album: String, seconds: Double, id: Int) -> StoreSearch.Song {
        StoreSearch.Song(trackName: name, artistName: artist, collectionName: album, trackTimeMillis: seconds * 1000,
                         trackId: id, collectionId: id * 10)
    }

    /// The same title and artist; the same album wins over another release, then the closest length.
    @Test func picksTheSongOnItsAlbum() {
        let results = [
            song("Clair de lune (Piano)", "Pianist", "Re-Works", seconds: 279, id: 1),
            song("Clair de lune", "Pianist", "Best of", seconds: 300, id: 2),
            song("Clair de lune", "Pianist", "Piano Works", seconds: 301, id: 3),
            song("Clair de lune", "Other Pianist", "Piano Works", seconds: 300, id: 4),
        ]
        let best = StoreSearch.best(results, name: "Clair de Lune", artist: "Pianist", album: "Piano Works",
                                    duration: 300)
        #expect(best?.trackId == 3)
        #expect(StoreSearch.link(for: best!, storefront: "us") == "https://music.apple.com/us/album/30?i=3")
        let closest = StoreSearch.best(Array(results[1...2]), name: "Clair de lune", artist: "Pianist",
                                       album: "Live", duration: 299)
        #expect(closest?.trackId == 2)
    }

    /// No result with the title, and none of the same length: no link, rather than a wrong one.
    @Test func noTitleMatchGivesNothing() {
        let results = [song("Clair de lune (Piano)", "Pianist", "Re-Works", seconds: 279, id: 1)]
        #expect(StoreSearch.best(results, name: "Clair de lune", artist: "Pianist", album: "", duration: nil) == nil)
        #expect(StoreSearch.best(results, name: "Clair de lune", artist: "Pianist", album: "", duration: 301) == nil)
    }

    /// 02:03: the Taiwan store names Music's "Wandering" by Samingad 流浪記 by 紀曉君; its length matches to the
    /// millisecond.
    @Test func storeInAnotherLanguageMatchesByLength() {
        let results = [song("流浪記", "紀曉君", "野火春風", seconds: 358.96, id: 153_149_542)]
        let best = StoreSearch.best(results, name: "Wandering", artist: "Samingad", album: "Wild Fire, Spring Wind",
                                    duration: 358.959999)
        #expect(best?.trackId == 153_149_542)
        #expect(StoreSearch.best(results, name: "Wandering", artist: "Samingad", album: "", duration: 358.5) == nil)
    }

    /// Results that are not songs are skipped; a title's `&` and `+` stay in the search term.
    @Test func decodesSongsAndEscapesTheTerm() throws {
        let json = """
            {"resultCount": 2, "results": [
              {"wrapperType": "artist", "artistName": "Pianist"},
              {"wrapperType": "track", "kind": "song", "trackName": "A & B", "artistName": "Pianist",
               "collectionName": "Album", "trackTimeMillis": 205311, "trackId": 12, "collectionId": 34}
            ]}
            """
        let results = try JSONDecoder().decode(StoreSearch.Response.self, from: Data(json.utf8)).results
        #expect(results == [StoreSearch.Song(trackName: "A & B", artistName: "Pianist", collectionName: "Album",
                                             trackTimeMillis: 205_311, trackId: 12, collectionId: 34)])
        let url = StoreSearch.request(name: "A & B+C", artist: "Pianist", storefront: "us")
        let term = URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "term" }
        #expect(term?.value == "A & B+C Pianist")
        #expect(url!.absoluteString.contains("A%20%26%20B%2BC%20Pianist"))
    }
}
