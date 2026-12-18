import os
import random
import re
import json
import shlex
import shutil
import subprocess
import sys
import time
import unicodedata
import requests
from importlib import metadata as importlib_metadata
from datetime import date, timedelta
from typing import Callable, Dict, List, Optional, Set
from dotenv import load_dotenv, set_key
from yt_dlp import YoutubeDL
from yt_dlp.cookies import extract_cookies_from_browser
from ytmusicapi import YTMusic, setup as ytm_setup
from postprocessors import BeetsPostProcessor
from logger_setup import setup_logger

# Initialize logger
logger = setup_logger("Orpheus")

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
LISTENBRAINZ_API = "https://api.listenbrainz.org/1"
DEFAULT_DEVICE_AUDIO_PREFIX = "/storage/external_sd/Music"

# load environment variables
load_dotenv(os.path.join(BASE_DIR, ".env"))


CONFIG_FIELDS: List[Dict[str, str]] = [
    {
        "key": "LIBRARY_PATH",
        "label": "Library Path",
        "desc": "Local folder for downloaded .mp3 files",
        "default": "/Users/norbey/Music/Library",
        "is_path": True,
    },
    {
        "key": "PLAYLISTS_PATH",
        "label": "Playlists Path",
        "desc": "Single canonical folder storing local .m3u8 playlists",
        "default": "~/Music/Playlists",
        "is_path": True,
    },
    {
        "key": "BEETS_PATH",
        "label": "Beets Binary",
        "desc": "Path to the 'beet' executable",
        "default": "beet",
        "is_path": True,
    },
    {
        "key": "BLENDS_PATH",
        "label": "Blends Registry",
        "desc": "JSON file storing custom blends",
        "default": os.path.join(BASE_DIR, "blends.json"),
        "is_path": True,
    },
    {
        "key": "DEVICES_PATH",
        "label": "Devices Registry",
        "desc": "JSON file storing DAP/device sync targets",
        "default": os.path.join(BASE_DIR, "devices.json"),
        "is_path": True,
    },
    {
        "key": "LISTENBRAINZ_USER",
        "label": "ListenBrainz User",
        "desc": "Username for weekly discovery sync",
        "default": "tom-bombadil",
        "is_path": False,
    },
    {
        "key": "LISTENBRAINZ_TOKEN",
        "label": "ListenBrainz Token",
        "desc": "User token from listenbrainz.org/settings for scrobbling playback",
        "default": "",
        "is_path": False,
    },
    {
        "key": "LISTENBRAINZ_SCROBBLE",
        "label": "Scrobble to ListenBrainz",
        "desc": "Submit playing-now and completed tracks to ListenBrainz (true/false)",
        "default": "true",
        "is_path": False,
    },
    {
        "key": "DISCOVERY_PLAYLIST_NAME",
        "label": "Discovery Playlist",
        "desc": "YouTube Music playlist overwritten by weekly discovery",
        "default": "discovery",
        "is_path": False,
    },
    {
        "key": "AUTO_UPDATE_PACKAGES",
        "label": "Auto-Update Packages",
        "desc": "Automatically check & update yt-dlp/ytmusicapi every 24h (true/false)",
        "default": "true",
        "is_path": False,
    },
    {
        "key": "AUTH_BROWSER",
        "label": "Auth Browser",
        "desc": "Browser to auto-sync YT Music cookies from (brave, chrome, firefox, safari, vivaldi, edge, none)",
        "default": "brave",
        "is_path": False,
    },
    {
        "key": "AUTH_BROWSER_PROFILE",
        "label": "Browser Profile",
        "desc": "Browser profile folder (e.g. Default or Profile 1)",
        "default": "Default",
        "is_path": False,
    },
]

CORE_PACKAGES: List[str] = [
    "yt-dlp",
    "yt-dlp-ejs",
    "ytmusicapi",
    "beets",
    "requests",
    "python-dotenv",
    "PyYAML",
    "rich",
    "readchar",
    "yaspin",
    "questionary",
    "art",
]


class Orpheus:
    ytmusic: YTMusic
    library_path: str
    archive: Set[str]
    m3u8_tracks: List[Dict]

    def __init__(self) -> None:
        # init client
        self.browser_path = os.environ.get(
            "YTM_BROWSER_PATH", os.path.join(BASE_DIR, "browser.json")
        )
        self.env_path = os.path.join(BASE_DIR, ".env")
        self.pkg_state_path = os.path.join(BASE_DIR, ".pkg_update_state.json")
        self._load_settings()

        if os.path.exists(self.browser_path):
            self.ytmusic = YTMusic(self.browser_path)
        elif self.auth_browser:
            self.refresh_auth_from_browser()
        else:
            self.ytmusic = YTMusic(self.browser_path)

        self.archive = set()
        self.m3u8_tracks = []

    def _load_settings(self) -> None:
        """Apply path and preference settings from environment variables."""
        def _env(key: str, default: str, expand: bool = False) -> str:
            val = os.environ.get(key) or default
            return os.path.expanduser(val) if expand else val

        self.library_path = _env("LIBRARY_PATH", "/Users/norbey/Music/Library", expand=True)
        self.playlists_path = _env("PLAYLISTS_PATH", "~/Music/Playlists", expand=True)

        os.makedirs(self.playlists_path, exist_ok=True)

        self.blends_path = _env("BLENDS_PATH", os.path.join(BASE_DIR, "blends.json"), expand=True)
        self.devices_path = _env("DEVICES_PATH", os.path.join(BASE_DIR, "devices.json"), expand=True)
        self.discovery_playlist_name = _env("DISCOVERY_PLAYLIST_NAME", "discovery")
        self.auto_update_packages = (
            _env("AUTO_UPDATE_PACKAGES", "true").strip().lower()
            not in ("0", "false", "no", "off")
        )
        raw_browser = _env("AUTH_BROWSER", "brave").strip().lower()
        self.auth_browser = "" if raw_browser in ("none", "off", "disabled") else raw_browser
        raw_profile = _env("AUTH_BROWSER_PROFILE", "Default").strip()
        self.auth_browser_profile = "" if raw_profile.lower() in ("none", "off") else raw_profile
        self.sync_ignore = {
            self.discovery_playlist_name.strip().lower(),
            "episodes for later",
        }

    def get_config(self) -> List[Dict]:
        """Return editable config fields with effective values and source ('env' vs 'default')."""
        items: List[Dict] = []
        for field in CONFIG_FIELDS:
            key = field["key"]
            raw = os.environ.get(key, "")
            is_set = bool(raw)
            effective = raw if is_set else field["default"]
            if field["is_path"] and effective.startswith("~"):
                effective = os.path.expanduser(effective)
            items.append(
                {
                    "key": key,
                    "label": field["label"],
                    "desc": field["desc"],
                    "value": effective,
                    "default": field["default"],
                    "source": "env" if is_set else "default",
                    "is_path": field["is_path"],
                }
            )
        return items

    def set_config_value(self, key: str, value: str) -> str:
        """Persist a config value into .env and reload runtime settings."""
        valid_keys = {f["key"]: f for f in CONFIG_FIELDS}
        if key not in valid_keys:
            raise ValueError(f"Unknown config key: {key}")

        field = valid_keys[key]
        cleaned = value.strip()
        if field["is_path"] and cleaned.startswith("~"):
            cleaned = os.path.expanduser(cleaned)
        if not cleaned:
            raise ValueError(f"Value for {key} cannot be empty")

        env_path = getattr(self, "env_path", os.path.join(BASE_DIR, ".env"))
        if not os.path.exists(env_path):
            with open(env_path, "w") as f:
                f.write("")
        set_key(env_path, key, cleaned)
        os.environ[key] = cleaned
        self._load_settings()
        logger.info(f"Updated config {key}={cleaned}")
        return cleaned

    def load_devices(self) -> Dict[str, Dict]:
        """Load saved DAP / device sync profiles from devices.json."""
        devices_path = getattr(self, "devices_path", os.path.join(BASE_DIR, "devices.json"))
        if os.path.exists(devices_path):
            try:
                with open(devices_path, "r") as f:
                    data = json.load(f)
                    if isinstance(data, dict):
                        return data
            except (json.JSONDecodeError, OSError) as e:
                logger.error(f"Error reading devices registry: {e}")
        return {}

    @staticmethod
    def _resolve_device_mount(mount_path: str) -> str:
        """Resolve read-only MacDroid ADB root paths to writable Android internal storage."""
        clean = os.path.expanduser((mount_path or "").strip())
        emulated = os.path.join(clean, "storage", "emulated", "0")
        if os.path.isdir(emulated) and (
            os.path.basename(clean).startswith("MacDroid-")
            or not os.access(clean, os.W_OK)
        ):
            return emulated
        return clean

    def save_device(
        self,
        name: str,
        mount_path: str,
        music_dir: str = "Music",
        playlists_dir: str = "Playlists",
        audio_prefix: Optional[str] = None,
        delete_removed: bool = False,
        playlists: Optional[List[str]] = None,
    ) -> Dict:
        """Create or update a named DAP / device sync profile."""
        clean_name = name.strip()
        if not clean_name:
            raise ValueError("Device name cannot be empty")
        clean_mount = self._resolve_device_mount(mount_path)
        if not clean_mount:
            raise ValueError("Device mount/destination path cannot be empty")

        default_prefix = (
            "/storage/emulated/0/Music"
            if "/storage/emulated/0" in clean_mount
            else DEFAULT_DEVICE_AUDIO_PREFIX
        )
        clean_playlists = [p.strip() for p in (playlists or []) if p and p.strip()]
        profile = {
            "mount_path": clean_mount,
            "music_dir": music_dir.strip().strip("/"),
            "playlists_dir": playlists_dir.strip().strip("/"),
            "audio_prefix": (
                audio_prefix.strip().rstrip("/")
                if audio_prefix is not None
                else default_prefix
            ),
            "delete_removed": bool(delete_removed),
            "playlists": clean_playlists,
        }
        devices = self.load_devices()
        devices[clean_name] = profile
        devices_path = getattr(self, "devices_path", os.path.join(BASE_DIR, "devices.json"))
        os.makedirs(os.path.dirname(devices_path) or ".", exist_ok=True)
        with open(devices_path, "w") as f:
            json.dump(devices, f, indent=2)
        logger.info(f"Saved device profile '{clean_name}' -> {clean_mount}")
        return profile

    def remove_device(self, name: str) -> bool:
        """Remove a saved device profile from devices.json."""
        devices = self.load_devices()
        if name not in devices:
            return False
        del devices[name]
        devices_path = getattr(self, "devices_path", os.path.join(BASE_DIR, "devices.json"))
        with open(devices_path, "w") as f:
            json.dump(devices, f, indent=2)
        logger.info(f"Removed device profile '{name}'")
        return True

    @staticmethod
    def list_mounted_volumes(
        volumes_root: str = "/Volumes",
        cloud_storage_root: Optional[str] = None,
    ) -> List[Dict[str, str]]:
        """List external/mounted volumes on macOS and MacDroid mounts in CloudStorage."""
        found: List[Dict[str, str]] = []
        if os.path.isdir(volumes_root):
            for entry in sorted(os.listdir(volumes_root)):
                full = os.path.join(volumes_root, entry)
                if entry.startswith(".") or os.path.realpath(full) == "/":
                    continue
                if os.path.isdir(full):
                    found.append({"name": entry, "path": full})

        macdroid_root = cloud_storage_root
        if macdroid_root is None and volumes_root == "/Volumes":
            macdroid_root = os.path.expanduser("~/Library/CloudStorage")
        if macdroid_root and os.path.isdir(macdroid_root):
            for entry in sorted(os.listdir(macdroid_root)):
                if not entry.startswith("MacDroid-"):
                    continue
                full = os.path.join(macdroid_root, entry)
                if os.path.isdir(full):
                    display = entry[len("MacDroid-") :] or entry
                    found.append(
                        {
                            "name": f"MacDroid · {display}",
                            "path": Orpheus._resolve_device_mount(full),
                        }
                    )
        return found

    @staticmethod
    def _needs_copy(src: str, dst: str) -> bool:
        if not os.path.exists(dst):
            return True
        s1, s2 = os.stat(src), os.stat(dst)
        # Match size and allow 2s mtime slack for FAT32/exFAT SD cards.
        return s1.st_size != s2.st_size or abs(s1.st_mtime - s2.st_mtime) > 2

    def _select_playlist_files(
        self, src_dir: str, playlist_names: Optional[List[str]]
    ) -> List[str]:
        all_files = (
            sorted(f for f in os.listdir(src_dir) if f.endswith(".m3u8"))
            if os.path.isdir(src_dir)
            else []
        )
        if not playlist_names:
            return all_files
        wanted: Set[str] = set()
        for name in playlist_names:
            stripped = (name or "").strip().lower()
            if stripped:
                wanted.add(stripped)
                wanted.add(self._safe_playlist_filename(name).lower())
        selected_files = [
            f for f in all_files if os.path.splitext(f)[0].lower() in wanted
        ]
        if not selected_files:
            raise ValueError(
                f"No local playlists matched: {', '.join(playlist_names)}"
            )
        return selected_files

    def sync_to_device(
        self,
        device: Dict,
        playlist_names: Optional[List[str]] = None,
        on_progress: Optional[Callable[[int, int, str], None]] = None,
    ) -> Dict:
        """Sync local .mp3 library (or selected playlists) and .m3u8 playlists to a device/DAP.

        ``on_progress`` (if given) is called as (done, total, current_filename).
        """
        mount_path = self._resolve_device_mount(device["mount_path"])
        if not os.path.isdir(mount_path):
            raise FileNotFoundError(
                f"Device path is not mounted or does not exist: {mount_path}"
            )
        if not os.path.isdir(self.library_path):
            raise FileNotFoundError(
                f"Library path does not exist: {self.library_path}"
            )

        music_dir = device.get("music_dir", "Music").strip("/")
        playlists_dir = device.get("playlists_dir", "Playlists").strip("/")
        audio_prefix = (device.get("audio_prefix") or DEFAULT_DEVICE_AUDIO_PREFIX).rstrip("/")
        delete_removed = bool(device.get("delete_removed", False))
        selected = (
            [p.strip() for p in playlist_names if p and p.strip()]
            if playlist_names is not None
            else [p.strip() for p in (device.get("playlists") or []) if p and p.strip()]
        ) or None

        dest_music = os.path.join(mount_path, music_dir) if music_dir else mount_path
        os.makedirs(dest_music, exist_ok=True)

        playlists_dir_src = self._canonical_playlists_dir()
        local_playlists = self._select_playlist_files(playlists_dir_src, selected)
        if selected:
            needed_vids: Set[str] = set()
            for m3u8_file in local_playlists:
                pl_name = os.path.splitext(m3u8_file)[0]
                for t in self._parse_m3u8_tracks(pl_name):
                    if t.get("videoId"):
                        needed_vids.add(t["videoId"])
            mp3_files = sorted(
                f"{vid}.mp3"
                for vid in needed_vids
                if os.path.isfile(os.path.join(self.library_path, f"{vid}.mp3"))
            )
        else:
            mp3_files = sorted(
                f for f in os.listdir(self.library_path)
                if f.endswith(".mp3") and os.path.isfile(os.path.join(self.library_path, f))
            )

        total_steps = len(mp3_files) + (len(local_playlists) if playlists_dir else 0)
        done = 0
        copied = 0
        skipped = 0
        deleted_audio = 0
        written_playlists = 0
        deleted_playlists = 0

        for fname in mp3_files:
            src = os.path.join(self.library_path, fname)
            dst = os.path.join(dest_music, fname)
            if self._needs_copy(src, dst):
                shutil.copyfile(src, dst)
                try:
                    shutil.copystat(src, dst)
                except OSError:
                    pass
                copied += 1
            else:
                skipped += 1
            done += 1
            if on_progress is not None:
                on_progress(done, total_steps, fname)

        if delete_removed:
            expected_audio = set(mp3_files)
            for fname in os.listdir(dest_music):
                if fname.endswith(".mp3") and fname not in expected_audio:
                    try:
                        os.remove(os.path.join(dest_music, fname))
                        deleted_audio += 1
                    except OSError as e:
                        logger.error(f"Failed removing {fname} on device: {e}")

        if playlists_dir:
            dest_playlists = os.path.join(mount_path, playlists_dir)
            base_done = done

            def on_pl_progress(pl_done: int, _pl_total: int, m3u8_file: str) -> None:
                if on_progress is not None:
                    on_progress(base_done + pl_done, total_steps, m3u8_file)

            tr_res = self.translate_playlists(
                dest_playlists,
                audio_prefix,
                playlist_names=selected,
                delete_removed=delete_removed and not selected,
                on_progress=on_pl_progress,
            )
            written_playlists = tr_res["playlists"]
            deleted_playlists = tr_res["deleted_playlists"]
            if delete_removed and selected:
                expected_pl = set(local_playlists)
                for fname in os.listdir(dest_playlists):
                    if fname.endswith(".m3u8") and fname not in expected_pl:
                        try:
                            os.remove(os.path.join(dest_playlists, fname))
                            deleted_playlists += 1
                        except OSError as e:
                            logger.error(f"Failed removing {fname} on device: {e}")

        summary = {
            "mount_path": mount_path,
            "copied": copied,
            "skipped": skipped,
            "deleted_audio": deleted_audio,
            "playlists": written_playlists,
            "deleted_playlists": deleted_playlists,
        }
        logger.info(
            f"Device sync to {mount_path}: copied {copied}, skipped {skipped}, "
            f"playlists {written_playlists}, deleted {deleted_audio} audio / {deleted_playlists} playlists"
        )
        return summary

    def translate_playlists(
        self,
        dest_dir: str,
        audio_prefix: str,
        playlist_names: Optional[List[str]] = None,
        delete_removed: bool = False,
        on_progress: Optional[Callable[[int, int, str], None]] = None,
    ) -> Dict:
        """Transform canonical .m3u8 playlists into ``dest_dir`` using ``audio_prefix``."""
        clean_dest = os.path.expanduser((dest_dir or "").strip())
        if not clean_dest:
            raise ValueError("Destination playlist directory cannot be empty")
        clean_prefix = (audio_prefix or "").strip().rstrip("/")
        if not clean_prefix:
            raise ValueError("Audio prefix cannot be empty")

        src_dir = self._canonical_playlists_dir()
        all_files = (
            sorted(f for f in os.listdir(src_dir) if f.endswith(".m3u8"))
            if os.path.isdir(src_dir)
            else []
        )
        selected_files = self._select_playlist_files(src_dir, playlist_names)

        os.makedirs(clean_dest, exist_ok=True)
        total = len(selected_files)
        written = 0
        deleted_playlists = 0

        for idx, m3u8_file in enumerate(selected_files, start=1):
            pl_name = os.path.splitext(m3u8_file)[0]
            tracks = self._parse_m3u8_tracks(pl_name)
            self._write_m3u8_file(
                os.path.join(clean_dest, m3u8_file), tracks, clean_prefix
            )
            written += 1
            if on_progress is not None:
                on_progress(idx, total, m3u8_file)

        if delete_removed and playlist_names is None:
            expected_pl = set(all_files)
            for fname in os.listdir(clean_dest):
                if fname.endswith(".m3u8") and fname not in expected_pl:
                    try:
                        os.remove(os.path.join(clean_dest, fname))
                        deleted_playlists += 1
                    except OSError as e:
                        logger.error(f"Failed removing {fname} in {clean_dest}: {e}")

        logger.info(
            f"Translated {written} playlist(s) -> {clean_dest} (prefix: {clean_prefix}"
            + (f", deleted {deleted_playlists}" if deleted_playlists else "")
            + ")"
        )
        return {
            "dest_dir": clean_dest,
            "audio_prefix": clean_prefix,
            "playlists": written,
            "deleted_playlists": deleted_playlists,
        }

    def translate_device_playlists(
        self,
        device: Dict,
        playlist_names: Optional[List[str]] = None,
        on_progress: Optional[Callable[[int, int, str], None]] = None,
    ) -> Dict:
        """Translate canonical .m3u8 playlists onto a mounted device using its profile."""
        mount_path = self._resolve_device_mount(device["mount_path"])
        if not os.path.isdir(mount_path):
            raise FileNotFoundError(
                f"Device path is not mounted or does not exist: {mount_path}"
            )
        playlists_dir = (device.get("playlists_dir") or "").strip("/")
        if not playlists_dir:
            raise ValueError(
                "Device profile has no Playlists Subfolder configured"
            )
        audio_prefix = (device.get("audio_prefix") or DEFAULT_DEVICE_AUDIO_PREFIX).rstrip("/")
        selected = (
            [p.strip() for p in playlist_names if p and p.strip()]
            if playlist_names is not None
            else [p.strip() for p in (device.get("playlists") or []) if p and p.strip()]
        ) or None
        dest_playlists = os.path.join(mount_path, playlists_dir)
        delete_removed = bool(device.get("delete_removed", False))
        summary = self.translate_playlists(
            dest_playlists,
            audio_prefix,
            playlist_names=selected,
            delete_removed=delete_removed and not selected,
            on_progress=on_progress,
        )
        if delete_removed and selected and os.path.isdir(dest_playlists):
            expected_pl = set(self._select_playlist_files(self._canonical_playlists_dir(), selected))
            deleted_playlists = summary["deleted_playlists"]
            for fname in os.listdir(dest_playlists):
                if fname.endswith(".m3u8") and fname not in expected_pl:
                    try:
                        os.remove(os.path.join(dest_playlists, fname))
                        deleted_playlists += 1
                    except OSError as e:
                        logger.error(f"Failed removing {fname} on device: {e}")
            summary["deleted_playlists"] = deleted_playlists
        summary["mount_path"] = mount_path
        return summary

    def check_ytm_auth(self) -> Dict:
        """Verify whether the current YouTube Music session is authenticated."""
        try:
            info = self.ytmusic.get_account_info()
            return {"authenticated": True, "account": info.get("accountName", "")}
        except Exception as exc:
            return {"authenticated": False, "error": str(exc)}

    @staticmethod
    def _normalize_browser_headers(raw: str) -> str:
        """Accept either raw HTTP 'Key: Value' header lines or a 'curl ...' command."""
        text = (raw or "").strip()
        if not text.lower().startswith("curl "):
            return text

        tokens = shlex.split(text.replace("\\\r\n", " ").replace("\\\n", " "))
        lines: List[str] = []
        skip_keys = {"host", "content-length", "content-encoding", "accept-encoding"}
        i = 0
        while i < len(tokens):
            tok = tokens[i]
            if tok in ("-H", "--header") and i + 1 < len(tokens):
                hdr = tokens[i + 1]
                key, sep, _val = hdr.partition(":")
                if sep and key.strip().lower() not in skip_keys:
                    lines.append(hdr)
                i += 2
            elif tok in ("-b", "--cookie") and i + 1 < len(tokens):
                lines.append(f"cookie: {tokens[i + 1]}")
                i += 2
            else:
                i += 1
        if not lines:
            raise ValueError("Could not extract any headers from curl command")
        return "\n".join(lines)

    def save_browser_headers(self, headers_raw: str) -> Dict:
        """Write fresh browser.json credentials from copied request headers (or cURL) and reload YTMusic."""
        cleaned = self._normalize_browser_headers(headers_raw)
        if not cleaned:
            raise ValueError("Browser headers cannot be empty")
        browser_path = getattr(
            self, "browser_path", os.path.join(BASE_DIR, "browser.json")
        )
        ytm_setup(filepath=browser_path, headers_raw=cleaned)
        self.ytmusic = YTMusic(browser_path)
        auth = self.check_ytm_auth()
        if not auth.get("authenticated"):
            raise ValueError(
                "Saved headers did not authenticate with YouTube Music — "
                "ensure you copied full Request Headers (including Cookie & Authorization) from music.youtube.com"
            )
        logger.info(f"Updated browser.json for account '{auth.get('account', '')}'")
        return auth

    def refresh_auth_from_browser(
        self, browser: Optional[str] = None, profile: Optional[str] = None
    ) -> Dict:
        """Extract live YouTube cookies from the configured browser and update browser.json."""
        target_browser = (
            browser if browser is not None else getattr(self, "auth_browser", "brave")
        ).strip().lower()
        if not target_browser or target_browser in ("none", "off", "disabled"):
            raise ValueError(
                "No Auth Browser configured (set AUTH_BROWSER e.g. 'brave' in Settings → Integrations)"
            )
        target_profile = (
            profile
            if profile is not None
            else getattr(self, "auth_browser_profile", "Default")
        ).strip()

        jar = extract_cookies_from_browser(
            target_browser, profile=target_profile or None
        )
        yt_cookies = {
            ck.name: ck.value
            for ck in jar
            if (ck.domain or "").lstrip(".").endswith("youtube.com")
        }
        if not ("__Secure-3PAPISID" in yt_cookies or "SAPISID" in yt_cookies):
            raise ValueError(
                f"No signed-in YouTube session found in {target_browser} "
                f"(profile: {target_profile or 'default'}). Open music.youtube.com and sign in."
            )

        cookie_hdr = "; ".join(f"{k}={v}" for k, v in yt_cookies.items())
        raw_headers = "\n".join(
            [
                "authorization: SAPISIDHASH 0_0",
                "origin: https://music.youtube.com",
                "referer: https://music.youtube.com/",
                "x-origin: https://music.youtube.com",
                "x-goog-authuser: 0",
                "x-youtube-bootstrap-logged-in: true",
                f"cookie: {cookie_hdr}",
            ]
        )
        auth = self.save_browser_headers(raw_headers)
        auth["browser"] = target_browser
        auth["profile"] = target_profile or "default"
        return auth

    def ensure_ytm_auth(self) -> Dict:
        """Return valid auth status, automatically syncing from browser if browser.json expired."""
        auth = self.check_ytm_auth()
        if auth.get("authenticated"):
            return auth
        if getattr(self, "auth_browser", ""):
            logger.info(
                f"YouTube Music session expired; refreshing from {self.auth_browser}..."
            )
            return self.refresh_auth_from_browser()
        raise ValueError(
            "YouTube Music session (browser.json) has expired or is signed out. "
            "Enable Auth Browser or update headers in Settings → Integrations (⌘,)."
        )

    def get_package_versions(self) -> List[Dict[str, str]]:
        """Return installed versions for Orpheus's core Python dependencies."""
        versions: List[Dict[str, str]] = []
        for pkg in CORE_PACKAGES:
            try:
                ver = importlib_metadata.version(pkg)
            except importlib_metadata.PackageNotFoundError:
                ver = "not installed"
            versions.append({"name": pkg, "version": ver})
        return versions

    def _read_pkg_update_timestamp(self) -> float:
        path = getattr(self, "pkg_state_path", os.path.join(BASE_DIR, ".pkg_update_state.json"))
        if os.path.exists(path):
            try:
                with open(path, "r") as f:
                    return float(json.load(f).get("last_checked_at", 0.0))
            except (OSError, ValueError, json.JSONDecodeError):
                pass
        return 0.0

    def _write_pkg_update_timestamp(self, ts: float) -> None:
        path = getattr(self, "pkg_state_path", os.path.join(BASE_DIR, ".pkg_update_state.json"))
        try:
            with open(path, "w") as f:
                json.dump({"last_checked_at": ts}, f)
        except OSError as exc:
            logger.warning(f"Could not write package update timestamp: {exc}")

    def check_and_update_packages(
        self, force: bool = False, min_interval_hours: float = 24.0
    ) -> Dict:
        """Check PyPI for outdated Orpheus dependencies and upgrade them via pip."""
        enabled = getattr(self, "auto_update_packages", True)
        if not force and not enabled:
            return {"skipped": True, "reason": "disabled", "updated": []}

        now = time.time()
        last_checked = self._read_pkg_update_timestamp()
        if not force and last_checked and (now - last_checked) < min_interval_hours * 3600:
            return {"skipped": True, "reason": "recent", "updated": []}

        if sys.version_info < (3, 11):
            logger.warning(
                "Python %d.%d detected; newer yt-dlp and yt-dlp-ejs releases require Python 3.11+.",
                sys.version_info.major,
                sys.version_info.minor,
            )

        core_map = {p.lower().replace("_", "-"): p for p in CORE_PACKAGES}
        outdated_res = subprocess.run(
            [sys.executable, "-m", "pip", "list", "--outdated", "--format=json"],
            capture_output=True,
            text=True,
            check=False,
        )
        if outdated_res.returncode != 0:
            raise RuntimeError(
                outdated_res.stderr.strip() or "pip list --outdated failed"
            )

        self._write_pkg_update_timestamp(now)
        try:
            all_outdated = json.loads(outdated_res.stdout or "[]")
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"Invalid pip outdated JSON: {exc}") from exc

        targets: List[Dict[str, str]] = []
        for entry in all_outdated:
            norm = entry.get("name", "").lower().replace("_", "-")
            if norm in core_map:
                targets.append(
                    {
                        "name": core_map[norm],
                        "from": entry.get("version", "?"),
                        "to": entry.get("latest_version", "?"),
                    }
                )

        if not targets:
            return {"skipped": False, "updated": [], "packages": self.get_package_versions()}

        pkg_names = [t["name"] for t in targets]
        logger.info(f"Updating outdated Python packages: {', '.join(pkg_names)}")
        up_res = subprocess.run(
            [sys.executable, "-m", "pip", "install", "--upgrade", *pkg_names],
            capture_output=True,
            text=True,
            check=False,
        )
        if up_res.returncode != 0:
            raise RuntimeError(up_res.stderr.strip() or "pip install --upgrade failed")

        logger.info(f"Updated {len(targets)} package(s): {', '.join(pkg_names)}")
        return {
            "skipped": False,
            "updated": targets,
            "packages": self.get_package_versions(),
        }

    def is_ignored_for_sync(self, title: str) -> bool:
        """Whether a playlist should be skipped by full/automated sync."""
        return (title or "").strip().lower() in self.sync_ignore

    def load_blends(self) -> Dict[str, Dict]:
        """Load the registry of combined ("blend") playlists.

        Returns a mapping of blend name -> {"sources": List[str]}, where each
        source is the name of an already-downloaded playlist.
        """
        if os.path.exists(self.blends_path):
            try:
                with open(self.blends_path, "r") as f:
                    return json.load(f)
            except (json.JSONDecodeError, OSError) as e:
                logger.error(f"Error reading blends registry: {e}")
        return {}

    def save_blend(self, name: str, source_playlist_names: List[str]) -> None:
        """Record (or update) a blend's source definition."""
        blends = self.load_blends()
        blends[name] = {"sources": source_playlist_names}
        with open(self.blends_path, "w") as f:
            json.dump(blends, f, indent=2)

    @staticmethod
    def _weekly_source_patch(playlist: Dict) -> Optional[str]:
        """Pull the troi algorithm source_patch (e.g. 'weekly-exploration') out
        of a ListenBrainz playlist's JSPF extension block, if present."""
        return (
            playlist.get("extension", {})
            .get("https://musicbrainz.org/doc/jspf#playlist", {})
            .get("additional_metadata", {})
            .get("algorithm_metadata", {})
            .get("source_patch")
        )

    def get_listenbrainz_weekly_discovery(
        self, username: Optional[str] = None
    ) -> Optional[Dict]:
        """Fetch the most recent ListenBrainz "Weekly Exploration" playlist.

        ListenBrainz generates weekly discovery ("Weekly Exploration") playlists
        for each user, surfaced on their /recommendations page. This lists the
        bot-generated "created for you" playlists, picks the newest one whose
        algorithm source is ``weekly-exploration``, then fetches its tracks
        (the listing endpoint omits them).

        Returns a dict with ``title``, ``week`` (YYYY-MM-DD), ``playlist_mbid``
        and ``tracks`` (each {title, artist, album, duration_ms}), or ``None``
        if the user has no weekly exploration playlist.
        """
        username = username or os.environ.get("LISTENBRAINZ_USER", "tom-bombadil")

        resp = requests.get(
            f"{LISTENBRAINZ_API}/user/{username}/playlists/createdfor",
            params={"count": 25},
            timeout=30,
        )
        resp.raise_for_status()
        playlists = [p["playlist"] for p in resp.json().get("playlists", [])]

        weekly = [p for p in playlists if self._weekly_source_patch(p) == "weekly-exploration"]
        if not weekly:
            logger.warning(f"No weekly exploration playlist found for '{username}'")
            return None
        # API returns newest first; sort by creation date to be explicit.
        weekly.sort(key=lambda p: p.get("date", ""), reverse=True)
        summary = weekly[0]

        mbid = summary["identifier"].rstrip("/").split("/")[-1]

        detail = requests.get(f"{LISTENBRAINZ_API}/playlist/{mbid}", timeout=30)
        detail.raise_for_status()
        playlist = detail.json()["playlist"]

        tracks = [
            {
                "title": t.get("title", "?"),
                "artist": t.get("creator", "?"),
                "album": t.get("album", ""),
                "duration_ms": t.get("duration", 0),
            }
            for t in playlist.get("track", [])
        ]

        week_match = re.search(r"week of (\d{4}-\d{2}-\d{2})", playlist.get("title", ""))
        week = week_match.group(1) if week_match else playlist.get("date", "")[:10]

        # ListenBrainz keys each weekly playlist to a Monday and regenerates it
        # Monday morning. Compare against this week's Monday so callers can tell
        # whether they're looking at the current list or a stale one (e.g. this
        # week's hasn't been generated yet).
        today = date.today()
        current_week = (today - timedelta(days=today.weekday())).isoformat()
        is_current = week == current_week

        logger.info(
            f"Weekly discovery for '{username}' (week of {week}, "
            f"{'current' if is_current else 'outdated'}): {len(tracks)} tracks"
        )
        return {
            "title": playlist.get("title", "Weekly Exploration"),
            "week": week,
            "current_week": current_week,
            "is_current": is_current,
            "playlist_mbid": mbid,
            "tracks": tracks,
        }

    def find_playlist_by_name(
        self, name: str, upstream_playlists: Optional[List[Dict]] = None
    ) -> Optional[Dict]:
        """Return the library playlist whose title matches `name`
        (case-insensitive, or by sanitized filename), or None."""
        target = (name or "").strip().lower()
        safe_target = self._safe_playlist_filename(name).lower()
        items = (
            upstream_playlists
            if upstream_playlists is not None
            else self.ytmusic.get_library_playlists(limit=None)
        )
        for p in items:
            if p.get("title", "").strip().lower() == target:
                return p
        for p in items:
            if self._safe_playlist_filename(p.get("title")).lower() == safe_target:
                return p
        return None

    def resolve_tracks_to_ytmusic(
        self,
        tracks: List[Dict],
        on_progress: Optional[Callable[[int, int], None]] = None,
    ) -> List[Dict]:
        """Resolve (artist, title) pairs to YouTube Music songs via search.

        Returns {videoId, title, artist} for each track that matched; misses
        are logged and skipped. Used to turn a ListenBrainz playlist (which has
        no YouTube ids) into something we can push to a YouTube Music playlist.

        ``on_progress`` (if given) is called with (attempted, total) after each
        track so a caller such as the TUI can render a progress bar.
        """
        resolved: List[Dict] = []
        total = len(tracks)
        for index, t in enumerate(tracks, start=1):
            query = f"{t.get('artist', '')} {t.get('title', '')}".strip()
            try:
                results = self.ytmusic.search(query, filter="songs", limit=1)
                if not results:
                    logger.warning(f"No YouTube Music match for '{query}'")
                else:
                    hit = results[0]
                    resolved.append(
                        {
                            "videoId": hit.get("videoId"),
                            "title": hit.get("title"),
                            "artist": ", ".join(
                                a["name"]
                                for a in hit.get("artists", [])
                                if a.get("name")
                            ),
                        }
                    )
            except Exception as e:
                logger.warning(f"Search failed for '{query}': {e}")
            if on_progress is not None:
                on_progress(index, total)
        logger.info(f"Resolved {len(resolved)}/{total} tracks on YouTube Music")
        return resolved

    def overwrite_ytmusic_playlist(self, name: str, video_ids: List[str]) -> Dict:
        """Replace ALL items in the named YouTube Music playlist with video_ids.

        Removes every existing track, then adds the new ones. Returns a summary
        dict {playlist, removed, added}. Raises ValueError if no playlist with
        that name exists.
        """
        pl = self.find_playlist_by_name(name)
        if not pl:
            raise ValueError(f"No YouTube Music playlist named '{name}'")
        playlist_id = pl["playlistId"]

        existing = self.ytmusic.get_playlist(playlistId=playlist_id, limit=None)
        removable = [
            {"videoId": t["videoId"], "setVideoId": t["setVideoId"]}
            for t in existing.get("tracks", [])
            if t.get("videoId") and t.get("setVideoId")
        ]
        if removable:
            self.ytmusic.remove_playlist_items(playlist_id, removable)
        if video_ids:
            self.ytmusic.add_playlist_items(
                playlist_id, videoIds=video_ids, duplicates=True
            )

        logger.info(
            f"Overwrote playlist '{pl['title']}': "
            f"removed {len(removable)}, added {len(video_ids)}"
        )
        return {
            "playlist": pl["title"],
            "removed": len(removable),
            "added": len(video_ids),
        }

    def load_download_archive(self) -> None:
        archive_path = os.path.join(self.library_path, "download_archive.txt")
        self.archive = set()
        if os.path.exists(archive_path):
            with open(archive_path, "r") as f:
                for line in f:
                    parts = line.strip().split()
                    if len(parts) >= 2:
                        self.archive.add(parts[1])
                    elif len(parts) == 1:
                        self.archive.add(parts[0])

    def update_download_archive(self) -> None:
        os.makedirs(self.library_path, exist_ok=True)
        archive_path = os.path.join(self.library_path, "download_archive.txt")
        with open(archive_path, "w") as f:
            lines = [f"youtube {track_id}\n" for track_id in sorted(self.archive)]
            f.writelines(lines)

    def get_playlists(self) -> List[Dict]:
        return self.ytmusic.get_library_playlists(limit=None)

    @staticmethod
    def _safe_playlist_filename(name: Optional[str]) -> str:
        """Sanitize a playlist or blend name for safe use as a .m3u8 filename."""
        cleaned = re.sub(r"[\\/]+", "_", (name or "").strip())
        if cleaned in ("", ".", ".."):
            return "default"
        return cleaned

    def _canonical_playlists_dir(self) -> str:
        """Return the single canonical directory holding local .m3u8 playlists."""
        return getattr(self, "playlists_path", os.path.expanduser("~/Music/Playlists"))

    def _protected_video_ids(self, exclude_playlist: Optional[str] = None) -> Set[str]:
        """Collect all videoIds referenced by local playlists other than ``exclude_playlist``."""
        protected: Set[str] = set()
        playlists_dir = self._canonical_playlists_dir()
        if not os.path.exists(playlists_dir):
            return protected
        excluded = (
            self._safe_playlist_filename(exclude_playlist)
            if exclude_playlist is not None
            else None
        )
        for f in os.listdir(playlists_dir):
            other = os.path.splitext(f)[0]
            if not f.endswith(".m3u8") or (excluded is not None and other == excluded):
                continue
            for t in self._parse_m3u8_tracks(other):
                if t.get("videoId"):
                    protected.add(t["videoId"])
        return protected

    def get_playlist_details(self, playlist_id: str) -> Dict:
        return self.ytmusic.get_playlist(playlistId=playlist_id, limit=None)

    def get_local_playlists(self) -> List[str]:
        """Return the names of already-downloaded playlists (from the canonical
        .m3u8 files), excluding any registered blends."""
        playlists_dir = self._canonical_playlists_dir()
        if not os.path.exists(playlists_dir):
            return []
        blend_names = set(self.load_blends().keys())
        names = [
            os.path.splitext(f)[0]
            for f in os.listdir(playlists_dir)
            if f.endswith(".m3u8")
        ]
        return sorted(n for n in names if n not in blend_names)

    def _parse_m3u8_tracks(self, playlist_name: str) -> List[Dict]:
        """Parse the canonical .m3u8 file for a playlist into track dicts of
        {videoId, title, duration_seconds}."""
        safe_name = self._safe_playlist_filename(playlist_name)
        playlist_file = os.path.join(self._canonical_playlists_dir(), f"{safe_name}.m3u8")
        tracks: List[Dict] = []
        if not os.path.exists(playlist_file):
            logger.error(f"Playlist file not found: {playlist_file}")
            return tracks

        title = None
        duration = "-1"
        with open(playlist_file, "r") as f:
            for line in f:
                line = line.strip()
                if not line or line == "#EXTM3U":
                    continue
                if line.startswith("#EXTINF:"):
                    # format: #EXTINF:<duration>,<title>
                    meta = line[len("#EXTINF:") :]
                    duration, _, title = meta.partition(",")
                elif not line.startswith("#"):
                    video_id = os.path.splitext(os.path.basename(line))[0]
                    tracks.append(
                        {
                            "videoId": video_id,
                            "title": title,
                            "duration_seconds": duration,
                        }
                    )
                    title, duration = None, "-1"
        return tracks

    def combine_local_playlists(
        self, name: str, source_playlist_names: List[str]
    ) -> None:
        """Create a new blend .m3u8 by mixing already-downloaded playlists.

        Tracks are merged across the source playlists, de-duplicated by
        videoId while preserving first-seen order, then written to the
        canonical playlists folder under the blend ``name``.
        """
        seen: Set[str] = set()
        combined: List[Dict] = []

        for source in source_playlist_names:
            logger.info(f"Mixing in tracks from playlist: {source}")
            for track in self._parse_m3u8_tracks(source):
                video_id = track.get("videoId")
                if video_id and video_id not in seen:
                    seen.add(video_id)
                    combined.append(track)

        logger.info(f"Creating blend '{name}' with {len(combined)} tracks")
        self.create_m3u8_playlist_file(name, tracks=combined)
        self.save_blend(name, source_playlist_names)

    def update_local_blend(
        self, name: str, source_playlist_names: List[str] | None = None
    ) -> None:
        """Regenerate an existing blend from its (possibly updated) source
        playlists. If ``source_playlist_names`` is omitted, the sources
        recorded in the blends registry are used."""
        if source_playlist_names is None:
            blend = self.load_blends().get(name)
            if not blend:
                raise ValueError(
                    f"No recorded sources for blend '{name}'; "
                    "pass source_playlist_names explicitly."
                )
            source_playlist_names = blend.get("sources", [])

        self.combine_local_playlists(name, source_playlist_names)

    @staticmethod
    def _write_m3u8_file(
        target_file: str, tracks: List[Dict], audio_prefix: str
    ) -> None:
        prefix = audio_prefix.rstrip("/")
        with open(target_file, "w") as f:
            f.write("#EXTM3U\n")
            for track in tracks:
                f.write(
                    f"#EXTINF:{track.get('duration_seconds', '-1')},{track.get('title')}\n"
                )
                f.write(f"{prefix}/{track.get('videoId')}.mp3\n")

    def create_m3u8_playlist_file(
        self,
        playlist_name: str,
        tracks: Optional[List[Dict]] = None,
        audio_prefix: Optional[str] = None,
    ) -> str:
        """Write the canonical .m3u8 file for ``playlist_name`` into ``playlists_path``."""
        safe_name = self._safe_playlist_filename(playlist_name)
        entries = self.m3u8_tracks if tracks is None else tracks
        playlists_dir = self._canonical_playlists_dir()
        prefix = audio_prefix if audio_prefix is not None else self.library_path
        try:
            os.makedirs(playlists_dir, exist_ok=True)
            target_file = os.path.join(playlists_dir, f"{safe_name}.m3u8")
            self._write_m3u8_file(target_file, entries, prefix)
            return target_file
        finally:
            self.m3u8_tracks = []

    def get_ydl_opts(self, quiet: bool = False) -> Dict:
        opts = {
            "format": "bestaudio/best",
            "outtmpl": f"{self.library_path}/%(id)s.%(ext)s",
            "ignoreerrors": True,
            "writethumbnail": True,
            "noplaylist": True,
            "download_archive": f"{self.library_path}/download_archive.txt",
            "remote_components": ["ejs:github"],
            "postprocessors": [
                {
                    "key": "FFmpegExtractAudio",
                    "preferredcodec": "mp3",
                    "preferredquality": "320",
                },
                {
                    "key": "EmbedThumbnail",
                },
                {
                    "key": "FFmpegMetadata",
                },
            ],
            "postprocessor_args": {
                "thumbnailsconvertor+ffmpeg_o": ["-c:v", "mjpeg", "-vf", "crop=ih:ih"],
                "metadata+ffmpeg_o": ["-metadata", "genre="],
            },
            "sleep_interval": 5,
            "max_sleep_interval": 10,
        }

        # Prefer live browser cookies so yt-dlp stays in sync when Chrome/Brave rotates PSIDTS/SIDCC;
        # otherwise fall back to cookies.txt to bypass 429/bot detection.
        auth_browser = getattr(self, "auth_browser", "")
        if auth_browser:
            profile = getattr(self, "auth_browser_profile", "") or None
            opts["cookiesfrombrowser"] = (auth_browser, profile, None, None)
            logger.info(f"Using live browser cookies from: {auth_browser} ({profile or 'default'})")
        else:
            cookies_path = os.environ.get(
                "YTM_COOKIES_PATH", os.path.join(BASE_DIR, "cookies.txt")
            )
            if os.path.exists(cookies_path):
                opts["cookiefile"] = cookies_path
                logger.info(f"Using cookies from: {cookies_path}")

        # In quiet mode (the TUI) keep yt-dlp off stdout, which would corrupt a
        # full-screen display. Route its output to our logger instead.
        if quiet:
            opts["quiet"] = True
            opts["no_warnings"] = True
            opts["noprogress"] = True
            opts["logger"] = logger

        return opts

    def download_playlist_tracks(
        self,
        playlist: dict,
        on_progress: Optional[Callable[[int, int], None]] = None,
        quiet: bool = False,
    ) -> List[Dict]:
        """Download every track in ``playlist``.

        ``on_progress`` (if given) is called with (completed, total) after each
        track so a caller such as the TUI can render a progress bar. ``quiet``
        suppresses yt-dlp's own stdout output.
        """
        self.m3u8_tracks = []
        self.load_download_archive()
        tracks = playlist.get("tracks", [])
        total = len(tracks)
        base_url = "https://www.youtube.com/watch?v="

        logger.info(f"Processing {total} tracks from playlist {playlist.get('title')}")
        with YoutubeDL(self.get_ydl_opts(quiet=quiet)) as ydl:
            ydl.add_post_processor(BeetsPostProcessor())
            for index, track in enumerate(tracks, start=1):
                video_id = track.get("videoId")
                if not video_id:
                    logger.warning(
                        f"Skipping track without videoId: {track.get('title', '?')}"
                    )
                    if on_progress is not None:
                        on_progress(index, total)
                    continue

                was_archived = video_id in self.archive
                ydl.download([f"{base_url}{video_id}"])

                mp3_path = os.path.join(self.library_path, f"{video_id}.mp3")
                if os.path.exists(mp3_path):
                    self.m3u8_tracks.append(
                        {
                            "videoId": video_id,
                            "title": track.get("title"),
                            "duration_seconds": track.get("duration_seconds", "-1"),
                        }
                    )
                else:
                    logger.warning(
                        f"Skipping failed/unavailable track from playlist: "
                        f"{track.get('title', '?')} ({video_id})"
                    )
                    # yt-dlp's sleep_interval doesn't run when extraction fails;
                    # pace consecutive failed attempts to avoid rate-limiting.
                    if not was_archived and index < total:
                        time.sleep(random.uniform(5, 10))

                if on_progress is not None:
                    on_progress(index, total)

        return list(self.m3u8_tracks)

    def remove_playlist(self, name: str) -> None:
        """Delete a playlist/blend's local canonical .m3u8 file and drop it
        from the blends registry if present."""
        safe_name = self._safe_playlist_filename(name)
        playlist_file = os.path.join(
            self._canonical_playlists_dir(), f"{safe_name}.m3u8"
        )
        if os.path.exists(playlist_file):
            try:
                os.remove(playlist_file)
                logger.info(f"Removed playlist file: {playlist_file}")
            except OSError as e:
                logger.error(f"Error removing {playlist_file}: {e}")

        blends = self.load_blends()
        if name in blends:
            del blends[name]
            with open(self.blends_path, "w") as f:
                json.dump(blends, f, indent=2)
            logger.info(f"Removed blend '{name}' from registry")

    def _delete_unprotected_tracks(
        self, candidate_ids: Set[str], exclude_playlist: Optional[str] = None
    ) -> tuple[int, int]:
        """Delete local .mp3 files for ``candidate_ids`` unless referenced by another playlist."""
        protected = self._protected_video_ids(exclude_playlist=exclude_playlist)
        to_delete = candidate_ids - protected
        kept_shared = len(candidate_ids & protected)

        self.load_download_archive()
        deleted = 0
        for video_id in to_delete:
            mp3 = os.path.join(self.library_path, f"{video_id}.mp3")
            if os.path.exists(mp3):
                try:
                    os.remove(mp3)
                    deleted += 1
                    logger.info(f"Deleted: {mp3}")
                except OSError as e:
                    logger.error(f"Error deleting {mp3}: {e}")
            self.archive.discard(video_id)
        self.update_download_archive()
        return deleted, kept_shared

    @staticmethod
    def _normalize_song_title(title: Optional[str]) -> str:
        """Strip version, remaster, video, explicit, and featuring markers from a track title."""
        text = unicodedata.normalize("NFKC", (title or "").strip()).lower()
        text = text.replace("’", "'").replace("‘", "'").replace("–", "-").replace("—", "-")
        # Strip bracketed/parenthesized edition, version, format, feat, or year tags (repeatedly if chained).
        bracket_re = re.compile(
            r"\s*[\(\[]\s*(?:"
            r"(?:official\s+)?(?:music\s+)?(?:video|audio|lyric\s*video|lyrics|visualizer|mv)"
            r"|hd|4k|hq|explicit|clean|bonus(?:\s+track)?"
            r"|(?:\d{4}\s+)?remaster(?:ed)?(?:\s*\d{4})?"
            r"|(?:single|album|radio|acoustic|unplugged|extended|original|deluxe|live|demo|instrumental)\s*(?:version|edit|mix|edition)?"
            r"|live(?:\s+(?:at|in|from|on)\b[^\]\)]*)?"
            r"|(?:\d{4}\s+)?(?:re)?mix(?:\s+[^\]\)]*)?"
            r"|deluxe(?:\s+edition)?|mono|stereo|\d{4}"
            r"|(?:feat\.?|ft\.?|featuring|with)\s+[^\]\)]*"
            r")\s*[\)\]]\s*$"
        )
        prev = None
        while prev != text:
            prev = text
            text = bracket_re.sub("", text).strip()

        # Strip trailing dash suffixes like " - Remastered 2011" or " - Acoustic Version".
        dash_re = re.compile(
            r"\s*-\s*(?:"
            r"(?:\d{4}\s+)?remaster(?:ed)?(?:\s*\d{4})?"
            r"|(?:single|album|radio|acoustic|unplugged|extended|original|deluxe|live|demo|instrumental)\s*(?:version|edit|mix|edition)?"
            r"|official\s*(?:music\s*)?(?:video|audio)|lyric\s*video|lyrics|live(?:\s+.*)?|mono|stereo"
            r")\s*$"
        )
        prev = None
        while prev != text:
            prev = text
            text = dash_re.sub("", text).strip()

        # Strip trailing inline "feat. Artist" outside brackets.
        text = re.sub(r"\s+(?:feat\.?|ft\.?|featuring)\s+.*$", "", text).strip()
        return re.sub(r"\s+", " ", text).strip(" -")

    @classmethod
    def _normalized_song_key(
        cls, title: str, artist_names: List[str]
    ) -> Optional[tuple[str, str]]:
        norm_title = cls._normalize_song_title(title)
        if not norm_title or not artist_names:
            return None
        primary_artist = unicodedata.normalize("NFKC", artist_names[0]).strip().lower()
        primary_artist = re.split(r"\s*(?:feat\.?|ft\.?|featuring|,|&)\s*", primary_artist)[0].strip()
        if not primary_artist:
            return None
        return (norm_title, primary_artist)

    def deduplicate_playlist(
        self,
        playlist_name: str,
        match_title_artist: bool = True,
        match_versions: bool = True,
        dry_run: bool = False,
        upstream_playlists: Optional[List[Dict]] = None,
    ) -> Dict:
        """Remove duplicate tracks from both the local .m3u8 and upstream YT Music playlist.

        Matches exact ``videoId`` duplicates, exact ``(title, artists)`` entries, and
        (when ``match_versions`` is True) normalized version/naming variants sharing
        the same base song title and primary artist.
        """
        safe_name = self._safe_playlist_filename(playlist_name)
        local_file = os.path.join(self._canonical_playlists_dir(), f"{safe_name}.m3u8")
        has_local = os.path.exists(local_file)
        local_tracks = self._parse_m3u8_tracks(playlist_name) if has_local else []

        is_blend = playlist_name in self.load_blends()
        upstream_pl = None
        if not is_blend:
            if upstream_playlists is None:
                self.ensure_ytm_auth()
            upstream_pl = self.find_playlist_by_name(
                playlist_name, upstream_playlists=upstream_playlists
            )

        if not has_local and not upstream_pl:
            raise ValueError(
                f"Playlist '{playlist_name}' not found locally or on YouTube Music"
            )

        upstream_tracks: List[Dict] = []
        removable_upstream: List[Dict[str, str]] = []
        unremovable_upstream = 0
        kept_upstream_vids: Set[str] = set()
        removed_secondary_vids: Set[str] = set()
        dup_entries: List[Dict] = []
        groups_by_id: Dict[str, Dict] = {}
        group_order: List[str] = []
        group_for_vid: Dict[str, str] = {}

        def _fmt_dur(track_dict: Dict) -> str:
            if track_dict.get("duration"):
                return str(track_dict["duration"])
            raw = track_dict.get("duration_seconds")
            try:
                secs = int(raw)
                if secs >= 0:
                    return f"{secs // 60}:{secs % 60:02d}"
            except (TypeError, ValueError):
                pass
            return "—"

        def _ensure_group(gid: str, track_info: Dict) -> None:
            if gid not in groups_by_id:
                groups_by_id[gid] = {
                    "group_id": gid,
                    "kept": track_info,
                    "duplicates": [],
                }
                group_order.append(gid)

        if upstream_pl:
            details = self.get_playlist_details(upstream_pl["playlistId"])
            upstream_tracks = details.get("tracks", [])
            seen_vids: Dict[str, str] = {}
            seen_ta: Dict[tuple[str, str], tuple[str, str]] = {}
            seen_ver: Dict[tuple[str, str], tuple[str, str]] = {}

            for idx, track in enumerate(upstream_tracks):
                vid = track.get("videoId")
                title = (track.get("title") or "").strip()
                artist_names = [
                    a.get("name", "").strip()
                    for a in (track.get("artists") or [])
                    if a.get("name")
                ]
                artist_display = ", ".join(artist_names)
                ta_key = (
                    (title.lower(), ", ".join(sorted(n.lower() for n in artist_names)))
                    if (match_title_artist and title and artist_names)
                    else None
                )
                ver_key = (
                    self._normalized_song_key(title, artist_names)
                    if match_versions
                    else None
                )

                is_vid_dup = bool(vid and vid in seen_vids)
                is_ta_dup = bool(ta_key is not None and ta_key in seen_ta)
                is_ver_dup = bool(ver_key is not None and ver_key in seen_ver)

                if not is_vid_dup and not is_ta_dup and not is_ver_dup:
                    gid = vid or f"up-{idx}"
                    _ensure_group(
                        gid,
                        {
                            "videoId": vid or "",
                            "title": title or vid or "Unknown Track",
                            "artist": artist_display,
                            "duration": _fmt_dur(track),
                            "scope": "Kept",
                        },
                    )
                    if vid:
                        seen_vids[vid] = gid
                        kept_upstream_vids.add(vid)
                        group_for_vid[vid] = gid
                    if ta_key is not None:
                        seen_ta[ta_key] = (vid or "", gid)
                    if ver_key is not None:
                        seen_ver[ver_key] = (vid or "", gid)
                else:
                    if is_vid_dup:
                        kept_vid = vid or ""
                        gid = seen_vids[vid]
                        reason = "Same video ID"
                    elif is_ta_dup:
                        kept_vid, gid = seen_ta[ta_key]
                        reason = "Same title & artist"
                    else:
                        kept_vid, gid = seen_ver[ver_key]
                        reason = "Different version / naming"

                    if vid and vid not in kept_upstream_vids:
                        removed_secondary_vids.add(vid)
                    set_vid = track.get("setVideoId")
                    removable = bool(vid and set_vid)
                    if removable:
                        removable_upstream.append({"videoId": vid, "setVideoId": set_vid})
                    else:
                        unremovable_upstream += 1
                    dup_entries.append(
                        {
                            "videoId": vid or "",
                            "title": title or vid or "Unknown Track",
                            "artist": artist_display,
                            "duration": _fmt_dur(track),
                            "reason": reason if removable else f"{reason} (read-only)",
                            "kept_videoId": kept_vid or "",
                            "_in_upstream": True,
                            "_in_local": False,
                            "_group_id": gid,
                        }
                    )

            removed_secondary_vids -= kept_upstream_vids

            if removable_upstream and not dry_run:
                pid = upstream_pl["playlistId"]
                for i in range(0, len(removable_upstream), 50):
                    self.ytmusic.remove_playlist_items(pid, removable_upstream[i : i + 50])
                logger.info(
                    f"Removed {len(removable_upstream)} upstream duplicate(s) from '{playlist_name}'"
                )

        seen_local_vids: Set[str] = set()
        deduped_local: List[Dict] = []
        for idx, track in enumerate(local_tracks):
            vid = track.get("videoId")
            is_dup_local = bool(
                vid and (vid in removed_secondary_vids or vid in seen_local_vids)
            )
            if is_dup_local:
                matched = next(
                    (
                        d
                        for d in dup_entries
                        if d["videoId"] == vid and not d["_in_local"]
                    ),
                    None,
                )
                if matched is not None:
                    matched["_in_local"] = True
                else:
                    gid = group_for_vid.get(vid or "", f"local-{vid or idx}")
                    _ensure_group(
                        gid,
                        {
                            "videoId": vid or "",
                            "title": (track.get("title") or vid or "Unknown Track").strip(),
                            "artist": "",
                            "duration": _fmt_dur(track),
                            "scope": "Kept",
                        },
                    )
                    dup_entries.append(
                        {
                            "videoId": vid or "",
                            "title": (track.get("title") or vid or "Unknown Track").strip(),
                            "artist": "",
                            "duration": _fmt_dur(track),
                            "reason": "Local playlist duplicate",
                            "kept_videoId": vid or "",
                            "_in_upstream": False,
                            "_in_local": True,
                            "_group_id": gid,
                        }
                    )
                continue
            if vid:
                seen_local_vids.add(vid)
                if vid not in group_for_vid:
                    gid = f"local-{vid}"
                    group_for_vid[vid] = gid
                    _ensure_group(
                        gid,
                        {
                            "videoId": vid,
                            "title": (track.get("title") or vid).strip(),
                            "artist": "",
                            "duration": _fmt_dur(track),
                            "scope": "Kept",
                        },
                    )
            deduped_local.append(track)

        local_removed = len(local_tracks) - len(deduped_local)
        duplicates: List[Dict] = []
        for d in dup_entries:
            if d["_in_upstream"] and d["_in_local"]:
                scope = "Upstream & Local"
            elif d["_in_upstream"]:
                scope = "YouTube Music"
            else:
                scope = "Local .m3u8"
            item = {
                "videoId": d["videoId"],
                "title": d["title"],
                "artist": d["artist"],
                "duration": d["duration"],
                "reason": d["reason"],
                "kept_videoId": d["kept_videoId"],
                "scope": scope,
            }
            duplicates.append(item)
            gid = d["_group_id"]
            if gid in groups_by_id:
                groups_by_id[gid]["duplicates"].append(item)

        duplicate_groups = [
            groups_by_id[gid]
            for gid in group_order
            if groups_by_id[gid]["duplicates"]
        ]

        deleted_audio = 0
        if not dry_run:
            if has_local and local_removed > 0:
                self.create_m3u8_playlist_file(playlist_name, tracks=deduped_local)
                logger.info(
                    f"Removed {local_removed} local duplicate(s) from '{playlist_name}'"
                )
            orphan_candidates = removed_secondary_vids - seen_local_vids
            if orphan_candidates:
                deleted_audio, _ = self._delete_unprotected_tracks(
                    orphan_candidates, exclude_playlist=playlist_name
                )

        return {
            "playlist": playlist_name,
            "local_before": len(local_tracks),
            "local_after": len(deduped_local),
            "local_removed": local_removed,
            "upstream_found": bool(upstream_pl),
            "upstream_before": len(upstream_tracks),
            "upstream_after": len(upstream_tracks) - len(removable_upstream),
            "upstream_removed": len(removable_upstream),
            "upstream_unremovable": unremovable_upstream,
            "deleted_audio": deleted_audio,
            "dry_run": dry_run,
            "duplicate_titles": [d["title"] for d in duplicates],
            "duplicates": duplicates,
            "duplicate_groups": duplicate_groups,
        }

    def deduplicate_playlists(
        self,
        playlist_names: Optional[List[str]] = None,
        match_title_artist: bool = True,
        match_versions: bool = True,
        dry_run: bool = False,
        on_progress: Optional[Callable[[int, int, str], None]] = None,
    ) -> Dict:
        """Deduplicate one, several, or all local playlists locally and upstream."""
        names = (
            list(playlist_names)
            if playlist_names is not None
            else self.get_local_playlists()
        )
        blends = self.load_blends()
        needs_upstream = any(n not in blends for n in names)
        upstream: List[Dict] = []
        if needs_upstream:
            self.ensure_ytm_auth()
            upstream = self.get_playlists()

        results: List[Dict] = []
        total = len(names)
        for idx, name in enumerate(names, start=1):
            res = self.deduplicate_playlist(
                name,
                match_title_artist=match_title_artist,
                match_versions=match_versions,
                dry_run=dry_run,
                upstream_playlists=upstream if upstream else None,
            )
            results.append(res)
            if on_progress is not None:
                on_progress(idx, total, name)

        return {
            "results": results,
            "playlists_processed": len(results),
            "total_local_removed": sum(r["local_removed"] for r in results),
            "total_upstream_removed": sum(r["upstream_removed"] for r in results),
            "total_deleted_audio": sum(r["deleted_audio"] for r in results),
            "dry_run": dry_run,
        }

    def remove_playlist_downloads(self, name: str) -> Dict:
        """Delete a playlist's downloaded audio AND its canonical .m3u8 file.

        The playlist's tracks are read from its canonical .m3u8. Any .mp3 still
        referenced by another local playlist or blend is kept, so removing one
        playlist's downloads can't break others. Once the unshared audio is
        deleted, the playlist definition (.m3u8 + blend registry entry) is
        removed too.

        Returns {playlist, deleted, kept_shared}.
        """
        own_ids = {
            t["videoId"] for t in self._parse_m3u8_tracks(name) if t.get("videoId")
        }
        deleted, kept_shared = self._delete_unprotected_tracks(
            own_ids, exclude_playlist=name
        )

        # finally drop the playlist definition (canonical .m3u8 + blend registry)
        self.remove_playlist(name)

        logger.info(
            f"Removed downloads for '{name}': "
            f"deleted {deleted}, kept {kept_shared} shared"
        )
        return {"playlist": name, "deleted": deleted, "kept_shared": kept_shared}

    def remove_playlists(
        self, names: List[str], delete_downloads: bool = False
    ) -> Dict:
        """Delete multiple local playlists/blends at once and optionally remove unshared audio."""
        clean_names = [n for n in names if n and n.strip()]
        own_ids: Set[str] = set()
        for name in clean_names:
            for t in self._parse_m3u8_tracks(name):
                if t.get("videoId"):
                    own_ids.add(t["videoId"])

        for name in clean_names:
            self.remove_playlist(name)

        deleted = 0
        kept_shared = 0
        if delete_downloads and own_ids:
            deleted, kept_shared = self._delete_unprotected_tracks(
                own_ids, exclude_playlist=None
            )

        logger.info(
            f"Removed {len(clean_names)} playlist(s) "
            f"(delete_downloads={delete_downloads}, deleted={deleted}, kept_shared={kept_shared})"
        )
        return {
            "removed": clean_names,
            "count": len(clean_names),
            "deleted": deleted,
            "kept_shared": kept_shared,
        }

    def prune_orphaned_audio(self, dry_run: bool = False) -> Dict:
        """Find or delete .mp3 files in LIBRARY_PATH not referenced by any local .m3u8 playlist."""
        if not os.path.isdir(self.library_path):
            return {
                "orphaned_count": 0,
                "deleted_count": 0,
                "freed_bytes": 0,
                "dry_run": dry_run,
                "sample": [],
            }

        referenced = self._protected_video_ids()
        orphans: List[tuple[str, str, int]] = []
        for entry in sorted(os.listdir(self.library_path)):
            if not entry.endswith(".mp3"):
                continue
            vid = os.path.splitext(entry)[0]
            if vid in referenced:
                continue
            full_path = os.path.join(self.library_path, entry)
            if not os.path.isfile(full_path):
                continue
            try:
                size = os.path.getsize(full_path)
            except OSError:
                size = 0
            orphans.append((vid, full_path, size))

        deleted = 0
        freed_bytes = sum(sz for _, _, sz in orphans)
        if not dry_run and orphans:
            self.load_download_archive()
            for vid, mp3_path, _ in orphans:
                try:
                    os.remove(mp3_path)
                    deleted += 1
                    logger.info(f"Pruned orphaned audio: {mp3_path}")
                except OSError as exc:
                    logger.error(f"Error pruning {mp3_path}: {exc}")
                for ext in ("webp", "jpg", "jpeg", "png"):
                    thumb = os.path.join(self.library_path, f"{vid}.{ext}")
                    if os.path.isfile(thumb):
                        try:
                            os.remove(thumb)
                        except OSError:
                            pass
                self.archive.discard(vid)
            self.update_download_archive()

        return {
            "orphaned_count": len(orphans),
            "deleted_count": deleted,
            "freed_bytes": freed_bytes,
            "dry_run": dry_run,
            "sample": [v for v, _, _ in orphans[:20]],
        }

    def cleanup_missing_tracks_from_playlist(self, playlist: dict) -> None:
        title = playlist.get("title")
        upstream_tracks = {
            track.get("videoId")
            for track in playlist.get("tracks", [])
            if track.get("videoId")
        }
        local_tracks = {
            t["videoId"] for t in self._parse_m3u8_tracks(title or "") if t.get("videoId")
        }

        missing_tracks = local_tracks - upstream_tracks
        deleted, kept_shared = self._delete_unprotected_tracks(
            missing_tracks, exclude_playlist=title
        )
        logger.info(
            f"Removing {deleted} track(s) from playlist {title}"
            + (f" ({kept_shared} shared kept)" if kept_shared else "")
        )

    def cleanup_removed_playlists(self) -> None:
        """Removes local .m3u8 files that are no longer in the upstream library."""
        logger.info("Cleaning up removed playlists...")
        try:
            self.ensure_ytm_auth()
            upstream_playlists = self.get_playlists()
            if not upstream_playlists:
                logger.warning(
                    "Upstream playlist list was empty; skipping local playlist cleanup to protect existing files."
                )
                return
            upstream_titles = {
                self._safe_playlist_filename(p.get("title"))
                for p in upstream_playlists
                if p.get("title")
            }
            # Local blends have no upstream counterpart — keep them so they
            # aren't deleted just for not being a YouTube Music playlist.
            keep_titles = upstream_titles | {
                self._safe_playlist_filename(k) for k in self.load_blends().keys()
            }

            playlists_dir = self._canonical_playlists_dir()
            if os.path.exists(playlists_dir):
                for m3u8_file in os.listdir(playlists_dir):
                    if not m3u8_file.endswith(".m3u8"):
                        continue
                    playlist_title = os.path.splitext(m3u8_file)[0]
                    if playlist_title not in keep_titles:
                        file_path = os.path.join(playlists_dir, m3u8_file)
                        try:
                            os.remove(file_path)
                            logger.info(
                                f"Removed local playlist file (not found upstream): {file_path}"
                            )
                        except OSError as e:
                            logger.error(f"Error removing playlist file {file_path}: {e}")
        except Exception as e:
            logger.error(f"Error during playlist cleanup: {e}")
