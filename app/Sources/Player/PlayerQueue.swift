import Foundation

enum RepeatMode: String, Codable, Sendable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
}

/// One place in the queue. The same song can be queued twice, so items have their own id.
struct QueueItem: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let song: Song

    init(_ song: Song, id: UUID = UUID()) {
        self.id = id
        self.song = song
    }
}

/// What plays and in which order. No audio here, so it can be tested on its own.
struct PlayerQueue: Codable, Equatable, Sendable {
    /// In play order.
    private(set) var items: [QueueItem] = []
    private(set) var currentIndex: Int?
    /// The order before shuffling; nil when not shuffled.
    private var unshuffled: [QueueItem]?
    var repeatMode = RepeatMode.off

    var isShuffled: Bool { unshuffled != nil }
    var isEmpty: Bool { items.isEmpty }

    var current: QueueItem? {
        currentIndex.map { items[$0] }
    }

    /// Everything after the current song.
    var upNext: [QueueItem] {
        guard let currentIndex else { return items }
        return Array(items[(currentIndex + 1)...])
    }

    // MARK: - Starting

    /// With `shuffled`, the song at `start` plays first, or a random one when `start` is nil.
    mutating func replace(with songs: [Song], startingAt start: Int? = nil, shuffled: Bool = false) {
        items = songs.map { QueueItem($0) }
        unshuffled = nil
        currentIndex = items.isEmpty ? nil : min(max(start ?? 0, 0), items.count - 1)
        if shuffled { shuffle(keepingCurrentFirst: start != nil) }
    }

    mutating func clear() {
        self = PlayerQueue(repeatMode: repeatMode)
    }

    // MARK: - Moving through

    /// Moves to the next song. `automatic` means the previous one ended by itself, which is when "repeat one" applies.
    /// Returns false at the end of the queue, leaving the last song current.
    @discardableResult
    mutating func advance(automatic: Bool) -> Bool {
        guard let currentIndex else { return false }
        if automatic && repeatMode == .one { return true }
        if currentIndex + 1 < items.count {
            self.currentIndex = currentIndex + 1
            return true
        }
        if repeatMode != .off {
            self.currentIndex = 0
            return true
        }
        return false
    }

    /// Returns false when already at the start (the caller restarts the song).
    @discardableResult
    mutating func goBack() -> Bool {
        guard let currentIndex else { return false }
        if currentIndex > 0 {
            self.currentIndex = currentIndex - 1
            return true
        }
        if repeatMode == .all && items.count > 1 {
            self.currentIndex = items.count - 1
            return true
        }
        return false
    }

    /// Makes the item with this id current.
    mutating func jump(to id: QueueItem.ID) {
        if let index = items.firstIndex(where: { $0.id == id }) { currentIndex = index }
    }

    // MARK: - Editing

    mutating func playNext(_ songs: [Song]) {
        let new = songs.map { QueueItem($0) }
        guard let currentIndex, let current else { return start(with: new) }
        items.insert(contentsOf: new, at: currentIndex + 1)
        if let position = unshuffled?.firstIndex(of: current) {
            unshuffled?.insert(contentsOf: new, at: position + 1)
        }
    }

    /// Plays the song now, keeping the rest of the queue after it.
    mutating func playNow(_ song: Song) {
        let item = QueueItem(song)
        guard let currentIndex, let current else { return start(with: [item]) }
        items.insert(item, at: currentIndex + 1)
        if let position = unshuffled?.firstIndex(of: current) {
            unshuffled?.insert(item, at: position + 1)
        }
        self.currentIndex = currentIndex + 1
    }

    /// Swaps a song for another everywhere it is queued, keeping each place (and the one playing).
    mutating func replaceSong(id: String, with song: Song) {
        let swap = { (item: QueueItem) in item.song.id == id ? QueueItem(song, id: item.id) : item }
        items = items.map(swap)
        unshuffled = unshuffled?.map(swap)
    }

    mutating func append(_ songs: [Song]) {
        let new = songs.map { QueueItem($0) }
        guard currentIndex != nil else { return start(with: new) }
        items += new
        unshuffled? += new
    }

    /// Offsets are positions in `upNext`, as given by `List.onMove`.
    mutating func moveUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        let base = (currentIndex ?? -1) + 1
        var tail = Array(items[base...])
        tail.move(fromOffsets: source, toOffset: destination)
        items.replaceSubrange(base..., with: tail)
    }

    /// Offsets are positions in `upNext`.
    mutating func removeUpNext(atOffsets offsets: IndexSet) {
        let base = (currentIndex ?? -1) + 1
        let removed = Set(offsets.map { items[base + $0].id })
        items.removeAll { removed.contains($0.id) }
        unshuffled?.removeAll { removed.contains($0.id) }
    }

    /// Takes every place of these songs out. When the current one goes, the next song takes its
    /// place (or the previous one at the end of the queue).
    mutating func removeSongs(ids: Set<String>) {
        guard let currentIndex else {
            items.removeAll { ids.contains($0.song.id) }
            return
        }
        let before = items[..<currentIndex].filter { ids.contains($0.song.id) }.count
        let currentGoes = ids.contains(items[currentIndex].song.id)
        items.removeAll { ids.contains($0.song.id) }
        unshuffled?.removeAll { ids.contains($0.song.id) }
        if items.isEmpty {
            self.currentIndex = nil
            unshuffled = nil
        } else {
            let position = currentIndex - before
            self.currentIndex = currentGoes ? min(position, items.count - 1) : position
        }
    }

    mutating func clearUpNext() {
        removeUpNext(atOffsets: IndexSet(upNext.indices))
    }

    // MARK: - Shuffle

    mutating func setShuffled(_ shuffled: Bool) {
        guard shuffled != isShuffled else { return }
        if shuffled {
            shuffle(keepingCurrentFirst: true)
        } else if let original = unshuffled {
            let current = current
            items = original
            unshuffled = nil
            currentIndex = current.flatMap { items.firstIndex(of: $0) } ?? (items.isEmpty ? nil : 0)
        }
    }

    /// Shuffles everything, or everything but the current song, which then goes first.
    private mutating func shuffle(keepingCurrentFirst: Bool) {
        unshuffled = items
        guard let currentIndex else { return }
        if keepingCurrentFirst {
            var rest = items
            let current = rest.remove(at: currentIndex)
            items = [current] + rest.shuffled()
        } else {
            items.shuffle()
        }
        self.currentIndex = 0
    }

    private mutating func start(with new: [QueueItem]) {
        items = new
        unshuffled = nil
        currentIndex = new.isEmpty ? nil : 0
    }
}
