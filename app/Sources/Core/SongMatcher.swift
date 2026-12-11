import Foundation

/// Tells whether a YouTube Music song is already in the library, so it is not imported twice.
enum SongMatcher {
    /// Lowercased, without accents, punctuation or bracketed extras such as
    /// "(From "TRON: Legacy")", "[Remastered]" or "(feat. X)".
    static func normalized(_ text: String) -> String {
        var text = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        text = text.replacingOccurrences(of: #"[\(\[][^\)\]]*[\)\]]"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s(feat\.?|ft\.?|featuring)\s.*$"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s-\s.*(remaster|version|edit|mono|stereo).*$"#, with: " ", options: .regularExpression)
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar -> Unicode.Scalar in
            CharacterSet.alphanumerics.contains(scalar) ? scalar : " "
        }))
        return cleaned.split(separator: " ").joined(separator: " ")
    }

    /// Two recordings with the same title and artist but different lengths are different versions.
    static let durationTolerance = 4

    static func matches(_ youtube: YouTubeSong, _ song: Song) -> Bool {
        guard normalized(youtube.title) == normalized(song.title) else { return false }
        if let artist = song.artist {
            let a = normalized(artist), b = normalized(youtube.artist)
            guard !a.isEmpty, !b.isEmpty, a.contains(b) || b.contains(a) else { return false }
        }
        if let mine = song.duration, let theirs = youtube.durationSeconds, mine > 0, theirs > 0 {
            return abs(mine - theirs) <= durationTolerance
        }
        return true
    }

    /// The library song that is this YouTube Music song, if any.
    static func match(_ youtube: YouTubeSong, in songs: [Song]) -> Song? {
        songs.first { !ImporterClient.isPreviewID($0.id) && matches(youtube, $0) }
    }
}
