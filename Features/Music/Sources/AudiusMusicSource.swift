import Foundation
import UntitledCore

struct MusicTrack: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let duration: Int
    let permalink: String?

    var sourcePage: URL? {
        guard let permalink, permalink.hasPrefix("/"), !permalink.hasPrefix("//") else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "audius.co"
        components.path = permalink
        return components.url
    }
}

enum AudiusMusicSource {
    static let homePage = URL(string: "https://audius.co")!
    static let resultLimit = 30
    static let queryLimit = 100
    private static let responseLimit = 1_048_576

    static func search(_ query: String) async throws -> [MusicTrack] {
        var request = URLRequest(url: searchURL(query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Untitled/\(HostInfo.version)", forHTTPHeaderField: "User-Agent")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            if (response as? HTTPURLResponse)?.statusCode == 429 {
                throw PluginError.network("Audius 搜索过于频繁，请稍后重试。")
            }
            throw PluginError.network("Audius 目前无法提供搜索结果，请稍后重试。")
        }
        guard response.expectedContentLength <= responseLimit else { throw invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < responseLimit else { throw invalidResponse }
            data.append(byte)
        }
        return try decodeTracks(data)
    }

    static func searchURL(_ query: String) -> URL {
        endpoint("/v1/tracks/search", query: [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "limit", value: String(resultLimit)),
        ])
    }

    static func streamURL(for track: MusicTrack) -> URL? {
        guard validID(track.id) else { return nil }
        return endpoint("/v1/tracks/\(track.id)/stream")
    }

    static func decodeTracks(_ data: Data) throws -> [MusicTrack] {
        let response = try JSONDecoder().decode(SearchResponse.self, from: data)
        var seen: Set<String> = []
        return response.data.prefix(resultLimit).compactMap { hit in
            guard let track = hit.track,
                  track.isStreamGated == false, track.isAvailable == true, track.isUnlisted != true,
                  validID(track.id), seen.insert(track.id).inserted else { return nil }
            let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return MusicTrack(
                id: track.id,
                title: String(title.prefix(160)),
                artist: String(track.user.name.prefix(120)),
                duration: max(0, track.duration),
                permalink: track.permalink.flatMap { $0.utf8.count <= 512 ? $0 : nil }
            )
        }
    }

    private static var invalidResponse: PluginError { .network("Audius 返回的数据过大，请换个关键词。") }

    private static func validID(_ id: String) -> Bool {
        (1...32).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    private static func endpoint(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.audius.co"
        components.path = path
        components.queryItems = query + [URLQueryItem(name: "app_name", value: "Untitled")]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    private struct SearchResponse: Decodable {
        let data: [Hit]
    }

    private struct Hit: Decodable {
        let track: Track?

        init(from decoder: any Decoder) { track = try? Track(from: decoder) }
    }

    private struct Track: Decodable {
        struct User: Decodable { let name: String }

        let id: String
        let title: String
        let duration: Int
        let user: User
        let permalink: String?
        let isStreamGated: Bool?
        let isAvailable: Bool?
        let isUnlisted: Bool?

        enum CodingKeys: String, CodingKey {
            case id, title, duration, user, permalink
            case isStreamGated = "is_stream_gated"
            case isAvailable = "is_available"
            case isUnlisted = "is_unlisted"
        }
    }
}
