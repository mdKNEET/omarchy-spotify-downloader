# Spotify & YouTube Downloader for Omarchy

A native [Omarchy](https://omarchy.org/) bar plugin that downloads Spotify
tracks, albums, and playlists using
[spotDL](https://github.com/spotdl/spotify-downloader) and YouTube videos and
playlists using [yt-dlp](https://github.com/yt-dlp/yt-dlp). Paste a link, queue
it, and keep browsing: several downloads run in parallel and everything
lives in one bar icon, in the same style as Omarchy's built-in widgets
(Dropbox, Tailscale, Weather, ...).

## Features

- 🎵 One bar icon; click it to open a small panel with a link field and a
  download queue.
- ⬇️ Paste a Spotify track/album/playlist/artist link (or any query spotDL
  understands) and hit Enter or "Downloaden".
- ▶️ Paste a YouTube or YouTube Music link: it is saved as audio in your
  chosen format, or as an mp4 of at most 1080p if you set "YouTube opslaan
  als" to video.
- ☁️ Paste a SoundCloud track or set: it is saved as audio straight from
  SoundCloud.
- ⚡ Several downloads run at once (configurable, default 3).
- 📁 Pick the destination folder from a native folder picker, or save
  straight to a network share (`smb://server/share/folder`).
- 🎚️ Choose the audio format (mp3, flac, opus, m4a, wav, ogg) per site, with
  a separate one for long SoundCloud sets.
- 🔑 Log in to a network share from the widget when it is not connected;
  downloads that failed because of it continue by themselves afterwards.
- ✅ Per-download status (queued / downloading / done / failed) with the
  last line the download tool reported, and a cancel/remove button per row.

## Requirements

- [Omarchy](https://omarchy.org/) (Quickshell-based bar/shell).
- [spotDL](https://github.com/spotdl/spotify-downloader) on `PATH` (the
  widget detects a missing install and offers a one-click installer via
  `pipx`).
- [yt-dlp](https://github.com/yt-dlp/yt-dlp) plus `deno` for YouTube links.
  Keep yt-dlp up to date: YouTube changes often, and an old version is the
  usual reason a YouTube download fails.
- `ffmpeg` (spotDL and yt-dlp use it to encode audio; Omarchy ships it by default).
- `python-gobject` and `gvfs-smb` for network shares.
- `zenity` (native folder picker for the settings panel).

Install the dependencies manually if you don't use the in-widget installer:

```bash
omarchy pkg add python-pipx zenity yt-dlp deno
pipx install spotdl
```

## Install

```bash
omarchy plugin add https://github.com/mdKNEET/omarchy-spotify-downloader.git --enable --yes
```

This clones the plugin into `~/.config/omarchy/plugins/io.github.mdkneet.spotify-downloader/`,
enables it, and drops its icon into the right section of the bar. Move it
with:

```bash
omarchy bar move io.github.mdkneet.spotify-downloader --section left
```

### Manual install

```bash
git clone https://github.com/mdKNEET/omarchy-spotify-downloader.git \
  ~/.config/omarchy/plugins/io.github.mdkneet.spotify-downloader
omarchy-shell shell rescanPlugins
omarchy plugin enable io.github.mdkneet.spotify-downloader
```

## Usage

1. Click the music-note icon in the bar.
2. Paste a Spotify or YouTube link (or a search query spotDL understands)
   and press Enter or click "Downloaden".
3. Repeat (or paste several links at once): every link you add joins the queue and starts as soon as a
   download slot is free.
4. Click the gear icon for settings: download folder (with a native
   "Bladeren…" folder picker), max simultaneous downloads, audio format,
   and whether YouTube links are saved as audio or video. Changes save immediately and persist in
   `~/.config/omarchy/shell.json`.

## YouTube links

A link to a single video downloads that video, even when it has a `list=`
part (such as a mix). A `/playlist?list=...` link downloads the whole
playlist. Files are named `Artist - Title` when YouTube knows the artist,
otherwise after the video title, and a `|` in a title becomes ` - ` because
SMB shares do not accept it. Metadata is embedded for every format; cover art
only for mp3.

## SoundCloud links

SoundCloud tracks, sets and long live sets are downloaded from SoundCloud itself with yt-dlp,
always as audio. Tracks longer than 10 minutes are saved as m4a by default,
which usually keeps the original audio and is far smaller than an mp3 of the
same set; format and limit are in the settings. Tracks that only offer a preview
without a Go+ subscription fail instead of being saved as a 30 second clip, and
so do tracks that SoundCloud protects with DRM.

## Saving to a network share (SMB)

Set the download folder to an `smb://` URI, for example
`smb://10.0.0.118/plex/Muziek/SpotDL`. A folder picked from the gvfs mount
in your file manager (`/run/user/1000/gvfs/smb-share:server=...,share=...`)
is recognised and converted to the same `smb://` URI automatically.

Files are downloaded to a private staging folder under
`~/.cache/spotify-downloader/` first and then copied to the share with
`gio copy`. Files that already exist on the share are skipped. The widget
never writes to the `/run/user/$UID/gvfs/...` path itself: when
`gvfsd-fuse` is not running that path is ordinary tmpfs, so writes appear
to succeed but only land in RAM and never reach the server.

Songs that are already on the share are skipped before they are downloaded,
so queueing a playlist again only fetches what is new.

### Logging in

Opening the widget checks the share and connects it with the saved password.
If that is not possible the widget shows a login form (user name, password,
"Wachtwoord onthouden"), or tells you that the server cannot be reached. Use
`DOMAIN\user` for a domain account. To switch accounts, open the settings and
click "Ander account…".

The password is passed to gvfs over stdin and, if you let it be remembered,
stored in your keyring. It never ends up in `shell.json` or in the process
list; only the user name is saved as a setting. A refused login is not
retried, because many NAS systems block an address after a few attempts.

## Speed

`spotdl-run.py` starts spotDL with a small cache in
`~/.cache/spotify-downloader/`. Without it spotDL downloads all of Spotify's
web player scripts again for every job, which takes many seconds. The cache
refreshes itself when Spotify ships a new player and after a week. Part of the
remaining time is a wait that YouTube imposes and yt-dlp respects.

## Updating / removing

```bash
omarchy plugin update io.github.mdkneet.spotify-downloader
omarchy plugin remove io.github.mdkneet.spotify-downloader
```

## How it works

The widget is a single `bar-widget` plugin (`BarWidget.qml`). Up to
`maxConcurrent` worker "lanes" each own one `download-job.sh` process (which
runs `spotdl download` or `yt-dlp` and, for SMB targets, copies the result to the share); the
queue hands the next waiting link to the first free lane. Settings
(download folder, concurrency, audio format, quality, YouTube mode) are declared in `manifest.json`
via the standard Omarchy plugin settings schema, so they also show up in
Omarchy's own widget-settings UI, and are additionally editable from the
widget's own settings panel.

## License

MIT, see [LICENSE](LICENSE).
