# Musique pour la famille

Private iPhone app for the family's own music library. See [SPEC.md](SPEC.md).

## Run it

Start the test server (needs Docker Desktop). The first time, generate the fake library (needs ffmpeg):

```bash
bash server/make-test-music.sh
```

```bash
docker compose -f server/docker-compose.dev.yml up -d
```

Two services run: Navidrome (port 4533) and the YouTube Music import service (port 4534), which the app expects on the port right after the music server. The import service is built the first time; rebuild it once in a while, yt-dlp needs frequent updates.

Create the Xcode project (needs XcodeGen; rerun after adding or removing files), then run it from Xcode:

```bash
cd app && xcodegen generate && open MusiqueFamille.xcodeproj
```

In the app, log in to `http://localhost:4533` with user `admin` and the password in [server/dev.env](server/dev.env).

To try it on an iPhone on the same Wi-Fi, start the server with `BIND_ADDRESS=0.0.0.0` in front of the `docker compose` command above. In the app, log in to `http://<the Mac's address>:4533` (`ipconfig getifaddr en0` prints the address). Anyone on that Wi-Fi can then reach the server, so leave it this way only for a demo.

## Tests

Run them with ⌘U in Xcode. The tests against the real server are skipped when the server is not running.

To try the cellular quality on Wi-Fi, add the launch argument `-forceTranscode YES` to the scheme (Product › Scheme › Edit Scheme › Run › Arguments). Songs are then converted to MP3 at the bit rate chosen in Réglages.

## Command-line builds

Keep build output outside `~/Documents` (the Xcode default is fine). On the Mac this was set up on, `simctl install` hung forever for an app built inside the project folder.

## Status

- [x] 1. Test server, login, browse albums and artists
- [x] 2. Player: streaming, queue, background and lock screen
  - Not checked yet on a real iPhone: lock screen and Control Center, AirPlay, phone calls, unplugging headphones.
  - The iOS 26 mini player (tab bar accessory) has not been tried: no iOS 26 simulator here.
  - Gapless: the next song is queued ahead, so albums play without a gap. When the queue ends, playback stops on the last song.
- [x] 3. Search, playlists, favorites, home screen
  - Favorites are per Navidrome user. They are shared only if the family uses one account.
  - Playlists are public, so everyone sees them, but only their creator can change or delete them. Other people's playlists are read-only.
  - The home screen refreshes only when you pull it down.
- [x] 4. Offline downloads
  - Downloads are listed in a small JSON file (Application Support/Downloads/index.json) instead of SwiftData. The folder is not backed up to iCloud.
  - Downloads also run over cellular data.
  - Logging out deletes the downloads from the iPhone.
  - Downloaded playlists pick up new songs when the app opens or comes back to the foreground, or when you pull down in Téléchargés. An open playlist screen doesn't refresh by itself.
  - Downloads that continue while the app is closed have not been tried on a real iPhone yet.
  - Téléchargés is the last chip in Bibliothèque: scroll the chips sideways to reach it.
- [x] 5. Import from YouTube Music (Rechercher)
  - The search also queries YouTube Music; touching a result plays it right away (streamed through the import service) while the server downloads it with yt-dlp, tags it (title, artist, album, cover) and files it into the music folder, then asks Navidrome to scan right away.
  - Uses the same account as the music server: the import service only accepts the Subsonic token the app already sends.
  - Files land in `Artist/Album/Artist - Title.mp3`. Delete an unwanted import from the folder on the server.
- [ ] 6. VPS deployment and TestFlight
  - [x] Server deployed on the VPS at `https://m.gcollard.com` (files in [server/prod](server/prod), copied to `/opt/musique` on the VPS; Navidrome and the import service listen on localhost, nginx and a Let's Encrypt certificate sit in front).
  - The admin password is in `/opt/musique/.env` on the VPS (`ND_DEVAUTOCREATEADMINPASSWORD`). Create one account per family member in Navidrome's web page, then stop using `admin` in the app.
  - The import service is reached at `https://m.gcollard.com/import/` because only ports 22, 80 and 443 are open; the app uses that path whenever the server address is `https://` with no port.
  - The music library on the VPS (`/opt/musique/music`) starts empty. Update: `cd /opt/musique && docker compose pull && docker compose build --pull && docker compose up -d` (yt-dlp needs frequent updates).
  - [ ] TestFlight
