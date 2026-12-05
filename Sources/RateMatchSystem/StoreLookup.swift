import Foundation
import RateMatchCore

/// Looks a song up in Apple's iTunes Search API (title and artist sent, no account) for its Apple Music link.
public enum StoreLookup {
    public static func link(name: String, artist: String, album: String, duration: Double?,
                            storefront: String) async -> String? {
        guard let url = StoreSearch.request(name: name, artist: artist, storefront: storefront) else { return nil }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 6)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let results = try? JSONDecoder().decode(StoreSearch.Response.self, from: data).results,
              let song = StoreSearch.best(results, name: name, artist: artist, album: album, duration: duration)
        else { return nil }
        return StoreSearch.link(for: song, storefront: storefront)
    }
}
