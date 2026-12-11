import AVFoundation
import MediaPlayer
import Observation
import UIKit

/// Plays the queue: streaming, lock screen and Control Center, interruptions, and saving the queue.
@MainActor
@Observable
final class PlayerModel {
    private(set) var queue = PlayerQueue() {
        didSet {
            guard queue != oldValue else { return }
            saveNow()
            preloadUpcoming()
        }
    }
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var elapsed: Double = 0
    var errorMessage: String?

    var client: SubsonicClient?
    /// The downloaded file for a song, played instead of streaming.
    var localFile: (@MainActor (Song) -> URL?)?
    /// The live stream for a song that is not on the server yet (a YouTube Music preview).
    var previewStream: (@MainActor (Song) -> YouTubeStream?)?

    var current: Song? { queue.current?.song }

    /// The server's duration when known; a converted stream's own duration is only an estimate.
    var duration: Double {
        if let seconds = current?.duration, seconds > 0 { return Double(seconds) }
        return itemDuration
    }

    private var itemDuration: Double = 0

    /// Holds the current song and the next one, loaded ahead so there is no gap between songs.
    @ObservationIgnored private let player = AVQueuePlayer()
    /// The AVPlayerItem of the current song.
    @ObservationIgnored private var currentPlayerItem: AVPlayerItem?
    /// The next song, already in the AVQueuePlayer.
    @ObservationIgnored private var preloaded: (id: QueueItem.ID, item: AVPlayerItem)?
    @ObservationIgnored private let store: PlaybackStore
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var loadedItemID: QueueItem.ID?
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var itemObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemNotifications: [NSObjectProtocol] = []
    @ObservationIgnored private var systemObservers: [Any] = []
    @ObservationIgnored private var artwork: (songID: String, image: MPMediaItemArtwork)?
    @ObservationIgnored private var scrobbled = (nowPlaying: false, listened: false)
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var lastPeriodicSave = Date.distantPast

    init(store: PlaybackStore = PlaybackStore()) {
        self.store = store
    }

    /// Connects to the system (audio session, lock screen, interruptions). Called once by the app, never by tests.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
        observePlayer()
        observeAudioSession()
        setUpRemoteCommands()
        updateNowPlaying()
    }

    // MARK: - Playing

    /// Replaces the queue. With `shuffled` and no `index`, the first song is random.
    func play(_ songs: [Song], startingAt index: Int? = nil, shuffled: Bool = false) {
        queue.replace(with: songs, startingAt: index, shuffled: shuffled)
        loadCurrent(autoplay: true)
    }

    func play() {
        guard let item = queue.current else { return }
        if loadedItemID != item.id { loadCurrent(at: elapsed, autoplay: false) }
        guard loadedItemID == item.id else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        errorMessage = nil
        player.play()
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        player.pause()
        isPlaying = false
        saveNow()
        updateNowPlaying()
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func next() {
        if queue.advance(automatic: false) {
            loadCurrent(autoplay: isPlaying)
        } else {
            finish()
        }
    }

    /// Restarts the song after its first 3 seconds, otherwise goes to the previous one.
    func previous() {
        if elapsed > 3 || !queue.goBack() {
            seek(to: 0)
        } else {
            loadCurrent(autoplay: isPlaying)
        }
    }

    func seek(to seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        elapsed = target
        if loadedItemID != nil, player.currentItem?.status == .readyToPlay {
            isSeeking = true
            let time = CMTime(seconds: target, preferredTimescale: 600)
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in self?.isSeeking = false }
            }
        } else {
            pendingSeek = target
        }
        updateNowPlaying()
    }

    func jump(to id: QueueItem.ID) {
        queue.jump(to: id)
        loadCurrent(autoplay: true)
    }

    // MARK: - Queue

    func playNext(_ songs: [Song]) {
        let wasEmpty = queue.current == nil
        queue.playNext(songs)
        if wasEmpty { loadCurrent(autoplay: true) }
    }

    /// Plays the song right away without dropping what was queued after the current one.
    func playNow(_ song: Song) {
        queue.playNow(song)
        loadCurrent(autoplay: true)
    }

    /// A YouTube Music preview became a library song: the queue points at the library from now on
    /// (favorites, playlists, streaming from the server). The song playing goes on uninterrupted.
    func replaceSong(id: String, with song: Song) {
        guard queue.items.contains(where: { $0.song.id == id }) else { return }
        queue.replaceSong(id: id, with: song)
        updateNowPlaying()
    }

    /// Songs deleted from the server leave the queue; the one playing stops if it was one of them.
    func removeSongs(ids: [String]) {
        let ids = Set(ids)
        guard queue.items.contains(where: { ids.contains($0.song.id) }) else { return }
        let currentWasRemoved = queue.current.map { ids.contains($0.song.id) } ?? false
        queue.removeSongs(ids: ids)
        guard currentWasRemoved else { return }
        if queue.isEmpty {
            reset()
        } else {
            loadCurrent(autoplay: false)
        }
    }

    func addToQueue(_ songs: [Song]) {
        let wasEmpty = queue.current == nil
        queue.append(songs)
        if wasEmpty { loadCurrent(autoplay: true) }
    }

    func moveUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        queue.moveUpNext(fromOffsets: source, toOffset: destination)
    }

    func removeUpNext(atOffsets offsets: IndexSet) {
        queue.removeUpNext(atOffsets: offsets)
    }

    func clearUpNext() {
        queue.clearUpNext()
    }

    func toggleShuffle() {
        queue.setShuffled(!queue.isShuffled)
    }

    func cycleRepeatMode() {
        queue.repeatMode = queue.repeatMode.next
    }

    // MARK: - Saving

    /// Brings back the queue from the last session, paused.
    func restore() {
        guard let saved = store.load() else { return }
        // Position first: setting the queue saves, and would save the old position.
        elapsed = saved.position
        queue = saved.queue
        updateNowPlaying()
    }

    func saveNow() {
        if queue.isEmpty {
            store.clear()
        } else {
            store.save(SavedPlayback(queue: queue, position: elapsed))
        }
    }

    /// Stops and forgets everything (on logout).
    func reset() {
        player.pause()
        player.removeAllItems()
        currentPlayerItem = nil
        preloaded = nil
        loadedItemID = nil
        isPlaying = false
        elapsed = 0
        itemDuration = 0
        queue.clear()
        store.clear()
        updateNowPlaying()
    }

    // MARK: - Loading songs

    private func loadCurrent(at position: Double = 0, autoplay: Bool) {
        player.removeAllItems()
        currentPlayerItem = nil
        preloaded = nil
        guard let item = queue.current, let playerItem = makePlayerItem(for: item.song) else {
            loadedItemID = nil
            if let song = queue.current?.song, ImporterClient.isPreviewID(song.id) {
                errorMessage = "Ce titre n’est plus disponible : relancez-le depuis Rechercher."
            }
            return
        }

        observe(playerItem)
        currentPlayerItem = playerItem
        loadedItemID = item.id
        pendingSeek = position > 0 ? position : nil
        elapsed = position
        itemDuration = 0
        errorMessage = nil
        scrobbled = (false, false)
        player.insert(playerItem, after: nil)
        preloadUpcoming()

        if autoplay { play() } else { updateNowPlaying() }
        loadArtwork(for: item.song)
    }

    private func makePlayerItem(for song: Song) -> AVPlayerItem? {
        if let file = localFile?(song) { return AVPlayerItem(url: file) }
        if ImporterClient.isPreviewID(song.id) {
            // YouTube's link lasts a few hours; the server has no file under this id.
            guard let preview = previewStream?(song) else { return nil }
            return AVPlayerItem(asset: AVURLAsset(url: preview.url, options: preview.assetOptions))
        }
        guard let client else { return nil }
        let maxBitRate = StreamingQuality.maxBitRate(onCellular: NetworkMonitor.shared.isExpensive)
        return AVPlayerItem(url: client.streamURL(for: song, maxBitRate: maxBitRate))
    }

    /// The song that plays when the current one ends by itself, or nil at the end of the queue.
    private var upcoming: QueueItem? {
        var lookahead = queue
        return lookahead.advance(automatic: true) ? lookahead.current : nil
    }

    /// Puts the upcoming song in the AVQueuePlayer after the current one, replacing a stale one
    /// after the queue was edited (play next, shuffle, repeat…).
    private func preloadUpcoming() {
        guard let current = currentPlayerItem, loadedItemID != nil, loadedItemID == queue.current?.id else { return }
        let next = upcoming
        if let preloaded, preloaded.id == next?.id { return }
        if let preloaded {
            player.remove(preloaded.item)
            self.preloaded = nil
        }
        guard let next, let item = makePlayerItem(for: next.song), player.canInsert(item, after: current) else { return }
        player.insert(item, after: current)
        preloaded = (next.id, item)
    }

    /// The AVQueuePlayer moved on by itself: to the preloaded song, or to nothing at the end of the queue.
    private func currentItemChanged() {
        let item = player.currentItem
        guard item !== currentPlayerItem else { return }
        if let preloaded, item === preloaded.item {
            submitListenIfNeeded(force: true)
            self.preloaded = nil
            currentPlayerItem = item
            loadedItemID = preloaded.id
            observe(preloaded.item)
            elapsed = 0
            itemDuration = 0
            scrobbled = (false, false)
            // Changes `queue` only if it moved to another item; "repeat one" keeps the same one.
            queue.jump(to: preloaded.id)
            preloadUpcoming()
            if let song = current { loadArtwork(for: song) }
            updateNowPlaying()
        } else if item == nil, let ended = currentPlayerItem {
            // AVQueuePlayer also drops a song it cannot play. That is not the song ending: reloading
            // it would fail again, over and over (the error blinked and the app ended up killed).
            if ended.status == .failed || ended.error != nil { return }
            songEndedWithNothingNext()
        }
    }

    private func observe(_ item: AVPlayerItem) {
        itemNotifications.forEach(NotificationCenter.default.removeObserver)
        itemObservations = [
            item.observe(\.status, options: [.initial]) { [weak self] item, _ in
                let status = item.status
                let seconds = item.duration.seconds
                let message = item.error?.localizedDescription
                let id = ObjectIdentifier(item)
                Task { @MainActor in self?.statusChanged(status, of: id, duration: seconds, error: message) }
            },
        ]
        let center = NotificationCenter.default
        let id = ObjectIdentifier(item)
        itemNotifications = [
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.statusChanged(.failed, of: id, duration: 0, error: "lecture interrompue") }
            },
        ]
    }

    private func statusChanged(_ status: AVPlayerItem.Status, of item: ObjectIdentifier, duration seconds: Double, error: String?) {
        // News about a song the player already left (it failed and the queue moved on).
        guard currentPlayerItem.map(ObjectIdentifier.init) == item else { return }
        switch status {
        case .readyToPlay:
            guard player.currentItem === currentPlayerItem else { return }
            if seconds.isFinite, seconds > 0 { itemDuration = seconds }
            if let pendingSeek {
                self.pendingSeek = nil
                seek(to: pendingSeek)
            }
            updateNowPlaying()
        case .failed:
            player.pause()
            isPlaying = false
            loadedItemID = nil
            errorMessage = "Impossible de lire « \(current?.title ?? "ce titre") »."
            print("Playback failed: \(error ?? "unknown")")
            updateNowPlaying()
        default:
            break
        }
    }

    /// The last song of the queue ended: stays on it, paused at its start.
    private func songEndedWithNothingNext() {
        submitListenIfNeeded(force: true)
        // The player is still at full speed; without this the reloaded song would start again.
        player.pause()
        isPlaying = false
        loadCurrent(autoplay: false)
        saveNow()
    }

    /// End of the queue: stays on the last song, paused at its start.
    private func finish() {
        player.pause()
        isPlaying = false
        seek(to: 0)
        saveNow()
    }

    // MARK: - Progress

    private func observePlayer() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        let timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            MainActor.assumeIsolated { self?.tick(seconds) }
        }
        let statusObserver = player.observe(\.timeControlStatus) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in self?.timeControlChanged(status) }
        }
        let itemObserver = player.observe(\.currentItem) { [weak self] _, _ in
            Task { @MainActor in self?.currentItemChanged() }
        }
        systemObservers += [timeObserver, statusObserver, itemObserver]
    }

    private func tick(_ seconds: Double) {
        guard loadedItemID != nil, !isSeeking, pendingSeek == nil, seconds.isFinite else { return }
        elapsed = seconds
        guard isPlaying else { return }
        // A preview that is not on the server yet cannot be scrobbled.
        if !scrobbled.nowPlaying, seconds > 0, let id = current?.id, let client, !ImporterClient.isPreviewID(id) {
            scrobbled.nowPlaying = true
            Task { try? await client.scrobble(id: id, submission: false) }
        }
        submitListenIfNeeded(force: false)
        if Date.now.timeIntervalSince(lastPeriodicSave) > 10 {
            lastPeriodicSave = .now
            saveNow()
        }
    }

    private func submitListenIfNeeded(force: Bool) {
        guard !scrobbled.listened, let id = current?.id, let client, !ImporterClient.isPreviewID(id) else { return }
        guard force || Scrobbling.isListened(elapsed: elapsed, duration: duration) else { return }
        scrobbled.listened = true
        Task { try? await client.scrobble(id: id, submission: true) }
    }

    /// Follows pauses and resumes that did not come from the app (AirPlay, Siri, the system).
    private func timeControlChanged(_ status: AVPlayer.TimeControlStatus) {
        isBuffering = status == .waitingToPlayAtSpecifiedRate
        let playing = status != .paused
        if playing != isPlaying, loadedItemID != nil {
            isPlaying = playing
            updateNowPlaying()
        }
    }

    // MARK: - System

    private func observeAudioSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        systemObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { self?.interrupted(type, options: options) }
        })
        systemObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            // Headphones unplugged or Bluetooth disconnected: pause instead of playing out loud.
            guard reason == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.pause() }
        })
    }

    private func interrupted(_ type: AVAudioSession.InterruptionType?, options: AVAudioSession.InterruptionOptions) {
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            isPlaying = false
            saveNow()
            updateNowPlaying()
        case .ended:
            if wasPlayingBeforeInterruption && options.contains(.shouldResume) { play() }
            wasPlayingBeforeInterruption = false
        default:
            break
        }
    }

    private func setUpRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            self?.play()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: event.positionTime)
            return .success
        }
    }

    private func updateNowPlaying() {
        guard isStarted else { return }
        let center = MPNowPlayingInfoCenter.default()
        guard let song = current else {
            center.nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist ?? "",
            MPMediaItemPropertyAlbumTitle: song.album ?? "",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artwork, artwork.songID == song.id {
            info[MPMediaItemPropertyArtwork] = artwork.image
        }
        center.nowPlayingInfo = info
    }

    private func loadArtwork(for song: Song) {
        guard isStarted, let url = client?.coverImageURL(id: song.coverArt, size: 600), artwork?.songID != song.id else { return }
        Task {
            guard let image = await CoverArtCache.shared.image(for: url), current?.id == song.id else { return }
            artwork = (song.id, Self.makeArtwork(image))
            updateNowPlaying()
        }
    }

    /// Kept off the main actor: the system asks for the image from a background thread.
    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
