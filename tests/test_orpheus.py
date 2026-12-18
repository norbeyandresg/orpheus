import os
import tempfile
import types
import unittest
from unittest.mock import MagicMock, patch

from orpheus import Orpheus
import tui


def _make_orpheus(tmp_dir: str) -> Orpheus:
    orp = Orpheus.__new__(Orpheus)
    orp.ytmusic = MagicMock()
    orp.env_path = os.path.join(tmp_dir, ".env")
    orp.library_path = os.path.join(tmp_dir, "library")
    orp.playlists_path = os.path.join(tmp_dir, "playlists")
    orp.blends_path = os.path.join(tmp_dir, "blends.json")
    orp.devices_path = os.path.join(tmp_dir, "devices.json")
    orp.pkg_state_path = os.path.join(tmp_dir, ".pkg_update_state.json")
    orp.browser_path = os.path.join(tmp_dir, "browser.json")
    orp.discovery_playlist_name = "discovery"
    orp.auto_update_packages = True
    orp.auth_browser = ""
    orp.auth_browser_profile = "Default"
    orp.sync_ignore = {"discovery", "episodes for later"}
    orp.archive = set()
    orp.m3u8_tracks = []

    os.makedirs(orp.library_path, exist_ok=True)
    os.makedirs(orp.playlists_path, exist_ok=True)
    return orp


def _touch_mp3(orp: Orpheus, video_id: str) -> str:
    path = os.path.join(orp.library_path, f"{video_id}.mp3")
    with open(path, "wb") as f:
        f.write(b"ID3")
    return path


class TestOrpheusCore(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.orp = _make_orpheus(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_load_download_archive_preserves_youtube_substring_in_id(self) -> None:
        archive_path = os.path.join(self.orp.library_path, "download_archive.txt")
        with open(archive_path, "w") as f:
            f.write("youtube youtube1234\nyoutube abc_def-99\n")

        self.orp.load_download_archive()
        self.assertEqual(self.orp.archive, {"youtube1234", "abc_def-99"})

    def test_create_m3u8_writes_single_canonical_file_and_sanitizes_slashes(self) -> None:
        tracks = [{"videoId": "vid1", "title": "Song 1", "duration_seconds": "180"}]
        target = self.orp.create_m3u8_playlist_file("Rock / Indie", tracks=tracks)

        m3u8_path = os.path.join(self.orp.playlists_path, "Rock _ Indie.m3u8")
        self.assertEqual(target, m3u8_path)
        self.assertTrue(os.path.exists(m3u8_path))
        with open(m3u8_path, "r") as f:
            content = f.read()
        self.assertIn("#EXTINF:180,Song 1\n", content)
        self.assertIn(f"{self.orp.library_path}/vid1.mp3\n", content)
        self.assertEqual(os.listdir(self.orp.playlists_path), ["Rock _ Indie.m3u8"])
        self.assertEqual(self.orp.m3u8_tracks, [])

    def test_cleanup_missing_tracks_keeps_tracks_used_by_other_playlists(self) -> None:
        _touch_mp3(self.orp, "shared1")
        _touch_mp3(self.orp, "onlyA1")
        self.orp.archive = {"shared1", "onlyA1"}
        self.orp.update_download_archive()

        self.orp.create_m3u8_playlist_file(
            "PlaylistA",
            tracks=[
                {"videoId": "shared1", "title": "Shared", "duration_seconds": "100"},
                {"videoId": "onlyA1", "title": "Only A", "duration_seconds": "120"},
            ],
        )
        self.orp.create_m3u8_playlist_file(
            "PlaylistB",
            tracks=[
                {"videoId": "shared1", "title": "Shared", "duration_seconds": "100"},
            ],
        )

        # Upstream PlaylistA dropped both tracks; shared1 must survive for PlaylistB.
        self.orp.cleanup_missing_tracks_from_playlist({"title": "PlaylistA", "tracks": []})

        self.assertTrue(os.path.exists(os.path.join(self.orp.library_path, "shared1.mp3")))
        self.assertFalse(os.path.exists(os.path.join(self.orp.library_path, "onlyA1.mp3")))
        self.orp.load_download_archive()
        self.assertEqual(self.orp.archive, {"shared1"})

    def test_download_playlist_tracks_skips_failed_and_missing_videoid(self) -> None:
        self.orp.m3u8_tracks = [{"videoId": "stale", "title": "Stale"}]
        _touch_mp3(self.orp, "ok123")

        fake_ydl = MagicMock()
        fake_ydl.__enter__.return_value = fake_ydl
        fake_ydl.__exit__.return_value = False

        with (
            patch("orpheus.YoutubeDL", return_value=fake_ydl),
            patch("orpheus.BeetsPostProcessor"),
            patch("orpheus.time.sleep") as mock_sleep,
        ):
            playlist = {
                "title": "Test",
                "tracks": [
                    {"videoId": None, "title": "Missing ID"},
                    {"videoId": "ok123", "title": "Works", "duration_seconds": "200"},
                    {"videoId": "fail888", "title": "Fails mid-loop"},
                    {"videoId": "fail999", "title": "Fails last"},
                ],
            }
            result = self.orp.download_playlist_tracks(playlist, quiet=True)

        self.assertEqual([t["videoId"] for t in result], ["ok123"])
        self.assertEqual([t["videoId"] for t in self.orp.m3u8_tracks], ["ok123"])
        mock_sleep.assert_called_once()  # slept after fail888, not after ok123 or fail999

    def test_combine_and_remove_downloads_protects_shared_tracks(self) -> None:
        _touch_mp3(self.orp, "v1")
        _touch_mp3(self.orp, "v2")
        _touch_mp3(self.orp, "v3")
        self.orp.archive = {"v1", "v2", "v3"}
        self.orp.update_download_archive()

        self.orp.create_m3u8_playlist_file(
            "P1",
            tracks=[
                {"videoId": "v1", "title": "One", "duration_seconds": "10"},
                {"videoId": "v2", "title": "Two", "duration_seconds": "20"},
            ],
        )
        self.orp.create_m3u8_playlist_file(
            "P2",
            tracks=[
                {"videoId": "v2", "title": "Two", "duration_seconds": "20"},
                {"videoId": "v3", "title": "Three", "duration_seconds": "30"},
            ],
        )

        self.orp.combine_local_playlists("Blend1", ["P1", "P2"])
        blend_tracks = self.orp._parse_m3u8_tracks("Blend1")
        self.assertEqual([t["videoId"] for t in blend_tracks], ["v1", "v2", "v3"])

        # Remove P1 downloads: v1 and v2 are still referenced by Blend1 / P2!
        res = self.orp.remove_playlist_downloads("P1")
        self.assertEqual(res["deleted"], 0)
        self.assertEqual(res["kept_shared"], 2)
        self.assertTrue(os.path.exists(os.path.join(self.orp.library_path, "v1.mp3")))

    def test_get_playlists_requests_all_playlists(self) -> None:
        self.orp.ytmusic.get_library_playlists.return_value = [{"title": "Mix"}]
        self.assertEqual(self.orp.get_playlists(), [{"title": "Mix"}])
        self.orp.ytmusic.get_library_playlists.assert_called_with(limit=None)
        self.orp.find_playlist_by_name("mix")
        self.orp.ytmusic.get_library_playlists.assert_called_with(limit=None)

    def test_deduplicate_playlist_removes_local_and_upstream_duplicates(self) -> None:
        _touch_mp3(self.orp, "v1")
        _touch_mp3(self.orp, "v2")
        _touch_mp3(self.orp, "v2_alt")
        self.orp.archive = {"v1", "v2", "v2_alt"}
        self.orp.update_download_archive()

        self.orp.create_m3u8_playlist_file(
            "Other",
            tracks=[{"videoId": "v1", "title": "Song 1", "duration_seconds": "100"}],
        )
        self.orp.create_m3u8_playlist_file(
            "Mix",
            tracks=[
                {"videoId": "v1", "title": "Song 1", "duration_seconds": "100"},
                {"videoId": "v1", "title": "Song 1", "duration_seconds": "100"},
                {"videoId": "v2", "title": "Song 2", "duration_seconds": "200"},
                {"videoId": "v2_alt", "title": "Song 2", "duration_seconds": "200"},
            ],
        )

        self.orp.ytmusic.get_account_info.return_value = {"accountName": "User"}
        self.orp.ytmusic.get_library_playlists.return_value = [
            {"playlistId": "PL_MIX", "title": "Mix"}
        ]
        self.orp.ytmusic.get_playlist.return_value = {
            "playlistId": "PL_MIX",
            "title": "Mix",
            "tracks": [
                {"videoId": "v1", "setVideoId": "s1", "title": "Song 1", "artists": [{"name": "A"}]},
                {"videoId": "v1", "setVideoId": "s2", "title": "Song 1", "artists": [{"name": "A"}]},
                {"videoId": "v2", "setVideoId": "s3", "title": "Song 2", "artists": [{"name": "B"}]},
                {"videoId": "v2_alt", "setVideoId": "s4", "title": "Song 2", "artists": [{"name": "B"}]},
            ],
        }

        preview = self.orp.deduplicate_playlist("Mix", dry_run=True)
        self.assertEqual(preview["upstream_removed"], 2)
        self.assertEqual(preview["local_removed"], 2)
        self.assertEqual(len(preview["duplicates"]), 2)
        self.assertEqual(preview["duplicates"][0]["reason"], "Same video ID")
        self.assertEqual(preview["duplicates"][0]["scope"], "Upstream & Local")
        self.assertEqual(preview["duplicates"][1]["reason"], "Same title & artist")
        self.assertEqual(preview["duplicates"][1]["kept_videoId"], "v2")
        self.assertEqual(preview["duplicates"][1]["artist"], "B")
        self.orp.ytmusic.remove_playlist_items.assert_not_called()

        res = self.orp.deduplicate_playlist("Mix", dry_run=False)
        self.assertEqual(res["upstream_removed"], 2)
        self.assertEqual(res["local_removed"], 2)
        self.assertEqual(res["deleted_audio"], 1)  # v2_alt deleted cleanly; v1/v2 kept
        self.orp.ytmusic.remove_playlist_items.assert_called_once_with(
            "PL_MIX",
            [{"videoId": "v1", "setVideoId": "s2"}, {"videoId": "v2_alt", "setVideoId": "s4"}],
        )
        self.assertEqual(
            [t["videoId"] for t in self.orp._parse_m3u8_tracks("Mix")],
            ["v1", "v2"],
        )
        self.assertFalse(os.path.exists(os.path.join(self.orp.library_path, "v2_alt.mp3")))
        self.assertTrue(os.path.exists(os.path.join(self.orp.library_path, "v1.mp3")))

    def test_deduplicate_matches_different_versions_and_builds_groups(self) -> None:
        self.orp.create_m3u8_playlist_file(
            "PopPunk",
            tracks=[
                {"videoId": "v_ac", "title": "The Reason (Acoustic Version)", "duration_seconds": "230"},
                {"videoId": "v_orig", "title": "The Reason", "duration_seconds": "233"},
                {"videoId": "v_rem", "title": "Song - 2011 Remaster", "duration_seconds": "180"},
                {"videoId": "v_vid", "title": "Song (Official Music Video)", "duration_seconds": "182"},
            ],
        )
        self.orp.ytmusic.get_account_info.return_value = {"accountName": "User"}
        self.orp.ytmusic.get_library_playlists.return_value = [
            {"playlistId": "PL_PP", "title": "PopPunk"}
        ]
        self.orp.ytmusic.get_playlist.return_value = {
            "playlistId": "PL_PP",
            "title": "PopPunk",
            "tracks": [
                {"videoId": "v_ac", "setVideoId": "s1", "title": "The Reason (Acoustic Version)", "artists": [{"name": "Hoobastank"}], "duration": "3:50"},
                {"videoId": "v_orig", "setVideoId": "s2", "title": "The Reason", "artists": [{"name": "Hoobastank"}], "duration": "3:53"},
                {"videoId": "v_rem", "setVideoId": "s3", "title": "Song - 2011 Remaster", "artists": [{"name": "Artist"}], "duration": "3:00"},
                {"videoId": "v_vid", "setVideoId": "s4", "title": "Song (Official Music Video)", "artists": [{"name": "Artist"}], "duration": "3:02"},
            ],
        }

        preview = self.orp.deduplicate_playlist("PopPunk", dry_run=True)
        self.assertEqual(preview["upstream_removed"], 2)
        self.assertEqual(preview["local_removed"], 2)
        self.assertEqual(len(preview["duplicate_groups"]), 2)
        g0 = preview["duplicate_groups"][0]
        self.assertEqual(g0["kept"]["title"], "The Reason (Acoustic Version)")
        self.assertEqual(g0["duplicates"][0]["title"], "The Reason")
        self.assertEqual(g0["duplicates"][0]["reason"], "Different version / naming")
        self.assertEqual(preview["duplicate_groups"][1]["duplicates"][0]["title"], "Song (Official Music Video)")

        # Disabling match_versions skips version-based pairs cleanly.
        no_ver = self.orp.deduplicate_playlist("PopPunk", match_versions=False, dry_run=True)
        self.assertEqual(no_ver["upstream_removed"], 0)
        self.assertEqual(no_ver["duplicate_groups"], [])


class TestTuiErrorHandling(unittest.TestCase):
    def test_run_menu_item_catches_exception_and_resets_state(self) -> None:
        state = tui.AppState()
        state.overlay = "stale"
        state.progress.active = True
        loop = MagicMock()
        loop.state = state

        def boom(_loop, _orp):
            raise RuntimeError("network down")

        with patch.dict(tui.MENU[0], {"action": boom, "label": "Sync playlists"}):
            tui.run_menu_item(0, loop, MagicMock())

        self.assertIsNone(state.overlay)
        self.assertFalse(state.progress.active)
        self.assertEqual(state.status, "Sync playlists failed: network down")
        loop.refresh.assert_called_once()

    def test_menu_panel_windows_long_option_lists(self) -> None:
        options = [(f"Item {i}", i) for i in range(12)]
        panel = tui._menu_panel("Pick", options, idx=8, max_rows=6)
        self.assertIsNotNone(panel)


class TestOrpheusConfigAndDevices(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.orp = _make_orpheus(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_set_config_value_persists_env_and_reloads_attributes(self) -> None:
        with open(self.orp.env_path, "w") as f:
            f.write("YTM_CLIENT_ID='keep-secret'\n")

        new_lib = os.path.join(self._tmp.name, "custom_lib")
        env_patch = {
            "LIBRARY_PATH": self.orp.library_path,
            "PLAYLISTS_PATH": self.orp.playlists_path,
            "BLENDS_PATH": self.orp.blends_path,
            "DEVICES_PATH": self.orp.devices_path,
        }
        with patch.dict(os.environ, env_patch):
            self.orp.set_config_value("LIBRARY_PATH", new_lib)
            self.assertEqual(self.orp.library_path, new_lib)
            items = {i["key"]: i for i in self.orp.get_config()}
            self.assertEqual(items["LIBRARY_PATH"]["value"], new_lib)
            self.assertEqual(items["LIBRARY_PATH"]["source"], "env")

        with open(self.orp.env_path, "r") as f:
            env_text = f.read()
        self.assertIn("YTM_CLIENT_ID='keep-secret'", env_text)
        self.assertIn(new_lib, env_text)

        with self.assertRaises(ValueError):
            self.orp.set_config_value("UNKNOWN_KEY", "x")

    def test_device_profiles_and_sync_to_device(self) -> None:
        mount_dir = os.path.join(self._tmp.name, "FIIO_SD")
        os.makedirs(mount_dir, exist_ok=True)

        profile = self.orp.save_device(
            "FiiO M11",
            mount_dir,
            music_dir="Music",
            playlists_dir="Playlists",
            audio_prefix="/storage/external_sd/Music",
            delete_removed=True,
        )
        self.assertIn("FiiO M11", self.orp.load_devices())

        _touch_mp3(self.orp, "trk1")
        _touch_mp3(self.orp, "trk2")
        self.orp.create_m3u8_playlist_file(
            "Mix",
            tracks=[
                {"videoId": "trk1", "title": "First", "duration_seconds": "111"},
                {"videoId": "trk2", "title": "Second", "duration_seconds": "222"},
            ],
        )

        # Put a stale file and stale playlist on the device to test mirror delete.
        os.makedirs(os.path.join(mount_dir, "Music"), exist_ok=True)
        os.makedirs(os.path.join(mount_dir, "Playlists"), exist_ok=True)
        stale_mp3 = os.path.join(mount_dir, "Music", "old.mp3")
        stale_m3u8 = os.path.join(mount_dir, "Playlists", "Old.m3u8")
        with open(stale_mp3, "wb") as f:
            f.write(b"old")
        with open(stale_m3u8, "w") as f:
            f.write("#EXTM3U\n")

        progress_calls = []
        res1 = self.orp.sync_to_device(
            profile, on_progress=lambda d, t, n: progress_calls.append((d, t, n))
        )
        self.assertEqual(res1["copied"], 2)
        self.assertEqual(res1["skipped"], 0)
        self.assertEqual(res1["playlists"], 1)
        self.assertEqual(res1["deleted_audio"], 1)
        self.assertEqual(res1["deleted_playlists"], 1)
        self.assertEqual(len(progress_calls), 3)
        self.assertFalse(os.path.exists(stale_mp3))
        self.assertFalse(os.path.exists(stale_m3u8))

        with open(os.path.join(mount_dir, "Playlists", "Mix.m3u8"), "r") as f:
            m3u8_text = f.read()
        self.assertIn("/storage/external_sd/Music/trk1.mp3\n", m3u8_text)

        # Second sync skips unchanged files.
        res2 = self.orp.sync_to_device(profile)
        self.assertEqual(res2["copied"], 0)
        self.assertEqual(res2["skipped"], 2)

        self.assertTrue(self.orp.remove_device("FiiO M11"))
        self.assertEqual(self.orp.load_devices(), {})

    def test_translate_playlists_rewrites_prefix_without_copying_audio(self) -> None:
        self.orp.create_m3u8_playlist_file(
            "Chill",
            tracks=[{"videoId": "v1", "title": "Song", "duration_seconds": "95"}],
        )
        self.orp.create_m3u8_playlist_file(
            "Workout",
            tracks=[{"videoId": "v2", "title": "Run", "duration_seconds": "180"}],
        )
        mount_dir = os.path.join(self._tmp.name, "FIIO_SD")
        pl_dir = os.path.join(mount_dir, "Playlists")
        os.makedirs(pl_dir, exist_ok=True)
        stale = os.path.join(pl_dir, "Old.m3u8")
        with open(stale, "w") as f:
            f.write("#EXTM3U\n")

        profile = self.orp.save_device(
            "FiiO",
            mount_dir,
            music_dir="Music",
            playlists_dir="Playlists",
            audio_prefix="/storage/external_sd/Music",
            delete_removed=True,
        )
        res = self.orp.translate_device_playlists(profile)
        self.assertEqual(res["playlists"], 2)
        self.assertEqual(res["deleted_playlists"], 1)
        self.assertFalse(os.path.exists(stale))
        self.assertFalse(os.path.exists(os.path.join(mount_dir, "Music")))

        with open(os.path.join(pl_dir, "Chill.m3u8"), "r") as f:
            text = f.read()
        self.assertIn("/storage/external_sd/Music/v1.mp3\n", text)

        # Subset translation for Navidrome does not delete unrelated existing files.
        navi_dir = os.path.join(self._tmp.name, "navi_playlists")
        sub = self.orp.translate_playlists(
            navi_dir,
            "/music/Library",
            playlist_names=["Workout"],
            delete_removed=True,
        )
        self.assertEqual(sub["playlists"], 1)
        self.assertEqual(sub["deleted_playlists"], 0)
        self.assertEqual(os.listdir(navi_dir), ["Workout.m3u8"])
        with open(os.path.join(navi_dir, "Workout.m3u8"), "r") as f:
            self.assertIn("/music/Library/v2.mp3\n", f.read())

    def test_sync_to_device_selected_playlists_and_macdroid_adb_root(self) -> None:
        _touch_mp3(self.orp, "a1")
        _touch_mp3(self.orp, "b2")
        self.orp.create_m3u8_playlist_file(
            "KeepMe", tracks=[{"videoId": "a1", "title": "A", "duration_seconds": "10"}]
        )
        self.orp.create_m3u8_playlist_file(
            "SkipMe", tracks=[{"videoId": "b2", "title": "B", "duration_seconds": "20"}]
        )

        # Simulate a read-only MacDroid ADB root containing storage/emulated/0.
        macdroid_root = os.path.join(self._tmp.name, "MacDroid-samsungSM-S948B")
        emulated = os.path.join(macdroid_root, "storage", "emulated", "0")
        os.makedirs(emulated, exist_ok=True)

        profile = self.orp.save_device(
            "Galassi",
            macdroid_root,
            music_dir="Music",
            playlists_dir="Playlists",
            delete_removed=True,
            playlists=["KeepMe"],
        )
        self.assertEqual(profile["mount_path"], emulated)
        self.assertEqual(profile["audio_prefix"], "/storage/emulated/0/Music")
        self.assertEqual(profile["playlists"], ["KeepMe"])

        res = self.orp.sync_to_device(profile)
        self.assertEqual(res["copied"], 1)
        self.assertEqual(res["playlists"], 1)
        self.assertTrue(os.path.isfile(os.path.join(emulated, "Music", "a1.mp3")))
        self.assertFalse(os.path.exists(os.path.join(emulated, "Music", "b2.mp3")))
        self.assertEqual(os.listdir(os.path.join(emulated, "Playlists")), ["KeepMe.m3u8"])

    def test_sync_to_unmounted_device_raises(self) -> None:
        with self.assertRaises(FileNotFoundError):
            self.orp.sync_to_device({"mount_path": os.path.join(self._tmp.name, "missing")})

    def test_list_mounted_volumes_filters_hidden_and_detects_macdroid(self) -> None:
        vols = os.path.join(self._tmp.name, "Volumes")
        cloud = os.path.join(self._tmp.name, "CloudStorage")
        os.makedirs(os.path.join(vols, "FIIO_SD"))
        os.makedirs(os.path.join(vols, ".Trashes"))
        os.makedirs(os.path.join(cloud, "MacDroid-Samsung"))
        os.makedirs(os.path.join(cloud, "GoogleDrive-me"))
        found = self.orp.list_mounted_volumes(vols, cloud_storage_root=cloud)
        self.assertEqual(
            found,
            [
                {"name": "FIIO_SD", "path": os.path.join(vols, "FIIO_SD")},
                {"name": "MacDroid · Samsung", "path": os.path.join(cloud, "MacDroid-Samsung")},
            ],
        )

    def test_package_auto_update_throttles_and_upgrades(self) -> None:
        self.orp.auto_update_packages = False
        self.assertEqual(
            self.orp.check_and_update_packages(force=False),
            {"skipped": True, "reason": "disabled", "updated": []},
        )

        self.orp.auto_update_packages = True
        outdated_json = '[{"name": "yt-dlp", "version": "2026.1.1", "latest_version": "2026.10.21"}, {"name": "unrelated", "version": "1", "latest_version": "2"}]'
        outdated_proc = MagicMock(returncode=0, stdout=outdated_json, stderr="")
        upgrade_proc = MagicMock(returncode=0, stdout="Successfully installed", stderr="")

        with patch("orpheus.subprocess.run", side_effect=[outdated_proc, upgrade_proc]) as mock_run:
            res = self.orp.check_and_update_packages(force=False)
        self.assertFalse(res["skipped"])
        self.assertEqual(res["updated"], [{"name": "yt-dlp", "from": "2026.1.1", "to": "2026.10.21"}])
        self.assertEqual(mock_run.call_count, 2)

        # Second non-forced call within 24h is throttled without spawning pip.
        with patch("orpheus.subprocess.run") as mock_run:
            res2 = self.orp.check_and_update_packages(force=False)
        self.assertTrue(res2["skipped"])
        self.assertEqual(res2["reason"], "recent")
        mock_run.assert_not_called()

    def test_check_ytm_auth_reports_logged_out(self) -> None:
        self.orp.ytmusic.get_account_info.side_effect = KeyError("header")
        res = self.orp.check_ytm_auth()
        self.assertFalse(res["authenticated"])

    def test_normalize_browser_headers_extracts_curl_headers(self) -> None:
        curl_cmd = (
            "curl --url 'https://music.youtube.com/youtubei/v1/browse' \\\n"
            "  -H 'x-goog-authuser: 0' \\\n"
            "  -H 'content-encoding: gzip' \\\n"
            "  -b 'SAPISID=abc; SID=def'"
        )
        normalized = Orpheus._normalize_browser_headers(curl_cmd)
        self.assertIn("x-goog-authuser: 0", normalized)
        self.assertIn("cookie: SAPISID=abc; SID=def", normalized)
        self.assertNotIn("content-encoding", normalized)

    def test_ensure_ytm_auth_refreshes_from_browser_when_expired(self) -> None:
        self.orp.auth_browser = "brave"
        self.orp.auth_browser_profile = "Default"
        self.orp.ytmusic.get_account_info.side_effect = KeyError("header")

        fake_cookie = types.SimpleNamespace(
            domain=".youtube.com", name="__Secure-3PAPISID", value="secret"
        )
        with (
            patch("orpheus.extract_cookies_from_browser", return_value=[fake_cookie]) as mock_extract,
            patch.object(
                self.orp,
                "save_browser_headers",
                return_value={"authenticated": True, "account": "Norbey"},
            ) as mock_save,
        ):
            res = self.orp.ensure_ytm_auth()

        mock_extract.assert_called_once_with("brave", profile="Default")
        mock_save.assert_called_once()
        self.assertTrue(res["authenticated"])
        self.assertEqual(res["account"], "Norbey")

    def test_get_ydl_opts_prefers_cookiesfrombrowser_when_configured(self) -> None:
        self.orp.auth_browser = "brave"
        self.orp.auth_browser_profile = "Profile 1"
        opts = self.orp.get_ydl_opts(quiet=True)
        self.assertEqual(opts["cookiesfrombrowser"], ("brave", "Profile 1", None, None))
        self.assertNotIn("cookiefile", opts)

    def test_cleanup_removed_playlists_skips_when_upstream_is_empty(self) -> None:
        keep_file = os.path.join(self.orp.playlists_path, "Rock Legends.m3u8")
        with open(keep_file, "w") as f:
            f.write("#EXTM3U\n")

        self.orp.ytmusic.get_account_info.return_value = {"accountName": "User"}
        self.orp.ytmusic.get_library_playlists.return_value = []
        self.orp.cleanup_removed_playlists()
        self.assertTrue(os.path.exists(keep_file))

        # With a valid non-empty upstream list, stale playlists are still removed.
        self.orp.ytmusic.get_library_playlists.return_value = [
            {"playlistId": "PL1", "title": "Other Playlist"}
        ]
        self.orp.cleanup_removed_playlists()
        self.assertFalse(os.path.exists(keep_file))


if __name__ == "__main__":
    unittest.main()
