import Foundation

/// A playlist made up on the spot from one song, like Spotify's "song radio".
struct PlaylistSuggestion: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case radio, artist, genre, decade
    }

    let kind: Kind
    let title: String
    let subtitle: String
    /// The seed song comes first.
    let songs: [Song]

    var id: String { kind.rawValue }

    /// The cover of the first song that is not the seed, so the suggestions don't all look alike.
    var coverArt: String? { songs.dropFirst().first?.coverArt ?? songs.first?.coverArt }

    var symbol: String {
        switch kind {
        case .radio: "dot.radiowaves.left.and.right"
        case .artist: "person.wave.2"
        case .genre: "guitars"
        case .decade: "calendar"
        }
    }

    /// "30 titres · Camille Aubin, Zoé & Théo…"
    var summary: String {
        "\(songs.count) titres · \(subtitle)"
    }
}

/// Builds the playlists suggested for a song, from what the library offers: songs the server finds
/// similar, more from the same artist, the same genre and the same decade.
enum InspiredPlaylists {
    /// Songs in each suggestion, the seed included.
    static let size = 30

    /// A suggestion shorter than this is not worth showing.
    private static func minimumOthers(_ kind: PlaylistSuggestion.Kind) -> Int {
        switch kind {
        case .radio, .artist: 1
        case .genre, .decade: 3
        }
    }

    static func suggestions(for seed: Song, client: SubsonicClient) async throws -> [PlaylistSuggestion] {
        async let similar = attempt { try await client.similarSongs(to: seed.id, count: size * 2) }
        async let sameArtist = attempt { try await Self.songs(by: seed.artist, client: client) }
        async let sameGenre = attempt {
            guard let genre = seed.genre, !genre.isEmpty else { return [] }
            return try await client.randomSongs(size: size * 2, genre: genre)
        }
        async let sameDecade = attempt {
            guard let years = decade(of: seed.year) else { return [] }
            return try await client.randomSongs(size: size * 2, years: years)
        }
        let results = await [similar, sameArtist, sameGenre, sameDecade]

        // Nothing came back because the server could not be reached, not because it is short on songs.
        if results.allSatisfy({ $0.songs.isEmpty }), results.contains(where: { ($0.failure as? SubsonicError) == .unreachable }) {
            throw SubsonicError.unreachable
        }

        let kinds: [PlaylistSuggestion.Kind] = [.radio, .artist, .genre, .decade]
        let built = zip(kinds, results).compactMap { kind, result in
            build(kind, seed: seed, candidates: result.songs)
        }
        return withoutRepeats(built)
    }

    /// Drops a suggestion whose songs are all already in an earlier one: without Last.fm the radio
    /// is just the artist's own songs, and showing both would offer the same list twice.
    static func withoutRepeats(_ suggestions: [PlaylistSuggestion]) -> [PlaylistSuggestion] {
        var kept: [PlaylistSuggestion] = []
        for suggestion in suggestions {
            let ids = Set(suggestion.songs.map(\.id))
            if !kept.contains(where: { ids.isSubset(of: Set($0.songs.map(\.id))) }) { kept.append(suggestion) }
        }
        return kept
    }

    // MARK: - Building

    /// The suggestion for one kind, or nil when there are too few songs.
    static func build(_ kind: PlaylistSuggestion.Kind, seed: Song, candidates: [Song]) -> PlaylistSuggestion? {
        // "More from the artist" is the same artist's songs in a fresh order each time;
        // the radio keeps the server's order (most similar first).
        var others = pick(from: candidates, excluding: seed)
        if kind != .radio { others.shuffle() }
        // Keep the genre and decade mixes from being only the seed's own artist.
        if kind == .genre || kind == .decade {
            let elsewhere = others.filter { $0.artist != seed.artist }
            if elsewhere.count >= minimumOthers(kind) { others = elsewhere }
        }
        others = Array(others.prefix(size - 1))
        guard others.count >= minimumOthers(kind) else { return nil }

        let title: String
        switch kind {
        case .radio: title = "Radio · \(seed.title)"
        case .artist: title = "Plus de \(seed.artist ?? "cet artiste")"
        case .genre: title = "Ambiance \(seed.genre ?? "")"
        case .decade: title = decadeName(of: seed.year) ?? "Même époque"
        }
        return PlaylistSuggestion(kind: kind, title: title, subtitle: artistsLine(others), songs: [seed] + others)
    }

    /// The candidates without the seed (even a copy on another album) and without repeats.
    static func pick(from candidates: [Song], excluding seed: Song) -> [Song] {
        var seen: Set<String> = [seed.id, key(seed)]
        return candidates.filter { seen.insert($0.id).inserted && seen.insert(key($0)).inserted }
    }

    private static func key(_ song: Song) -> String {
        SongMatcher.normalized(song.title) + "|" + SongMatcher.normalized(song.artist ?? "")
    }

    /// "Camille Aubin, Zoé & Théo et plus" (the first three artists).
    static func artistsLine(_ songs: [Song]) -> String {
        var names: [String] = []
        for name in songs.compactMap(\.artist) where !names.contains(name) { names.append(name) }
        let shown = names.prefix(3).joined(separator: ", ")
        return names.count > 3 ? shown + " et plus" : shown
    }

    // MARK: - Decades

    /// 1994 → 1990...1999
    static func decade(of year: Int?) -> ClosedRange<Int>? {
        guard let year, year >= 1900 else { return nil }
        let start = year / 10 * 10
        return start...(start + 9)
    }

    /// "Années 90", "Années 2000"
    static func decadeName(of year: Int?) -> String? {
        guard let start = decade(of: year)?.lowerBound else { return nil }
        return start < 2000 ? "Années \(start % 100)" : "Années \(start)"
    }

    // MARK: - Loading

    /// Songs by the artist (the search also matches titles and albums, so keep the exact artist).
    private static func songs(by artist: String?, client: SubsonicClient) async throws -> [Song] {
        guard let artist, !artist.isEmpty else { return [] }
        let found = try await client.search(artist, artistCount: 0, albumCount: 0, songCount: 100)
        let wanted = SongMatcher.normalized(artist)
        return (found.song ?? []).filter { SongMatcher.normalized($0.artist ?? "") == wanted }
    }

    private struct Attempt: Sendable {
        var songs: [Song] = []
        var failure: Error?
    }

    /// One source failing (Last.fm not set up, no network) must not hide the others.
    private static func attempt(_ load: @Sendable () async throws -> [Song]) async -> Attempt {
        do {
            return Attempt(songs: try await load())
        } catch {
            return Attempt(failure: error)
        }
    }
}
