import Foundation

/// The radio YouTube Music builds from a song of the library: songs that are probably not in the
/// library yet, to listen to and add.
enum YouTubeRadio {
    struct Services: Sendable {
        /// YouTube Music's songs matching a text.
        var search: @Sendable (String) async throws -> [YouTubeSong]
        /// The radio of a YouTube Music song.
        var radio: @Sendable (String) async throws -> [YouTubeSong]

        /// Straight from the phone. The search falls back on the import service when YouTube Music
        /// refuses the phone; the radio has no such fallback.
        static func live(importer: ImporterClient, direct: YouTubeMusicDirect = YouTubeMusicDirect()) -> Services {
            Services(
                search: { query in
                    do {
                        return try await direct.search(query)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return try await importer.search(query)
                    }
                },
                radio: { try await direct.radio(videoID: $0) }
            )
        }
    }

    enum Failure: LocalizedError, Equatable {
        /// YouTube Music has no song that is this one.
        case unknownSong

        var errorDescription: String? {
            "YouTube Music ne connaît pas ce titre."
        }
    }

    /// Songs in the radio.
    static let size = 30

    static func songs(for seed: Song, services: Services) async throws -> [YouTubeSong] {
        let candidates = try await services.search(searchText(for: seed))
        guard let match = candidates.first(where: { SongMatcher.matches($0, seed) }) else { throw Failure.unknownSong }
        return clean(try await services.radio(match.videoId), seed: seed, seedVideoID: match.videoId)
    }

    /// "Title Artist": what a person would type to find the song.
    static func searchText(for seed: Song) -> String {
        [seed.title, seed.artist].compactMap { $0 }.joined(separator: " ")
    }

    /// Without the seed (the radio starts with it), without repeats, at most `size` songs.
    static func clean(_ songs: [YouTubeSong], seed: Song, seedVideoID: String) -> [YouTubeSong] {
        var seen: Set<String> = [seedVideoID]
        let kept = songs.filter { song in
            guard !SongMatcher.matches(song, seed) else { return false }
            return seen.insert(song.videoId).inserted && seen.insert(key(song)).inserted
        }
        return Array(kept.prefix(size))
    }

    private static func key(_ song: YouTubeSong) -> String {
        SongMatcher.normalized(song.title) + "|" + SongMatcher.normalized(song.artist)
    }
}
