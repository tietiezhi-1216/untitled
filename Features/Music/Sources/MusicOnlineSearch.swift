import Foundation

enum MusicOnlineSearch {
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    static func searchSongs(_ query: String, scope: MusicSearchScope, limitPerPlatform: Int = 25) async -> [MusicTrack] {
        let platforms = scope.platforms
        let perPlatform = platforms.count > 1 ? min(limitPerPlatform, 15) : limitPerPlatform
        let buckets = await withTaskGroup(of: (Int, [MusicTrack]).self, returning: [[MusicTrack]].self) { group in
            for (index, platform) in platforms.enumerated() {
                group.addTask {
                    let tracks = await searchPlatform(query, platform: platform, limit: perPlatform)
                    return (index, tracks)
                }
            }
            var ordered = Array(repeating: [MusicTrack](), count: platforms.count)
            for await (index, tracks) in group {
                ordered[index] = tracks
            }
            return ordered
        }
        if buckets.count == 1 { return MusicCatalog.uniqueTracks(buckets[0]) }
        // Interleave results across platforms so aggregate search surfaces every platform evenly.
        var merged: [MusicTrack] = []
        let maxCount = buckets.map(\.count).max() ?? 0
        for row in 0..<maxCount {
            for bucket in buckets where row < bucket.count {
                merged.append(bucket[row])
            }
        }
        return Array(MusicCatalog.uniqueTracks(merged).prefix(100))
    }

    static func searchPlatform(_ query: String, platform: MusicPlatform, limit: Int = 20, timeout: TimeInterval = 8) async -> [MusicTrack] {
        guard !Task.isCancelled else { return [] }
        switch platform {
        case .wy: return await searchNetease(query, limit: limit, timeout: timeout)
        case .kw: return await searchKuwo(query, limit: limit, timeout: timeout)
        case .kg: return await searchKugou(query, limit: limit, timeout: timeout)
        case .tx: return await searchQQ(query, limit: limit, timeout: timeout)
        case .mg: return await searchMigu(query, limit: limit, timeout: timeout)
        }
    }

    /// Per-platform cross-platform fallback lookup (`findMusic` in LX Music): returns the closest matching
    /// track on a single platform without waiting on sibling search endpoints.
    static func bestAlternative(for track: MusicTrack, on platform: MusicPlatform, timeout: TimeInterval = 3.5) async -> MusicTrack? {
        guard platform.rawValue != track.platform else { return nil }
        let searchTerms = cleanTitle(track.title) + (track.artist.isEmpty ? "" : " " + primaryArtist(track.artist))
        let candidates = await searchPlatform(searchTerms, platform: platform, limit: 8, timeout: timeout)
        guard !Task.isCancelled else { return nil }
        return candidates
            .compactMap { candidate -> (MusicTrack, Int)? in
                let score = matchScore(reference: track, candidate: candidate)
                return score >= 45 ? (candidate, score) : nil
            }
            .max { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                return abs(lhs.0.duration - track.duration) > abs(rhs.0.duration - track.duration)
            }?
            .0
    }

    static func fetchToplists() async -> [MusicPlaylist] {
        guard let url = URL(string: "https://music.163.com/api/toplist"),
              let root = await fetchJSON(url, headers: ["Referer": "https://music.163.com/"], timeout: 8),
              let list = root["list"] as? [[String: Any]] else { return [] }
        return Array(list.prefix(4)).compactMap { item in
            guard let id = (item["id"] as? NSNumber)?.intValue,
                  let name = MusicCatalog.trimmed(item["name"] as? String) else { return nil }
            let trackCount = (item["trackCount"] as? NSNumber)?.intValue
            let playCount = (item["playCount"] as? NSNumber)?.intValue
            let subtitle = MusicCatalog.trimmed(item["updateFrequency"] as? String)
            return MusicPlaylist(id: "online:\(id)", name: name, tracks: [],
                                 trackCount: trackCount, playCount: playCount, subtitle: subtitle)
        }
    }

    static func fetchRecommendedPlaylists(category: MusicPlaylistCategory) async -> [MusicPlaylist] {
        let items: [[String: Any]]
        if category == .recommended {
            guard var components = URLComponents(string: "https://music.163.com/api/personalized/playlist") else { return [] }
            components.queryItems = [URLQueryItem(name: "limit", value: "18")]
            guard let url = components.url,
                  let root = await fetchJSON(url, headers: ["Referer": "https://music.163.com/"], timeout: 8),
                  let result = root["result"] as? [[String: Any]] else { return [] }
            items = result
        } else {
            guard var components = URLComponents(string: "https://music.163.com/api/playlist/list") else { return [] }
            components.queryItems = [
                URLQueryItem(name: "cat", value: category.rawValue),
                URLQueryItem(name: "order", value: "hot"),
                URLQueryItem(name: "limit", value: "24"),
                URLQueryItem(name: "offset", value: "0"),
            ]
            guard let url = components.url,
                  let root = await fetchJSON(url, headers: ["Referer": "https://music.163.com/"], timeout: 8),
                  let playlists = root["playlists"] as? [[String: Any]] else { return [] }
            items = playlists
        }
        var seen: Set<String> = []
        return items.compactMap { item in
            guard let id = (item["id"] as? NSNumber)?.intValue,
                  let name = MusicCatalog.trimmed(item["name"] as? String) else { return nil }
            let playlistID = "online:\(id)"
            guard seen.insert(playlistID).inserted else { return nil }
            let trackCount = (item["trackCount"] as? NSNumber)?.intValue
            let playCount = (item["playCount"] as? NSNumber)?.intValue
            let tags = (item["tags"] as? [String] ?? []).compactMap(MusicCatalog.trimmed).prefix(2)
            let subtitle: String?
            if !tags.isEmpty {
                subtitle = tags.joined(separator: " · ")
            } else if let copywriter = MusicCatalog.trimmed(item["copywriter"] as? String) {
                subtitle = copywriter
            } else {
                subtitle = nil
            }
            return MusicPlaylist(id: playlistID, name: name, tracks: [],
                                 trackCount: trackCount, playCount: playCount, subtitle: subtitle)
        }
    }

    static func searchPlaylists(_ query: String) async -> [MusicPlaylist] {
        guard let playlists = await neteaseCloudsearch(query, type: "1000", limit: 30)["playlists"] as? [[String: Any]] else {
            return []
        }
        return playlists.compactMap { item in
            guard let id = (item["id"] as? NSNumber)?.intValue,
                  let name = MusicCatalog.trimmed(item["name"] as? String) else { return nil }
            let trackCount = (item["trackCount"] as? NSNumber)?.intValue
            let playCount = (item["playCount"] as? NSNumber)?.intValue
            let creator = (item["creator"] as? [String: Any])?["nickname"] as? String
            return MusicPlaylist(id: "online:\(id)", name: name, tracks: [],
                                 trackCount: trackCount, playCount: playCount,
                                 subtitle: MusicCatalog.trimmed(creator))
        }
    }

    static func loadPlaylist(_ item: MusicPlaylist) async -> MusicPlaylist {
        guard item.id.hasPrefix("online:") else { return item }
        let identifier = String(item.id.dropFirst(7))
        guard var components = URLComponents(string: "https://music.163.com/api/v6/playlist/detail") else { return item }
        components.queryItems = [URLQueryItem(name: "id", value: identifier), URLQueryItem(name: "n", value: "200")]
        guard let url = components.url,
              let root = await fetchJSON(url, headers: ["Referer": "https://music.163.com/"]),
              let playlist = root["playlist"] as? [String: Any] else { return item }
        var songs = playlist["tracks"] as? [[String: Any]] ?? []
        let order = (playlist["trackIds"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? Int }
        let known = Set(songs.compactMap { $0["id"] as? Int })
        let missing = Array(order.prefix(200).filter { !known.contains($0) })
        // Fetch missing track details in chunks of 100.
        for offset in stride(from: 0, to: missing.count, by: 100) {
            guard !Task.isCancelled else { break }
            let chunk = missing[offset..<min(offset + 100, missing.count)]
            guard var detail = URLComponents(string: "https://music.163.com/api/v3/song/detail") else { continue }
            let query = chunk.map { "{\"id\":\($0)}" }.joined(separator: ",")
            detail.queryItems = [URLQueryItem(name: "c", value: "[\(query)]")]
            if let detailURL = detail.url,
               let extraRoot = await fetchJSON(detailURL, headers: ["Referer": "https://music.163.com/"]),
               let extra = extraRoot["songs"] as? [[String: Any]] {
                songs.append(contentsOf: extra)
            }
        }
        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        let tracks = MusicCatalog.uniqueTracks(songs.compactMap(makeNeteaseTrack)).sorted { a, b in
            guard let ai = Int(a.id.replacingOccurrences(of: "wy:", with: "")),
                  let bi = Int(b.id.replacingOccurrences(of: "wy:", with: "")) else { return false }
            return (position[ai] ?? Int.max) < (position[bi] ?? Int.max)
        }
        let count = (playlist["trackCount"] as? NSNumber)?.intValue ?? item.trackCount ?? tracks.count
        let playCount = (playlist["playCount"] as? NSNumber)?.intValue ?? item.playCount
        return MusicPlaylist(id: item.id, name: item.name, tracks: tracks,
                             trackCount: count, playCount: playCount, subtitle: item.subtitle)
    }

    // MARK: - Platform search implementations

    private static func neteaseCloudsearch(_ text: String, type: String, limit: Int, timeout: TimeInterval = 8) async -> [String: Any] {
        guard var components = URLComponents(string: "https://music.163.com/api/cloudsearch/pc") else { return [:] }
        components.queryItems = [
            URLQueryItem(name: "s", value: text),
            URLQueryItem(name: "type", value: type),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: "0"),
        ]
        guard let url = components.url,
              let root = await fetchJSON(url, headers: ["Referer": "https://music.163.com/"], timeout: timeout),
              let result = root["result"] as? [String: Any] else { return [:] }
        return result
    }

    private static func searchNetease(_ query: String, limit: Int, timeout: TimeInterval) async -> [MusicTrack] {
        guard let songs = await neteaseCloudsearch(query, type: "1", limit: limit, timeout: timeout)["songs"] as? [[String: Any]] else {
            return []
        }
        return songs.compactMap(makeNeteaseTrack)
    }

    private static func makeNeteaseTrack(_ song: [String: Any]) -> MusicTrack? {
        guard let id = song["id"] as? Int, let name = song["name"] as? String, !name.isEmpty else { return nil }
        let artists = (song["ar"] as? [[String: Any]] ?? song["artists"] as? [[String: Any]] ?? [])
            .compactMap { $0["name"] as? String }
        let artist = artists.joined(separator: " / ")
        let duration = ((song["dt"] as? Int) ?? 0) / 1000
        let album = song["al"] as? [String: Any] ?? [:]
        let albumName = album["name"] as? String ?? ""
        let albumId = String((album["id"] as? Int) ?? 0)
        let picUrl = album["picUrl"] as? String ?? ""
        let interval = MusicCatalog.formatInterval(duration)
        let qualityTypes: [[String: Any]] = [["type": "128k"], ["type": "320k"], ["type": "flac"]]
        let qualityMap: [String: [String: Any]] = ["128k": [:], "320k": [:], "flac": [:]]
        let info: [String: Any] = [
            "songmid": String(id),
            "songId": String(id),
            "name": name,
            "singer": artist,
            "source": "wy",
            "albumName": albumName,
            "albumId": albumId,
            "interval": interval,
            "img": picUrl,
            "types": qualityTypes,
            "_types": qualityMap,
            "typeUrl": [String: String](),
            "meta": [
                "songId": String(id),
                "albumName": albumName,
                "picUrl": picUrl,
                "qualitys": qualityTypes,
                "_qualitys": qualityMap,
            ],
        ]
        guard let encoded = encodeInfo(info) else { return nil }
        return MusicTrack(id: "wy:\(id)", title: name, artist: artist, duration: duration,
                          platform: "wy", musicInfo: encoded)
    }

    private static func searchKuwo(_ query: String, limit: Int, timeout: TimeInterval) async -> [MusicTrack] {
        guard var components = URLComponents(string: "https://search.kuwo.cn/r.s") else { return [] }
        components.queryItems = [
            URLQueryItem(name: "client", value: "kt"),
            URLQueryItem(name: "all", value: query),
            URLQueryItem(name: "pn", value: "0"),
            URLQueryItem(name: "rn", value: String(limit)),
            URLQueryItem(name: "uid", value: "794762570"),
            URLQueryItem(name: "ver", value: "kwplayer_ar_9.2.2.1"),
            URLQueryItem(name: "vipver", value: "1"),
            URLQueryItem(name: "show_copyright_off", value: "1"),
            URLQueryItem(name: "newver", value: "1"),
            URLQueryItem(name: "ft", value: "music"),
            URLQueryItem(name: "cluster", value: "0"),
            URLQueryItem(name: "strategy", value: "2012"),
            URLQueryItem(name: "encoding", value: "utf8"),
            URLQueryItem(name: "rformat", value: "json"),
            URLQueryItem(name: "vermerge", value: "1"),
            URLQueryItem(name: "mobi", value: "1"),
            URLQueryItem(name: "issubtitle", value: "1"),
        ]
        guard let url = components.url,
              let root = await fetchJSON(url, timeout: timeout),
              let list = root["abslist"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let rawID = item["MUSICRID"] as? String else { return nil }
            let songmid = rawID.replacingOccurrences(of: "MUSIC_", with: "")
            guard !songmid.isEmpty, let rawName = item["NAME"] as? String else { return nil }
            let name = decodeHTML(rawName)
            guard !name.isEmpty else { return nil }
            let artist = decodeHTML(item["ARTIST"] as? String ?? "").replacingOccurrences(of: "&", with: " / ")
            let albumName = decodeHTML(item["ALBUM"] as? String ?? "")
            let albumId = item["ALBUMID"] as? String ?? ""
            let duration = Int(item["DURATION"] as? String ?? "") ?? (item["DURATION"] as? Int ?? 0)
            let shortPic = item["web_albumpic_short"] as? String ?? ""
            let img = shortPic.isEmpty ? "" : "https://img4.kuwo.cn/star/albumcover/\(shortPic)"
            let interval = MusicCatalog.formatInterval(duration)
            let qualityTypes: [[String: Any]] = [["type": "128k"], ["type": "320k"], ["type": "flac"]]
            let qualityMap: [String: [String: Any]] = ["128k": [:], "320k": [:], "flac": [:]]
            let info: [String: Any] = [
                "songmid": songmid,
                "songId": songmid,
                "name": name,
                "singer": artist,
                "source": "kw",
                "albumName": albumName,
                "albumId": albumId,
                "interval": interval,
                "img": img,
                "types": qualityTypes,
                "_types": qualityMap,
                "typeUrl": [String: String](),
                "meta": [
                    "songId": songmid,
                    "albumName": albumName,
                    "picUrl": img,
                    "qualitys": qualityTypes,
                    "_qualitys": qualityMap,
                ],
            ]
            guard let encoded = encodeInfo(info) else { return nil }
            return MusicTrack(id: "kw:\(songmid)", title: name, artist: artist, duration: duration,
                              platform: "kw", musicInfo: encoded)
        }
    }

    private static func searchKugou(_ query: String, limit: Int, timeout: TimeInterval) async -> [MusicTrack] {
        guard var components = URLComponents(string: "https://songsearch.kugou.com/song_search_v2") else { return [] }
        components.queryItems = [
            URLQueryItem(name: "keyword", value: query),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: String(limit)),
            URLQueryItem(name: "userid", value: "0"),
            URLQueryItem(name: "clientver", value: ""),
            URLQueryItem(name: "platform", value: "WebFilter"),
            URLQueryItem(name: "filter", value: "2"),
            URLQueryItem(name: "iscorrection", value: "1"),
            URLQueryItem(name: "privilege_filter", value: "0"),
        ]
        guard let url = components.url,
              let root = await fetchJSON(url, timeout: timeout),
              let data = root["data"] as? [String: Any],
              let list = data["lists"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let fileHash = item["FileHash"] as? String, !fileHash.isEmpty,
                  let rawName = item["SongName"] as? String else { return nil }
            let name = stripTags(decodeHTML(rawName))
            guard !name.isEmpty else { return nil }
            let artist = stripTags(decodeHTML(item["SingerName"] as? String ?? "")).replacingOccurrences(of: "、", with: " / ")
            let albumName = stripTags(decodeHTML(item["AlbumName"] as? String ?? ""))
            let albumId = item["AlbumID"] as? String ?? ""
            let duration = item["Duration"] as? Int ?? 0
            let hqHash = item["HQFileHash"] as? String ?? ""
            let sqHash = item["SQFileHash"] as? String ?? ""
            let resHash = item["ResFileHash"] as? String ?? ""
            let audioID = (item["Audioid"] as? NSNumber)?.stringValue ?? (item["MixSongID"] as? String ?? "")
            let rawImg = item["Image"] as? String ?? ""
            let img = rawImg.replacingOccurrences(of: "{size}", with: "400")
            let interval = MusicCatalog.formatInterval(duration)
            var types: [[String: Any]] = [["type": "128k", "hash": fileHash]]
            var typeMap: [String: [String: Any]] = ["128k": ["hash": fileHash]]
            if !hqHash.isEmpty {
                types.append(["type": "320k", "hash": hqHash])
                typeMap["320k"] = ["hash": hqHash]
            }
            if !sqHash.isEmpty {
                types.append(["type": "flac", "hash": sqHash])
                typeMap["flac"] = ["hash": sqHash]
            }
            if !resHash.isEmpty {
                types.append(["type": "flac24bit", "hash": resHash])
                typeMap["flac24bit"] = ["hash": resHash]
            }
            let info: [String: Any] = [
                "songmid": audioID.isEmpty ? fileHash : audioID,
                "hash": fileHash,
                "albumAudioId": audioID,
                "name": name,
                "singer": artist,
                "source": "kg",
                "albumName": albumName,
                "albumId": albumId,
                "interval": interval,
                "img": img,
                "types": types,
                "_types": typeMap,
                "typeUrl": [String: String](),
                "meta": [
                    "songId": audioID.isEmpty ? fileHash : audioID,
                    "hash": fileHash,
                    "albumName": albumName,
                    "picUrl": img,
                    "qualitys": types,
                    "_qualitys": typeMap,
                ],
            ]
            guard let encoded = encodeInfo(info) else { return nil }
            return MusicTrack(id: "kg:\(fileHash)", title: name, artist: artist, duration: duration,
                              platform: "kg", musicInfo: encoded)
        }
    }

    private static func searchQQ(_ query: String, limit: Int, timeout: TimeInterval) async -> [MusicTrack] {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return [] }
        let body: [String: Any] = [
            "comm": [
                "ct": 11,
                "cv": "1003006",
                "v": "1003006",
                "os_ver": "12",
                "phonetype": "0",
                "devicelevel": "31",
                "tmeAppID": "qqmusiclight",
                "nettype": "NETWORK_WIFI",
            ],
            "req": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicMobile",
                "param": [
                    "search_type": 0,
                    "query": query,
                    "page_num": 1,
                    "num_per_page": limit,
                    "grp": 1,
                ],
            ],
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body),
              let root = await fetchJSON(url, method: "POST",
                                         headers: ["Referer": "https://y.qq.com/", "Content-Type": "application/json"],
                                         body: payload, timeout: timeout),
              let req = root["req"] as? [String: Any],
              let data = req["data"] as? [String: Any],
              let bodyObj = data["body"] as? [String: Any],
              let list = bodyObj["item_song"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let mid = item["mid"] as? String, !mid.isEmpty else { return nil }
            let rawName = (item["title"] as? String) ?? (item["name"] as? String) ?? ""
            let name = stripTags(decodeHTML(rawName))
            guard !name.isEmpty else { return nil }
            let singers = (item["singer"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let artist = singers.joined(separator: " / ")
            let duration = item["interval"] as? Int ?? 0
            let album = item["album"] as? [String: Any] ?? [:]
            let albumName = album["name"] as? String ?? ""
            let albumId = (album["id"] as? NSNumber)?.stringValue ?? ""
            let albumMid = album["mid"] as? String ?? ""
            let file = item["file"] as? [String: Any] ?? [:]
            let mediaMid = (file["media_mid"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mid
            let songId = (item["id"] as? NSNumber)?.stringValue ?? mid
            let img = albumMid.isEmpty ? "" : "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumMid).jpg"
            let interval = MusicCatalog.formatInterval(duration)
            var types: [[String: Any]] = []
            var typeMap: [String: [String: Any]] = [:]
            if (file["size_128mp3"] as? Int ?? 0) > 0 || types.isEmpty {
                types.append(["type": "128k"])
                typeMap["128k"] = [:]
            }
            if (file["size_320mp3"] as? Int ?? 0) > 0 {
                types.append(["type": "320k"])
                typeMap["320k"] = [:]
            }
            if (file["size_flac"] as? Int ?? 0) > 0 {
                types.append(["type": "flac"])
                typeMap["flac"] = [:]
            }
            if (file["size_hires"] as? Int ?? 0) > 0 {
                types.append(["type": "flac24bit"])
                typeMap["flac24bit"] = [:]
            }
            let info: [String: Any] = [
                "songmid": mid,
                "songId": songId,
                "strMediaMid": mediaMid,
                "mediaMid": mediaMid,
                "name": name,
                "singer": artist,
                "source": "tx",
                "albumName": albumName,
                "albumId": albumId,
                "albumMid": albumMid,
                "interval": interval,
                "img": img,
                "types": types,
                "_types": typeMap,
                "typeUrl": [String: String](),
                "meta": [
                    "songId": songId,
                    "strMediaMid": mediaMid,
                    "albumName": albumName,
                    "albumId": albumId,
                    "albumMid": albumMid,
                    "picUrl": img,
                    "qualitys": types,
                    "_qualitys": typeMap,
                ],
            ]
            guard let encoded = encodeInfo(info) else { return nil }
            return MusicTrack(id: "tx:\(mid)", title: name, artist: artist, duration: duration,
                              platform: "tx", musicInfo: encoded)
        }
    }

    private static func searchMigu(_ query: String, limit: Int, timeout: TimeInterval) async -> [MusicTrack] {
        guard var components = URLComponents(string: "https://pd.musicapp.migu.cn/MIGUM3.0/v1.0/content/search_all.do") else {
            return []
        }
        components.queryItems = [
            URLQueryItem(name: "text", value: query),
            URLQueryItem(name: "pageNo", value: "1"),
            URLQueryItem(name: "pageSize", value: String(limit)),
            URLQueryItem(name: "searchSwitch", value: #"{"song":1}"#),
        ]
        guard let url = components.url,
              let root = await fetchJSON(url, headers: ["Referer": "https://music.migu.cn/", "channel": "0146921"], timeout: timeout),
              let data = root["songResultData"] as? [String: Any],
              let list = data["result"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let copyrightId = item["copyrightId"] as? String, !copyrightId.isEmpty,
                  let name = item["name"] as? String, !name.isEmpty else { return nil }
            let singers = (item["singers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let artist = singers.joined(separator: " / ")
            let album = (item["albums"] as? [[String: Any]])?.first ?? [:]
            let albumName = album["name"] as? String ?? ""
            let albumId = album["id"] as? String ?? ""
            let songId = item["id"] as? String ?? copyrightId
            let contentId = item["contentId"] as? String ?? ""
            let img = ((item["imgItems"] as? [[String: Any]])?.first?["img"] as? String) ?? ""
            let qualityTypes: [[String: Any]] = [["type": "128k"], ["type": "320k"], ["type": "flac"]]
            let qualityMap: [String: [String: Any]] = ["128k": [:], "320k": [:], "flac": [:]]
            let info: [String: Any] = [
                "songmid": copyrightId,
                "copyrightId": copyrightId,
                "songId": songId,
                "contentId": contentId,
                "name": name,
                "singer": artist,
                "source": "mg",
                "albumName": albumName,
                "albumId": albumId,
                "img": img,
                "lrcUrl": item["lyricUrl"] as? String ?? "",
                "mrcUrl": item["mrcurl"] as? String ?? "",
                "trcUrl": item["trcUrl"] as? String ?? "",
                "types": qualityTypes,
                "_types": qualityMap,
                "typeUrl": [String: String](),
                "meta": [
                    "songId": songId,
                    "copyrightId": copyrightId,
                    "albumName": albumName,
                    "picUrl": img,
                    "qualitys": qualityTypes,
                    "_qualitys": qualityMap,
                ],
            ]
            guard let encoded = encodeInfo(info) else { return nil }
            return MusicTrack(id: "mg:\(copyrightId)", title: name, artist: artist, duration: 0,
                              platform: "mg", musicInfo: encoded)
        }
    }

    // MARK: - Networking & matching helpers

    private static func fetchJSON(_ url: URL, method: String = "GET", headers: [String: String] = [:],
                                  body: Data? = nil, timeout: TimeInterval = 8) async -> [String: Any]? {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root
    }

    private static func encodeInfo(_ info: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: info, options: .sortedKeys)
    }

    private static func matchScore(reference: MusicTrack, candidate: MusicTrack) -> Int {
        let refTitle = normalize(cleanTitle(reference.title))
        let candTitle = normalize(cleanTitle(candidate.title))
        guard !refTitle.isEmpty, !candTitle.isEmpty else { return 0 }

        var score = 0
        if refTitle == candTitle {
            score += 60
        } else if candTitle.contains(refTitle) || refTitle.contains(candTitle) {
            score += 35
        } else {
            return 0
        }

        let refArtist = normalize(reference.artist)
        let candArtist = normalize(candidate.artist)
        if !refArtist.isEmpty, !candArtist.isEmpty {
            let refTokens = artistTokens(reference.artist)
            let candTokens = artistTokens(candidate.artist)
            if refArtist == candArtist || !refTokens.isDisjoint(with: candTokens) {
                score += 30
            } else if overlapRatio(refArtist, candArtist) >= 0.6 {
                score += 22
            } else {
                score -= 10
            }
        }

        if reference.duration > 0, candidate.duration > 0 {
            let diff = abs(reference.duration - candidate.duration)
            if diff <= 3 { score += 25 }
            else if diff <= 8 { score += 12 }
            else if diff > 25 { score -= 30 }
        }
        return score
    }

    private static func cleanTitle(_ text: String) -> String {
        var result = text
        for pattern in [#"\([^)]*\)"#, #"（[^）]*）"#, #"\[[^\]]*\]"#, #"【[^】]*】"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
            }
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text : trimmed
    }

    private static func primaryArtist(_ artist: String) -> String {
        let first = artist.split(whereSeparator: { "/&、,".contains($0) }).first.map(String.init) ?? artist
        return cleanTitle(first)
    }

    private static func artistTokens(_ artist: String) -> Set<String> {
        Set(artist.split(whereSeparator: { "/&、,".contains($0) })
            .map { normalize(cleanTitle(String($0))) }
            .filter { !$0.isEmpty })
    }

    private static func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func overlapRatio(_ a: String, _ b: String) -> Double {
        let setA = Set(a)
        let setB = Set(b)
        guard !setA.isEmpty, !setB.isEmpty else { return 0 }
        return Double(setA.intersection(setB).count) / Double(min(setA.count, setB.count))
    }

    private static func decodeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    private static func stripTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<em>", with: "").replacingOccurrences(of: "</em>", with: "")
    }
}
