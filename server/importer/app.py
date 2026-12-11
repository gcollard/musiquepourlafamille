"""Import service for Musique pour la famille.

Searches YouTube Music (ytmusicapi), downloads the picked song with yt-dlp,
tags the file with the metadata the app sent, drops it into the Navidrome
music folder and asks Navidrome to scan.

It also streams YouTube Music songs live (api/stream), so the app can start
playing while the import runs in the background.

The iOS app authenticates with the same Subsonic token (u, t, s) it already
sends to Navidrome; every request is verified against Navidrome's own ping.
"""

import asyncio
import logging
import os
import re
import secrets
import shutil
import time
import uuid
from pathlib import Path

import httpx
import yt_dlp
from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.responses import StreamingResponse
from mutagen.id3 import ID3, ID3NoHeaderError, TALB, TIT2, TPE1, TPE2
from pydantic import BaseModel
from starlette.background import BackgroundTask
from ytmusicapi import YTMusic

app = FastAPI(title="Musique importer", docs_url=None, redoc_url=None)

log = logging.getLogger("importer")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")

MUSIC_DIR = Path(os.environ.get("MUSIC_DIR", "/music"))
NAVIDROME_URL = os.environ.get("NAVIDROME_URL", "http://navidrome:4533")
SEARCH_LIMIT = 10


class YouTubeSong(BaseModel):
    """One search result, as sent back to the app for the import request."""

    videoId: str
    title: str
    artist: str
    album: str | None = None
    durationSeconds: int | None = None
    thumbnailUrl: str | None = None


class ImportRequest(YouTubeSong):
    """What the app sends when the user picks a YouTube Music song."""


class ImportJob(BaseModel):
    state: str  # queued, downloading, tagging, scanning, done, failed
    error: str | None = None


jobs: dict[str, ImportJob] = {}


# MARK: - Authentication


def subsonic_auth(username: str, token: str, salt: str) -> dict[str, str]:
    return {"u": username, "t": token, "s": salt, "v": "1.16.1", "c": "MusiqueImporter", "f": "json"}


async def verify_credentials(client: httpx.AsyncClient, username: str, token: str, salt: str) -> None:
    """Throws 401 unless the token matches a real Navidrome account."""
    try:
        response = await client.get(f"{NAVIDROME_URL}/rest/ping", params=subsonic_auth(username, token, salt))
        body = response.json()
    except Exception:
        raise HTTPException(502, "Navidrome n’a pas répondu.")
    if body.get("subsonic-response", {}).get("status") != "ok":
        raise HTTPException(401, "Nom d’utilisateur ou mot de passe incorrect.")


# MARK: - Search


@app.get("/api/search")
async def search(q: str, u: str, t: str, s: str) -> dict:
    if not q.strip():
        return {"results": []}
    async with httpx.AsyncClient() as client:
        await verify_credentials(client, u, t, s)

    def do_search() -> list[dict]:
        return YTMusic().search(q.strip(), filter="songs", limit=SEARCH_LIMIT)

    raw = await asyncio.to_thread(do_search)
    results = [
        YouTubeSong(
            videoId=hit["videoId"],
            title=hit["title"],
            artist=", ".join(a["name"] for a in hit.get("artists") or []) or "Artiste inconnu",
            album=(hit.get("album") or {}).get("name"),
            durationSeconds=_duration_seconds(hit.get("duration")),
            thumbnailUrl=_largest_thumbnail(hit.get("thumbnails")),
        ).model_dump()
        for hit in raw
        if hit.get("videoId") and hit.get("title")
    ]
    return {"results": results}


def _duration_seconds(duration: str | None) -> int | None:
    if not duration:
        return None
    parts = [int(piece) for piece in duration.split(":")]
    return sum(value * 60**power for power, value in enumerate(reversed(parts)))


def _largest_thumbnail(thumbnails: list[dict] | None) -> str | None:
    if not thumbnails:
        return None
    return max(thumbnails, key=lambda thumb: thumb.get("width", 0) or 0).get("url")


# MARK: - Import


@app.post("/api/import")
async def start_import(request: ImportRequest, u: str, t: str, s: str) -> dict:
    async with httpx.AsyncClient() as client:
        await verify_credentials(client, u, t, s)
    job_id = uuid.uuid4().hex
    jobs[job_id] = ImportJob(state="queued")
    asyncio.create_task(run_import(job_id, request, username=u, token=t, salt=s), name=f"import-{job_id}")
    return {"jobId": job_id}


@app.get("/api/import/{job_id}")
async def import_status(job_id: str) -> ImportJob:
    job = jobs.get(job_id)
    if job is None:
        raise HTTPException(404, "Tâche inconnue.")
    return job


async def run_import(job_id: str, song: ImportRequest, username: str, token: str, salt: str) -> None:
    """Downloads, tags and moves one song; updates the job for the polling app."""
    try:
        jobs[job_id] = ImportJob(state="downloading")
        audio = await download_audio(song.videoId)

        jobs[job_id] = ImportJob(state="tagging")
        target = (
            MUSIC_DIR / safe_name(song.artist) / safe_name(album_of(song)) / f"{safe_name(song.artist)} - {safe_name(song.title)}.mp3"
        )
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(audio, target)
        await tag(target, song)

        jobs[job_id] = ImportJob(state="scanning")
        await trigger_scan(username, token, salt)
        log.info("imported %s – %s to %s", song.artist, song.title, target)
        jobs[job_id] = ImportJob(state="done")
    except Exception as error:
        log.exception("import failed for %s", song.videoId)
        jobs[job_id] = ImportJob(state="failed", error=str(error) or type(error).__name__)


def album_of(song: ImportRequest) -> str:
    # A song without an album on YouTube Music becomes its own single.
    return song.album or song.title


def safe_name(name: str) -> str:
    """A name that can be a folder or file name on any filesystem."""
    cleaned = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "-", name)
    cleaned = re.sub(r"\s+", " ", cleaned).strip().strip(".").strip("-").strip()
    return cleaned[:180] or "inconnu"


async def download_audio(video_id: str) -> Path:
    """Runs yt-dlp in a scratch directory and returns the converted mp3."""
    scratch = Path("/tmp/import") / secrets.token_hex(8)
    scratch.mkdir(parents=True, exist_ok=True)
    options = {
        # Audio only, converted to mp3 by the local ffmpeg (best compatibility with iOS and Navidrome).
        "format": "bestaudio/best",
        "postprocessors": [{"key": "FFmpegExtractAudio", "preferredcodec": "mp3", "preferredquality": "0"}],
        "outtmpl": str(scratch / "%(id)s.%(ext)s"),
        "noplaylist": True,
        "quiet": True,
        "no_warnings": True,
        "retries": 3,
        "socket_timeout": 20,
        # yt-dlp writes its own tags from the YouTube page; the tagging step
        # replaces them with the ones the app chose from the search results.
        "writethumbnail": False,
    }
    url = f"https://music.youtube.com/watch?v={video_id}"

    def run() -> Path:
        with yt_dlp.YoutubeDL(options) as downloader:
            downloader.extract_info(url, download=True)
        files = sorted(scratch.glob("*.mp3"))
        if not files:
            raise RuntimeError("yt-dlp n’a produit aucun fichier.")
        return files[0]

    return await asyncio.to_thread(run)


async def tag(file: Path, song: ImportRequest) -> None:
    """Writes the metadata the user saw in the search results, including the cover."""
    try:
        tags = ID3(file)
    except ID3NoHeaderError:
        tags = ID3()

    tags.delall("TIT2")
    tags.delall("TPE1")
    tags.delall("TALB")
    tags.delall("TPE2")
    tags.add(TIT2(encoding=3, text=song.title))
    tags.add(TPE1(encoding=3, text=song.artist))
    tags.add(TALB(encoding=3, text=album_of(song)))
    tags.add(TPE2(encoding=3, text=song.artist))  # album artist, so the album groups under one name
    if song.thumbnailUrl:
        if cover := await fetch_cover(song.thumbnailUrl):
            tags.add(_cover_frame(cover))

    tags.save(file)


def _cover_frame(cover: bytes) -> object:
    from mutagen.id3 import APIC

    return APIC(encoding=3, mime="image/jpeg", type=3, desc="Cover", data=cover)


async def fetch_cover(url: str) -> bytes | None:
    try:
        async with httpx.AsyncClient(timeout=20) as client:
            response = await client.get(url)
            response.raise_for_status()
            return response.content
    except Exception:
        log.warning("cover download failed from %s", url)
        return None


async def trigger_scan(username: str, token: str, salt: str) -> None:
    """Needs an admin account; the scheduled scan picks the file up otherwise."""
    try:
        async with httpx.AsyncClient() as client:
            response = await client.get(f"{NAVIDROME_URL}/rest/startScan", params=subsonic_auth(username, token, salt))
            response.raise_for_status()
    except Exception:
        log.warning("could not trigger a Navidrome scan; the scheduled scan will pick the file up")


# MARK: - Upload from the phone

# YouTube blocks this server's address, so the phone downloads the song itself and
# sends the audio here; the server only converts, tags, files and scans it.
MAX_UPLOAD_BYTES = 80 * 1024 * 1024


@app.post("/api/upload")
async def upload(
    request: Request,
    u: str,
    t: str,
    s: str,
    videoId: str,
    title: str,
    artist: str,
    album: str | None = None,
    thumbnailUrl: str | None = None,
) -> dict:
    """The body is the raw audio file (m4a, as YouTube serves it). The song's
    details come from the search result the user picked."""
    await require_auth(u, t, s)
    song = ImportRequest(videoId=videoId, title=title, artist=artist, album=album, thumbnailUrl=thumbnailUrl)

    scratch = Path("/tmp/import") / secrets.token_hex(8)
    scratch.mkdir(parents=True, exist_ok=True)
    try:
        received = scratch / "upload.bin"
        size = 0
        with received.open("wb") as handle:
            async for chunk in request.stream():
                size += len(chunk)
                if size > MAX_UPLOAD_BYTES:
                    raise HTTPException(413, "Fichier trop volumineux.")
                handle.write(chunk)
        if size == 0:
            raise HTTPException(400, "Aucun fichier reçu.")

        converted = scratch / "song.mp3"
        await convert_to_mp3(received, converted)

        target = (
            MUSIC_DIR / safe_name(song.artist) / safe_name(album_of(song)) / f"{safe_name(song.artist)} - {safe_name(song.title)}.mp3"
        )
        if target.exists():
            # Already in the library (imported twice, or from two phones): keep the file the family has.
            log.info("upload of %s – %s skipped: %s already exists", song.artist, song.title, target)
            return {"state": "done", "existing": True}
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(converted, target)
        await tag(target, song)
        await trigger_scan(u, t, s)
        log.info("uploaded %s – %s to %s (%d bytes received)", song.artist, song.title, target, size)
        return {"state": "done"}
    except HTTPException:
        raise
    except Exception as error:
        log.exception("upload failed for %s", videoId)
        raise HTTPException(500, f"Conversion impossible : {error}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


async def convert_to_mp3(source: Path, destination: Path) -> None:
    """mp3 plays everywhere and Navidrome reads its tags reliably."""
    process = await asyncio.create_subprocess_exec(
        "ffmpeg", "-y", "-loglevel", "error", "-i", str(source), "-vn",
        "-codec:a", "libmp3lame", "-q:a", "2", str(destination),
        stderr=asyncio.subprocess.PIPE,
    )
    _, stderr = await process.communicate()
    if process.returncode != 0 or not destination.exists():
        raise RuntimeError(stderr.decode(errors="replace").strip()[-200:] or "ffmpeg a échoué")


# MARK: - Delete from the library

AUDIO_SUFFIXES = {".mp3", ".m4a", ".flac", ".ogg", ".opus", ".wav", ".aac"}


class DeleteRequest(BaseModel):
    ids: list[str]


@app.post("/api/delete")
async def delete_songs(request: DeleteRequest, u: str, t: str, s: str) -> dict:
    """Deletes songs' files from the music folder. Navidrome has no way to do this, and the
    files are shared by the whole family, so only an administrator may. A song is found by its
    tags (Navidrome's own `path` is built from tags, not the real file name)."""
    if not 0 < len(request.ids) <= 500:
        raise HTTPException(400, "Liste de titres invalide.")
    async with httpx.AsyncClient(timeout=20) as client:
        await verify_credentials(client, u, t, s)
        await require_admin(client, u, t, s)
        songs = [await fetch_song(client, song_id, u, t, s) for song_id in request.ids]

    deleted, missing = [], []
    for song_id, song in zip(request.ids, songs):
        files = await asyncio.to_thread(find_song_files, song) if song else []
        if not files:
            missing.append(song_id)
            continue
        for file in files:
            file.unlink()
            remove_empty_parents(file.parent)
            log.info("deleted %s (%s – %s)", file, song and song.get("artist"), song and song.get("title"))
        deleted.append(song_id)

    if deleted:
        await trigger_scan(u, t, s)
    return {"deleted": deleted, "missing": missing}


async def require_admin(client: httpx.AsyncClient, username: str, token: str, salt: str) -> None:
    try:
        response = await client.get(
            f"{NAVIDROME_URL}/rest/getUser", params={**subsonic_auth(username, token, salt), "username": username}
        )
        is_admin = bool(response.json()["subsonic-response"]["user"].get("adminRole"))
    except Exception:
        raise HTTPException(502, "Navidrome n’a pas répondu.")
    if not is_admin:
        raise HTTPException(403, "Seul un administrateur peut supprimer des fichiers du serveur.")


async def fetch_song(client: httpx.AsyncClient, song_id: str, username: str, token: str, salt: str) -> dict | None:
    try:
        response = await client.get(
            f"{NAVIDROME_URL}/rest/getSong", params={**subsonic_auth(username, token, salt), "id": song_id}
        )
        return response.json()["subsonic-response"].get("song")
    except Exception:
        raise HTTPException(502, "Navidrome n’a pas répondu.")


def _first_tag(audio, *keys: str) -> str:
    for key in keys:
        values = audio.get(key)
        if values:
            return str(values[0]).strip().casefold()
    return ""


def find_song_files(song: dict) -> list[Path]:
    """The files in the music folder whose tags match the song, never anything outside it."""
    from mutagen import File as AudioFile

    root = MUSIC_DIR.resolve()
    title = str(song.get("title", "")).strip().casefold()
    album = str(song.get("album", "")).strip().casefold()
    artists = {str(song.get("artist", "")).strip().casefold(), str(song.get("albumArtist", "")).strip().casefold()}
    artists.discard("")
    duration = song.get("duration")
    suffix = f".{str(song.get('suffix', '')).lower()}"

    matches: list[Path] = []
    for file in root.rglob("*"):
        if not file.is_file() or file.is_symlink() or file.suffix.lower() not in AUDIO_SUFFIXES:
            continue
        if suffix != "." and file.suffix.lower() != suffix:
            continue
        try:
            audio = AudioFile(file, easy=True)
        except Exception:
            continue
        if audio is None or _first_tag(audio, "title") != title or _first_tag(audio, "album") != album:
            continue
        if artists and not ({_first_tag(audio, "artist"), _first_tag(audio, "albumartist")} & artists):
            continue
        if duration and getattr(audio.info, "length", None) and abs(audio.info.length - float(duration)) > 3:
            continue
        resolved = file.resolve()
        if resolved.is_relative_to(root):
            matches.append(resolved)
    return matches


def remove_empty_parents(folder: Path) -> None:
    """Drops the artist and album folders a deleted song leaves empty."""
    root = MUSIC_DIR.resolve()
    folder = folder.resolve()
    while folder != root and folder.is_relative_to(root):
        try:
            folder.rmdir()
        except OSError:
            return
        folder = folder.parent


# MARK: - Streaming preview

# The player issues many range requests per song; validating each one against
# Navidrome (and resolving the stream each time) would be wasteful.
AUTH_TTL = 600.0
STREAM_TTL = 600.0
verified_auth: dict[str, float] = {}
resolved_streams: dict[str, tuple[str, float]] = {}


async def require_auth(u: str, t: str, s: str) -> None:
    key = f"{u}\x00{t}\x00{s}"
    if verified_auth.get(key, 0) > time.monotonic():
        return
    async with httpx.AsyncClient() as client:
        await verify_credentials(client, u, t, s)
    verified_auth[key] = time.monotonic() + AUTH_TTL


async def resolve_stream_url(video_id: str) -> str:
    """The direct audio stream URL, resolved by yt-dlp. An m4a (AAC) stream is
    chosen because iOS's player cannot play YouTube's webm/opus streams."""

    def extract() -> str:
        options = {
            "quiet": True,
            "no_warnings": True,
            "format": "140/bestaudio[ext=m4a]/bestaudio",
            "socket_timeout": 20,
            }
        with yt_dlp.YoutubeDL(options) as downloader:
            info = downloader.extract_info(f"https://music.youtube.com/watch?v={video_id}", download=False)
        return info["url"]

    url = await asyncio.to_thread(extract)
    for stale in [key for key, (_, expiry) in resolved_streams.items() if expiry <= time.monotonic()]:
        del resolved_streams[stale]
    resolved_streams[video_id] = (url, time.monotonic() + STREAM_TTL)
    return url


@app.api_route("/api/stream/{video_id}", methods=["GET", "HEAD"])
async def stream(video_id: str, request: Request, u: str, t: str, s: str) -> Response:
    """Streams a song straight from YouTube Music through this server. The app
    plays this while the import downloads and tags the file in the background."""
    await require_auth(u, t, s)
    try:
        target = await resolve_stream_url(video_id)
    except Exception as error:
        raise HTTPException(502, f"yt-dlp n’a pas résolu le flux : {error}")

    # The player seeks with range requests; forward them untouched.
    headers = {"range": value} if (value := request.headers.get("range")) else {}
    client = httpx.AsyncClient(timeout=httpx.Timeout(10, read=None))
    upstream = await client.send(client.build_request("GET", target, headers=headers), stream=True)
    if upstream.status_code >= 400:
        status = upstream.status_code
        await upstream.aclose()
        await client.aclose()
        raise HTTPException(502, f"YouTube Music a refusé le flux (HTTP {status}).")

    passthrough = {
        name: value
        for name in ("content-length", "content-range", "accept-ranges")
        if (value := upstream.headers.get(name)) is not None
    }
    passthrough["content-type"] = upstream.headers.get("content-type", "audio/mp4")
    if request.method == "HEAD":
        await upstream.aclose()
        await client.aclose()
        return Response(status_code=upstream.status_code, headers=passthrough)
    return StreamingResponse(
        upstream.aiter_bytes(64 * 1024),
        status_code=upstream.status_code,
        headers=passthrough,
        background=BackgroundTask(client.aclose),
    )


# Uvicorn entry point for `python app.py` during development.
if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("PORT", "4534")))
