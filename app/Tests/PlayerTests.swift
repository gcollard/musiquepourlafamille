import Foundation
import Testing
@testable import MusiqueFamille

private func songs(_ count: Int) -> [Song] {
    (1...count).map { Song(id: "s\($0)", title: "Titre \($0)", duration: 200) }
}

private func ids(_ items: [QueueItem]) -> [String] {
    items.map(\.song.id)
}

@Suite struct PlayerQueueTests {
    @Test func startsAtTheChosenSong() {
        var queue = PlayerQueue()
        queue.replace(with: songs(4), startingAt: 2)
        #expect(queue.current?.song.id == "s3")
        #expect(ids(queue.upNext) == ["s4"])
    }

    @Test func stopsAtTheEndUnlessRepeating() {
        var queue = PlayerQueue()
        queue.replace(with: songs(2), startingAt: 1)
        do { let moved = queue.advance(automatic: true); #expect(!moved) }
        #expect(queue.current?.song.id == "s2")

        queue.repeatMode = .all
        do { let moved = queue.advance(automatic: true); #expect(moved) }
        #expect(queue.current?.song.id == "s1")
    }

    @Test func repeatOneOnlyAppliesWhenASongEndsByItself() {
        var queue = PlayerQueue()
        queue.replace(with: songs(3))
        queue.repeatMode = .one
        do { let moved = queue.advance(automatic: true); #expect(moved) }
        #expect(queue.current?.song.id == "s1")
        do { let moved = queue.advance(automatic: false); #expect(moved) }
        #expect(queue.current?.song.id == "s2")
    }

    @Test func goesBack() {
        var queue = PlayerQueue()
        queue.replace(with: songs(3), startingAt: 1)
        do { let moved = queue.goBack(); #expect(moved) }
        #expect(queue.current?.song.id == "s1")
        do { let moved = queue.goBack(); #expect(!moved) }
    }

    @Test func shufflingKeepsTheCurrentSongAndUnshufflingRestoresTheOrder() {
        var queue = PlayerQueue()
        queue.replace(with: songs(20), startingAt: 5)
        queue.setShuffled(true)
        #expect(queue.isShuffled)
        #expect(queue.current?.song.id == "s6")
        #expect(queue.currentIndex == 0)
        #expect(Set(ids(queue.items)) == Set(ids(songs(20).map { QueueItem($0) })))

        queue.advance(automatic: false)
        let playing = queue.current?.song.id
        queue.setShuffled(false)
        #expect(ids(queue.items) == (1...20).map { "s\($0)" })
        #expect(queue.current?.song.id == playing)
    }

    @Test func shuffledStartWithoutASongPicksAnyFirst() {
        var queue = PlayerQueue()
        queue.replace(with: songs(5), shuffled: true)
        #expect(queue.currentIndex == 0)
        #expect(queue.items.count == 5)
        #expect(queue.isShuffled)
    }

    @Test func playNextAndAppend() {
        var queue = PlayerQueue()
        queue.replace(with: songs(3))
        queue.playNext([Song(id: "next", title: "Ensuite")])
        queue.append([Song(id: "last", title: "À la fin")])
        #expect(ids(queue.upNext) == ["next", "s2", "s3", "last"])
    }

    @Test func addingToAnEmptyQueueStartsIt() {
        var queue = PlayerQueue()
        queue.append(songs(2))
        #expect(queue.current?.song.id == "s1")
    }

    @Test func addedSongsSurviveUnshuffling() {
        var queue = PlayerQueue()
        queue.replace(with: songs(5))
        queue.setShuffled(true)
        queue.playNext([Song(id: "next", title: "Ensuite")])
        queue.append([Song(id: "last", title: "À la fin")])
        queue.setShuffled(false)
        #expect(ids(queue.items) == ["s1", "next", "s2", "s3", "s4", "s5", "last"])
    }

    @Test func editsUpNextByOffset() {
        var queue = PlayerQueue()
        queue.replace(with: songs(5), startingAt: 1)
        // Up next: s3 s4 s5. Move s5 to the front, then remove s3.
        queue.moveUpNext(fromOffsets: [2], toOffset: 0)
        #expect(ids(queue.upNext) == ["s5", "s3", "s4"])
        queue.removeUpNext(atOffsets: [1])
        #expect(ids(queue.upNext) == ["s5", "s4"])
        #expect(queue.current?.song.id == "s2")
        queue.clearUpNext()
        #expect(queue.upNext.isEmpty)
        #expect(ids(queue.items) == ["s1", "s2"])
    }

    @Test func jumpsToAnItem() {
        var queue = PlayerQueue()
        queue.replace(with: songs(4))
        queue.jump(to: queue.items[3].id)
        #expect(queue.current?.song.id == "s4")
    }
}

@Suite struct RemoveSongsTests {
    @Test func theNextSongTakesTheRemovedOnesPlace() {
        var queue = PlayerQueue()
        queue.replace(with: songs(5), startingAt: 2)
        queue.removeSongs(ids: ["s1", "s3"])
        #expect(ids(queue.items) == ["s2", "s4", "s5"])
        #expect(queue.current?.song.id == "s4")
    }

    @Test func thePreviousSongPlaysWhenTheLastOneGoes() {
        var queue = PlayerQueue()
        queue.replace(with: songs(3), startingAt: 2)
        queue.removeSongs(ids: ["s3"])
        #expect(queue.current?.song.id == "s2")
        queue.removeSongs(ids: ["s1", "s2"])
        #expect(queue.isEmpty)
        #expect(queue.current == nil)
    }

    @Test func keepsTheCurrentSongWhenOthersGo() {
        var queue = PlayerQueue()
        queue.replace(with: songs(4), startingAt: 1)
        queue.setShuffled(true)
        let playing = queue.current?.song.id
        queue.removeSongs(ids: Set(songs(4).map(\.id).filter { $0 != playing }))
        #expect(ids(queue.items) == [playing])
        queue.setShuffled(false)
        #expect(ids(queue.items) == [playing])
    }
}

@MainActor
@Suite struct UnplayableSongTests {
    /// A song the player cannot read (its file was deleted from the server) used to be reloaded
    /// endlessly: the error blinked, and the app was eventually killed.
    @Test func aSongThatCannotPlayIsNotReloadedOverAndOver() async throws {
        let store = PlaybackStore(fileURL: URL.temporaryDirectory.appending(path: "playback-\(UUID().uuidString).json"))
        defer { store.clear() }
        let broken = URL.temporaryDirectory.appending(path: "broken-\(UUID().uuidString).mp3")
        try Data("not audio".utf8).write(to: broken)
        defer { try? FileManager.default.removeItem(at: broken) }

        let player = PlayerModel(store: store)
        player.start()  // follows the AVQueuePlayer, where the loop happened
        var loads = 0
        player.localFile = { _ in
            loads += 1
            return broken
        }
        player.play([Song(id: "gone", title: "Supprimé")])
        for _ in 0..<40 where player.errorMessage == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(player.errorMessage == "Impossible de lire « Supprimé »." )
        try await Task.sleep(for: .seconds(1))
        #expect(loads <= 2)
        #expect(player.errorMessage != nil)
        #expect(!player.isPlaying)
    }

    @Test func deletedSongsLeaveTheQueue() {
        let store = PlaybackStore(fileURL: URL.temporaryDirectory.appending(path: "playback-\(UUID().uuidString).json"))
        defer { store.clear() }
        let player = PlayerModel(store: store)
        player.addToQueue(songs(3))
        player.pause()
        player.removeSongs(ids: ["s1"])
        #expect(player.current?.id == "s2")
        player.removeSongs(ids: ["s2", "s3"])
        #expect(player.current == nil)
    }
}

@Suite struct StreamingTests {
    private let client = SubsonicClient(credentials: Credentials(
        serverURL: URL(string: "https://musique.example.com")!, username: "famille", password: "sesame", salt: "c19b2d"
    ))

    private func parameters(_ song: Song, _ maxBitRate: Int?) -> [String: String] {
        let items = URLComponents(url: client.streamURL(for: song, maxBitRate: maxBitRate), resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func playsTheOriginalFileOnWiFi() {
        let flac = Song(id: "1", title: "x", suffix: "flac", bitRate: 900)
        #expect(parameters(flac, nil)["format"] == "raw")
    }

    @Test func convertsOnCellularWhenAboveTheLimit() {
        let flac = Song(id: "1", title: "x", suffix: "flac", bitRate: 900)
        let query = parameters(flac, 192)
        #expect(query["format"] == "mp3")
        #expect(query["maxBitRate"] == "192")
        #expect(query["estimateContentLength"] == "true")

        let smallMP3 = Song(id: "2", title: "x", suffix: "mp3", bitRate: 128)
        #expect(parameters(smallMP3, 192)["format"] == "raw")
    }

    @Test func convertsFormatsIOSCannotPlay() {
        let ogg = Song(id: "1", title: "x", suffix: "ogg", bitRate: 160)
        #expect(parameters(ogg, nil)["format"] == "mp3")
    }

    @Test func choosesTheCellularLimit() throws {
        let defaults = try #require(UserDefaults(suiteName: "tests.\(UUID().uuidString)"))
        #expect(StreamingQuality.maxBitRate(onCellular: false, defaults: defaults) == nil)
        #expect(StreamingQuality.maxBitRate(onCellular: true, defaults: defaults) == 192)
        defaults.set(96, forKey: StreamingQuality.cellularBitRateKey)
        #expect(StreamingQuality.maxBitRate(onCellular: true, defaults: defaults) == 96)
        defaults.set(true, forKey: StreamingQuality.forceTranscodeKey)
        #expect(StreamingQuality.maxBitRate(onCellular: false, defaults: defaults) == 96)
    }

    @Test func countsAListenAfterHalfTheSongOrFourMinutes() {
        #expect(!Scrobbling.isListened(elapsed: 99, duration: 200))
        #expect(Scrobbling.isListened(elapsed: 100, duration: 200))
        #expect(Scrobbling.isListened(elapsed: 240, duration: 3600))
        #expect(!Scrobbling.isListened(elapsed: 239, duration: 3600))
    }
}

@MainActor
@Suite struct PlaybackSavingTests {
    private func temporaryStore() -> PlaybackStore {
        PlaybackStore(fileURL: URL.temporaryDirectory.appending(path: "playback-\(UUID().uuidString).json"))
    }

    @Test func savedPlaybackRoundTrips() {
        let store = temporaryStore()
        defer { store.clear() }
        var queue = PlayerQueue()
        queue.replace(with: songs(5), startingAt: 2)
        queue.setShuffled(true)
        queue.repeatMode = .all
        store.save(SavedPlayback(queue: queue, position: 42.5))
        #expect(store.load() == SavedPlayback(queue: queue, position: 42.5))
    }

    @Test func playerRestoresTheQueuePausedAndForgetsItOnReset() {
        let store = temporaryStore()
        defer { store.clear() }

        let first = PlayerModel(store: store)
        first.addToQueue(songs(3))
        first.jump(to: first.queue.items[1].id)
        first.pause()

        store.save(SavedPlayback(queue: first.queue, position: 42))
        let second = PlayerModel(store: store)
        second.restore()
        #expect(second.current?.id == "s2")
        #expect(second.elapsed == 42)
        #expect(!second.isPlaying)
        #expect(store.load()?.position == 42)

        second.reset()
        #expect(second.current == nil)
        #expect(store.load() == nil)
    }
}

/// Streams each format from the local test server (see server/docker-compose.dev.yml).
@Suite(.enabled("local Navidrome is not running") {
    await (try? SubsonicClient(credentials: localCredentials).ping()) != nil
})
struct LocalStreamingTests {
    @Test func streamsOriginalAndConvertedFiles() async throws {
        let client = SubsonicClient(credentials: localCredentials)
        var checked: Set<String> = []
        for album in try await client.albums() {
            for song in try await client.album(id: album.id).song ?? [] where !checked.contains(song.suffix ?? "") {
                checked.insert(song.suffix ?? "")
                for limit in [nil, 96] as [Int?] {
                    var request = URLRequest(url: client.streamURL(for: song, maxBitRate: limit))
                    request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
                    let (data, response) = try await URLSession.shared.data(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    #expect([200, 206].contains(status), "\(song.suffix ?? "?") limit \(String(describing: limit))")
                    #expect(data.count > 100)
                }
            }
        }
        #expect(checked.isSuperset(of: ["mp3", "m4a", "flac"]))
    }
}

private let localCredentials = Credentials(
    serverURL: URL(string: "http://localhost:4533")!, username: "admin", password: "local-test-only-4533"
)
