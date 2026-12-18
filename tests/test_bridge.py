import io
import json
import logging
import os
import tempfile
import unittest
from unittest.mock import patch

import bridge
from test_orpheus import _make_orpheus, _touch_mp3


class TestBridge(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.orp = _make_orpheus(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run_bridge(self, argv):
        buf = io.StringIO()
        saved_handlers = {
            name: list(logging.getLogger(name).handlers)
            for name in ("Orpheus", "OrpheusPP", "OrpheusBridge")
        }
        try:
            with (
                patch.object(bridge, "_STDOUT", buf),
                patch("bridge.Orpheus", return_value=self.orp),
            ):
                rc = bridge.main(argv)
        finally:
            for name, handlers in saved_handlers.items():
                logging.getLogger(name).handlers = handlers
        events = [json.loads(line) for line in buf.getvalue().strip().splitlines() if line.strip()]
        return rc, events

    def test_state_returns_playlists_config_devices(self) -> None:
        _touch_mp3(self.orp, "v1")
        self.orp.create_m3u8_playlist_file(
            "Chill",
            tracks=[
                {"videoId": "v1", "title": "Track 1", "duration_seconds": "90"},
                {"videoId": "v2", "title": "Track 2", "duration_seconds": "120"},
            ],
        )
        os.makedirs(os.path.join(self._tmp.name, "DAP"), exist_ok=True)
        self.orp.save_device("DAP", os.path.join(self._tmp.name, "DAP"))

        rc, events = self._run_bridge(["state"])
        self.assertEqual(rc, 0)
        res = [e for e in events if e["type"] == "result"][0]["data"]
        self.assertEqual([p["name"] for p in res["playlists"]], ["Chill"])
        self.assertEqual(
            [t["downloaded"] for t in res["playlists"][0]["tracks"]], [True, False]
        )
        self.assertEqual(len(res["devices"]), 1)
        self.assertTrue(res["devices"][0]["mounted"])

    def test_device_sync_streams_progress_and_result(self) -> None:
        mount = os.path.join(self._tmp.name, "SD")
        os.makedirs(mount, exist_ok=True)
        _touch_mp3(self.orp, "abc1")
        self.orp.create_m3u8_playlist_file(
            "Mix", tracks=[{"videoId": "abc1", "title": "Song", "duration_seconds": "60"}]
        )
        self.orp.save_device("SD", mount)

        rc, events = self._run_bridge(["device-sync", "--name", "SD"])
        self.assertEqual(rc, 0)
        types = [e["type"] for e in events]
        self.assertIn("progress", types)
        self.assertEqual(types[-1], "result")
        result_data = events[-1]["data"]
        self.assertEqual(result_data["copied"], 1)
        self.assertEqual(result_data["playlists"], 1)

    def test_device_sync_filters_by_playlists_flag(self) -> None:
        mount = os.path.join(self._tmp.name, "Phone")
        os.makedirs(mount, exist_ok=True)
        _touch_mp3(self.orp, "k1")
        _touch_mp3(self.orp, "s2")
        self.orp.create_m3u8_playlist_file(
            "Keep", tracks=[{"videoId": "k1", "title": "Keep", "duration_seconds": "60"}]
        )
        self.orp.create_m3u8_playlist_file(
            "Skip", tracks=[{"videoId": "s2", "title": "Skip", "duration_seconds": "60"}]
        )
        self.orp.save_device("Phone", mount)

        rc, events = self._run_bridge(["device-sync", "--name", "Phone", "--playlists", "Keep"])
        self.assertEqual(rc, 0)
        data = events[-1]["data"]
        self.assertEqual(data["copied"], 1)
        self.assertEqual(data["playlists"], 1)
        self.assertEqual(os.listdir(os.path.join(mount, "Music")), ["k1.mp3"])
        self.assertEqual(os.listdir(os.path.join(mount, "Playlists")), ["Keep.m3u8"])

    def test_error_emits_error_event_and_nonzero_exit(self) -> None:
        rc, events = self._run_bridge(["device-sync", "--name", "MissingDevice"])
        self.assertEqual(rc, 1)
        self.assertEqual(events[-1]["type"], "error")
        self.assertIn("Unknown device profile", events[-1]["message"])

    def test_sync_by_title_resolves_upstream_playlist(self) -> None:
        self.orp.ytmusic.get_library_playlists.return_value = [
            {"playlistId": "PL_ROCK", "title": "Rock / Indie", "count": 1},
            {"playlistId": "PL_OTHER", "title": "Other", "count": 2},
        ]
        self.orp.ytmusic.get_playlist.return_value = {"title": "Rock / Indie", "tracks": []}

        rc, events = self._run_bridge(["sync", "--titles", "Rock _ Indie"])
        self.assertEqual(rc, 0)
        res = events[-1]["data"]
        self.assertEqual(res, {"synced": 1, "failed": 0, "total": 1})
        self.orp.ytmusic.get_playlist.assert_called_once_with(playlistId="PL_ROCK", limit=None)

    def test_translate_playlists_command_for_device_and_folder(self) -> None:
        mount = os.path.join(self._tmp.name, "DAP")
        os.makedirs(mount, exist_ok=True)
        self.orp.create_m3u8_playlist_file(
            "Chill",
            tracks=[{"videoId": "v1", "title": "Track 1", "duration_seconds": "90"}],
        )
        self.orp.save_device(
            "DAP", mount, playlists_dir="Playlists", audio_prefix="/sd/Music"
        )

        rc, events = self._run_bridge(["translate-playlists", "--device", "DAP"])
        self.assertEqual(rc, 0)
        types = [e["type"] for e in events]
        self.assertIn("progress", types)
        self.assertEqual(events[-1]["data"]["playlists"], 1)
        with open(os.path.join(mount, "Playlists", "Chill.m3u8"), "r") as f:
            self.assertIn("/sd/Music/v1.mp3\n", f.read())

        custom_dir = os.path.join(self._tmp.name, "navidrome")
        rc2, events2 = self._run_bridge(
            [
                "translate-playlists",
                "--dest-dir",
                custom_dir,
                "--audio-prefix",
                "/music/Library",
            ]
        )
        self.assertEqual(rc2, 0)
        self.assertEqual(events2[-1]["data"]["playlists"], 1)
        with open(os.path.join(custom_dir, "Chill.m3u8"), "r") as f:
            self.assertIn("/music/Library/v1.mp3\n", f.read())

    def test_sync_by_unknown_title_emits_error(self) -> None:
        self.orp.ytmusic.get_library_playlists.return_value = []
        self.orp.ytmusic.get_account_info.return_value = {"accountName": "User"}
        rc, events = self._run_bridge(["sync", "--titles", "NonExistent"])
        self.assertEqual(rc, 1)
        self.assertEqual(events[-1]["type"], "error")

    def test_upstream_playlists_surfaces_expired_auth(self) -> None:
        self.orp.ytmusic.get_library_playlists.return_value = []
        self.orp.ytmusic.get_account_info.side_effect = KeyError("header")
        rc, events = self._run_bridge(["upstream-playlists"])
        self.assertEqual(rc, 1)
        self.assertIn("expired", events[-1]["message"].lower())

    def test_upstream_playlists_casts_string_counts_to_int(self) -> None:
        self.orp.ytmusic.get_account_info.return_value = {"accountName": "User"}
        self.orp.ytmusic.get_library_playlists.return_value = [
            {"playlistId": "PL1", "title": "Mix", "count": "253"},
            {"playlistId": "PL2", "title": "Recap", "count": None},
        ]
        rc, events = self._run_bridge(["upstream-playlists"])
        self.assertEqual(rc, 0)
        data = events[-1]["data"]
        self.assertEqual([d["count"] for d in data], [253, None])

    def test_packages_status_returns_versions(self) -> None:
        rc, events = self._run_bridge(["packages-status"])
        self.assertEqual(rc, 0)
        pkgs = events[-1]["data"]["packages"]
        names = {p["name"] for p in pkgs}
        self.assertIn("yt-dlp", names)
        self.assertIn("ytmusicapi", names)

    def test_auth_refresh_calls_browser_sync(self) -> None:
        with patch.object(
            self.orp,
            "refresh_auth_from_browser",
            return_value={"authenticated": True, "account": "User", "browser": "brave"},
        ) as mock_ref:
            rc, events = self._run_bridge(["auth-refresh"])
        self.assertEqual(rc, 0)
        mock_ref.assert_called_once_with(browser=None, profile=None)
        self.assertTrue(events[-1]["data"]["authenticated"])

    def test_playlist_deduplicate_command_streams_progress_and_summary(self) -> None:
        self.orp.create_m3u8_playlist_file(
            "Chill",
            tracks=[
                {"videoId": "v1", "title": "One", "duration_seconds": "90"},
                {"videoId": "v1", "title": "One", "duration_seconds": "90"},
            ],
        )
        self.orp.ytmusic.get_account_info.return_value = {"accountName": "User"}
        self.orp.ytmusic.get_library_playlists.return_value = [
            {"playlistId": "PL_CHILL", "title": "Chill"}
        ]
        self.orp.ytmusic.get_playlist.return_value = {
            "playlistId": "PL_CHILL",
            "title": "Chill",
            "tracks": [
                {"videoId": "v1", "setVideoId": "s1", "title": "One", "artists": [{"name": "X"}]},
                {"videoId": "v1", "setVideoId": "s2", "title": "One", "artists": [{"name": "X"}]},
            ],
        }

        rc, events = self._run_bridge(["playlist-deduplicate", "--names", "Chill"])
        self.assertEqual(rc, 0)
        types = [e["type"] for e in events]
        self.assertIn("progress", types)
        summary = events[-1]["data"]
        self.assertEqual(summary["total_local_removed"], 1)
        self.assertEqual(summary["total_upstream_removed"], 1)

    def test_playlists_remove_deletes_batch_and_protects_unselected_shared_tracks(self) -> None:
        _touch_mp3(self.orp, "shared_unselected")
        _touch_mp3(self.orp, "shared_both_deleted")
        _touch_mp3(self.orp, "only_a")
        self.orp.create_m3u8_playlist_file(
            "A",
            tracks=[
                {"videoId": "shared_unselected", "title": "U", "duration_seconds": "60"},
                {"videoId": "shared_both_deleted", "title": "B", "duration_seconds": "60"},
                {"videoId": "only_a", "title": "A", "duration_seconds": "60"},
            ],
        )
        self.orp.create_m3u8_playlist_file(
            "B",
            tracks=[
                {"videoId": "shared_both_deleted", "title": "B", "duration_seconds": "60"},
            ],
        )
        self.orp.create_m3u8_playlist_file(
            "Keep",
            tracks=[
                {"videoId": "shared_unselected", "title": "U", "duration_seconds": "60"},
            ],
        )

        rc, events = self._run_bridge(["playlists-remove", "--names", "A", "B", "--delete-downloads"])
        self.assertEqual(rc, 0)
        res = events[-1]["data"]
        self.assertEqual(res["count"], 2)
        self.assertEqual(res["deleted"], 2)
        self.assertEqual(res["kept_shared"], 1)
        self.assertTrue(os.path.exists(os.path.join(self.orp.library_path, "shared_unselected.mp3")))
        self.assertFalse(os.path.exists(os.path.join(self.orp.library_path, "shared_both_deleted.mp3")))
        self.assertFalse(os.path.exists(os.path.join(self.orp.library_path, "only_a.mp3")))
        self.assertEqual(self.orp.get_local_playlists(), ["Keep"])

    def test_prune_orphaned_audio_dry_run_and_apply(self) -> None:
        _touch_mp3(self.orp, "in_playlist")
        _touch_mp3(self.orp, "orphan1")
        _touch_mp3(self.orp, "orphan2")
        with open(os.path.join(self.orp.library_path, "orphan1.webp"), "wb") as f:
            f.write(b"img")
        archive = os.path.join(self.orp.library_path, "download_archive.txt")
        with open(archive, "w") as f:
            f.write("youtube in_playlist\nyoutube orphan1\n")

        self.orp.create_m3u8_playlist_file(
            "Active",
            tracks=[{"videoId": "in_playlist", "title": "Keep", "duration_seconds": "60"}],
        )

        rc_dry, ev_dry = self._run_bridge(["prune-orphaned-audio", "--dry-run"])
        self.assertEqual(rc_dry, 0)
        self.assertEqual(ev_dry[-1]["data"]["orphaned_count"], 2)
        self.assertEqual(ev_dry[-1]["data"]["deleted_count"], 0)
        self.assertTrue(os.path.exists(os.path.join(self.orp.library_path, "orphan1.mp3")))

        rc_apply, ev_apply = self._run_bridge(["prune-orphaned-audio"])
        self.assertEqual(rc_apply, 0)
        self.assertEqual(ev_apply[-1]["data"]["deleted_count"], 2)
        self.assertTrue(os.path.exists(os.path.join(self.orp.library_path, "in_playlist.mp3")))
        self.assertFalse(os.path.exists(os.path.join(self.orp.library_path, "orphan1.mp3")))
        self.assertFalse(os.path.exists(os.path.join(self.orp.library_path, "orphan1.webp")))
        self.assertFalse(os.path.exists(os.path.join(self.orp.library_path, "orphan2.mp3")))
        with open(archive) as f:
            self.assertEqual(f.read().strip(), "youtube in_playlist")


if __name__ == "__main__":
    unittest.main()
