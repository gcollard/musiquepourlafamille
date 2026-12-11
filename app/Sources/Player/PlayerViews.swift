import AVKit
import CoreImage
import SwiftUI

/// The bar above the tabs: current song, play/pause and next. Tapping it opens the full player.
struct MiniPlayer: View {
    let client: SubsonicClient
    let open: () -> Void

    @Environment(PlayerModel.self) private var player

    var body: some View {
        if let song = player.current {
            HStack(spacing: 12) {
                CoverArtView(client: client, id: song.coverArt, size: 150)
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let error = player.errorMessage {
                        Text(error).font(.caption).foregroundStyle(.red).lineLimit(1)
                    } else {
                        Text(song.artist ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                PlayPauseButton(font: .title2)
                Button("Suivant", systemImage: "forward.fill", action: player.next)
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .frame(width: 40, height: 40)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
            .overlay(alignment: .bottom) {
                ProgressBar(fraction: player.duration > 0 ? player.elapsed / player.duration : 0)
                    .padding(.horizontal, 10)
            }
            .foregroundStyle(.white)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Ouvre le lecteur")
        }
    }
}

private struct ProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(.white.opacity(0.2))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white).frame(width: proxy.size.width * min(max(fraction, 0), 1))
                }
        }
        .frame(height: 2)
    }
}

private struct PlayPauseButton: View {
    var font: Font

    @Environment(PlayerModel.self) private var player

    var body: some View {
        Button(player.isPlaying ? "Pause" : "Lecture", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
            player.togglePlayPause()
        }
        .labelStyle(.iconOnly)
        .font(font)
        .frame(width: 44, height: 44)
        .contentTransition(.symbolEffect(.replace))
    }
}

// MARK: - Full player

struct NowPlayingView: View {
    let client: SubsonicClient

    @Environment(PlayerModel.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var background = Theme.surface
    @State private var dragPosition: Double?
    @State private var isShowingQueue = false
    @State private var addingToPlaylist: Song?
    @State private var inspiringSong: Song?
    @Environment(LibraryModel.self) private var library

    var body: some View {
        VStack(spacing: 24) {
            header
            if let song = player.current {
                CoverArtView(client: client, id: song.coverArt, size: 800)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .shadow(radius: 20)
                    .scaleEffect(player.isPlaying ? 1 : 0.9)
                    .animation(.spring, value: player.isPlaying)
                    .frame(maxHeight: .infinity)

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(song.title).font(.title2.bold()).lineLimit(1)
                        Text(song.artist ?? "").foregroundStyle(.secondary).lineLimit(1)
                        if let error = player.errorMessage {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // A YouTube Music preview is not on the server until its import ends.
                    if !ImporterClient.isPreviewID(song.id) {
                        let isFavorite = library.isFavorite(song)
                        Button(isFavorite ? "Retirer des favoris" : "Ajouter aux favoris", systemImage: isFavorite ? "heart.fill" : "heart") {
                            Task { await library.toggleFavorite(song) }
                        }
                        .labelStyle(.iconOnly)
                        .font(.title2)
                        .foregroundStyle(isFavorite ? Theme.accent : .white)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44)
                    }
                }

                seekBar
                controls
                HStack {
                    AirPlayButton().frame(width: 44, height: 44)
                    Spacer()
                    Button("File d’attente", systemImage: "list.bullet") { isShowingQueue = true }
                        .labelStyle(.iconOnly)
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
            } else {
                ContentUnavailableView("Rien en cours de lecture", systemImage: "music.note")
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [background, .black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.6), value: background)
        }
        .task(id: player.current?.coverArt) { await loadBackground() }
        .sheet(isPresented: $isShowingQueue) { QueueView(client: client) }
        .sheet(item: $addingToPlaylist) { song in AddToPlaylistSheet { [song] } }
        .sheet(item: $inspiringSong) { InspiredPlaylistsSheet(client: client, seed: $0) }
        .libraryErrorAlert()
    }

    private var header: some View {
        HStack {
            Button("Fermer", systemImage: "chevron.down") { dismiss() }
                .labelStyle(.iconOnly)
                .font(.title3)
                .frame(width: 44, height: 44)
            Spacer()
            Text(player.current?.album ?? "")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer()
            Menu("Plus", systemImage: "ellipsis") {
                if let song = player.current, !ImporterClient.isPreviewID(song.id) {
                    Button("Ajouter à une playlist…", systemImage: "music.note.list") { addingToPlaylist = song }
                    Button("Playlists inspirées de ce titre", systemImage: "sparkles") { inspiringSong = song }
                } else {
                    Text("Ce titre s’ajoute à la bibliothèque…")
                }
            }
            .labelStyle(.iconOnly)
            .font(.title3)
            .frame(width: 44, height: 44)
        }
    }

    private var seekBar: some View {
        let duration = max(player.duration, 1)
        let shown = dragPosition ?? player.elapsed
        return VStack(spacing: 2) {
            Slider(
                value: Binding(get: { min(shown, duration) }, set: { dragPosition = $0 }),
                in: 0...duration
            ) { editing in
                if !editing, let dragPosition {
                    player.seek(to: dragPosition)
                    self.dragPosition = nil
                }
            }
            .tint(.white)
            .accessibilityLabel("Position")
            .accessibilityValue("\(Self.format(shown)) sur \(Self.format(player.duration))")
            HStack {
                Text(Self.format(shown))
                Spacer()
                Text("-" + Self.format(max(player.duration - shown, 0)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        HStack {
            Button("Aléatoire", systemImage: "shuffle", action: player.toggleShuffle)
                .foregroundStyle(player.queue.isShuffled ? Theme.accent : .white)
                .accessibilityValue(player.queue.isShuffled ? "activé" : "désactivé")
            Spacer()
            Button("Précédent", systemImage: "backward.fill", action: player.previous)
                .font(.title)
            Spacer()
            Button(player.isPlaying ? "Pause" : "Lecture", systemImage: player.isPlaying ? "pause.circle.fill" : "play.circle.fill") {
                player.togglePlayPause()
            }
            .font(.system(size: 64))
            .contentTransition(.symbolEffect(.replace))
            .overlay {
                if player.isBuffering && player.isPlaying { ProgressView().tint(.black) }
            }
            Spacer()
            Button("Suivant", systemImage: "forward.fill", action: player.next)
                .font(.title)
            Spacer()
            Button(repeatLabel, systemImage: player.queue.repeatMode == .one ? "repeat.1" : "repeat", action: player.cycleRepeatMode)
                .foregroundStyle(player.queue.repeatMode == .off ? .white : Theme.accent)
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .buttonStyle(.plain)
    }

    private var repeatLabel: String {
        switch player.queue.repeatMode {
        case .off: "Répéter : non"
        case .all: "Répéter : tout"
        case .one: "Répéter : ce titre"
        }
    }

    private func loadBackground() async {
        guard let id = player.current?.coverArt,
              let url = client.coverImageURL(id: id, size: 800),
              let image = await CoverArtCache.shared.image(for: url)
        else { return }
        if let color = await Task.detached(operation: { averageColor(of: image) }).value {
            background = color
        }
    }

    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The cover's average color, darkened so white text stays readable.
private func averageColor(of image: UIImage) -> Color? {
    guard let input = CIImage(image: image),
          let filter = CIFilter(name: "CIAreaAverage", parameters: [
              kCIInputImageKey: input,
              kCIInputExtentKey: CIVector(cgRect: input.extent),
          ]),
          let output = filter.outputImage
    else { return nil }
    var pixel = [UInt8](repeating: 0, count: 4)
    CIContext(options: [.workingColorSpace: NSNull()]).render(
        output, toBitmap: &pixel, rowBytes: 4,
        bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil
    )
    let scale = 0.65 / 255
    return Color(red: Double(pixel[0]) * scale, green: Double(pixel[1]) * scale, blue: Double(pixel[2]) * scale)
}

private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(Theme.accent)
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - Queue

struct QueueView: View {
    let client: SubsonicClient

    @Environment(PlayerModel.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let current = player.queue.current {
                    Section("En cours") {
                        SongRow(client: client, song: current.song, isCurrent: true)
                    }
                }
                Section("À suivre") {
                    if player.queue.upNext.isEmpty {
                        Text("Rien d’autre dans la file d’attente.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(player.queue.upNext) { item in
                        Button { player.jump(to: item.id) } label: {
                            SongRow(client: client, song: item.song, isCurrent: false)
                        }
                        .buttonStyle(.plain)
                    }
                    .onMove(perform: player.moveUpNext)
                    .onDelete(perform: player.removeUpNext)
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("File d’attente")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Effacer", action: player.clearUpNext)
                        .disabled(player.queue.upNext.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { dismiss() }
                }
            }
        }
    }
}
