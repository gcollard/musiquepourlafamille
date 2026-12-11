import SwiftUI

/// Small icon after a song: downloaded, downloading, or failed. Nothing when not downloaded.
struct DownloadBadge: View {
    let songID: String

    @Environment(DownloadStore.self) private var downloads

    var body: some View {
        switch downloads.state(of: songID) {
        case .none:
            EmptyView()
        case .done:
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Téléchargé")
        case .waiting:
            Image(systemName: "arrow.down.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("En attente de téléchargement")
        case .downloading(let fraction):
            ProgressRing(fraction: fraction)
                .frame(width: 12, height: 12)
                .accessibilityLabel("Téléchargement en cours")
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityLabel("Échec du téléchargement")
        }
    }
}

struct ProgressRing: View {
    /// nil when the size is unknown: the ring spins.
    let fraction: Double?

    var body: some View {
        if let fraction {
            ZStack {
                Circle().stroke(.secondary.opacity(0.3), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: max(0.03, fraction))
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        } else {
            ProgressView().controlSize(.mini)
        }
    }
}

/// Toolbar button on an album or playlist: download it, see progress, or remove the download.
struct CollectionDownloadButton: View {
    let kind: DownloadedCollection.Kind
    let itemID: String
    let download: () async -> Void

    @Environment(DownloadStore.self) private var downloads
    @State private var isConfirmingRemoval = false
    @State private var isStarting = false

    var body: some View {
        Group {
            if let saved = downloads.collection(kind, itemID) {
                let (done, total) = downloads.progress(of: saved)
                Button {
                    isConfirmingRemoval = true
                } label: {
                    if done == total {
                        Label("Téléchargé", systemImage: "arrow.down.circle.fill")
                    } else {
                        // Progress of the whole collection, in songs.
                        ProgressRing(fraction: total == 0 ? 0 : Double(done) / Double(total))
                            .frame(width: 20, height: 20)
                            .accessibilityLabel("Téléchargement : \(done) sur \(total)")
                    }
                }
                .tint(Theme.accent)
            } else {
                Button("Télécharger", systemImage: "arrow.down.circle") {
                    isStarting = true
                    Task {
                        await download()
                        isStarting = false
                    }
                }
                .disabled(isStarting)
            }
        }
        .confirmationDialog("Supprimer le téléchargement ?", isPresented: $isConfirmingRemoval, titleVisibility: .visible) {
            Button("Supprimer", role: .destructive) {
                downloads.removeCollection(id: DownloadedCollection.id(kind, itemID))
            }
        } message: {
            Text("La musique restera disponible en streaming.")
        }
    }
}

/// The Téléchargés section of the library. Works with no network.
struct DownloadsList: View {
    let client: SubsonicClient

    @Environment(DownloadStore.self) private var downloads
    @Environment(PlayerModel.self) private var player

    var body: some View {
        let collections = downloads.index.collections
        let singles = downloads.index.singleSongs
        Group {
            if collections.isEmpty && singles.isEmpty {
                ContentUnavailableView(
                    "Aucun téléchargement",
                    systemImage: "arrow.down.circle",
                    description: Text("Touchez ↓ sur un album ou une playlist, ou maintenez un titre appuyé, pour l’écouter sans réseau.")
                )
            } else {
                List {
                    status
                    if !collections.isEmpty {
                        Section("Albums et playlists") {
                            ForEach(collections) { saved in
                                link(for: saved)
                                .swipeActions {
                                    Button("Supprimer", systemImage: "trash") { downloads.removeCollection(id: saved.id) }
                                        .tint(.red)
                                }
                            }
                        }
                    }
                    if !singles.isEmpty {
                        Section("Titres") {
                            ForEach(Array(singles.enumerated()), id: \.element.id) { index, song in
                                Button { player.play(singles, startingAt: index) } label: {
                                    SongRow(client: client, song: song, isCurrent: player.current?.id == song.id, showsDuration: true)
                                }
                                .buttonStyle(.plain)
                                .contextMenu { ItemMenu(client: client, item: .song(song)) }
                                .swipeActions {
                                    Button("Supprimer", systemImage: "trash") { downloads.removeSingle(song.id) }
                                        .tint(.red)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .refreshable { await downloads.sync() }
    }

    @ViewBuilder
    private var status: some View {
        if downloads.pendingCount > 0 || downloads.failedCount > 0 {
            Section {
                if downloads.pendingCount > 0 {
                    Label("\(downloads.pendingCount) titre(s) en cours de téléchargement", systemImage: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                }
                if downloads.failedCount > 0 {
                    HStack {
                        Label("\(downloads.failedCount) titre(s) en échec", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                        Spacer()
                        Button("Réessayer") { Task { await downloads.sync() } }
                            .buttonStyle(.bordered)
                    }
                }
            }
            .font(.subheadline)
        }
    }

    /// Opens the album or playlist as saved, so it works offline; the screen refreshes it from the server when it can.
    @ViewBuilder
    private func link(for saved: DownloadedCollection) -> some View {
        switch saved.kind {
        case .album:
            if let album = downloads.offlineAlbum(id: saved.itemID) {
                NavigationLink(value: album) { row(for: saved) }
            }
        case .playlist:
            if let playlist = downloads.offlinePlaylist(id: saved.itemID) {
                NavigationLink(value: playlist) { row(for: saved) }
            }
        }
    }

    private func row(for saved: DownloadedCollection) -> some View {
        let (done, total) = downloads.progress(of: saved)
        return HStack(spacing: 12) {
            CoverArtView(client: client, id: saved.coverArt, size: 150, placeholder: saved.kind == .album ? "square.stack" : "music.note.list")
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(saved.name).lineLimit(1)
                Group {
                    if done < total {
                        Text("\(done) sur \(total) titres")
                    } else {
                        Text([saved.kind == .album ? "Album" : "Playlist", saved.artist].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            if done == total {
                Image(systemName: "arrow.down.circle.fill").font(.caption).foregroundStyle(Theme.accent)
            } else {
                ProgressRing(fraction: total == 0 ? 0 : Double(done) / Double(total)).frame(width: 14, height: 14)
            }
        }
    }
}

/// Réglages › Téléchargements.
struct DownloadSettingsSection: View {
    @Environment(DownloadStore.self) private var downloads
    @State private var isConfirmingDeletion = false
    @State private var storageUsed: Int64 = 0

    var body: some View {
        Section {
            LabeledContent("Espace utilisé", value: ByteCountFormatter.string(fromByteCount: storageUsed, countStyle: .file))
            Button("Supprimer tous les téléchargements", role: .destructive) { isConfirmingDeletion = true }
                .disabled(downloads.index.collections.isEmpty && downloads.index.singles.isEmpty)
        } header: {
            Text("Téléchargements")
        } footer: {
            Text("Les titres téléchargés s’écoutent sans réseau. Les playlists téléchargées récupèrent les nouveaux titres à l’ouverture de l’app.")
        }
        .task(id: downloads.index) { storageUsed = downloads.storageUsed() }
        .confirmationDialog("Supprimer tous les téléchargements ?", isPresented: $isConfirmingDeletion, titleVisibility: .visible) {
            Button("Tout supprimer", role: .destructive) {
                downloads.removeAll()
                storageUsed = downloads.storageUsed()
            }
        } message: {
            Text("La musique restera disponible en streaming.")
        }
    }
}
