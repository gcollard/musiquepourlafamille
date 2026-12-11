import SwiftUI
import UIKit

@MainActor
final class CoverArtCache {
    static let shared = CoverArtCache()

    private let images = NSCache<NSURL, UIImage>()

    func image(for url: URL) async -> UIImage? {
        if let cached = images.object(forKey: url as NSURL) { return cached }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let image = UIImage(data: data)
        else { return nil }
        images.setObject(image, forKey: url as NSURL)
        return image
    }

    func image(atFile file: URL) -> UIImage? {
        if let cached = images.object(forKey: file as NSURL) { return cached }
        guard let image = UIImage(contentsOfFile: file.path) else { return nil }
        images.setObject(image, forKey: file as NSURL)
        return image
    }

    func removeAll() {
        images.removeAllObjects()
        URLCache.shared.removeAllCachedResponses()
    }
}

struct CoverArtView: View {
    let client: SubsonicClient
    let id: String?
    /// Pixels requested from the server.
    var size = 400
    var placeholder = "music.note"

    @State private var image: UIImage?

    var body: some View {
        Theme.surface
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: placeholder)
                        .font(.title)
                        .foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: id) {
                guard let id else { return }
                // A full URL means the song is not on the server yet (a YouTube Music preview).
                if SubsonicClient.isDirectCover(id) {
                    guard let direct = URL(string: id) else { return }
                    image = await CoverArtCache.shared.image(for: direct)
                    return
                }
                // Saved with downloads, so covers show offline.
                if let saved = CoverArtCache.shared.image(atFile: OfflineCovers.fileURL(id: id)) {
                    image = saved
                    return
                }
                image = await CoverArtCache.shared.image(for: client.coverArtURL(id: id, size: size))
            }
    }
}

/// Loads a value, and shows a spinner or a retry button until it is there.
struct LoadingView<Value: Sendable, Content: View>: View {
    let load: @Sendable () async throws -> Value
    @ViewBuilder let content: (Value) -> Content

    @State private var value: Value?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let value {
                content(value)
                    .refreshable { await reload() }
            } else if let errorMessage {
                LoadFailedView(message: errorMessage, retry: reload)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            if value == nil { await reload() }
        }
    }

    private func reload() async {
        errorMessage = nil
        do {
            value = try await load()
        } catch is CancellationError {
            // The view went away.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
