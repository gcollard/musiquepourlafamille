import SwiftUI

struct SearchView: View {
    let client: SubsonicClient

    @Environment(PlayerModel.self) private var player
    @Environment(LibraryModel.self) private var library
    @Environment(ImportCenter.self) private var imports
    @State private var text = ""
    @State private var model: SearchModel
    @State private var recentSearches: [String] = RecentSearches().all

    init(client: SubsonicClient, downloads: DownloadStore) {
        self.client = client
        let direct = YouTubeMusicDirect()
        let importer = ImporterClient(credentials: client.credentials)
        _model = State(initialValue: SearchModel(services: .init(
            library: { query, scope in
                let counts = scope.counts
                return try await client.search(query, artistCount: counts.artists, albumCount: counts.albums, songCount: counts.songs)
            },
            youtube: { query in
                // Searched straight from the phone, so it works even when the family server is
                // unreachable; the server's own search (ytmusicapi) is the fallback.
                do {
                    return try await direct.search(query)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return try await importer.search(query)
                }
            },
            offline: { [weak downloads] query in downloads?.offlineSearch(query) ?? SearchResult() }
        )))
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            content
                .navigationTitle("Rechercher")
                .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Titres, albums, artistes")
                .searchScopes($model.scope) {
                    ForEach(SearchModel.Scope.allCases) { Text($0.rawValue).tag($0) }
                }
                .autocorrectionDisabled()
                .onSubmit(of: .search) { remember() }
                .task(id: "\(text)|\(model.scope)") { await model.search(text) }
                .task(id: "\(library.serverRevision)|\(imports.revision)") { await model.refreshLibrary() }
                .libraryDestinations(client: client)
        }
    }

    @ViewBuilder
    private var content: some View {
        if text.trimmingCharacters(in: .whitespaces).isEmpty {
            EmptySearchView(
                client: client,
                recentSearches: recentSearches,
                recentImports: imports.recentSongs,
                onPick: { text = $0 },
                onRemove: { query in
                    RecentSearches().remove(query)
                    recentSearches = RecentSearches().all
                },
                onClear: {
                    RecentSearches().clear()
                    recentSearches = []
                }
            )
        } else if model.query.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.foundNothing {
            ContentUnavailableView.search(text: model.query)
        } else {
            results
        }
    }

    // MARK: - Results

    private var results: some View {
        let found = model.library ?? SearchResult()
        let songs = found.song ?? []
        let limits = model.scope.counts
        return List {
            if model.isOffline {
                Label("Serveur injoignable : résultats parmi vos téléchargements.", systemImage: "wifi.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let top = model.topResult {
                Section("Meilleur résultat") { topResultRow(top) }
                    .libraryResults(current: model.libraryIsCurrent)
            }
            if let artists = found.artist, !artists.isEmpty {
                Section {
                    ForEach(artists) { artist in
                        NavigationLink(value: artist) { ArtistRow(client: client, artist: artist) }
                            .simultaneousGesture(TapGesture().onEnded { remember() })
                    }
                } header: {
                    header("Artistes", showsAll: artists.count >= limits.artists, scope: .artists)
                }
                .libraryResults(current: model.libraryIsCurrent)
            }
            if let albums = found.album, !albums.isEmpty {
                Section {
                    ForEach(albums) { album in
                        NavigationLink(value: album) { AlbumRow(client: client, album: album) }
                            .simultaneousGesture(TapGesture().onEnded { remember() })
                            .contextMenu { ItemMenu(client: client, item: .album(album)) }
                    }
                } header: {
                    header("Albums", showsAll: albums.count >= limits.albums, scope: .albums)
                }
                .libraryResults(current: model.libraryIsCurrent)
            }
            if !songs.isEmpty {
                Section {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        Button {
                            remember()
                            player.play(songs, startingAt: index)
                        } label: {
                            SongRow(client: client, song: song, isCurrent: player.current?.id == song.id, showsDuration: true)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { ItemMenu(client: client, item: .song(song)) }
                    }
                } header: {
                    header("Titres", showsAll: songs.count >= limits.songs, scope: .songs)
                }
                .libraryResults(current: model.libraryIsCurrent)
            }
            if model.scope.includesYouTube {
                youtubeSection
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
    }

    private func header(_ title: String, showsAll: Bool, scope: SearchModel.Scope) -> some View {
        HStack {
            Text(title)
            Spacer()
            if model.scope == .all && showsAll {
                Button("Voir tout") { model.scope = scope }
                    .font(.subheadline)
                    .textCase(nil)
            }
        }
    }

    @ViewBuilder
    private func topResultRow(_ top: SearchModel.TopResult) -> some View {
        switch top {
        case .artist(let artist):
            NavigationLink(value: artist) {
                TopResultLabel(client: client, cover: artist.coverArt, title: artist.name, kind: "Artiste", round: true)
            }
            .simultaneousGesture(TapGesture().onEnded { remember() })
        case .album(let album):
            NavigationLink(value: album) {
                TopResultLabel(client: client, cover: album.coverArt, title: album.name, kind: ["Album", album.artist].compactMap { $0 }.joined(separator: " · "))
            }
            .simultaneousGesture(TapGesture().onEnded { remember() })
            .contextMenu { ItemMenu(client: client, item: .album(album)) }
        case .song(let song):
            Button {
                remember()
                player.playNow(song)
            } label: {
                TopResultLabel(client: client, cover: song.coverArt, title: song.title, kind: ["Titre", song.artist].compactMap { $0 }.joined(separator: " · "))
            }
            .buttonStyle(.plain)
            .contextMenu { ItemMenu(client: client, item: .song(song)) }
        }
    }

    // MARK: - YouTube Music

    /// Songs that are not in the library yet: playing one also adds it, "+" adds it without playing.
    private var youtubeSection: some View {
        Section {
            if let error = model.youtubeError {
                HStack {
                    Label(error, systemImage: "wifi.exclamationmark")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Réessayer") { Task { await model.search(text) } }
                        .buttonStyle(.bordered)
                }
            }
            ForEach(model.youtube ?? []) { song in
                let status = status(of: song)
                YouTubeSongRow(
                    song: song,
                    status: status,
                    isPlaying: isPlaying(song, status),
                    onPlay: { play(song, status) },
                    onAdd: { add(song) }
                )
                .contextMenu { youtubeMenu(song, status) }
                .opacity(model.youtubeIsCurrent ? 1 : 0.4)
                .disabled(!model.youtubeIsCurrent)
            }
        } header: {
            HStack(spacing: 8) {
                Text("YouTube Music")
                if !model.youtubeIsCurrent { ProgressView().controlSize(.small) }
            }
        } footer: {
            if !(model.youtube ?? []).isEmpty {
                Text("Toucher un titre pour l’écouter : il s’ajoute aussi à la bibliothèque. \u{2295} l’ajoute sans l’écouter.")
            }
        }
    }

    private func status(of song: YouTubeSong) -> YouTubeSongRow.Status {
        switch imports.state(of: song) {
        case .done(let found?): return .inLibrary(found)
        case .preparing, .uploading: return .importing
        case .failed(let message): return .failed(message)
        case .done(nil): return .added
        case nil:
            let known = (model.library?.song ?? []) + imports.recentSongs
            return SongMatcher.match(song, in: known).map(YouTubeSongRow.Status.inLibrary) ?? .new
        }
    }

    private func isPlaying(_ song: YouTubeSong, _ status: YouTubeSongRow.Status) -> Bool {
        guard let current = player.current?.id else { return false }
        if case .inLibrary(let found) = status, found.id == current { return true }
        return current == ImporterClient.previewSong(song).id
    }

    private enum Placement { case now, next, last }

    private func play(_ song: YouTubeSong, _ status: YouTubeSongRow.Status, _ placement: Placement = .now) {
        remember()
        if case .inLibrary(let found) = status {
            return enqueue(found, placement)
        }
        Task {
            // A failure is shown on the row.
            guard let preview = try? await imports.previewSong(for: song) else { return }
            enqueue(preview, placement)
            imports.importSong(song)
        }
    }

    private func enqueue(_ song: Song, _ placement: Placement) {
        switch placement {
        case .now: player.playNow(song)
        case .next: player.playNext([song])
        case .last: player.addToQueue([song])
        }
    }

    private func add(_ song: YouTubeSong) {
        remember()
        imports.importSong(song)
    }

    @ViewBuilder
    private func youtubeMenu(_ song: YouTubeSong, _ status: YouTubeSongRow.Status) -> some View {
        if case .inLibrary(let found) = status {
            ItemMenu(client: client, item: .song(found))
        } else {
            Button("Lire", systemImage: "play") { play(song, status) }
            Button("Lire ensuite", systemImage: "text.line.first.and.arrowtriangle.forward") { play(song, status, .next) }
            Button("Ajouter à la file d’attente", systemImage: "text.line.last.and.arrowtriangle.forward") { play(song, status, .last) }
            switch status {
            case .new, .failed:
                Button("Ajouter à la bibliothèque", systemImage: "plus.circle") { add(song) }
            case .importing, .added, .inLibrary:
                EmptyView()
            }
        }
    }

    /// Keeps the search for next time, once the user did something with its results.
    private func remember() {
        RecentSearches().add(text)
        recentSearches = RecentSearches().all
    }
}

private extension View {
    /// Results of an earlier search stay visible, dimmed and inactive, until the new ones arrive.
    func libraryResults(current: Bool) -> some View {
        opacity(current ? 1 : 0.4).disabled(!current)
    }
}

// MARK: - Rows

private struct ArtistRow: View {
    let client: SubsonicClient
    let artist: Artist

    var body: some View {
        HStack(spacing: 12) {
            CoverArtView(client: client, id: artist.coverArt, size: 150, placeholder: "music.mic")
                .frame(width: 44, height: 44)
                .clipShape(Circle())
            Text(artist.name)
        }
    }
}

private struct AlbumRow: View {
    let client: SubsonicClient
    let album: Album

    var body: some View {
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
}

private struct TopResultLabel: View {
    let client: SubsonicClient
    let cover: String?
    let title: String
    let kind: String
    var round = false

    var body: some View {
        HStack(spacing: 16) {
            CoverArtView(client: client, id: cover, size: 300, placeholder: round ? "music.mic" : "music.note")
                .frame(width: 80, height: 80)
                .clipShape(round ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 6)))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.bold()).lineLimit(2)
                Text(kind).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

struct YouTubeSongRow: View {
    enum Status: Equatable {
        case new, importing, added
        case inLibrary(Song)
        case failed(String)
    }

    let song: YouTubeSong
    let status: Status
    let isPlaying: Bool
    let onPlay: () -> Void
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    RemoteCover(url: song.thumbnailUrl.flatMap(URL.init(string:)))
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .foregroundStyle(isPlaying ? Theme.accent : .primary)
                            .lineLimit(1)
                        if case .failed(let message) = status {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        } else {
                            Text(song.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if !song.formattedDuration.isEmpty {
                        Text(song.formattedDuration)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Écoute ce titre et l’ajoute à la bibliothèque du serveur.")
            badge.frame(width: 28, height: 28)
        }
    }

    @ViewBuilder
    private var badge: some View {
        switch status {
        case .new:
            Button(action: onAdd) {
                Image(systemName: "plus.circle").font(.title3).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Ajouter à la bibliothèque sans écouter")
        case .importing:
            ProgressRing(fraction: nil).frame(width: 14, height: 14)
                .accessibilityLabel("Ajout en cours")
        case .added, .inLibrary:
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Dans la bibliothèque")
        case .failed:
            Button(action: onAdd) {
                Image(systemName: "arrow.clockwise.circle").font(.title3).foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Échec de l’ajout : réessayer")
        }
    }
}

// MARK: - Empty field

private struct EmptySearchView: View {
    let client: SubsonicClient
    let recentSearches: [String]
    let recentImports: [Song]
    let onPick: (String) -> Void
    let onRemove: (String) -> Void
    let onClear: () -> Void

    @Environment(PlayerModel.self) private var player

    var body: some View {
        if recentSearches.isEmpty && recentImports.isEmpty {
            ContentUnavailableView(
                "Rechercher",
                systemImage: "magnifyingglass",
                description: Text("Un titre, un album ou un artiste, dans la bibliothèque et sur YouTube Music.")
            )
        } else {
            List {
                if !recentSearches.isEmpty {
                    Section {
                        ForEach(recentSearches, id: \.self) { query in
                            Button { onPick(query) } label: {
                                Label(query, systemImage: "clock.arrow.circlepath")
                                    .foregroundStyle(.primary)
                            }
                            .swipeActions {
                                Button("Retirer", systemImage: "xmark") { onRemove(query) }.tint(.red)
                            }
                        }
                    } header: {
                        HStack {
                            Text("Recherches récentes")
                            Spacer()
                            Button("Effacer", action: onClear).font(.subheadline).textCase(nil)
                        }
                    }
                }
                if !recentImports.isEmpty {
                    Section("Ajoutés récemment depuis YouTube Music") {
                        ForEach(Array(recentImports.enumerated()), id: \.element.id) { index, song in
                            Button { player.play(recentImports, startingAt: index) } label: {
                                SongRow(client: client, song: song, isCurrent: player.current?.id == song.id, showsDuration: true)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { ItemMenu(client: client, item: .song(song)) }
                        }
                    }
                }
            }
            .listStyle(.plain)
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
