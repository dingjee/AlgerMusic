import Foundation

extension BridgeService {
    public func followedArtists() async throws -> [RemoteArtist] {
        let response = try await callDictionary("net.artistSublist")
        var seen = Set<Int64>()
        return JSONValue.array(response["artists"]).compactMap(RemoteArtist.parse)
            .filter { $0.id > 0 && seen.insert($0.id).inserted }
    }

    public func followedArtistSongs(artistIDs: Set<Int64>) async throws -> [RemoteSong] {
        let response = try await callDictionary("net.artistNewWorks")
        var seen = Set<Int64>()
        return JSONValue.array(response["works"]).flatMap { work in
            let group = JSONValue.dictionary(work)
            let groupFollows = RemoteArtist.parse(group["artist"]).map { artistIDs.contains($0.id) } ?? false
            return JSONValue.array(group["songs"]).compactMap(RemoteSong.parse).filter { song in
                (groupFollows || song.artists.contains { artistIDs.contains($0.id) })
                    && seen.insert(song.id).inserted
            }
        }
    }

    public func artistTopSongs(id: Int64) async throws -> [RemoteSong] {
        let response = try await callDictionary("net.artistTopSongs", params: ["id": id])
        return JSONValue.array(response["songs"]).compactMap(RemoteSong.parse)
    }

    public func setFollowed(_ followed: Bool, artistID: Int64, userID: Int64) async throws {
        let response = try await callDictionary("net.artistFollow", params: [
            "id": artistID, "followed": followed, "userId": userID,
        ])
        guard JSONValue.bool(response["followed"]) == followed else {
            throw FFIClientError.bridge(code: "Decode", message: "网易云未确认关注状态")
        }
    }

    public func songDetails(id: Int64) async throws -> RemoteSong? {
        let response = try await callDictionary("net.songDetails", params: ["ids": [id]])
        return JSONValue.array(response["songs"]).compactMap(RemoteSong.parse).first { $0.id == id }
    }

    public func searchArtists(named name: String) async throws -> [RemoteArtist] {
        let response = try await callDictionary("net.searchArtists", params: ["keywords": name])
        return JSONValue.array(response["artists"]).compactMap(RemoteArtist.parse)
    }
}
