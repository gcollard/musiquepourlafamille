import Foundation
import Network

/// The queue and position, saved so that playback picks up where it stopped after the app is closed.
struct SavedPlayback: Codable, Equatable, Sendable {
    var queue: PlayerQueue
    var position: Double
}

struct PlaybackStore: Sendable {
    var fileURL = URL.applicationSupportDirectory.appending(path: "playback.json")

    func load() -> SavedPlayback? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(SavedPlayback.self, from: data)
    }

    func save(_ playback: SavedPlayback) {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(playback).write(to: fileURL, options: .atomic)
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

enum StreamingQuality {
    static let cellularBitRateKey = "cellularMaxBitRate"
    /// Debug launch argument (`-forceTranscode YES`) to test converted streams on Wi-Fi.
    static let forceTranscodeKey = "forceTranscode"
    static let defaultBitRate = 192
    static let choices = [96, 128, 192, 256, 320]

    /// kbps limit for the next stream, or nil for the original file.
    static func maxBitRate(onCellular: Bool, defaults: UserDefaults = .standard) -> Int? {
        guard onCellular || defaults.bool(forKey: forceTranscodeKey) else { return nil }
        let chosen = defaults.integer(forKey: cellularBitRateKey)
        return chosen > 0 ? chosen : defaultBitRate
    }
}

enum Scrobbling {
    /// A song counts as listened after half of it, or four minutes, like Last.fm.
    static func isListened(elapsed: Double, duration: Double) -> Bool {
        let threshold = duration > 0 ? min(duration / 2, 240) : 30
        return elapsed >= threshold
    }
}

/// Whether the phone is on cellular or another metered connection.
final class NetworkMonitor: @unchecked Sendable {
    static let shared = NetworkMonitor()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var expensive = false

    var isExpensive: Bool { lock.withLock { expensive } }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            lock.withLock { self.expensive = path.isExpensive }
        }
        monitor.start(queue: DispatchQueue(label: "NetworkMonitor"))
    }
}
