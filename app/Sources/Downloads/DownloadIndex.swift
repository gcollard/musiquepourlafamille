import Foundation

/// A downloaded album or playlist. Kept so it can be browsed and played with no network.
struct DownloadedCollection: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case album, playlist }

    let kind: Kind
    /// The album or playlist id on the server.
    let itemID: String
    var name: String
    /// Album artist, or playlist owner.
    var artist: String?
    var coverArt: String?
    var year: Int?
    var isEditable: Bool
    var songIDs: [String]

    var id: String { Self.id(kind, itemID) }

    static func id(_ kind: Kind, _ itemID: String) -> String { "\(kind.rawValue):\(itemID)" }
}

/// What is downloaded, saved as JSON. No files are touched here: methods return the files to delete.
struct DownloadIndex: Codable, Equatable, Sendable {
    /// Every wanted song, so lists can be shown offline.
    private(set) var songs: [String: Song] = [:]
    /// Song id → file name, once the file is there.
    private(set) var files: [String: String] = [:]
    /// Newest first.
    private(set) var collections: [DownloadedCollection] = []
    /// Songs downloaded on their own, newest first.
    private(set) var singles: [String] = []

    /// Songs that should be on the phone.
    var wanted: Set<String> { Set(singles).union(collections.flatMap(\.songIDs)) }

    /// Wanted songs whose file is not there yet, in the order they should download.
    var missing: [String] {
        var seen = Set<String>()
        return (collections.flatMap(\.songIDs) + singles).filter { files[$0] == nil && seen.insert($0).inserted }
    }

    var singleSongs: [Song] { singles.compactMap { songs[$0] } }

    func collection(_ kind: DownloadedCollection.Kind, _ itemID: String) -> DownloadedCollection? {
        collections.first { $0.id == DownloadedCollection.id(kind, itemID) }
    }

    func songs(in collection: DownloadedCollection) -> [Song] {
        collection.songIDs.compactMap { songs[$0] }
    }

    func isDownloaded(_ songID: String) -> Bool { files[songID] != nil }

    // MARK: - Changes

    /// Adds a collection, or updates it with the server's latest songs (a playlist that changed).
    /// - Returns: files no longer needed.
    mutating func add(_ collection: DownloadedCollection, songs list: [Song]) -> [String] {
        for song in list { songs[song.id] = song }
        if let position = collections.firstIndex(where: { $0.id == collection.id }) {
            collections[position] = collection
        } else {
            collections.insert(collection, at: 0)
        }
        return prune()
    }

    mutating func add(single song: Song) {
        songs[song.id] = song
        singles.removeAll { $0 == song.id }
        singles.insert(song.id, at: 0)
    }

    mutating func removeCollection(id: DownloadedCollection.ID) -> [String] {
        collections.removeAll { $0.id == id }
        return prune()
    }

    mutating func removeSingle(_ songID: String) -> [String] {
        singles.removeAll { $0 == songID }
        return prune()
    }

    mutating func removeAll() -> [String] {
        let all = Array(files.values)
        self = DownloadIndex()
        return all
    }

    /// Records a finished file. Ignored if the song was removed while it downloaded.
    /// - Returns: false when the file is not wanted (the caller deletes it).
    mutating func fileFinished(songID: String, fileName: String) -> Bool {
        guard wanted.contains(songID) else { return false }
        files[songID] = fileName
        return true
    }

    /// Forgets songs nobody wants any more.
    /// - Returns: their files.
    private mutating func prune() -> [String] {
        let wanted = wanted
        let unwanted = files.filter { !wanted.contains($0.key) }
        for id in unwanted.keys { files[id] = nil }
        songs = songs.filter { wanted.contains($0.key) }
        return Array(unwanted.values)
    }
}
