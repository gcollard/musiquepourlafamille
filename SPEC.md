# Musique pour la famille: v1 spec

Working name. A private, Spotify-inspired iPhone app that plays the family's own music library.

## Decisions

| Topic | Choice |
|---|---|
| Music source | Files the family owns (CD rips, Bandcamp, Qobuz, iTunes purchases), plus YouTube Music songs imported from the app |
| Server | Navidrome on a cloud VPS, with an import service that downloads YouTube Music songs with yt-dlp |
| Users | One shared library; playlists and favorites shared by everyone |
| Platform | iPhone, iOS 17+ |
| Language | French only |
| Look | Dark, Spotify-like layout, with our own name, colors and icon |
| Distribution | TestFlight (paid Apple Developer account) |

Not supported: downloading or ripping audio from Spotify or other streaming services. YouTube Music is the exception: songs picked in the app are imported into the family's own library, where they behave like any owned file.

## Screens (labels in French)

- **Connexion**: server address, user name, password. Asked once.
- **Accueil**: recently played, recently added, most played, random albums.
- **Rechercher**: songs, albums, artists, plus YouTube Music songs that can be imported with one touch.
- **Bibliothèque**: playlists, favorites, albums, artists, downloads.
- **Album / Artiste / Playlist**: track list, play, shuffle, download.
- **Mini player**: above the tab bar on every screen.
- **Lecteur**: large cover, seek bar, previous / play / next, shuffle, repeat, favorite, AirPlay, queue.
- **Réglages**: streaming quality, storage used, delete downloads, log out.

## Features

### Playback
- Background playback, lock screen and Control Center controls, headphone buttons.
- Queue: play next, add to queue, reorder, remove.
- Shuffle, repeat (off / all / one), AirPlay and Bluetooth.
- Pauses and resumes correctly on phone calls and when headphones are unplugged.
- The queue and position are restored when the app reopens.

### Playlists and favorites
- Create, rename, delete, add, remove and reorder. Stored on the server, so every phone sees the same ones.

### Offline
- Download a song, album or playlist; downloads continue in the background.
- Downloaded music plays with no network, and the app stays browsable offline.
- A downloaded playlist picks up new songs at the next sync.

### Streaming quality
- Wi-Fi: original file. Cellular: converted to a lower bitrate (default 192 kbps), adjustable.

### Import from YouTube Music
- Searching also queries YouTube Music; its results appear in a section of their own.
- Touching a YouTube Music song plays it right away: the import service streams the audio live (an m4a stream resolved by yt-dlp, proxied through the server) while, in the background, it downloads the song with yt-dlp, tags it with the title, artist, album and cover shown in the search results, and files it into the music folder (`Artist/Album/Artist - Title.mp3`).
- The server then asks Navidrome to scan, so the song appears in the library within seconds. The app shows the import's progress (downloading, tagging, scanning, done or failed).
- The import service authenticates with the same Subsonic token as the app sends to Navidrome; no extra password.

## Technical design

- **App**: Swift and SwiftUI. AVFoundation for playback, MediaPlayer for system controls, SwiftData for the local library cache and download index, background URLSession for downloads. No third-party libraries unless a clear need appears.
- **API**: Navidrome's Subsonic / OpenSubsonic API. Play events are reported back so "recently played" and "most played" work.
- **Import service**: a small FastAPI app next to Navidrome (`server/importer`, Python): ytmusicapi for the search, yt-dlp for the download and the live stream resolution, mutagen for the tags. It listens on the port after Navidrome's (4534) and writes only to the music folder.
- **Security**: HTTPS only; password kept in the iOS Keychain.
- **Server**: Docker Compose with Navidrome, the import service and Caddy (automatic HTTPS). Music is added by copying files to the VPS from a computer, or imported from YouTube Music in the app. The music and the Navidrome database are backed up.

## Milestones

1. Test server on this Mac, app skeleton, login, browse albums and artists.
2. Player: streaming, queue, background and lock screen.
3. Search, playlists, favorites, home screen.
4. Offline downloads.
5. Import from YouTube Music.
6. VPS deployment and TestFlight.

Each milestone is done when it works in the simulator and its tests pass. Background audio, interruptions and downloads are also checked on a real iPhone.

## Out of scope for v1

CarPlay, lyrics, smart recommendations, per-person profiles, iPad layout, Android.

## Risks

- **Seeking in converted streams** can be unreliable with iOS's player. Test this early in milestone 2.
- **Formats**: iOS does not play every format (Ogg, for example); the server must convert those.
- **yt-dlp**: YouTube changes its site often, which breaks downloads until yt-dlp is updated. Rebuild the import service image when imports fail.
- **TestFlight**: external testers require Apple's beta review, which needs a demo login with music we may legally share. Adding family members as internal testers avoids the review but gives them a role in the App Store Connect account. Builds expire after 90 days.

## Still open (not blocking milestone 1)

- Library size and formats (sets the VPS disk size).
- VPS provider and domain name.
- Final app name and icon.
