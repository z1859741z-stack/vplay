// SPDX-License-Identifier: AGPL-3.0-or-later
// Kumone 汽水: maps 汽水音乐 (Qishui / Soda Music) objects onto Kumone's
// NetEase-shaped models so the existing lists, player and pages show them.
//
// ID scheme: NetEase IDs are positive. A 汽水 track or playlist keeps its own
// numeric ID, negated (汽水 IDs are 19-digit numbers below Int64.max). So any
// negative track/playlist ID belongs to 汽水, and `-id` is its 汽水 ID again.
import Foundation

enum QishuiBridge {
    static func isQishui(_ id: Int) -> Bool { id < 0 }

    static func kumoneID(_ qishuiID: String) -> Int? {
        guard let value = Int(qishuiID), value > 0 else { return nil }
        return -value
    }

    static func qishuiID(_ kumoneID: Int) -> String? {
        guard kumoneID < 0, kumoneID != Int.min else { return nil }
        return String(-kumoneID)
    }

    // MARK: Catalog

    /// Tracks seen in 汽水 responses this session, for `songDetails` lookups.
    @MainActor static var trackCache: [Int: Track] = [:]
    /// Playlist type per Kumone playlist ID (1 = 我喜欢); the app route needs it.
    @MainActor static var playlistTypes: [Int: Int] = [:]

    @MainActor
    static func track(_ song: QishuiSong) -> Track? {
        guard let id = kumoneID(song.trackID) else { return nil }
        let names = song.artists.isEmpty ? [""] : song.artists
        var object: [String: Any] = [
            "id": id,
            "name": song.name,
            // Artist/album IDs stay 0: Kumone links only positive (NetEase) IDs.
            "ar": names.map { ["id": 0, "name": $0] as [String: Any] },
            "al": ["id": 0, "name": song.album, "picUrl": song.coverURL] as [String: Any],
            "dt": song.durationMS,
            "fee": 0,
        ]
        if song.coverURL.isEmpty { object["al"] = ["id": 0, "name": song.album] as [String: Any] }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let track = try? JSONDecoder().decode(Track.self, from: data) else { return nil }
        trackCache[id] = track
        return track
    }

    @MainActor
    static func tracks(_ songs: [QishuiSong]) -> [Track] {
        var seen = Set<Int>()
        return songs.compactMap(track).filter { seen.insert($0.id).inserted }
    }

    @MainActor
    static func playlist(_ item: QishuiPlaylistItem, name: String? = nil) -> PlaylistSummary? {
        guard let id = kumoneID(item.playlistID) else { return nil }
        playlistTypes[id] = item.type
        let object: [String: Any] = [
            "id": id,
            "name": name ?? item.name,
            "coverImgUrl": item.coverURL,
            "trackCount": item.trackCount,
            "playCount": 0,
            "creator": ["userId": 0, "nickname": item.ownerName] as [String: Any],
            "specialType": 0,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(PlaylistSummary.self, from: data)
    }

    // MARK: Routed MusicAPI calls

    @MainActor
    static func songURL(id: Int, level: String) async throws -> SongURLData {
        guard let trackID = qishuiID(id) else { throw MusicProviderError.missingTrack }
        let resource = try await QishuiMusicAPI.shared.playback(trackID: trackID, quality: AudioQuality(rawValue: level))
        let format = resource.format.isEmpty ? "m4a" : resource.format
        return SongURLData(qishuiID: id, url: resource.url, bitrate: resource.bitrate ?? 0, size: resource.size,
                           type: format, level: resource.level.rawValue, durationMS: resource.durationMS)
    }

    @MainActor
    static func lyric(id: Int) async throws -> LyricResponse {
        guard let trackID = qishuiID(id) else { throw MusicProviderError.missingTrack }
        let (lrc, translation) = try await QishuiMusicAPI.shared.lyricLRC(trackID: trackID)
        return LyricResponse(lrc: .init(lyric: lrc), tlyric: translation.map { .init(lyric: $0) }, romalrc: nil,
                             yrc: nil, ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil,
                             nolyric: lrc == nil, uncollected: nil)
    }

    @MainActor
    static func playlistDetail(id: Int) async throws -> MusicAPI.PlaylistDetailResponse {
        guard let playlistID = qishuiID(id) else { throw MusicProviderError.missingTrack }
        let reference = QishuiPlaylistReference(playlistID: playlistID, type: playlistTypes[id] ?? 0)
        let (item, songs) = try await QishuiMusicAPI.shared.playlistDetail(reference)
        let list = tracks(songs)
        if let item { playlistTypes[id] = item.type }
        if (item?.type ?? reference.type) == 1 { QishuiLibrary.shared.updateLiked(list.map(\.id)) }
        let encoded = try list.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
        let object: [String: Any] = [
            "id": id,
            "name": item?.name ?? "",
            "coverImgUrl": item?.coverURL ?? list.first?.album.picUrl ?? "",
            "creator": ["userId": 0, "nickname": item?.ownerName ?? ""] as [String: Any],
            "description": "",
            "trackCount": list.count,
            "playCount": 0,
            "subscribedCount": 0,
            "subscribed": false,
            "trackIds": list.map { ["id": $0.id] },
            "tracks": encoded,
            "specialType": 0,
            "updateTime": 0,
        ]
        let data = try JSONSerialization.data(withJSONObject: ["playlist": object])
        return try JSONDecoder().decode(MusicAPI.PlaylistDetailResponse.self, from: data)
    }

    @MainActor
    static func cachedTracks(_ ids: [Int]) -> [Track] { ids.compactMap { trackCache[$0] } }

    @MainActor
    static func setLiked(id: Int, liked: Bool) async throws {
        guard let trackID = qishuiID(id) else { throw MusicProviderError.missingTrack }
        try await QishuiMusicAPI.shared.setLiked(trackID: trackID, liked: liked)
    }

    @MainActor
    static func setPlaylistSaved(id: Int, saved: Bool) async throws {
        guard let playlistID = qishuiID(id) else { throw MusicProviderError.missingTrack }
        try await QishuiMusicAPI.shared.setCollection(.playlist, id: playlistID, saved: saved)
    }

    @MainActor
    static func search(_ keyword: String, songs: Bool, limit: Int) async throws -> (tracks: [Track], playlists: [PlaylistSummary]) {
        if songs {
            let result = try await QishuiMusicAPI.shared.search(keyword: keyword, kind: .songs, limit: limit)
            return (tracks(result.songs), [])
        }
        let result = try await QishuiMusicAPI.shared.search(keyword: keyword, kind: .playlists, limit: limit)
        return ([], result.playlists.compactMap { playlist($0) })
    }
}

extension SongURLData {
    /// A 汽水 playback resource in the shape the player reads.
    init(qishuiID: Int, url: String, bitrate: Int, size: Int, type: String, level: String, durationMS: Int) {
        self.id = qishuiID
        self.url = url
        self.br = bitrate
        self.size = size
        self.type = type
        self.level = level
        self.fee = 0
        self.freeTrialInfo = nil
        self.time = durationMS
        self.code = 200
        self.md5 = nil
    }
}
