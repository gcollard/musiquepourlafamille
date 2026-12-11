import SwiftUI

struct SearchView: View {
    let client: SubsonicClient

    @Environment(PlayerModel.self) private var player
    @Environment(\.openURL) private var openURL
    @State private var query = ""
    @State private var results: SearchResult?
    @State private var errorMessage: String?
    @State private var youtubeResults: [YouTubeSong]?
    @State private var youtubeError: String?
    /// Where each YouTube Music import stands, by song. Kept across searches.
    @State private var imports: [String: ImportState] = [:]

    fileprivate enum ImportState {
        case importing, done
        case failed(String)
        /// The server could not be reached: the song opens in the YouTube Music app instead.
        case offline
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var importer: ImporterClient { ImporterClient(credentials: client.credentials) }
    private var direct: YouTubeMusicDirect { YouTubeMusicDirect() }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Rechercher")
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Titres, albums, artistes")
                .autocorrectionDisabled()
                .task(id: trimmedQuery) { await search(trimmedQuery) }
                .libraryDestinations(client: client)
        }
    }

    @ViewBuilder
    private var content: some View {
        if trimmedQuery.isEmpty {
            ContentUnavailableView(
                "Rechercher dans la bibliothèque",
                systemImage: "magnifyingglass",
                description: Text("Un titre, un album ou un artiste.")
            )
        } else if let errorMessage {
            LoadFailedView(message: errorMessage) { await search(trimmedQuery) }
        } else if let results {
            if results.isEmpty && (youtubeResults ?? []).isEmpty && youtubeError == nil {
                ContentUnavailableView.search(text: trimmedQuery)
            } else {
                list(results)
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func list(_ results: SearchResult) -> some View {
        let songs = results.song ?? []
        let youtubeSongs = youtubeResults ?? []
        return List {
            if let artists = results.artist, !artists.isEmpty {
                Section("Artistes") {
                    ForEach(artists) { artist in
                        NavigationLink(value: artist) {
                            HStack(spacing: 12) {
                                CoverArtView(client: client, id: artist.coverArt, size: 150, placeholder: "music.mic")
                                    .frame(width: 44, height: 44)
                                    .clipShape(Circle())
                                Text(artist.name)
                            }
                        }
                    }
                }
            }
            if let albums = results.album, !albums.isEmpty {
                Section("Albums") {
                    ForEach(albums) { album in
                        NavigationLink(value: album) {
                            HStack(spacing: 12) {
                                CoverArtView(client: client, id: album.coverArt, size: 150)
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(album.name).lineLimit(1)
                                    Text(album.artist ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        .contextMenu { ItemMenu(client: client, item: .album(album)) }
                    }
                }
            }
            if !songs.isEmpty {
                Section("Titres") {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        Button { player.play(songs, startingAt: index) } label: {
                            SongRow(client: client, song: song, isCurrent: player.current?.id == song.id, showsDuration: true)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { ItemMenu(client: client, item: .song(song)) }
                    }
                }
            }
            youtubeSection(youtubeSongs)
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
    }

    // MARK: - YouTube Music

    /// Songs from YouTube Music: touching one downloads it on the server and adds it to the library.
    @ViewBuilder
    private func youtubeSection(_ songs: [YouTubeSong]) -> some View {
        Section {
            if let youtubeError {
                HStack {
                    Label(youtubeError, systemImage: "wifi.exclamationmark")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Réessayer") { Task { await search(trimmedQuery) } }
                        .buttonStyle(.bordered)
                }
            }
            ForEach(songs) { song in
                YouTubeSongRow(song: song, state: imports[song.videoId]) { await openSong(song) }
            }
        } header: {
            if !songs.isEmpty || youtubeError != nil {
                Text("YouTube Music")
            }
        } footer: {
            if !songs.isEmpty {
                Text("Toucher un titre : il se joue tout de suite, pendant que le serveur l’ajoute à la bibliothèque. Sans serveur, il s’ouvre dans l’app YouTube Music.")
            }
        }
    }

    /// Touching a YouTube Music song plays it right away while the server imports it.
    /// When the server cannot be reached, the official YouTube Music app takes over.
    private func openSong(_ song: YouTubeSong) async {
        let preview = ImporterClient.previewSong(song)
        switch imports[song.videoId] {
        case .offline:
            openInYouTubeMusic(song)
            return
        case .importing, .done:
            player.play([preview])
            return
        case .failed, nil:
            break  // (re)start the import below
        }

        do {
            // The import request doubles as the server probe: it fails right away when
            // the server cannot be reached.
            let jobID = try await importer.importSong(song)
            imports[song.videoId] = .importing
            player.play([preview])
            await pollImport(jobID, song)
        } catch is CancellationError {
        } catch ImporterError.unreachable {
            imports[song.videoId] = .offline
            openInYouTubeMusic(song)
        } catch {
            imports[song.videoId] = .failed(error.localizedDescription)
        }
    }

    /// Follows the server's import until it is done or failed.
    private func pollImport(_ jobID: String, _ song: YouTubeSong) async {
        while true {
            do {
                try await Task.sleep(for: .seconds(2))
                let job = try await importer.job(id: jobID)
                switch job.state {
                case .done:
                    imports[song.videoId] = .done
                    return
                case .failed:
                    imports[song.videoId] = .failed(job.error ?? "erreur inconnue")
                    return
                case .queued, .downloading, .tagging, .scanning:
                    continue
                }
            } catch is CancellationError {
                return
            } catch {
                imports[song.videoId] = .failed(error.localizedDescription)
                return
            }
        }
    }

    private func openInYouTubeMusic(_ song: YouTubeSong) {
        if let url = URL(string: "https://music.youtube.com/watch?v=\(song.videoId)") {
            openURL(url)
        }
    }

    // MARK: - Library search

    private func search(_ text: String) async {
        guard !text.isEmpty else {
            results = nil
            youtubeResults = nil
            youtubeError = nil
            return
        }
        // Wait for a pause in typing; a new letter cancels this task.
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }

        async let libraryResults = client.search(text)
        async let youtubeMatches = searchYouTubeMusic(text)
        do {
            let found = try await libraryResults
            guard !Task.isCancelled else { return }
            results = found
            errorMessage = nil
            // YouTube Music can fail on its own; the library results stay usable.
            do {
                youtubeResults = try await youtubeMatches
                youtubeError = nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                youtubeResults = []
                youtubeError = error.localizedDescription
            }
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// YouTube Music is searched straight from the phone, so it works even when the
    /// family's server is unreachable; the server's own search (ytmusicapi) is the fallback.
    private func searchYouTubeMusic(_ text: String) async throws -> [YouTubeSong] {
        do {
            return try await direct.search(text)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return try await importer.search(text)
        }
    }
}

// MARK: - YouTube Music rows

private struct YouTubeSongRow: View {
    let song: YouTubeSong
    let state: SearchView.ImportState?
    let onOpen: () async -> Void

    var body: some View {
        Button {
            Task { await onOpen() }
        } label: {
            HStack(spacing: 12) {
                RemoteCover(url: song.thumbnailUrl.flatMap(URL.init(string:)))
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title).lineLimit(1)
                    Text(song.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if !song.formattedDuration.isEmpty {
                    Text(song.formattedDuration)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                badge
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Écoute ce titre et l’ajoute à la bibliothèque du serveur.")
    }

    @ViewBuilder
    private var badge: some View {
        switch state {
        case .importing:
            ProgressRing(fraction: nil).frame(width: 12, height: 12)
                .accessibilityLabel("Import en cours")
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Ajouté à la bibliothèque")
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityLabel("Échec de l’import : touchez pour réessayer")
        case .offline:
            Image(systemName: "arrow.up.forward.app")
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Serveur injoignable : ouvre YouTube Music")
        case nil:
            Image(systemName: "plus.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Ajouter à la bibliothèque")
        }
    }
}

/// Cover art from a URL on the web, for songs that are not in the library yet.
struct RemoteCover: View {
    let url: URL?

    @State private var image: UIImage?

    var body: some View {
        Theme.surface
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note")
                        .font(.title)
                        .foregroundStyle(.secondary)
                }
            }
            .clipped()
            .task(id: url) {
                guard let url else { return }
                image = await CoverArtCache.shared.image(for: url)
            }
    }
}
