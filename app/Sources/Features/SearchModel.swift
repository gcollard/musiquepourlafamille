import Foundation
import Observation

/// What the search screen shows: the library's answer and YouTube Music's, each arriving on its own,
/// never mixed with an earlier search's. Falls back to downloaded songs when the server is unreachable.
@MainActor
@Observable
final class SearchModel {
    enum Scope: String, CaseIterable, Identifiable, Sendable {
        case all = "Tout", songs = "Titres", albums = "Albums", artists = "Artistes"

        var id: Self { self }

        /// How many of each the library returns: a filtered search shows many more.
        var counts: (artists: Int, albums: Int, songs: Int) {
            switch self {
            case .all: (5, 10, 30)
            case .songs: (0, 0, 100)
            case .albums: (0, 60, 0)
            case .artists: (40, 0, 0)
            }
        }

        var includesYouTube: Bool { self == .all || self == .songs }
    }

    /// The best match, shown big at the top.
    enum TopResult: Equatable {
        case artist(Artist), album(Album), song(Song)
    }

    struct Services {
        var library: @Sendable (String, Scope) async throws -> SearchResult
        var youtube: @Sendable (String) async throws -> [YouTubeSong]
        /// Downloaded songs and albums matching the text.
        var offline: @MainActor (String) -> SearchResult
        var debounce: Duration = .milliseconds(300)
    }

    var scope = Scope.all
    /// The search the results below belong to.
    private(set) var query = ""
    private(set) var library: SearchResult?
    /// Nil until the library answers; true once its results are those of `query`.
    private(set) var libraryIsCurrent = false
    /// The library could not be reached: `library` holds downloaded songs instead.
    private(set) var isOffline = false
    private(set) var youtube: [YouTubeSong]?
    private(set) var youtubeIsCurrent = false
    private(set) var youtubeError: String?

    private let services: Services

    init(services: Services) {
        self.services = services
    }

    var isLoading: Bool { !query.isEmpty && (!libraryIsCurrent || (scope.includesYouTube && !youtubeIsCurrent)) }

    /// Nothing anywhere, and nothing more on the way.
    var foundNothing: Bool {
        libraryIsCurrent && (library?.isEmpty ?? true)
            && (!scope.includesYouTube || (youtubeIsCurrent && (youtube ?? []).isEmpty && youtubeError == nil))
    }

    var topResult: TopResult? {
        guard scope == .all, libraryIsCurrent, let library else { return nil }
        let wanted = SongMatcher.normalized(query)
        guard !wanted.isEmpty else { return nil }
        if let artist = library.artist?.first(where: { SongMatcher.normalized($0.name) == wanted }) { return .artist(artist) }
        if let album = library.album?.first(where: { SongMatcher.normalized($0.name) == wanted }) { return .album(album) }
        if let song = library.song?.first(where: { SongMatcher.normalized($0.title) == wanted }) { return .song(song) }
        return nil
    }

    /// Runs as a SwiftUI task: a new letter cancels it and starts another.
    func search(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return clear() }
        try? await Task.sleep(for: services.debounce)
        guard !Task.isCancelled else { return }

        // Results stay on screen, dimmed and inactive, until the new ones arrive: no flashing,
        // and no touching a song from the previous search.
        query = text
        libraryIsCurrent = false
        youtubeIsCurrent = false
        if !scope.includesYouTube {
            youtube = nil
            youtubeError = nil
        }

        let scope = scope
        let services = services
        await withTaskGroup(of: Answer.self) { group in
            group.addTask {
                do { return .library(.success(try await services.library(text, scope))) }
                catch { return .library(.failure(error)) }
            }
            if scope.includesYouTube {
                group.addTask {
                    do { return .youtube(.success(try await services.youtube(text))) }
                    catch { return .youtube(.failure(error)) }
                }
            }
            for await answer in group {
                guard !Task.isCancelled else { return }
                apply(answer, for: text)
            }
        }
    }

    /// Asks the library again, quietly, after a song was added or deleted. YouTube Music is not asked
    /// again: its order changes between searches, and the rows would move under the user's finger.
    func refreshLibrary() async {
        let text = query
        guard !text.isEmpty, libraryIsCurrent else { return }
        let scope = scope
        guard let found = try? await services.library(text, scope), !Task.isCancelled, text == query, scope == self.scope else { return }
        library = found
        isOffline = false
    }

    private enum Answer: Sendable {
        case library(Result<SearchResult, Error>)
        case youtube(Result<[YouTubeSong], Error>)
    }

    private func apply(_ answer: Answer, for text: String) {
        guard text == query else { return }
        switch answer {
        case .library(.success(let found)):
            library = found
            isOffline = false
        case .library(.failure(let error)):
            if error is CancellationError { return }
            library = services.offline(text)
            isOffline = true
        case .youtube(.success(let songs)):
            youtube = songs
            youtubeError = nil
        case .youtube(.failure(let error)):
            if error is CancellationError { return }
            youtube = []
            youtubeError = error.localizedDescription
        }
        switch answer {
        case .library: libraryIsCurrent = true
        case .youtube: youtubeIsCurrent = true
        }
    }

    private func clear() {
        query = ""
        library = nil
        youtube = nil
        youtubeError = nil
        libraryIsCurrent = false
        youtubeIsCurrent = false
        isOffline = false
    }

    // MARK: - Offline

    /// Downloaded songs and albums whose title, artist or album holds every word typed.
    static func offlineResults(_ text: String, songs: [Song], albums: [Album]) -> SearchResult {
        let words = SongMatcher.normalized(text).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return SearchResult() }
        func matches(_ fields: String?...) -> Bool {
            let haystack = SongMatcher.normalized(fields.compactMap { $0 }.joined(separator: " "))
            return words.allSatisfy(haystack.contains)
        }
        let foundSongs = songs.filter { matches($0.title, $0.artist, $0.album) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let foundAlbums = albums.filter { matches($0.name, $0.artist) }
        return SearchResult(artist: nil, album: foundAlbums, song: foundSongs)
    }
}

/// The last searches, shown when the field is empty. Kept on the phone.
struct RecentSearches {
    static let key = "recentSearches"
    static let limit = 10

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var all: [String] { defaults.stringArray(forKey: Self.key) ?? [] }

    func add(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        var list = all.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        list.insert(query, at: 0)
        defaults.set(Array(list.prefix(Self.limit)), forKey: Self.key)
    }

    func remove(_ query: String) {
        defaults.set(all.filter { $0 != query }, forKey: Self.key)
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}
