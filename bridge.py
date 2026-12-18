#!/usr/bin/env python3
"""NDJSON CLI bridge exposing Orpheus backend operations to the macOS SwiftUI app.

Every command emits newline-delimited JSON objects on stdout:
  {"type": "log", "level": "INFO"|"WARNING"|"ERROR", "message": "..."}
  {"type": "progress", "phase": "...", "current": "...", "done": 1, "total": 10, "item_done": 1, "item_total": 5}
  {"type": "result", "data": ...}
  {"type": "error", "message": "..."}
"""

from __future__ import annotations

import argparse
import contextlib
import json
import logging
import os
import sys
import threading
from typing import Any, Dict, List, Optional

from logger_setup import setup_logger
from orpheus import DEFAULT_DEVICE_AUDIO_PREFIX, Orpheus

_STDOUT = sys.stdout
_EMIT_LOCK = threading.Lock()
logger = setup_logger("OrpheusBridge")


def emit(event_type: str, **payload: Any) -> None:
    record = {"type": event_type, **payload}
    line = json.dumps(record, ensure_ascii=False)
    with _EMIT_LOCK:
        _STDOUT.write(line + "\n")
        _STDOUT.flush()


class _BridgeLogHandler(logging.Handler):
    def emit(self, record: logging.LogRecord) -> None:
        try:
            emit("log", level=record.levelname, message=self.format(record))
        except Exception:
            pass


def configure_bridge_logging() -> None:
    names = {"Orpheus", "OrpheusPP", "OrpheusBridge", "OrpheusUI", "OrpheusTUI", "OrpheusSync"}
    names |= {n for n in logging.Logger.manager.loggerDict if n.startswith("Orpheus")}
    handler = _BridgeLogHandler()
    handler.setLevel(logging.INFO)
    handler.setFormatter(logging.Formatter("%(message)s"))
    for name in names:
        lg = logging.getLogger(name)
        for h in list(lg.handlers):
            if isinstance(h, logging.StreamHandler) and not isinstance(h, logging.FileHandler):
                lg.removeHandler(h)
        if not any(isinstance(h, _BridgeLogHandler) for h in lg.handlers):
            lg.addHandler(handler)


def _parse_playlist_count(val: Any) -> Optional[int]:
    if val is None or isinstance(val, bool):
        return None
    if isinstance(val, int):
        return val
    try:
        return int(str(val).replace(",", "").strip())
    except (ValueError, TypeError):
        return None


def _build_state(orp: Orpheus) -> Dict[str, Any]:
    blends = orp.load_blends()
    lib_ids = (
        {
            os.path.splitext(f)[0]
            for f in os.listdir(orp.library_path)
            if f.endswith(".mp3") and os.path.isfile(os.path.join(orp.library_path, f))
        }
        if os.path.isdir(orp.library_path)
        else set()
    )

    def _annotate_tracks(tracks: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
        for t in tracks:
            vid = t.get("videoId")
            t["downloaded"] = bool(vid) and vid in lib_ids
        return tracks

    playlists: List[Dict[str, Any]] = []

    for name in orp.get_local_playlists():
        playlists.append(
            {
                "name": name,
                "is_blend": False,
                "sources": [],
                "tracks": _annotate_tracks(orp._parse_m3u8_tracks(name)),
            }
        )
    for name, meta in blends.items():
        playlists.append(
            {
                "name": name,
                "is_blend": True,
                "sources": meta.get("sources", []),
                "tracks": _annotate_tracks(orp._parse_m3u8_tracks(name)),
            }
        )

    devices: List[Dict[str, Any]] = []
    for name, cfg in orp.load_devices().items():
        mount_path = orp._resolve_device_mount(cfg.get("mount_path", ""))
        devices.append(
            {
                "name": name,
                "mount_path": mount_path,
                "music_dir": cfg.get("music_dir", "Music"),
                "playlists_dir": cfg.get("playlists_dir", "Playlists"),
                "audio_prefix": cfg.get("audio_prefix", DEFAULT_DEVICE_AUDIO_PREFIX),
                "delete_removed": bool(cfg.get("delete_removed", False)),
                "playlists": cfg.get("playlists", []),
                "mounted": bool(mount_path) and os.path.isdir(mount_path),
            }
        )

    return {
        "playlists": playlists,
        "config": orp.get_config(),
        "devices": devices,
        "volumes": orp.list_mounted_volumes(),
        "packages": orp.get_package_versions(),
        "env_path": orp.env_path,
    }


def _ensure_ytm_authenticated(orp: Orpheus) -> None:
    orp.ensure_ytm_auth()


def _cmd_state(orp: Orpheus, _args: argparse.Namespace) -> Any:
    return _build_state(orp)


def _cmd_upstream_playlists(orp: Orpheus, _args: argparse.Namespace) -> Any:
    _ensure_ytm_authenticated(orp)
    raw = orp.get_playlists()
    out = []
    for p in raw:
        title = p.get("title", "?")
        out.append(
            {
                "playlistId": p.get("playlistId"),
                "title": title,
                "count": _parse_playlist_count(p.get("count")),
                "ignored": orp.is_ignored_for_sync(title),
            }
        )
    return out


def _cmd_weekly_discovery(orp: Orpheus, _args: argparse.Namespace) -> Any:
    return orp.get_listenbrainz_weekly_discovery()


def _cmd_config_set(orp: Orpheus, args: argparse.Namespace) -> Any:
    orp.set_config_value(args.key, args.value)
    return {"config": orp.get_config()}


def _cmd_blend_create(orp: Orpheus, args: argparse.Namespace) -> Any:
    orp.combine_local_playlists(args.name, args.sources)
    return {"name": args.name, "sources": args.sources}


def _cmd_blend_update(orp: Orpheus, args: argparse.Namespace) -> Any:
    orp.update_local_blend(args.name)
    return {"name": args.name}


def _cmd_playlist_remove(orp: Orpheus, args: argparse.Namespace) -> Any:
    orp.remove_playlist(args.name)
    return {"name": args.name}


def _cmd_playlist_remove_downloads(orp: Orpheus, args: argparse.Namespace) -> Any:
    return orp.remove_playlist_downloads(args.name)


def _cmd_playlists_remove(orp: Orpheus, args: argparse.Namespace) -> Any:
    return orp.remove_playlists(args.names, delete_downloads=bool(args.delete_downloads))


def _cmd_prune_orphaned_audio(orp: Orpheus, args: argparse.Namespace) -> Any:
    return orp.prune_orphaned_audio(dry_run=bool(args.dry_run))


def _cmd_playlist_deduplicate(orp: Orpheus, args: argparse.Namespace) -> Any:
    names = None if (args.all or not args.names) else args.names

    def on_progress(done: int, total: int, name: str) -> None:
        emit(
            "progress",
            phase="deduplicate",
            current=name,
            done=0,
            total=1,
            item_done=done,
            item_total=total,
        )

    return orp.deduplicate_playlists(
        playlist_names=names,
        match_title_artist=not args.exact_only,
        match_versions=(not args.exact_only) and (not args.no_versions),
        dry_run=args.dry_run,
        on_progress=on_progress,
    )


def _cmd_device_save(orp: Orpheus, args: argparse.Namespace) -> Any:
    profile = orp.save_device(
        args.name,
        args.mount_path,
        music_dir=args.music_dir,
        playlists_dir=args.playlists_dir,
        audio_prefix=args.audio_prefix,
        delete_removed=args.delete_removed,
        playlists=args.playlists,
    )
    return {"name": args.name, "profile": profile}


def _cmd_device_remove(orp: Orpheus, args: argparse.Namespace) -> Any:
    removed = orp.remove_device(args.name)
    return {"name": args.name, "removed": removed}


def _cmd_sync(orp: Orpheus, args: argparse.Namespace) -> Any:
    _ensure_ytm_authenticated(orp)
    upstream = orp.get_playlists()
    if args.all:
        targets = [
            (p.get("title", "?"), p.get("playlistId"))
            for p in upstream
            if p.get("playlistId") and not orp.is_ignored_for_sync(p.get("title", ""))
        ]
    elif args.titles:
        wanted = {t.strip().lower() for t in args.titles}
        targets = [
            (p.get("title", "?"), p.get("playlistId"))
            for p in upstream
            if p.get("playlistId")
            and (
                p.get("title", "").strip().lower() in wanted
                or orp._safe_playlist_filename(p.get("title")).lower() in wanted
            )
        ]
        if not targets:
            raise ValueError(
                f"No upstream YouTube Music playlist matched: {', '.join(args.titles)}"
            )
    else:
        wanted = set(args.ids or [])
        by_id = {p.get("playlistId"): p.get("title", "?") for p in upstream}
        targets = [(by_id.get(pid, pid), pid) for pid in args.ids or [] if pid in wanted]

    total = len(targets)
    synced = 0
    failed = 0

    for idx, (title, pid) in enumerate(targets):
        emit(
            "progress",
            phase="sync",
            current=title,
            done=idx,
            total=total,
            item_done=0,
            item_total=0,
        )
        try:
            playlist = orp.get_playlist_details(pid)
            tracks_total = len(playlist.get("tracks", []))

            def on_progress(done: int, tr_total: int) -> None:
                emit(
                    "progress",
                    phase="sync",
                    current=title,
                    done=idx,
                    total=total,
                    item_done=done,
                    item_total=tr_total,
                )

            emit(
                "progress",
                phase="sync",
                current=title,
                done=idx,
                total=total,
                item_done=0,
                item_total=tracks_total,
            )
            orp.download_playlist_tracks(playlist, on_progress=on_progress, quiet=True)
            orp.cleanup_missing_tracks_from_playlist(playlist)
            orp.create_m3u8_playlist_file(title)
            synced += 1
        except Exception as exc:
            failed += 1
            logger.exception(f"Error syncing playlist '{title}': {exc}")

        emit(
            "progress",
            phase="sync",
            current=title,
            done=idx + 1,
            total=total,
            item_done=0,
            item_total=0,
        )

    if args.all:
        for blend_name in orp.load_blends():
            try:
                orp.update_local_blend(blend_name)
            except Exception as exc:
                logger.error(f"Error updating blend '{blend_name}': {exc}")

    orp.cleanup_removed_playlists()
    return {"synced": synced, "failed": failed, "total": total}


def _cmd_discovery_overwrite(orp: Orpheus, args: argparse.Namespace) -> Any:
    _ensure_ytm_authenticated(orp)
    data = orp.get_listenbrainz_weekly_discovery()
    if not data or not data.get("tracks"):
        raise ValueError("No weekly discovery playlist found on ListenBrainz")

    tracks = data["tracks"]
    total = len(tracks)
    target = args.target or orp.discovery_playlist_name

    def on_progress(done: int, tr_total: int) -> None:
        emit(
            "progress",
            phase="discovery",
            current=target,
            done=0,
            total=1,
            item_done=done,
            item_total=tr_total,
        )

    emit(
        "progress",
        phase="discovery",
        current=target,
        done=0,
        total=1,
        item_done=0,
        item_total=total,
    )
    resolved = orp.resolve_tracks_to_ytmusic(tracks, on_progress=on_progress)
    video_ids = [r["videoId"] for r in resolved if r.get("videoId")]
    result = orp.overwrite_ytmusic_playlist(target, video_ids)
    result["missed"] = total - len(video_ids)
    emit(
        "progress",
        phase="discovery",
        current=target,
        done=1,
        total=1,
        item_done=total,
        item_total=total,
    )
    return result


def _cmd_device_sync(orp: Orpheus, args: argparse.Namespace) -> Any:
    devices = orp.load_devices()
    if args.name not in devices:
        raise ValueError(f"Unknown device profile: {args.name}")
    device = devices[args.name]

    def on_progress(done: int, total: int, fname: str) -> None:
        emit(
            "progress",
            phase="device-sync",
            current=f"{args.name} · {fname}",
            done=0,
            total=1,
            item_done=done,
            item_total=total,
        )

    summary = orp.sync_to_device(
        device,
        playlist_names=args.playlists,
        on_progress=on_progress,
    )
    summary["name"] = args.name
    return summary


def _cmd_translate_playlists(orp: Orpheus, args: argparse.Namespace) -> Any:
    target_label = args.device or args.dest_dir or "playlists"

    def on_progress(done: int, total: int, fname: str) -> None:
        emit(
            "progress",
            phase="translate",
            current=f"{target_label} · {fname}",
            done=0,
            total=1,
            item_done=done,
            item_total=total,
        )

    if args.device:
        devices = orp.load_devices()
        if args.device not in devices:
            raise ValueError(f"Unknown device profile: {args.device}")
        summary = orp.translate_device_playlists(
            devices[args.device],
            playlist_names=args.playlists,
            on_progress=on_progress,
        )
        summary["device"] = args.device
        return summary

    if not args.dest_dir or not args.audio_prefix:
        raise ValueError(
            "Provide either --device or both --dest-dir and --audio-prefix"
        )

    return orp.translate_playlists(
        args.dest_dir,
        args.audio_prefix,
        playlist_names=args.playlists,
        delete_removed=args.delete_removed,
        on_progress=on_progress,
    )


def _cmd_packages_status(orp: Orpheus, _args: argparse.Namespace) -> Any:
    return {"packages": orp.get_package_versions()}


def _cmd_packages_update(orp: Orpheus, args: argparse.Namespace) -> Any:
    return orp.check_and_update_packages(force=args.force)


def _cmd_auth_status(orp: Orpheus, _args: argparse.Namespace) -> Any:
    return orp.check_ytm_auth()


def _cmd_auth_refresh(orp: Orpheus, args: argparse.Namespace) -> Any:
    return orp.refresh_auth_from_browser(
        browser=args.browser, profile=args.profile
    )


def _cmd_auth_update(orp: Orpheus, _args: argparse.Namespace) -> Any:
    headers_raw = sys.stdin.read()
    return orp.save_browser_headers(headers_raw)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="bridge.py")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("state").set_defaults(fn=_cmd_state)
    sub.add_parser("upstream-playlists").set_defaults(fn=_cmd_upstream_playlists)
    sub.add_parser("weekly-discovery").set_defaults(fn=_cmd_weekly_discovery)

    p_cfg = sub.add_parser("config-set")
    p_cfg.add_argument("--key", required=True)
    p_cfg.add_argument("--value", required=True)
    p_cfg.set_defaults(fn=_cmd_config_set)

    p_bc = sub.add_parser("blend-create")
    p_bc.add_argument("--name", required=True)
    p_bc.add_argument("--sources", nargs="+", required=True)
    p_bc.set_defaults(fn=_cmd_blend_create)

    p_bu = sub.add_parser("blend-update")
    p_bu.add_argument("--name", required=True)
    p_bu.set_defaults(fn=_cmd_blend_update)

    p_pr = sub.add_parser("playlist-remove")
    p_pr.add_argument("--name", required=True)
    p_pr.set_defaults(fn=_cmd_playlist_remove)

    p_prd = sub.add_parser("playlist-remove-downloads")
    p_prd.add_argument("--name", required=True)
    p_prd.set_defaults(fn=_cmd_playlist_remove_downloads)

    p_prs = sub.add_parser("playlists-remove")
    p_prs.add_argument("--names", nargs="+", required=True)
    p_prs.add_argument("--delete-downloads", action="store_true")
    p_prs.set_defaults(fn=_cmd_playlists_remove)

    p_poa = sub.add_parser("prune-orphaned-audio")
    p_poa.add_argument("--dry-run", action="store_true")
    p_poa.set_defaults(fn=_cmd_prune_orphaned_audio)

    p_pdd = sub.add_parser("playlist-deduplicate")
    p_pdd.add_argument("--names", nargs="*", default=None)
    p_pdd.add_argument("--all", action="store_true")
    p_pdd.add_argument("--exact-only", action="store_true")
    p_pdd.add_argument("--no-versions", action="store_true")
    p_pdd.add_argument("--dry-run", action="store_true")
    p_pdd.set_defaults(fn=_cmd_playlist_deduplicate)

    p_ds = sub.add_parser("device-save")
    p_ds.add_argument("--name", required=True)
    p_ds.add_argument("--mount-path", required=True)
    p_ds.add_argument("--music-dir", default="Music")
    p_ds.add_argument("--playlists-dir", default="Playlists")
    p_ds.add_argument("--audio-prefix", default=None)
    p_ds.add_argument("--delete-removed", action="store_true")
    p_ds.add_argument("--playlists", nargs="*", default=None)
    p_ds.set_defaults(fn=_cmd_device_save)

    p_dr = sub.add_parser("device-remove")
    p_dr.add_argument("--name", required=True)
    p_dr.set_defaults(fn=_cmd_device_remove)

    p_sync = sub.add_parser("sync")
    p_sync.add_argument("--all", action="store_true")
    p_sync.add_argument("--ids", nargs="*")
    p_sync.add_argument("--titles", nargs="*")
    p_sync.set_defaults(fn=_cmd_sync)

    p_disc = sub.add_parser("discovery-overwrite")
    p_disc.add_argument("--target", default=None)
    p_disc.set_defaults(fn=_cmd_discovery_overwrite)

    p_dsync = sub.add_parser("device-sync")
    p_dsync.add_argument("--name", required=True)
    p_dsync.add_argument("--playlists", nargs="*", default=None)
    p_dsync.set_defaults(fn=_cmd_device_sync)

    p_tr = sub.add_parser("translate-playlists")
    p_tr.add_argument("--device", default=None)
    p_tr.add_argument("--dest-dir", default=None)
    p_tr.add_argument("--audio-prefix", default=None)
    p_tr.add_argument("--playlists", nargs="*", default=None)
    p_tr.add_argument("--delete-removed", action="store_true")
    p_tr.set_defaults(fn=_cmd_translate_playlists)

    sub.add_parser("packages-status").set_defaults(fn=_cmd_packages_status)

    p_pu = sub.add_parser("packages-update")
    p_pu.add_argument("--force", action="store_true")
    p_pu.set_defaults(fn=_cmd_packages_update)

    sub.add_parser("auth-status").set_defaults(fn=_cmd_auth_status)

    p_ar = sub.add_parser("auth-refresh")
    p_ar.add_argument("--browser", default=None)
    p_ar.add_argument("--profile", default=None)
    p_ar.set_defaults(fn=_cmd_auth_refresh)

    sub.add_parser("auth-update").set_defaults(fn=_cmd_auth_update)

    return parser


def main(argv: Optional[List[str]] = None) -> int:
    configure_bridge_logging()
    parser = build_parser()
    args = parser.parse_args(argv)

    # Keep any stray third-party print() off stdout so NDJSON stays valid.
    with contextlib.redirect_stdout(sys.stderr):
        try:
            orp = Orpheus()
            data = args.fn(orp, args)
        except Exception as exc:
            logger.exception(f"Bridge command '{args.command}' failed: {exc}")
            emit("error", message=str(exc))
            return 1

    emit("result", data=data)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
