import Foundation

enum SubsonicError: LocalizedError, Equatable {
    case wrongCredentials
    case unreachable
    case notAMusicServer
    case server(String)

    var errorDescription: String? {
        switch self {
        case .wrongCredentials: "Nom d’utilisateur ou mot de passe incorrect."
        case .unreachable: "Impossible de joindre le serveur. Vérifiez l’adresse et la connexion."
        case .notAMusicServer: "Cette adresse ne répond pas comme un serveur de musique."
        case .server(let message): "Erreur du serveur : \(message)"
        }
    }
}

/// Client for the Subsonic API exposed by Navidrome.
struct SubsonicClient: Sendable {
    typealias Transport = @Sendable (URL) async throws -> (Data, URLResponse)

    static let pageSize = 500

    let credentials: Credentials
    private let transport: Transport

    init(credentials: Credentials, transport: @escaping Transport = { try await URLSession.shared.data(from: $0) }) {
        self.credentials = credentials
        self.transport = transport
    }

    // MARK: - Endpoints

    func ping() async throws {
        let _: Empty = try await get("ping")
    }

    /// Every album, sorted by name.
    func albums() async throws -> [Album] {
        var all: [Album] = []
        while true {
            let response: AlbumList = try await get("getAlbumList2", [
                "type": "alphabeticalByName",
                "size": String(Self.pageSize),
                "offset": String(all.count),
            ])
            let page = response.albumList2.album ?? []
            all += page
            if page.count < Self.pageSize { return all }
        }
    }

    func album(id: String) async throws -> Album {
        let response: AlbumResponse = try await get("getAlbum", ["id": id])
        return response.album
    }

    func artists() async throws -> [ArtistIndex] {
        let response: ArtistsResponse = try await get("getArtists")
        return response.artists.index ?? []
    }

    func artist(id: String) async throws -> Artist {
        let response: ArtistResponse = try await get("getArtist", ["id": id])
        return response.artist
    }

    func coverArtURL(id: String, size: Int) -> URL {
        url("getCoverArt", ["id": id, "size": String(size)])
    }

    /// True when the id is itself a URL: a song that is not on the server yet
    /// (a YouTube Music preview) carries its cover as a web address.
    static func isDirectCover(_ id: String) -> Bool {
        id.hasPrefix("http://") || id.hasPrefix("https://")
    }

    /// The URL to load for a cover id, whichever kind it is.
    func coverImageURL(id: String?, size: Int) -> URL? {
        guard let id else { return nil }
        if Self.isDirectCover(id) { return URL(string: id) }
        return coverArtURL(id: id, size: size)
    }

    /// Formats iOS plays natively; anything else is converted to MP3 by the server.
    static let nativeFormats: Set<String> = ["mp3", "m4a", "mp4", "aac", "flac", "wav", "aif", "aiff", "caf", "alac"]

    private static func isNative(_ song: Song) -> Bool {
        song.suffix.map { nativeFormats.contains($0.lowercased()) } ?? true
    }

    /// The original file when iOS can play it, otherwise an MP3 conversion; and the extension to save it with.
    func downloadURL(for song: Song) -> (url: URL, fileExtension: String) {
        let isNative = Self.isNative(song)
        return (streamURL(for: song, maxBitRate: nil), isNative ? (song.suffix?.lowercased() ?? "mp3") : "mp3")
    }

    /// - Parameter maxBitRate: kbps limit (on cellular), or nil for the original file.
    func streamURL(for song: Song, maxBitRate: Int?) -> URL {
        let isNative = Self.isNative(song)
        let fitsLimit = maxBitRate.map { limit in (song.bitRate ?? .max) <= limit } ?? true
        if isNative && fitsLimit {
            return url("stream", ["id": song.id, "format": "raw"])
        }
        // A converted stream has no known length; the estimate lets iOS show the duration and seek.
        return url("stream", [
            "id": song.id,
            "format": "mp3",
            "maxBitRate": String(maxBitRate ?? 320),
            "estimateContentLength": "true",
        ])
    }

    /// Tells the server what is playing (`submission: false`) or that a song was listened to.
    func scrobble(id: String, submission: Bool) async throws {
        let _: Empty = try await get("scrobble", ["id": id, "submission": String(submission)])
    }

    // MARK: Home and search

    enum AlbumListType: String, Sendable {
        case recent, newest, frequent, random
    }

    func albums(_ type: AlbumListType, size: Int = 20) async throws -> [Album] {
        let response: AlbumList = try await get("getAlbumList2", ["type": type.rawValue, "size": String(size)])
        return response.albumList2.album ?? []
    }

    func search(_ query: String, artistCount: Int = 5, albumCount: Int = 10, songCount: Int = 30) async throws -> SearchResult {
        let response: SearchResponse = try await get("search3", [
            "query": query, "artistCount": "\(artistCount)", "albumCount": "\(albumCount)", "songCount": "\(songCount)",
        ])
        return response.searchResult3
    }

    // MARK: Suggestions

    /// Songs of the library that sound like this one. Needs the server to know similar artists
    /// (Last.fm); without it the list is short or empty.
    func similarSongs(to id: String, count: Int = 40) async throws -> [Song] {
        let response: SimilarSongsResponse = try await get("getSimilarSongs2", ["id": id, "count": String(count)])
        return response.similarSongs2.song ?? []
    }

    /// Random songs, optionally of one genre and/or released between two years.
    func randomSongs(size: Int = 40, genre: String? = nil, years: ClosedRange<Int>? = nil) async throws -> [Song] {
        var parameters = ["size": String(size)]
        parameters["genre"] = genre
        if let years {
            parameters["fromYear"] = String(years.lowerBound)
            parameters["toYear"] = String(years.upperBound)
        }
        let response: RandomSongsResponse = try await get("getRandomSongs", parameters)
        return response.randomSongs.song ?? []
    }

    // MARK: Playlists

    func playlists() async throws -> [Playlist] {
        let response: PlaylistsResponse = try await get("getPlaylists")
        return response.playlists.playlist ?? []
    }

    func playlist(id: String) async throws -> Playlist {
        let response: PlaylistResponse = try await get("getPlaylist", ["id": id])
        return response.playlist
    }

    /// Creates a playlist every user of the server can see.
    func createPlaylist(name: String, songIDs: [String] = []) async throws -> Playlist {
        let response: PlaylistResponse = try await get("createPlaylist", ["name": name], repeated: ["songId": songIDs])
        let _: Empty = try await get("updatePlaylist", ["playlistId": response.playlist.id, "public": "true"])
        return response.playlist
    }

    func updatePlaylist(id: String, name: String? = nil, adding songIDs: [String] = [], removingIndexes indexes: [Int] = []) async throws {
        var parameters = ["playlistId": id]
        parameters["name"] = name
        let _: Empty = try await get("updatePlaylist", parameters, repeated: [
            "songIdToAdd": songIDs,
            "songIndexToRemove": indexes.map(String.init),
        ])
    }

    /// Replaces the songs, to reorder them. The server ignores an empty list, so use
    /// `updatePlaylist(removingIndexes:)` to remove songs.
    func reorderPlaylist(id: String, songIDs: [String]) async throws {
        precondition(!songIDs.isEmpty)
        let _: Empty = try await get("createPlaylist", ["playlistId": id], repeated: ["songId": songIDs])
    }

    func deletePlaylist(id: String) async throws {
        let _: Empty = try await get("deletePlaylist", ["id": id])
    }

    // MARK: Favorites

    enum FavoriteItem: Sendable {
        case song(String), album(String)
    }

    func starred() async throws -> Starred {
        let response: StarredResponse = try await get("getStarred2")
        return response.starred2
    }

    func setFavorite(_ item: FavoriteItem, _ isFavorite: Bool) async throws {
        let parameters = switch item {
        case .song(let id): ["id": id]
        case .album(let id): ["albumId": id]
        }
        let _: Empty = try await get(isFavorite ? "star" : "unstar", parameters)
    }

    // MARK: - Requests

    /// - Parameter repeated: parameters sent once per value, such as `songId=1&songId=2`.
    func url(_ endpoint: String, _ parameters: [String: String] = [:], repeated: [String: [String]] = [:]) -> URL {
        var items = [
            "u": credentials.username,
            "t": credentials.token,
            "s": credentials.salt,
            "v": "1.16.1",
            "c": "MusiqueFamille",
            "f": "json",
        ]
        items.merge(parameters) { _, new in new }

        var components = URLComponents(
            url: credentials.serverURL.appending(path: "rest/\(endpoint)"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            + repeated.sorted { $0.key < $1.key }.flatMap { name, values in values.map { URLQueryItem(name: name, value: $0) } }
        // URLComponents leaves "+" as is, but servers read it as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    private func get<Body: Decodable>(
        _ endpoint: String, _ parameters: [String: String] = [:], repeated: [String: [String]] = [:]
    ) async throws -> Body {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(url(endpoint, parameters, repeated: repeated))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw SubsonicError.unreachable
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SubsonicError.notAMusicServer
        }

        let decoder = JSONDecoder()
        guard let status = try? decoder.decode(Envelope<Status>.self, from: data).response else {
            throw SubsonicError.notAMusicServer
        }
        if status.status != "ok" {
            // 40: wrong user name or password.
            if status.error?.code == 40 { throw SubsonicError.wrongCredentials }
            throw SubsonicError.server(status.error?.message ?? "inconnue")
        }
        guard let body = try? decoder.decode(Envelope<Body>.self, from: data).response else {
            throw SubsonicError.notAMusicServer
        }
        return body
    }
}

// MARK: - Response shapes

private struct Envelope<Body: Decodable>: Decodable {
    let response: Body

    enum CodingKeys: String, CodingKey { case response = "subsonic-response" }
}

private struct Status: Decodable {
    struct Failure: Decodable {
        let code: Int
        let message: String?
    }

    let status: String
    let error: Failure?
}

private struct Empty: Decodable {}

private struct AlbumList: Decodable {
    struct List: Decodable { let album: [Album]? }
    let albumList2: List
}

private struct AlbumResponse: Decodable { let album: Album }

private struct ArtistsResponse: Decodable {
    struct List: Decodable { let index: [ArtistIndex]? }
    let artists: List
}

private struct ArtistResponse: Decodable { let artist: Artist }

private struct SearchResponse: Decodable { let searchResult3: SearchResult }

private struct SimilarSongsResponse: Decodable {
    struct List: Decodable { let song: [Song]? }
    let similarSongs2: List
}

private struct RandomSongsResponse: Decodable {
    struct List: Decodable { let song: [Song]? }
    let randomSongs: List
}

private struct PlaylistsResponse: Decodable {
    struct List: Decodable { let playlist: [Playlist]? }
    let playlists: List
}

private struct PlaylistResponse: Decodable { let playlist: Playlist }

private struct StarredResponse: Decodable { let starred2: Starred }
