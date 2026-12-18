<p align="center">
  <img src="macos/Resources/logo.png" width="128" alt="Orpheus" />
</p>

<h1 align="center">Orpheus</h1>

<p align="center">
  YouTube Music library synchronizer, playlist deduplicator, blend builder, and DAP/phone sync manager with a native macOS SwiftUI app and Rich terminal UI.
</p>

## Features

- **Native macOS App (`macos/`):** SwiftUI interface featuring playlist artwork tiles, per-playlist/track sync status badges, floating navigation dock, Settings editor, and live log streaming via `bridge.py`.
- **Single Canonical Playlist Source:** Downloads audio as tagged 320 kbps `.mp3`s (`<videoId>.mp3`) into `LIBRARY_PATH` and stores one canonical `.m3u8` per playlist in `PLAYLISTS_PATH` (`~/Music/Playlists`).
- **Device & DAP Sync + On-Demand Playlist Translation:** Syncs full libraries or selected playlists to external SD cards (`/Volumes/...`) and Android devices via MacDroid (`~/Library/CloudStorage/MacDroid-*`), translating `.m3u8` audio prefixes per device and monitoring MacDroid FileProvider upload progress.
- **Playlist Deduplication:** Scans and removes duplicates across both local `.m3u8` files and YouTube Music by exact `videoId`, exact `(title, artist)`, or normalized version/naming variants (`Remastered`, `Acoustic`, `Official Video`, etc.) with a nested group preview.
- **Blends & Weekly Discovery:** Mix downloaded playlists into local blends (`blends.json`) and pull ListenBrainz Weekly Exploration playlists into YouTube Music.
- **Automatic Browser Auth Sync & Package Updates:** Refreshes expiring YouTube Music cookies automatically from your configured browser (`AUTH_BROWSER`, default `brave`) for both `ytmusicapi` and `yt-dlp`, and checks core Python dependencies every 24 hours.

## Screenshots

| Library & Sync Status | Devices, MacDroid & Playlist Translation |
| :---: | :---: |
| ![Library](docs/screenshots/library.jpg) | ![Devices](docs/screenshots/devices-blurred.jpg) |

| Blends |
| :---: |
| ![Blends](docs/screenshots/blends.jpg) |

## Setup

Requires Python 3.10+, `ffmpeg`, and Swift 6+ / Xcode Command Line Tools (for the macOS app).

```bash
git clone https://github.com/norbeyandresg/orpheus.git
cd orpheus
~/.virtualenvs/orph/bin/pip install -r requirements.txt
```

### Configuration (`.env`)

Settings can be edited in the macOS app (**Settings → Paths / Integrations / Runtime**), TUI (`c`), or `.env`:

- `LIBRARY_PATH` — local folder for downloaded `.mp3` files
- `PLAYLISTS_PATH` — canonical folder for local `.m3u8` files (default `~/Music/Playlists`)
- `BEETS_PATH`, `BLENDS_PATH`, `DEVICES_PATH` — beets binary & local registry JSON paths
- `AUTH_BROWSER`, `AUTH_BROWSER_PROFILE` — browser used to auto-sync live YouTube Music cookies (e.g. `brave` / `Default`)
- `LISTENBRAINZ_USER`, `DISCOVERY_PLAYLIST_NAME` — weekly discovery target
- `AUTO_UPDATE_PACKAGES` — `true` / `false` for 24h dependency update checks

## Usage

### macOS App (Build & Install)

```bash
./macos/run.sh release --install --open
```

This builds `Orpheus.app` in release mode, installs it to `/Applications/Orpheus.app`, and opens it.

### Terminal & Cron Entry Points

```bash
~/.virtualenvs/orph/bin/python tui.py   # Full-screen interactive Rich TUI
~/.virtualenvs/orph/bin/python sync.py  # Non-interactive full sync + blend update (cron)
~/.virtualenvs/orph/bin/python ui.py    # Legacy questionary CLI menu
```

## Verification

```bash
~/.virtualenvs/orph/bin/python -m unittest discover -s tests -v
~/.virtualenvs/orph/bin/ruff check --select E9,F .
```

## License

Orpheus is licensed under the [MIT License](LICENSE).
