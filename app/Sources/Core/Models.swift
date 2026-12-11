import Foundation

struct Album: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let artist: String?
    let coverArt: String?
    let year: Int?
    let songCount: Int?
    /// Only filled by `getAlbum`.
    let song: [Song]?
}

struct Song: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String?
    let album: String?
    let albumId: String?
    let coverArt: String?
    let track: Int?
    let discNumber: Int?
    /// Seconds.
    let duration: Int?
    /// File extension on the server, such as "flac".
    let suffix: String?
    /// Kilobits per second of the original file.
    let bitRate: Int?
    /// From the file's tags; nil when untagged. Used to suggest similar songs.
    let genre: String?
    let year: Int?

    init(
        id: String, title: String, artist: String? = nil, album: String? = nil, albumId: String? = nil,
        coverArt: String? = nil, track: Int? = nil, discNumber: Int? = nil, duration: Int? = nil,
        suffix: String? = nil, bitRate: Int? = nil, genre: String? = nil, year: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.albumId = albumId
        self.coverArt = coverArt
        self.track = track
        self.discNumber = discNumber
        self.duration = duration
        self.suffix = suffix
        self.bitRate = bitRate
        self.genre = genre
        self.year = year
    }

    var formattedDuration: String {
        guard let duration else { return "" }
        return Duration.seconds(duration).formatted(.time(pattern: .minuteSecond))
    }
}

struct Artist: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let albumCount: Int?
    let coverArt: String?
    /// Only filled by `getArtist`.
    let album: [Album]?
}

struct Playlist: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let owner: String?
    let songCount: Int?
    /// Seconds.
    let duration: Int?
    let coverArt: String?
    /// True when the logged-in user may not edit it (someone else's playlist).
    let readonly: Bool?
    /// Only filled by `getPlaylist`.
    let entry: [Song]?

    var isEditable: Bool { readonly != true }

    /// "4 titres · 12 min"
    var summary: String {
        let count = songCount ?? entry?.count ?? 0
        var parts = [count == 1 ? "1 titre" : "\(count) titres"]
        if let duration, duration > 0 {
            parts.append(Duration.seconds(duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
        }
        return parts.joined(separator: " · ")
    }
}

struct SearchResult: Decodable, Sendable {
    var artist: [Artist]?
    var album: [Album]?
    var song: [Song]?

    var isEmpty: Bool { (artist ?? []).isEmpty && (album ?? []).isEmpty && (song ?? []).isEmpty }
}

struct Starred: Decodable, Sendable {
    var album: [Album]?
    var song: [Song]?
}

struct ArtistIndex: Decodable, Identifiable, Sendable {
    let name: String
    let artist: [Artist]

    var id: String { name }
}
