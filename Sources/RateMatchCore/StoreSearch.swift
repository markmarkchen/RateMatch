import Foundation

/// Finds a song's Apple Music link in the iTunes Search API's results, when Music's change notification (which
/// carries the link) has not come since RateMatch started. A result counts when its title and artist match, or,
/// when none does, when its length matches to the hundredth of a second: the store names a song in its country's
/// language (the Taiwan store says 流浪記 for Music's "Wandering"), while its IDs are the same everywhere.
public enum StoreSearch {
    /// One result of `https://itunes.apple.com/search?entity=song`.
    public struct Song: Decodable, Equatable, Sendable {
        public var trackName: String
        public var artistName: String
        public var collectionName: String?
        public var trackTimeMillis: Double?
        public var trackId: Int
        public var collectionId: Int

        public init(trackName: String, artistName: String, collectionName: String?, trackTimeMillis: Double?,
                    trackId: Int, collectionId: Int) {
            self.trackName = trackName
            self.artistName = artistName
            self.collectionName = collectionName
            self.trackTimeMillis = trackTimeMillis
            self.trackId = trackId
            self.collectionId = collectionId
        }
    }

    /// The results that are songs; others are skipped.
    public struct Response: Decodable, Sendable {
        public var results: [Song]

        private enum Keys: String, CodingKey { case results }
        private struct Skip: Decodable { init(from decoder: Decoder) throws {} }

        public init(from decoder: Decoder) throws {
            var list = try decoder.container(keyedBy: Keys.self).nestedUnkeyedContainer(forKey: .results)
            var songs: [Song] = []
            while !list.isAtEnd {
                if let song = try? list.decode(Song.self) { songs.append(song) } else { _ = try list.decode(Skip.self) }
            }
            results = songs
        }
    }

    /// The search request for a song in the `storefront` country.
    public static func request(name: String, artist: String, storefront: String) -> URL? {
        // `&`, `=` and `+` in a title would end or change the value: escape them too.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?/")
        func value(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        var parts = URLComponents(string: "https://itunes.apple.com/search")
        parts?.percentEncodedQueryItems = [
            URLQueryItem(name: "term", value: value("\(name) \(artist)")),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "25"),
            URLQueryItem(name: "country", value: value(storefront)),
        ]
        return parts?.url
    }

    /// The result that is the song: the same title and artist; then the same album, the exact artist, and the
    /// closest length. With no such result, the first one (the search's best) of the same length.
    public static func best(_ songs: [Song], name: String, artist: String, album: String,
                            duration: Double?) -> Song? {
        let title = fold(name), who = fold(artist), record = fold(album)
        let candidates = songs.filter { song in
            let a = fold(song.artistName)
            return fold(song.trackName) == title && (a == who || a.contains(who) || who.contains(a))
        }
        if candidates.isEmpty, let duration {
            return songs.first { song in song.trackTimeMillis.map { abs($0 / 1000 - duration) < 0.05 } ?? false }
        }
        func score(_ song: Song) -> Double {
            var s = 0.0
            if let c = song.collectionName, fold(c) == record { s += 2 }
            if fold(song.artistName) == who { s += 1 }  // over a name that only contains it ("feat." credits)
            if let d = duration, let ms = song.trackTimeMillis { s -= min(1, abs(ms / 1000 - d) / 10) }
            return s
        }
        return candidates.max { score($0) < score($1) }
    }

    public static func link(for song: Song, storefront: String) -> String {
        "https://music.apple.com/\(storefront)/album/\(song.collectionId)?i=\(song.trackId)"
    }

    /// Case, accents and surrounding spaces do not count.
    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespaces)
    }
}
