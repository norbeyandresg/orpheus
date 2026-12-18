"""Orpheus TUI — a fast, keyboard-driven main-menu dashboard.

Rich handles rendering; a raw-key loop (readchar) handles input. No mouse, no
async, no widget framework — vim-style navigation over the existing Orpheus
logic.

Run with:  python tui.py

Keys:
  j / k or ↓ / ↑   move          g / G   top / bottom
  ↵                run action    r       refresh library
  s S w b u d x X c  shortcuts   q       quit
"""

from __future__ import annotations

import contextlib
import logging
import os
import select
import sys
import termios
import tty
from collections import deque
from dataclasses import dataclass, field
from typing import Deque, Dict, List, Optional, Tuple

import readchar
from art import text2art
from rich.align import Align
from rich.box import HEAVY, ROUNDED
from rich.console import Console, Group
from rich.layout import Layout
from rich.live import Live
from rich.panel import Panel
from rich.progress_bar import ProgressBar
from rich.table import Table
from rich.text import Text

from logger_setup import setup_logger
from orpheus import DEFAULT_DEVICE_AUDIO_PREFIX, Orpheus

logger = setup_logger("OrpheusTUI")

# --------------------------------------------------------------------------- #
# Palette  (a calm "hacker" green/cyan scheme)
# --------------------------------------------------------------------------- #
ACCENT = "bright_cyan"
ACCENT2 = "bright_magenta"
OK = "bright_green"
STAR = "yellow"
DIM = "grey42"
IDLE_BORDER = "grey37"

# gradient endpoints (green → cyan) for the logo/mascot
GREEN_RGB = (74, 222, 128)
CYAN_RGB = (34, 211, 238)

K = readchar.key


def _orpheus_logger_names() -> set:
    names = {"Orpheus", "OrpheusPP", "OrpheusUI", "OrpheusTUI", "OrpheusSync"}
    names |= {n for n in logging.Logger.manager.loggerDict if n.startswith("Orpheus")}
    return names


def silence_console_logging() -> None:
    """Detach stdout/console handlers from every Orpheus logger so download
    output (yt-dlp routes through the logger, beets logs, etc.) can't scroll
    and corrupt the full-screen UI. Rotating file handlers are kept, so
    orpheus.log still records everything.
    """
    for name in _orpheus_logger_names():
        lg = logging.getLogger(name)
        for h in list(lg.handlers):
            if isinstance(h, logging.StreamHandler) and not isinstance(h, logging.FileHandler):
                lg.removeHandler(h)


class _BufferLogHandler(logging.Handler):
    """Appends (levelno, formatted message) tuples to a bounded buffer that the
    TUI renders in its Logs panel, and triggers a redraw so log lines appear in
    real time during a (synchronous, single-threaded) download."""

    def __init__(self, buffer: "Deque", on_emit=None) -> None:
        super().__init__()
        self.buffer = buffer
        self.on_emit = on_emit

    def emit(self, record: logging.LogRecord) -> None:
        try:
            self.buffer.append((record.levelno, self.format(record)))
        except Exception:
            return
        if self.on_emit is not None:
            with contextlib.suppress(Exception):
                self.on_emit()


def attach_log_capture(buffer: "Deque", on_emit=None) -> None:
    """Route every Orpheus logger (incl. yt-dlp, which logs through the Orpheus
    logger when quiet) into the in-memory buffer for the Logs panel. ``on_emit``
    is called after each record so the UI can redraw immediately."""
    handler = _BufferLogHandler(buffer, on_emit)
    handler.setLevel(logging.INFO)
    handler.setFormatter(logging.Formatter("%(asctime)s  %(message)s", "%H:%M:%S"))
    for name in _orpheus_logger_names():
        logging.getLogger(name).addHandler(handler)


@contextlib.contextmanager
def raw_terminal():
    """Hold the terminal in cbreak mode for the whole session.

    Keeping non-canonical, no-echo mode active for the entire app (not just
    while reading a key) means keystrokes during a long blocking download
    don't echo as raw escape codes (e.g. ^[[B) or corrupt the display. cbreak
    leaves signals enabled so Ctrl-C still interrupts a running sync.
    """
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd, termios.TCSANOW)
        yield fd
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)


def read_key(fd: Optional[int] = None) -> str:
    """Read a single keypress. Assumes the terminal is already in cbreak/raw
    mode (see ``raw_terminal``).

    A lone Esc returns immediately instead of blocking to see whether it begins
    an escape sequence: after reading Esc we poll briefly for follow-up bytes
    (arrow keys send ``\\x1b[A`` etc.), reading them non-blocking so a lone Esc
    can never hang, and return just ``\\x1b`` when none arrive.
    """
    if fd is None:
        fd = sys.stdin.fileno()
    ch = os.read(fd, 1).decode("utf-8", "ignore")
    if ch == "\x1b":
        ready, _, _ = select.select([fd], [], [], 0.05)
        if ready:
            os.set_blocking(fd, False)
            try:
                ch += os.read(fd, 6).decode("utf-8", "ignore")
            except (BlockingIOError, OSError):
                pass
            finally:
                os.set_blocking(fd, True)
    return ch


def _lerp(a: int, b: int, t: float) -> int:
    return int(a + (b - a) * t)


def gradient(text: str, c1=GREEN_RGB, c2=CYAN_RGB) -> Text:
    """Color each character left→right, interpolating between two RGB colors."""
    lines = text.split("\n")
    width = max((len(line) for line in lines), default=1)
    out = Text()
    for li, line in enumerate(lines):
        for x, ch in enumerate(line):
            f = x / max(1, width - 1)
            r, g, b = _lerp(c1[0], c2[0], f), _lerp(c1[1], c2[1], f), _lerp(c1[2], c2[2], f)
            out.append(ch, style=f"#{r:02x}{g:02x}{b:02x}")
        if li != len(lines) - 1:
            out.append("\n")
    return out


# Startup mascot (shown on the splash screen)
MASCOT = r"""
             ,,,,,,,,
           ,|||````||||
     ,,,,|||||       ||,
  ,||||```````       `||
,|||`                 |||,
||`     ....,          `|||
||     ::::::::          |||,
||     :::::::'     ||    ``|||,
||,     :::::'               `|||
`||,                           |||
 `|||,       ||          ||    ,||
   `||                        |||`
    ||                   ,,,||||
    ||              ,||||||```
   ,||         ,,|||||`
  ,||`   ||   |||`
 |||`         ||
,||           ||
||`           ||
|||,         |||
 `|||,,    ,|||
   ``||||||||`
"""


# --------------------------------------------------------------------------- #
# State
# --------------------------------------------------------------------------- #


@dataclass
class SyncProgress:
    active: bool = False
    queue: List[str] = field(default_factory=list)  # playlist titles, in order
    playlists_done: int = 0
    playlists_total: int = 0
    current: str = ""
    tracks_done: int = 0
    tracks_total: int = 0
    title: str = "Syncing"        # panel title
    verb: str = "downloading"     # gerund shown next to the current item
    unit_label: str = "Tracks"    # label for the per-item progress bar


@dataclass
class AppState:
    entries: List[dict] = field(default_factory=list)  # {name, is_blend, tracks}
    menu_sel: int = 0
    status: str = "Ready."
    progress: SyncProgress = field(default_factory=SyncProgress)
    overlay: Optional[object] = None  # a renderable shown as a modal
    logs: Deque = field(default_factory=lambda: deque(maxlen=200))
    running: bool = True


# --------------------------------------------------------------------------- #
# Rendering  (pure: state -> renderable)
# --------------------------------------------------------------------------- #


def render_header() -> Panel:
    logo = gradient(text2art("Orpheus", font="small").rstrip("\n"))
    body = Group(logo, Text("youtube music · sync & blend", style=DIM))
    return Panel(body, box=ROUNDED, border_style=ACCENT, padding=(0, 2))


def render_splash() -> Group:
    """Full mascot + logo banner shown once on startup."""
    mascot = gradient(MASCOT.strip("\n"))
    logo = gradient(text2art("Orpheus", font="slant").rstrip("\n"))
    return Group(
        Text("\n\n"),  # top padding
        Align.center(mascot),
        Text(""),
        Align.center(logo),
        Align.center(Text("▶ sync & blend your library", style=f"bold {OK}")),
        Text(""),
        Align.center(Text("press any key to start", style=DIM)),
    )


def render_menu(state: AppState) -> Panel:
    # Compact rows (no blank spacers) so the menu fits alongside the status +
    # logs panels even on shorter terminals; the panel centers it with air
    # around the block on taller ones.
    grid = Table.grid(padding=(0, 1))
    grid.add_column()
    # pad every label to the longest one so the description column stays aligned
    label_w = max(len(item["label"]) for item in MENU)
    for i, item in enumerate(MENU):
        selected = i == state.menu_sel
        if selected:
            line = Text(
                f"  {item['key']}   {item['label']:<{label_w}}   {item['desc']}",
                style=f"bold black on {ACCENT}",
            )
        else:
            line = Text()
            line.append(f"  {item['key']}   ", style=f"bold {ACCENT}")
            line.append(f"{item['label']:<{label_w}}   ", style="bold")
            line.append(item["desc"], style=DIM)
        grid.add_row(line)

    def _plural(n: int, word: str) -> str:
        return f"{n} {word}" + ("" if n == 1 else "s")

    n_pl = sum(1 for e in state.entries if not e["is_blend"])
    n_bl = sum(1 for e in state.entries if e["is_blend"])
    summary = Text(
        f"library · {_plural(n_pl, 'playlist')} · {_plural(n_bl, 'blend')}",
        style=DIM,
        justify="center",
    )
    block = Group(Align.center(grid), Text(""), summary)
    return Panel(
        Align.center(block, vertical="middle"),
        title="[bold]Main Menu[/]",
        title_align="left",
        border_style=ACCENT,
        box=ROUNDED,
        padding=(1, 2),
    )


def render_status(state: AppState) -> Panel:
    """Idle status line. (Sync progress is shown by render_sync_view instead.)"""
    return Panel(
        Text(state.status, style=DIM), box=ROUNDED,
        border_style=IDLE_BORDER, title="Status", title_align="left",
    )


def render_sync_view(state: AppState) -> Panel:
    """Full-body progress display shown while a sync runs (replaces the menu)."""
    p = state.progress
    bar_w = 46

    bars = Table.grid(padding=(0, 2))
    bars.add_column(width=10, justify="right")
    bars.add_column(width=bar_w)
    bars.add_column(justify="left", style=DIM)
    bars.add_row(
        Text("Playlists", style=f"bold {ACCENT}"),
        ProgressBar(total=max(1, p.playlists_total), completed=p.playlists_done,
                    width=bar_w, complete_style=ACCENT, finished_style=OK),
        f"{p.playlists_done}/{p.playlists_total}",
    )
    bars.add_row(
        Text(p.unit_label, style=f"bold {ACCENT2}"),
        ProgressBar(total=max(1, p.tracks_total), completed=p.tracks_done,
                    width=bar_w, complete_style=ACCENT2, finished_style=OK),
        f"{p.tracks_done}/{p.tracks_total}",
    )

    # Queue: ✓ done · ▸ current · ○ pending. Window it so a long full-sync
    # list stays bounded and the current item is always visible.
    queue = Table.grid(padding=(0, 0))
    queue.add_column()
    n = len(p.queue)
    window = 10
    if n <= window:
        start, end = 0, n
    else:
        start = max(0, min(p.playlists_done - 3, n - window))
        end = start + window
    if start > 0:
        queue.add_row(Text(f"   … {start} more above", style=DIM))
    for i in range(start, end):
        name = p.queue[i]
        if i < p.playlists_done:
            line = Text(f"   ✓  {name}", style=OK)
        elif i == p.playlists_done:
            tail = f"   ({p.tracks_done}/{p.tracks_total})" if p.tracks_total else ""
            line = Text(f"   ▸  {name}{tail}", style=f"bold {ACCENT}")
        else:
            line = Text(f"   ○  {name}", style=DIM)
        queue.add_row(line)
    if end < n:
        queue.add_row(Text(f"   … {n - end} more below", style=DIM))

    done = p.playlists_done
    total = p.playlists_total
    body = Group(
        Align.center(Text(f"⟳  {p.verb}  {p.current}", style=f"bold {ACCENT}",
                          no_wrap=True, overflow="ellipsis")),
        Text(""),
        Align.center(bars),
        Text(""),
        Text(f"  Queue   [{done} done · {total - done} remaining]", style=f"bold {DIM}"),
        queue,
        Text(""),
        Align.center(Text("Ctrl-C to cancel", style=DIM)),
    )
    return Panel(
        body,
        title=f"[bold]{p.title}[/]",
        title_align="left",
        border_style=ACCENT2,
        box=ROUNDED,
        padding=(1, 2),
    )


def render_logs(state: AppState, max_lines: int = 6) -> Panel:
    """Tail of the captured yt-dlp/backend logs; warnings and errors stand out."""
    grid = Table.grid()
    grid.add_column()
    entries = list(state.logs)[-max_lines:]
    if not entries:
        grid.add_row(Text("no activity yet", style=DIM))
    n_warn = sum(1 for lvl, _ in state.logs if lvl >= logging.WARNING)
    for levelno, msg in entries:
        if levelno >= logging.ERROR:
            style = "bold red"
        elif levelno >= logging.WARNING:
            style = "yellow"
        else:
            style = DIM
        grid.add_row(Text(msg, style=style, no_wrap=True, overflow="ellipsis"))

    title = "Logs"
    if n_warn:
        title = f"Logs  [yellow]({n_warn} warning/error)[/]"
    return Panel(
        grid, title=title, title_align="left",
        border_style=IDLE_BORDER, box=ROUNDED, padding=(0, 1),
    )


def render_footer(syncing: bool = False) -> Panel:
    keys: List[Tuple[str, str]] = (
        [("Ctrl-C", "cancel sync")]
        if syncing
        else [("j/k", "move"), ("g/G", "top/btm"), ("↵", "select"),
              ("r", "refresh"), ("q", "quit")]
    )
    text = Text()
    for i, (k, label) in enumerate(keys):
        if i:
            text.append("   ")
        text.append(f" {k} ", style=f"bold black on {ACCENT}")
        text.append(f" {label}", style=DIM)
    return Panel(text, box=ROUNDED, border_style=IDLE_BORDER, padding=0)


def build_layout(state: AppState, width: int, height: int) -> Layout:
    root = Layout()

    # While syncing there's nothing to navigate — hand the whole body to the
    # progress view and drop the menu + separate status panel.
    if state.progress.active:
        root.split_column(
            Layout(render_header(), name="header", size=6),
            Layout(render_sync_view(state), name="body", ratio=1),
            Layout(render_logs(state), name="logs", size=8),
            Layout(render_footer(syncing=True), name="footer", size=3),
        )
        return root

    root.split_column(
        Layout(render_header(), name="header", size=6),
        Layout(name="body", ratio=1),
        Layout(render_status(state), name="status", size=4),
        Layout(render_logs(state), name="logs", size=8),
        Layout(render_footer(), name="footer", size=3),
    )
    if state.overlay is not None:
        root["body"].update(Align.center(state.overlay, vertical="middle"))
    else:
        root["body"].update(render_menu(state))
    return root


# --------------------------------------------------------------------------- #
# Overlays  (modal selection / text input, keyboard-driven)
# --------------------------------------------------------------------------- #


class _Loop:
    """Bundles the Live display + console + state so overlays can redraw."""

    def __init__(self, live: Live, console: Console, state: AppState):
        self.live = live
        self.console = console
        self.state = state

    def refresh(self) -> None:
        size = self.console.size
        self.live.update(build_layout(self.state, size.width, size.height), refresh=True)

    def _show_overlay(self, renderable) -> None:
        self.state.overlay = renderable
        self.refresh()

    def _clear_overlay(self) -> None:
        self.state.overlay = None
        self.refresh()

    def _menu_max_rows(self) -> int:
        # Leave room for header(6)+status(4)+logs(8)+footer(3) + overlay borders/padding(4)
        return max(5, self.console.size.height - 25)

    def select_one(
        self, title: str, options: List[Tuple[str, object]], width: int = 60
    ) -> Optional[object]:
        if not options:
            return None
        idx = 0
        box_w = min(width, max(40, self.console.size.width - 4))
        while True:
            self._show_overlay(
                _menu_panel(
                    title, options, idx, hint="↵ select · esc cancel",
                    width=box_w, max_rows=self._menu_max_rows(),
                )
            )
            key = read_key()
            if key in (K.DOWN, "j"):
                idx = (idx + 1) % len(options)
            elif key in (K.UP, "k"):
                idx = (idx - 1) % len(options)
            elif key in (K.ENTER, "\r", "\n"):
                self._clear_overlay()
                return options[idx][1]
            elif key in (K.ESC, "q", "\x03"):
                self._clear_overlay()
                return None

    def select_many(
        self, title: str, options: List[Tuple[str, object]], width: int = 60
    ) -> Optional[List[object]]:
        if not options:
            return None
        idx = 0
        chosen: set[int] = set()
        box_w = min(width, max(40, self.console.size.width - 4))
        while True:
            self._show_overlay(
                _menu_panel(
                    title, options, idx, chosen=chosen,
                    hint="space toggle · ↵ confirm · esc cancel",
                    width=box_w, max_rows=self._menu_max_rows(),
                )
            )
            key = read_key()
            if key in (K.DOWN, "j"):
                idx = (idx + 1) % len(options)
            elif key in (K.UP, "k"):
                idx = (idx - 1) % len(options)
            elif key in (K.SPACE, " "):
                chosen.symmetric_difference_update({idx})
            elif key in (K.ENTER, "\r", "\n"):
                self._clear_overlay()
                return [options[i][1] for i in sorted(chosen)]
            elif key in (K.ESC, "q", "\x03"):
                self._clear_overlay()
                return None

    def text_input(
        self,
        title: str,
        initial: str = "",
        allow_empty: bool = False,
        width: int = 72,
    ) -> Optional[str]:
        buf = initial
        box_w = min(width, max(44, self.console.size.width - 4))
        while True:
            field = Text()
            field.append(buf or " ", style="white on grey23")
            field.append("▏", style=ACCENT)
            panel = Panel(
                Group(Text(title, style=f"bold {ACCENT}"), Text(""), field),
                title="Input", title_align="left", border_style=ACCENT,
                box=HEAVY, width=box_w, padding=(1, 2),
                subtitle="↵ confirm · ctrl-u clear · esc cancel", subtitle_align="right",
            )
            self._show_overlay(panel)
            key = read_key()
            if key in (K.ENTER, "\r", "\n"):
                self._clear_overlay()
                val = buf.strip()
                if not val and not allow_empty:
                    return None
                return val
            elif key in (K.ESC, "\x03"):
                self._clear_overlay()
                return None
            elif key == "\x15":  # Ctrl-U clears input
                buf = ""
            elif key in (K.BACKSPACE, "\x7f", "\b"):
                buf = buf[:-1]
            elif len(key) == 1 and key.isprintable():
                buf += key

    def show_list(self, title: str, lines: List[str], subtitle: str = "") -> None:
        """Display a read-only, scrollable list filling the whole body area."""
        if not lines:
            lines = ["(empty)"]
        top = 0
        while True:
            # Size the panel to the full body region. The body Layout gets all
            # space left after the fixed header(6)+status(4)+logs(8)+footer(3),
            # and the panel's border(2)+padding(2 rows) eat into the visible rows.
            body_h = max(8, self.console.size.height - 21)
            window = max(4, body_h - 4)
            max_top = max(0, len(lines) - window)
            top = min(top, max_top)
            visible = lines[top:top + window]
            counter = ""
            if len(lines) > window:
                counter = f"  ·  {top + 1}–{min(top + window, len(lines))} of {len(lines)}"
            # Explicit full width: the body spans the whole terminal, so matching
            # the console width leaves the centering wrapper no slack to shrink us.
            panel = Panel(
                Text("\n".join(visible), overflow="ellipsis", no_wrap=True),
                title=f"[bold {ACCENT}]{title}[/]", title_align="left",
                border_style=ACCENT, box=HEAVY,
                width=self.console.size.width, height=body_h,
                padding=(1, 2),
                subtitle=f"[{DIM}]{subtitle}{counter}  ·  ↑/↓ scroll · esc close[/]",
                subtitle_align="right",
            )
            self._show_overlay(panel)
            key = read_key()
            if key in (K.DOWN, "j"):
                top = min(top + 1, max_top)
            elif key in (K.UP, "k"):
                top = max(top - 1, 0)
            elif key in (K.SPACE, " "):
                top = min(top + window, max_top)
            elif key in (K.ENTER, "\r", "\n", K.ESC, "q", "\x03"):
                self._clear_overlay()
                return

    def confirm(self, question: str) -> bool:
        panel = Panel(
            Text(question, style="bold"),
            title="Confirm", title_align="left", border_style=STAR,
            box=HEAVY, width=60, padding=(1, 2),
            subtitle="y confirm · n / esc cancel", subtitle_align="right",
        )
        self._show_overlay(panel)
        while True:
            key = read_key()
            if key in ("y", "Y"):
                self._clear_overlay()
                return True
            if key in ("n", "N", K.ESC, "\x03"):
                self._clear_overlay()
                return False


def _menu_panel(
    title, options, idx, chosen=None, hint="", width=60, max_rows=None
) -> Panel:
    table = Table.grid(padding=(0, 1), expand=True)
    table.add_column()
    n = len(options)
    if max_rows is not None and n > max_rows:
        win = max(3, max_rows - 2)
        start = max(0, min(idx - win // 2, n - win))
        end = start + win
    else:
        start, end = 0, n

    if start > 0:
        table.add_row(Text(f"… {start} more above", style=DIM))
    for i in range(start, end):
        label, _value = options[i]
        mark = ""
        if chosen is not None:
            mark = "[x] " if i in chosen else "[ ] "
        line = Text(f"{mark}{label}", no_wrap=True, overflow="ellipsis")
        if i == idx:
            line.stylize(f"bold black on {ACCENT}")
        table.add_row(line)
    if end < n:
        table.add_row(Text(f"… {n - end} more below", style=DIM))

    return Panel(
        table, title=f"[bold {ACCENT}]{title}[/]", title_align="left",
        border_style=ACCENT, box=HEAVY, width=width, padding=(1, 2),
        subtitle=f"[{DIM}]{hint}[/]", subtitle_align="right",
    )


# --------------------------------------------------------------------------- #
# Actions
# --------------------------------------------------------------------------- #


def load_entries(orp: Orpheus) -> List[dict]:
    blends = orp.load_blends()
    entries: List[dict] = []
    for name in orp.get_local_playlists():
        entries.append(
            {"name": name, "is_blend": False, "tracks": orp._parse_m3u8_tracks(name)}
        )
    for name in blends:
        entries.append(
            {"name": name, "is_blend": True, "tracks": orp._parse_m3u8_tracks(name)}
        )
    return entries


def _refresh_entries(loop: _Loop, orp: Orpheus) -> None:
    loop.state.entries = load_entries(orp)
    loop.refresh()


def _entry_options(entries: List[dict]) -> List[Tuple[str, str]]:
    return [
        (("★ " if e["is_blend"] else "• ") + e["name"], e["name"]) for e in entries
    ]


def _run_sync(loop: _Loop, orp: Orpheus, targets: List[Tuple[str, str]]) -> None:
    """targets: ordered list of (title, playlistId) to sync."""
    p = loop.state.progress
    p.active = True
    p.title = "Syncing"
    p.verb = "downloading"
    p.unit_label = "Tracks"
    p.queue = [title for title, _ in targets]
    p.playlists_total = len(targets)
    p.playlists_done = 0
    failed = 0
    try:
        for title, pid in targets:
            p.current = title
            p.tracks_done = 0
            p.tracks_total = 0
            loop.refresh()

            try:
                playlist = orp.get_playlist_details(pid)
                p.tracks_total = len(playlist.get("tracks", []))
                loop.refresh()

                def on_progress(done: int, total: int) -> None:
                    p.tracks_done, p.tracks_total = done, total
                    loop.refresh()

                orp.download_playlist_tracks(playlist, on_progress=on_progress, quiet=True)
                orp.cleanup_missing_tracks_from_playlist(playlist)
                orp.create_m3u8_playlist_file(title)
            except Exception as e:
                failed += 1
                logger.exception(f"Error syncing playlist '{title}': {e}")

            p.playlists_done += 1
            loop.refresh()
        orp.cleanup_removed_playlists()
        if failed:
            loop.state.status = (
                f"Synced {len(targets) - failed}/{len(targets)} playlist(s) "
                f"({failed} failed — see Logs)."
            )
        else:
            loop.state.status = f"Synced {len(targets)} playlist(s)."
    except KeyboardInterrupt:
        loop.state.status = "Sync cancelled."
    finally:
        p.active = False
        # discard any keys typed during the (blocking) download so they don't
        # replay as a burst of menu navigation afterwards
        with contextlib.suppress(Exception):
            termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
        _refresh_entries(loop, orp)


def action_sync(loop: _Loop, orp: Orpheus) -> None:
    loop.state.status = "Loading upstream playlists…"
    loop.refresh()
    playlists = orp.get_playlists()
    options = [(p.get("title", "?"), p.get("playlistId")) for p in playlists]
    title_by_id = {p.get("playlistId"): p.get("title", "?") for p in playlists}
    selected = loop.select_many("Sync — pick playlists", options)
    if selected:
        _run_sync(loop, orp, [(title_by_id.get(pid, pid), pid) for pid in selected])


def action_full_sync(loop: _Loop, orp: Orpheus) -> None:
    if not loop.confirm("Sync ALL upstream playlists?"):
        return
    loop.state.status = "Loading upstream playlists…"
    loop.refresh()
    targets = [
        (p.get("title", "?"), p.get("playlistId"))
        for p in orp.get_playlists()
        if not orp.is_ignored_for_sync(p.get("title", ""))
    ]
    _run_sync(loop, orp, targets)


def action_blend(loop: _Loop, orp: Orpheus) -> None:
    local = orp.get_local_playlists()
    if len(local) < 2:
        loop.state.status = "Need at least two downloaded playlists to blend."
        loop.refresh()
        return
    name = loop.text_input("Name for the new blend:")
    if not name:
        return
    sources = loop.select_many("Blend — pick 2+ playlists", [(n, n) for n in local])
    if not sources or len(sources) < 2:
        loop.state.status = "Blend needs at least two playlists."
        loop.refresh()
        return
    orp.combine_local_playlists(name, sources)
    loop.state.status = f"Created blend '{name}'."
    _refresh_entries(loop, orp)


def action_update(loop: _Loop, orp: Orpheus) -> None:
    blends = orp.load_blends()
    if not blends:
        loop.state.status = "No blends to update."
        loop.refresh()
        return
    name = loop.select_one("Update — pick a blend", [(n, n) for n in blends])
    if not name:
        return
    orp.update_local_blend(name)
    loop.state.status = f"Updated blend '{name}'."
    _refresh_entries(loop, orp)


def action_remove(loop: _Loop, orp: Orpheus) -> None:
    entries = loop.state.entries
    if not entries:
        loop.state.status = "Nothing to remove."
        loop.refresh()
        return
    name = loop.select_one("Remove — pick a playlist/blend", _entry_options(entries))
    if not name:
        return
    if loop.confirm(f"Remove '{name}' (deletes its .m3u8 files)?"):
        orp.remove_playlist(name)
        loop.state.status = f"Removed '{name}'."
        _refresh_entries(loop, orp)


def action_remove_downloads(loop: _Loop, orp: Orpheus) -> None:
    entries = loop.state.entries
    if not entries:
        loop.state.status = "Nothing to remove."
        loop.refresh()
        return
    name = loop.select_one(
        "Remove downloads — pick a playlist/blend", _entry_options(entries)
    )
    if not name:
        return
    if loop.confirm(f"Delete downloaded audio AND playlist files for '{name}'?"):
        loop.state.status = f"Removing downloads for '{name}'…"
        loop.refresh()
        result = orp.remove_playlist_downloads(name)
        shared = (
            f" ({result['kept_shared']} kept — shared)"
            if result["kept_shared"]
            else ""
        )
        loop.state.status = (
            f"Removed '{name}': deleted {result['deleted']} download(s){shared}."
        )
        _refresh_entries(loop, orp)


def action_weekly_discovery(loop: _Loop, orp: Orpheus) -> None:
    loop.state.status = "Fetching weekly discovery from ListenBrainz…"
    loop.refresh()
    try:
        data = orp.get_listenbrainz_weekly_discovery()
    except Exception as e:  # network / API errors shouldn't kill the TUI
        loop.state.status = f"ListenBrainz fetch failed: {e}"
        loop.refresh()
        return
    if not data or not data["tracks"]:
        loop.state.status = "No weekly discovery playlist found on ListenBrainz."
        loop.refresh()
        return

    tracks = data["tracks"]
    lines = []
    for i, t in enumerate(tracks, 1):
        line = f"{i:>2}. {t['artist']} — {t['title']}"
        if t.get("album"):
            line += f"   ·  {t['album']}"
        lines.append(line)

    if data["is_current"]:
        badge = "✓ current week"
        note = "current week"
    else:
        badge = f"⚠ outdated (this week is {data['current_week']})"
        note = f"OUTDATED — newest is week of {data['week']}, this week is {data['current_week']}"

    loop.show_list(
        f"Weekly Discovery · week of {data['week']}  ·  {badge}",
        lines,
        subtitle=f"{len(tracks)} songs",
    )
    loop.state.status = f"Weekly discovery ({note}): {len(tracks)} songs."
    loop.refresh()

    target = orp.discovery_playlist_name
    if not loop.confirm(
        f"Overwrite YouTube Music '{target}' playlist with these {len(tracks)} songs?"
    ):
        return

    p = loop.state.progress
    p.active = True
    p.title = "Overwriting"
    p.verb = "resolving"
    p.unit_label = "Songs"
    p.queue = [target]
    p.playlists_total = 1
    p.playlists_done = 0
    p.current = target
    p.tracks_done = 0
    p.tracks_total = len(tracks)
    loop.refresh()
    try:
        def on_progress(done: int, total: int) -> None:
            p.tracks_done, p.tracks_total = done, total
            loop.refresh()

        resolved = orp.resolve_tracks_to_ytmusic(tracks, on_progress=on_progress)
        video_ids = [r["videoId"] for r in resolved if r.get("videoId")]

        p.verb = "overwriting"
        loop.refresh()
        result = orp.overwrite_ytmusic_playlist(target, video_ids)
        p.playlists_done = 1
        loop.refresh()

        missed = len(tracks) - len(video_ids)
        miss_note = f" ({missed} not found)" if missed else ""
        loop.state.status = (
            f"Overwrote '{result['playlist']}': removed {result['removed']}, "
            f"added {result['added']}{miss_note}."
        )
    except KeyboardInterrupt:
        loop.state.status = "Overwrite cancelled."
    except Exception as e:
        loop.state.status = f"Overwrite failed: {e}"
    finally:
        p.active = False
        # discard keys typed during the blocking resolve so they don't replay
        with contextlib.suppress(Exception):
            termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
        loop.refresh()


def _pick_mount_path(loop: _Loop, orp: Orpheus) -> Optional[Tuple[str, str]]:
    """Let the user choose a mounted /Volumes drive or enter a custom path.
    Returns (suggested_name, path) or None on cancel."""
    volumes = orp.list_mounted_volumes()
    options: List[Tuple[str, object]] = [
        (f"● {v['name']}   ({v['path']})", v) for v in volumes
    ]
    options.append(("✎ Enter custom destination path…", "__custom__"))
    choice = loop.select_one("Select mounted device / destination", options, width=76)
    if choice is None:
        return None
    if choice == "__custom__":
        custom = loop.text_input("Destination root path (e.g. /Volumes/FIIO_SD):")
        if not custom:
            return None
        expanded = os.path.expanduser(custom)
        return (os.path.basename(expanded.rstrip("/")) or "Device", expanded)
    return (choice["name"], choice["path"])


def _prompt_device_profile(
    loop: _Loop, orp: Orpheus, default_name: str, mount_path: str
) -> Optional[Tuple[str, Dict]]:
    """Interactively build and optionally save a device sync profile."""
    name = loop.text_input("Device / DAP name:", initial=default_name)
    if not name:
        return None
    music_dir = loop.text_input(
        "Audio subfolder on device (blank = root):", initial="Music", allow_empty=True
    )
    if music_dir is None:
        return None
    playlists_dir = loop.text_input(
        "Playlists subfolder on device (blank = skip .m3u8):",
        initial="Playlists",
        allow_empty=True,
    )
    if playlists_dir is None:
        return None
    audio_prefix = loop.text_input(
        "Audio path prefix inside device .m3u8 files:",
        initial=DEFAULT_DEVICE_AUDIO_PREFIX,
        allow_empty=True,
    )
    if audio_prefix is None:
        return None
    delete_removed = loop.confirm(
        f"Mirror mode for '{name}' (delete tracks/playlists removed from library)?"
    )
    profile = {
        "mount_path": mount_path,
        "music_dir": music_dir.strip().strip("/"),
        "playlists_dir": playlists_dir.strip().strip("/"),
        "audio_prefix": (audio_prefix or DEFAULT_DEVICE_AUDIO_PREFIX).strip().rstrip("/"),
        "delete_removed": delete_removed,
    }
    return name, profile


def _run_device_sync(
    loop: _Loop,
    orp: Orpheus,
    name: str,
    device: Dict,
    playlist_names: Optional[List[str]] = None,
) -> None:
    p = loop.state.progress
    p.active = True
    p.title = f"Device Sync · {name}"
    p.verb = "syncing"
    p.unit_label = "Files"
    p.queue = [f"{name} ({device['mount_path']})"]
    p.playlists_total = 1
    p.playlists_done = 0
    p.current = device["mount_path"]
    p.tracks_done = 0
    p.tracks_total = 0
    loop.refresh()
    try:
        def on_progress(done: int, total: int, fname: str) -> None:
            p.tracks_done, p.tracks_total = done, total
            p.current = f"{name} · {fname}"
            loop.refresh()

        res = orp.sync_to_device(
            device, playlist_names=playlist_names, on_progress=on_progress
        )
        p.playlists_done = 1
        loop.refresh()
        del_note = ""
        if res["deleted_audio"] or res["deleted_playlists"]:
            del_note = (
                f", deleted {res['deleted_audio']} audio / "
                f"{res['deleted_playlists']} playlists"
            )
        loop.state.status = (
            f"Synced '{name}': copied {res['copied']}, skipped {res['skipped']}, "
            f"{res['playlists']} playlists{del_note}."
        )
    except KeyboardInterrupt:
        loop.state.status = "Device sync cancelled."
    finally:
        p.active = False
        with contextlib.suppress(Exception):
            termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
        loop.refresh()


def _run_device_translate(loop: _Loop, orp: Orpheus, name: str, device: Dict) -> None:
    p = loop.state.progress
    p.active = True
    p.title = f"Translate Playlists · {name}"
    p.verb = "translating"
    p.unit_label = "Playlists"
    p.queue = [f"{name} ({device['mount_path']})"]
    p.playlists_total = 1
    p.playlists_done = 0
    p.current = device["mount_path"]
    p.tracks_done = 0
    p.tracks_total = 0
    loop.refresh()
    try:
        def on_progress(done: int, total: int, fname: str) -> None:
            p.tracks_done, p.tracks_total = done, total
            p.current = f"{name} · {fname}"
            loop.refresh()

        res = orp.translate_device_playlists(device, on_progress=on_progress)
        p.playlists_done = 1
        loop.refresh()
        del_note = (
            f", deleted {res['deleted_playlists']} stale"
            if res.get("deleted_playlists")
            else ""
        )
        loop.state.status = (
            f"Translated {res['playlists']} playlist(s) for '{name}' "
            f"(prefix: {res['audio_prefix']}{del_note})."
        )
    except KeyboardInterrupt:
        loop.state.status = "Playlist translation cancelled."
    finally:
        p.active = False
        with contextlib.suppress(Exception):
            termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
        loop.refresh()


def action_device_sync(loop: _Loop, orp: Orpheus) -> None:
    devices = orp.load_devices()
    options: List[Tuple[str, object]] = []
    for name, cfg in devices.items():
        mounted = os.path.isdir(os.path.expanduser(cfg["mount_path"]))
        badge = "✓ mounted" if mounted else "○ unmounted"
        options.append((f"{name}  [{badge}]  {cfg['mount_path']}", ("saved", name, cfg)))
    options.append(("+ Select mounted volume / custom path…", ("quick", None, None)))

    picked = loop.select_one("Send library to device / DAP", options, width=82)
    if picked is None:
        return
    kind, name, device = picked
    if kind == "quick":
        target = _pick_mount_path(loop, orp)
        if not target:
            return
        suggested_name, mount_path = target
        built = _prompt_device_profile(loop, orp, suggested_name, mount_path)
        if not built:
            return
        name, device = built
        if loop.confirm(f"Save '{name}' to device profiles for future syncs?"):
            orp.save_device(
                name,
                device["mount_path"],
                music_dir=device["music_dir"],
                playlists_dir=device["playlists_dir"],
                audio_prefix=device["audio_prefix"],
                delete_removed=device["delete_removed"],
            )

    if not os.path.isdir(orp._resolve_device_mount(device["mount_path"])):
        loop.state.status = f"Device '{name}' is not mounted: {device['mount_path']}"
        loop.refresh()
        return

    mode = loop.select_one(
        f"Action for '{name}'",
        [
            ("Sync audio + translated playlists", "sync"),
            ("Sync selected playlists only…", "sync_selected"),
            ("Translate playlists only (.m3u8)", "translate"),
        ],
        width=60,
    )
    if mode is None:
        return
    if mode == "translate":
        _run_device_translate(loop, orp, name, device)
        return

    selected_playlists: Optional[List[str]] = None
    if mode == "sync_selected":
        all_local = sorted(set(orp.get_local_playlists()) | set(orp.load_blends().keys()))
        picked_pls = loop.select_many(
            f"Select playlists to sync to '{name}'",
            [(pl, pl) for pl in all_local],
        )
        if not picked_pls:
            return
        selected_playlists = picked_pls

    mirror_note = " [MIRROR DELETE ON]" if device.get("delete_removed") else ""
    scope_note = (
        f" ({len(selected_playlists)} selected playlists)"
        if selected_playlists
        else ""
    )
    if not loop.confirm(f"Sync library{scope_note} to '{name}' ({device['mount_path']}){mirror_note}?"):
        return
    _run_device_sync(loop, orp, name, device, playlist_names=selected_playlists)


def _configure_env_paths(loop: _Loop, orp: Orpheus) -> None:
    while True:
        items = orp.get_config()
        options: List[Tuple[str, object]] = [
            (
                f"{item['key']:<24} [{item['source']:<7}]  {item['value']}",
                item,
            )
            for item in items
        ]
        chosen = loop.select_one("Configure paths & settings (.env)", options, width=88)
        if chosen is None:
            return
        new_val = loop.text_input(
            f"{chosen['key']} — {chosen['desc']}",
            initial=chosen["value"],
            width=80,
        )
        if new_val is None:
            continue
        orp.set_config_value(chosen["key"], new_val)
        loop.state.status = f"Saved {chosen['key']} = {new_val}"
        _refresh_entries(loop, orp)


def _configure_add_device(loop: _Loop, orp: Orpheus) -> None:
    target = _pick_mount_path(loop, orp)
    if not target:
        return
    suggested_name, mount_path = target
    built = _prompt_device_profile(loop, orp, suggested_name, mount_path)
    if not built:
        return
    name, profile = built
    orp.save_device(
        name,
        profile["mount_path"],
        music_dir=profile["music_dir"],
        playlists_dir=profile["playlists_dir"],
        audio_prefix=profile["audio_prefix"],
        delete_removed=profile["delete_removed"],
    )
    loop.state.status = f"Saved device '{name}' -> {profile['mount_path']}"
    loop.refresh()


def _configure_remove_device(loop: _Loop, orp: Orpheus) -> None:
    devices = orp.load_devices()
    if not devices:
        loop.state.status = "No saved devices to remove."
        loop.refresh()
        return
    options = [(f"{n}  ({d['mount_path']})", n) for n, d in devices.items()]
    name = loop.select_one("Remove device profile", options, width=76)
    if name and loop.confirm(f"Remove saved device '{name}'?"):
        orp.remove_device(name)
        loop.state.status = f"Removed device '{name}'."
        loop.refresh()


def _configure_view_summary(loop: _Loop, orp: Orpheus) -> None:
    lines = ["[Paths & Settings (.env)]"]
    for item in orp.get_config():
        lines.append(f"  {item['key']} = {item['value']}  ({item['source']})")
    lines.append("")
    lines.append("[Saved Devices / DAPs]")
    devices = orp.load_devices()
    if not devices:
        lines.append("  (none configured)")
    else:
        for name, cfg in devices.items():
            mounted = "mounted" if os.path.isdir(os.path.expanduser(cfg["mount_path"])) else "unmounted"
            lines.append(
                f"  {name} [{mounted}] -> {cfg['mount_path']} "
                f"(music: {cfg.get('music_dir') or '.'}, "
                f"playlists: {cfg.get('playlists_dir') or 'off'}, "
                f"prefix: {cfg.get('audio_prefix', '')})"
            )
    loop.show_list("Active Configuration", lines, subtitle=orp.env_path)


def action_configure(loop: _Loop, orp: Orpheus) -> None:
    while True:
        choice = loop.select_one(
            "Configure Orpheus",
            [
                ("Edit paths & settings (.env)", "env"),
                ("Add / edit device or DAP profile", "add_dev"),
                ("Remove device profile", "rm_dev"),
                ("View active config & devices", "view"),
            ],
            width=64,
        )
        if choice is None:
            return
        if choice == "env":
            _configure_env_paths(loop, orp)
        elif choice == "add_dev":
            _configure_add_device(loop, orp)
        elif choice == "rm_dev":
            _configure_remove_device(loop, orp)
        elif choice == "view":
            _configure_view_summary(loop, orp)


def action_deduplicate(loop: _Loop, orp: Orpheus) -> None:
    local = orp.get_local_playlists()
    if not local:
        loop.state.status = "No local playlists to deduplicate."
        loop.refresh()
        return

    options: List[Tuple[str, object]] = [
        ("★ All local playlists", "__all__"),
        *[(n, n) for n in local],
    ]
    choice = loop.select_one("Deduplicate playlist (local + YouTube Music)", options, width=72)
    if choice is None:
        return
    names = local if choice == "__all__" else [str(choice)]
    preview = orp.deduplicate_playlists(playlist_names=names, dry_run=True)
    tot_loc = preview["total_local_removed"]
    tot_up = preview["total_upstream_removed"]
    if tot_loc == 0 and tot_up == 0:
        loop.state.status = "No duplicate tracks found."
        loop.refresh()
        return

    label = "all playlists" if choice == "__all__" else f"'{choice}'"
    preview_lines: List[str] = []
    for item in preview.get("results", []):
        for grp in item.get("duplicate_groups", []):
            kept = grp.get("kept", {})
            k_art = f" — {kept['artist']}" if kept.get("artist") else ""
            k_dur = f" [{kept['duration']}]" if kept.get("duration") and kept["duration"] != "—" else ""
            preview_lines.append(
                f"[{item['playlist']}] KEEP: {kept.get('title', '?')}{k_art}{k_dur} ({kept.get('videoId', '')})"
            )
            for d in grp.get("duplicates", []):
                artist = f" — {d['artist']}" if d.get("artist") else ""
                dur = f" [{d['duration']}]" if d.get("duration") and d["duration"] != "—" else ""
                preview_lines.append(
                    f"    ↳ REMOVE: {d['title']}{artist}{dur} ({d['reason']} · {d['scope']} · {d['videoId']})"
                )
    if preview_lines:
        loop.show_list(
            f"Duplicate tracks in {label}",
            preview_lines,
            subtitle=f"{tot_up} upstream · {tot_loc} local duplicate(s)",
        )
    if not loop.confirm(
        f"Remove {tot_up} upstream and {tot_loc} local duplicate(s) from {label}?"
    ):
        return
    res = orp.deduplicate_playlists(playlist_names=names, dry_run=False)
    loop.state.status = (
        f"Deduplicated {res['playlists_processed']} playlist(s): "
        f"-{res['total_upstream_removed']} upstream, -{res['total_local_removed']} local."
    )
    _refresh_entries(loop, orp)


# --------------------------------------------------------------------------- #
# Menu + event loop
# --------------------------------------------------------------------------- #

MENU = [
    {"key": "s", "label": "Sync playlists", "desc": "pick which playlists to download", "action": action_sync},
    {"key": "S", "label": "Full sync", "desc": "download all upstream playlists", "action": action_full_sync},
    {"key": "w", "label": "Sync weekly discovery", "desc": "list ListenBrainz weekly exploration", "action": action_weekly_discovery},
    {"key": "b", "label": "Create blend", "desc": "mix downloaded playlists into one", "action": action_blend},
    {"key": "u", "label": "Update blend", "desc": "regenerate a blend from its sources", "action": action_update},
    {"key": "d", "label": "Sync to device / DAP", "desc": "send library & playlists to a DAP or folder", "action": action_device_sync},
    {"key": "D", "label": "Deduplicate", "desc": "remove duplicate tracks locally & upstream", "action": action_deduplicate},
    {"key": "x", "label": "Remove", "desc": "delete a playlist or blend locally", "action": action_remove},
    {"key": "X", "label": "Remove downloads", "desc": "delete a playlist's downloaded audio + files", "action": action_remove_downloads},
    {"key": "c", "label": "Configure", "desc": "edit paths, settings & device profiles", "action": action_configure},
    {"key": "q", "label": "Quit", "desc": "exit Orpheus", "action": None},
]


def run_menu_item(index: int, loop: _Loop, orp: Orpheus) -> None:
    item = MENU[index]
    if item["action"] is None:
        loop.state.running = False
        return
    try:
        item["action"](loop, orp)
    except Exception as e:
        logger.exception(f"Action '{item['label']}' failed: {e}")
        loop.state.overlay = None
        loop.state.progress.active = False
        loop.state.status = f"{item['label']} failed: {e}"
        loop.refresh()


def handle_key(key: str, loop: _Loop, orp: Orpheus) -> None:
    state = loop.state
    if key in ("q", "\x03"):
        state.running = False
    elif key in (K.DOWN, "j"):
        state.menu_sel = (state.menu_sel + 1) % len(MENU)
    elif key in (K.UP, "k"):
        state.menu_sel = (state.menu_sel - 1) % len(MENU)
    elif key == "g":
        state.menu_sel = 0
    elif key == "G":
        state.menu_sel = len(MENU) - 1
    elif key in (K.ENTER, "\r", "\n"):
        run_menu_item(state.menu_sel, loop, orp)
    elif key == "r":
        _refresh_entries(loop, orp)
        state.status = "Refreshed."
    else:
        for i, item in enumerate(MENU):
            if key == item["key"]:
                state.menu_sel = i
                run_menu_item(i, loop, orp)
                break


def run(orp: Orpheus) -> None:
    silence_console_logging()
    console = Console()
    state = AppState(entries=load_entries(orp))
    with raw_terminal() as fd, Live(console=console, screen=True,
                                    auto_refresh=False, redirect_stdout=False,
                                    redirect_stderr=False) as live:
        # splash screen — any key (except q) enters the dashboard
        live.update(Align.center(render_splash(), vertical="middle"), refresh=True)
        try:
            if read_key(fd) in ("q", "\x03"):
                return
        except KeyboardInterrupt:
            return

        loop = _Loop(live, console, state)
        # capture logs into the panel and redraw on each record (real-time)
        attach_log_capture(state.logs, loop.refresh)
        loop.refresh()
        while state.running:
            try:
                key = read_key(fd)
                handle_key(key, loop, orp)
            except KeyboardInterrupt:
                break
            if state.running:
                loop.refresh()


def preview_banner() -> None:
    """Print the startup banner to the terminal (no app, no auth) so you can
    see it in full color:  python -c 'import tui; tui.preview_banner()'
    """
    Console().print(render_splash())


def main() -> None:
    orp = Orpheus()
    run(orp)


if __name__ == "__main__":
    main()
