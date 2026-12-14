#!/usr/bin/env python3
"""
rblib - a neutral description of a rekordbox device library, shared by
pdbtool.py (export.pdb / exportExt.pdb) and onelibtool.py (exportLibrary.db).

    lib = Library.from_json("library.json")      # or build one in code
    lib.finalize()                                # validates, fills in missing ids
    ids = lib.resolve()                           # artist/album/genre/... id tables

Both writers call `finalize()` and `resolve()`, so a single library description
produces databases whose ids agree with each other (rekordbox uses one id space
across the PDB files and the OneLibrary database).

JSON layout (all keys optional except tracks[].id):
    {"format": "rblib/1",
     "properties": {"created_date": "2026-10-09", "device_name": "", ...},
     "tag_categories": [{"name": "Genre", "tags": [{"name": "Techno"}, ...]}, ...],
     "tracks": [{"id": 1, "title": "...", "artist": "...", "tags": ["Genre/Techno"], ...}],
     "playlists": [{"id": 1, "name": "Warmup", "parent_id": 0, "is_folder": false,
                    "track_ids": [1, 2]}],
     "history": [{"id": 1, "name": "HISTORY 001", "track_ids": [1, 2]}],
     "ids": {"artist": {"Name": 7}, "album": [{"name": "X", "artist": "", "id": 3}], ...}}

`ids` pins entity ids (used when a library was read from an existing export so
that ids survive a round trip); anything not pinned is numbered from 1 in order
of first appearance.
"""

from __future__ import annotations

import datetime
import json
import zlib
from dataclasses import dataclass, field, asdict, fields
from typing import Dict, List, Optional, Tuple

FILE_TYPE_CODES = {"MP3": 1, "M4A": 4, "FLAC": 5, "WAV": 11, "AIFF": 12}
FILE_TYPE_NAMES = {v: k for k, v in FILE_TYPE_CODES.items()}

DEFAULT_COLORS = ["Pink", "Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple"]

# rekordbox's stock My Tag layout (as found in a real export).
DEFAULT_TAGS = [
    ("Genre", ["Acid House", "Deep House", "Techno", "Nu Disco", "Electro House",
               "Bass Music", "Trap"]),
    ("Components", ["Synth", "Vocal", "Beat", "Sub Bass", "Percussion", "Piano", "Dark", "Upper"]),
    ("Situation", ["Main Floor", "Second Floor", "Lounge", "Mid Night", "Morning", "Build up",
                   "Peak Time", "Build down"]),
    ("Untitled Column", ["My Comment"]),
]


class LibraryError(Exception):
    pass


@dataclass
class LibTrack:
    id: int
    title: str = ""
    subtitle: str = ""            # "mix name"
    artist: str = ""
    remixer: str = ""
    original_artist: str = ""
    composer: str = ""
    lyricist: str = ""
    album: str = ""
    album_artist: str = ""
    genre: str = ""
    label: str = ""
    key: str = ""                 # e.g. "Dm", "Abm"
    color: str = ""               # one of DEFAULT_COLORS, or ""
    bpm: float = 0.0
    duration: int = 0             # seconds
    year: int = 0
    track_number: int = 0
    disc_number: int = 0
    rating: int = 0               # 0-5
    play_count: int = 0
    comment: str = ""
    isrc: str = ""
    release_date: str = ""
    date_created: str = ""        # shown as "date added" by players (PDB date_added)
    date_added: str = ""          # PDB analyze_date
    file_path: str = ""           # path on the drive, e.g. /Contents/Artist/Track.wav
    filename: str = ""
    file_size: int = 0
    file_type: str = "WAV"        # MP3 / M4A / FLAC / WAV / AIFF
    bitrate: int = 0
    bit_depth: int = 0
    sample_rate: int = 44100
    analyze_path: str = ""        # e.g. /PIONEER/USBANLZ/P00B/0000ABCD/ANLZ0000.DAT
    artwork_path: str = ""        # e.g. /PIONEER/Artwork/00001/a1.jpg
    master_db_id: int = 0
    master_content_id: int = 0
    content_link: int = 0x0C0700
    analysed_bits: int = 41
    hot_cue_autoload: bool = True
    kuvo_deliver: bool = False
    kuvo_comment: str = ""
    has_modified: int = 0
    cue_update_count: int = 0
    analysis_update_count: int = 0
    information_update_count: int = 0
    tags: List[str] = field(default_factory=list)   # "Category/Tag"

    @property
    def file_type_code(self) -> int:
        return FILE_TYPE_CODES.get(self.file_type.upper(), 0)


@dataclass
class LibPlaylist:
    id: int
    name: str
    parent_id: int = 0
    is_folder: bool = False
    sequence: int = 0
    track_ids: List[int] = field(default_factory=list)


@dataclass
class LibHistory:
    id: int
    name: str
    sequence: int = 0
    track_ids: List[int] = field(default_factory=list)


@dataclass
class TagDef:
    name: str
    id: int = 0
    position: int = -1


@dataclass
class TagCategory:
    name: str
    id: int = 0
    position: int = -1
    tags: List[TagDef] = field(default_factory=list)


@dataclass
class Resolved:
    """Entity id tables shared by every writer."""
    artists: Dict[str, int]
    albums: Dict[Tuple[str, str], int]       # (album name, album artist name) -> id
    genres: Dict[str, int]
    labels: Dict[str, int]
    keys: Dict[str, int]
    images: Dict[str, int]                   # artwork path -> id
    colors: Dict[str, int]
    tag_ids: Dict[str, int]                  # "Category/Tag" -> id
    tag_category_ids: Dict[str, int]


def _today() -> str:
    return datetime.date.today().isoformat()


class Library:
    def __init__(self):
        self.tracks: List[LibTrack] = []
        self.playlists: List[LibPlaylist] = []
        self.history: List[LibHistory] = []
        self.tag_categories: List[TagCategory] = []
        self.properties: dict = {}
        self.ids: dict = {}                  # pinned entity ids (see module docstring)

    # ---- construction -----------------------------------------------------
    @classmethod
    def new(cls, default_tags: bool = True) -> "Library":
        lib = cls()
        if default_tags:
            lib.tag_categories = [TagCategory(n, tags=[TagDef(t) for t in ts])
                                  for n, ts in DEFAULT_TAGS]
        return lib

    @classmethod
    def from_dict(cls, d: dict) -> "Library":
        lib = cls()
        known = {f.name for f in fields(LibTrack)}
        for t in d.get("tracks", []):
            extra = set(t) - known
            if extra:
                raise LibraryError(f"unknown track field(s): {sorted(extra)}")
            lib.tracks.append(LibTrack(**t))
        lib.playlists = [LibPlaylist(**p) for p in d.get("playlists", [])]
        lib.history = [LibHistory(**h) for h in d.get("history", [])]
        lib.tag_categories = [
            TagCategory(c["name"], c.get("id", 0), c.get("position", -1),
                        [TagDef(**t) if isinstance(t, dict) else TagDef(t) for t in c.get("tags", [])])
            for c in d.get("tag_categories", [])]
        lib.properties = dict(d.get("properties", {}))
        lib.ids = dict(d.get("ids", {}))
        return lib

    @classmethod
    def from_json(cls, path: str) -> "Library":
        with open(path, encoding="utf-8") as f:
            return cls.from_dict(json.load(f))

    def to_dict(self) -> dict:
        return {
            "format": "rblib/1",
            "properties": self.properties,
            "tag_categories": [asdict(c) for c in self.tag_categories],
            "tracks": [asdict(t) for t in self.tracks],
            "playlists": [asdict(p) for p in self.playlists],
            "history": [asdict(h) for h in self.history],
            "ids": self.ids,
        }

    def to_json(self, path: str):
        with open(path, "w", encoding="utf-8") as f:
            json.dump(self.to_dict(), f, indent=1, ensure_ascii=False)
            f.write("\n")

    # ---- validation / defaults -------------------------------------------
    def finalize(self) -> "Library":
        """Validate and fill in everything the writers need. Safe to call twice."""
        seen = set()
        for t in self.tracks:
            if not isinstance(t.id, int) or t.id <= 0:
                raise LibraryError(f"track ids must be positive integers (got {t.id!r})")
            if t.id in seen:
                raise LibraryError(f"duplicate track id {t.id}")
            seen.add(t.id)
            if t.file_type.upper() not in FILE_TYPE_CODES:
                raise LibraryError(f"track {t.id}: unknown file_type {t.file_type!r} "
                                   f"(use one of {sorted(FILE_TYPE_CODES)})")
            if t.color and t.color not in DEFAULT_COLORS:
                raise LibraryError(f"track {t.id}: unknown color {t.color!r} "
                                   f"(use one of {DEFAULT_COLORS})")
            if not 0 <= t.rating <= 5:
                raise LibraryError(f"track {t.id}: rating must be 0-5")
            if not t.filename and t.file_path:
                t.filename = t.file_path.rsplit("/", 1)[-1]
            t.tags = sorted(dict.fromkeys(t.tags))        # a track's tags are a set
        self.tracks.sort(key=lambda t: t.id)

        p = self.properties
        p.setdefault("created_date", _today())
        p.setdefault("device_name", "")
        p.setdefault("db_version", "1000")
        p.setdefault("app_name", "rekordbox")
        p.setdefault("app_version", "70300")
        p.setdefault("background_color_type", 0)
        for t in self.tracks:
            t.date_created = t.date_created or p["created_date"]
            t.date_added = t.date_added or p["created_date"]

        self._finalize_tags()
        pl_ids = set()
        for pl in self.playlists:
            if pl.id in pl_ids:
                raise LibraryError(f"duplicate playlist id {pl.id}")
            pl_ids.add(pl.id)
            for tid in pl.track_ids:
                if tid not in seen:
                    raise LibraryError(f"playlist {pl.name!r} references unknown track {tid}")
        for pl in self.playlists:
            if pl.parent_id and pl.parent_id not in pl_ids:
                raise LibraryError(f"playlist {pl.name!r}: unknown parent {pl.parent_id}")
        for h in self.history:
            for tid in h.track_ids:
                if tid not in seen:
                    raise LibraryError(f"history {h.name!r} references unknown track {tid}")
        if not p.get("my_tag_master_id"):
            p["my_tag_master_id"] = zlib.crc32(
                f"mytag|{p['created_date']}|{len(self.tracks)}".encode()) | 0x80000000
        return self

    def _finalize_tags(self):
        cats = {c.name: c for c in self.tag_categories}
        for t in self.tracks:
            for full in t.tags:
                if "/" not in full:
                    raise LibraryError(f"track {t.id}: tag {full!r} must look like 'Category/Tag'")
                cname, tname = full.split("/", 1)
                c = cats.get(cname)
                if c is None:
                    c = TagCategory(cname)
                    self.tag_categories.append(c)
                    cats[cname] = c
                if tname not in {x.name for x in c.tags}:
                    c.tags.append(TagDef(tname))
        used_cat = {c.id for c in self.tag_categories if c.id}
        for i, c in enumerate(self.tag_categories):
            if c.position < 0:
                c.position = i
            if not c.id:
                c.id = next(n for n in range(1, 10000) if n not in used_cat)
                used_cat.add(c.id)
        used_tag = {t.id for c in self.tag_categories for t in c.tags if t.id}
        for c in self.tag_categories:
            for i, t in enumerate(c.tags):
                if t.position < 0:
                    t.position = i
                if not t.id:
                    n = zlib.crc32(f"{c.name}/{t.name}".encode()) | 0x10000000
                    while n in used_tag:
                        n = (n + 1) & 0xFFFFFFFF or 1
                    t.id = n
                    used_tag.add(n)
        self.tag_categories.sort(key=lambda c: c.position)

    # ---- id resolution ----------------------------------------------------
    def resolve(self) -> Resolved:
        pin = self.ids

        def assign(names, pinned: Dict[str, int]) -> Dict[str, int]:
            out = {n: int(pinned[n]) for n in names if n in pinned}
            nxt = max(list(out.values()) + [0]) + 1
            used = set(out.values())
            for n in names:
                if n and n not in out:
                    while nxt in used:
                        nxt += 1
                    out[n] = nxt
                    used.add(nxt)
            return {k: v for k, v in out.items() if k}

        def first_seen(getters) -> List[str]:
            seen: List[str] = []
            for t in self.tracks:
                for g in getters:
                    v = getattr(t, g)
                    if v and v not in seen:
                        seen.append(v)
            return seen
        artist_names = first_seen(["artist", "remixer", "original_artist", "composer",
                                   "lyricist", "album_artist"])
        artists = assign(artist_names, pin.get("artist", {}))
        genres = assign(first_seen(["genre"]), pin.get("genre", {}))
        labels = assign(first_seen(["label"]), pin.get("label", {}))
        keys = assign(first_seen(["key"]), pin.get("key", {}))
        images = assign(first_seen(["artwork_path"]), pin.get("image", {}))

        pinned_alb = {(a["name"], a.get("artist", "")): int(a["id"]) for a in pin.get("album", [])}
        albums = dict(pinned_alb)
        used = set(albums.values())
        nxt = max(list(used) + [0]) + 1
        for t in self.tracks:
            k = (t.album, t.album_artist)
            if t.album and k not in albums:
                while nxt in used:
                    nxt += 1
                albums[k] = nxt
                used.add(nxt)
        albums = {k: v for k, v in albums.items() if k[0]}
        colors = {n: i + 1 for i, n in enumerate(DEFAULT_COLORS)}
        tag_ids = {f"{c.name}/{t.name}": t.id for c in self.tag_categories for t in c.tags}
        cat_ids = {c.name: c.id for c in self.tag_categories}
        return Resolved(artists, albums, genres, labels, keys, images, colors, tag_ids, cat_ids)

    # ---- helpers ----------------------------------------------------------
    def pin_ids(self, res: Resolved):
        """Record a Resolved table as the pinned ids (used by readers)."""
        self.ids = {
            "artist": res.artists, "genre": res.genres, "label": res.labels, "key": res.keys,
            "image": res.images,
            "album": [{"name": n, "artist": a, "id": i} for (n, a), i in res.albums.items()],
        }


# --------------------------------------------------------------------------
# Editing: shared by pdbtool.py and onelibtool.py
# --------------------------------------------------------------------------
# Both tools read their database into a Library, call apply_edit(), and write a
# NEW database. Nothing is ever edited in place; see each tool's --in-place flag.

import os
import typing

_EXT_TYPES = {".mp3": "MP3", ".wav": "WAV", ".flac": "FLAC", ".m4a": "M4A", ".aac": "M4A",
              ".mp4": "M4A", ".aif": "AIFF", ".aiff": "AIFF"}

EDIT_COMMANDS = ("add-track", "remove-track", "set", "tag", "untag", "playlist-add",
                 "playlist-remove", "playlist-delete", "folder-add")


def auto_analyze_path(track_id: int) -> str:
    """A unique, well-formed analysis path for a new track (pair it with `anlztool.py new`)."""
    return f"/PIONEER/USBANLZ/P{track_id % 0x1000:03X}/{track_id:08X}/ANLZ0000.DAT"


def _coerce(name: str, raw: str):
    hints = typing.get_type_hints(LibTrack)
    if name not in hints:
        raise LibraryError(f"unknown track field {name!r}; fields: {', '.join(sorted(hints))}")
    if name == "id":
        raise LibraryError("a track's id cannot be changed")
    if name == "tags":
        return [x.strip() for x in raw.split(",") if x.strip()]
    t = hints[name]
    if t is bool:
        return raw.strip().lower() in ("1", "true", "yes", "on")
    if t is int:
        return int(raw, 0)
    if t is float:
        return float(raw)
    return raw


def _track(lib: Library, tid: int) -> LibTrack:
    for t in lib.tracks:
        if t.id == tid:
            return t
    raise LibraryError(f"no track with id {tid}")


def _playlist(lib: Library, name: str, parent_id: int = 0) -> Optional[LibPlaylist]:
    return next((p for p in lib.playlists if p.name == name and p.parent_id == parent_id), None)


def _parent_id(lib: Library, parent: Optional[str]) -> int:
    if not parent:
        return 0
    f = next((p for p in lib.playlists if p.name == parent and p.is_folder), None)
    if f is None:
        raise LibraryError(f"no folder named {parent!r} (create it with folder-add)")
    return f.id


def _new_playlist(lib: Library, name: str, parent_id: int, is_folder: bool) -> LibPlaylist:
    nid = max([p.id for p in lib.playlists] + [0]) + 1
    seq = sum(1 for p in lib.playlists if p.parent_id == parent_id)
    pl = LibPlaylist(nid, name, parent_id, is_folder, seq, [])
    lib.playlists.append(pl)
    return pl


def _wav_info(path: str) -> dict:
    import wave
    try:
        with wave.open(path, "rb") as w:
            sr, ch, sw, nf = w.getframerate(), w.getnchannels(), w.getsampwidth(), w.getnframes()
        return {"duration": int(round(nf / sr)), "sample_rate": sr, "bit_depth": sw * 8,
                "bitrate": int(sr * sw * 8 * ch / 1000)}
    except Exception:
        return {}


def apply_edit(lib: Library, a) -> str:
    """Apply one edit subcommand (an argparse namespace) to `lib`; return a summary line."""
    c = a.cmd
    if c == "add-track":
        tid = a.id or max([t.id for t in lib.tracks] + [0]) + 1
        if any(t.id == tid for t in lib.tracks):
            raise LibraryError(f"track id {tid} already exists")
        ext = os.path.splitext(a.file_path)[1].lower()
        t = LibTrack(id=tid, file_path=a.file_path, filename=a.file_path.rsplit("/", 1)[-1],
                     title=os.path.splitext(a.file_path.rsplit("/", 1)[-1])[0],
                     file_type=_EXT_TYPES.get(ext, "MP3"), analyze_path=auto_analyze_path(tid))
        if a.from_file:
            if not os.path.isfile(a.from_file):
                raise LibraryError(f"--from-file: {a.from_file} not found")
            t.file_size = os.path.getsize(a.from_file)
            for k, v in _wav_info(a.from_file).items():
                setattr(t, k, v)
        for flag, attr in (("title", "title"), ("artist", "artist"), ("album", "album"),
                           ("genre", "genre"), ("musical_key", "key"), ("bpm", "bpm"),
                           ("duration", "duration")):
            v = getattr(a, flag)
            if v is not None:
                setattr(t, attr, v)
        t.tags = list(a.tag or [])
        for kv in a.set or []:
            k, _, v = kv.partition("=")
            setattr(t, k, _coerce(k, v))
        lib.tracks.append(t)
        return f"added track {tid}: {t.title!r} ({t.file_type}, analysis path {t.analyze_path})"
    if c == "remove-track":
        gone = {_track(lib, i).id for i in a.ids}
        lib.tracks = [t for t in lib.tracks if t.id not in gone]
        for pl in lib.playlists:
            pl.track_ids = [i for i in pl.track_ids if i not in gone]
        for h in lib.history:
            h.track_ids = [i for i in h.track_ids if i not in gone]
        return f"removed {len(gone)} track(s) (and their playlist/history entries)"
    if c == "set":
        t = _track(lib, a.id)
        for kv in a.assignments:
            k, sep, v = kv.partition("=")
            if not sep:
                raise LibraryError(f"expected FIELD=VALUE, got {kv!r}")
            setattr(t, k, _coerce(k, v))
        return f"updated track {t.id}: {', '.join(kv.split('=')[0] for kv in a.assignments)}"
    if c in ("tag", "untag"):
        n = 0
        for tid in a.ids:
            t = _track(lib, tid)
            for full in a.tag:
                if c == "tag" and full not in t.tags:
                    t.tags.append(full)
                    n += 1
                if c == "untag" and full in t.tags:
                    t.tags.remove(full)
                    n += 1
        return f"{'added' if c == 'tag' else 'removed'} {n} tag assignment(s)"
    if c == "folder-add":
        parent = _parent_id(lib, a.parent)
        if _playlist(lib, a.name, parent):
            raise LibraryError(f"{a.name!r} already exists there")
        _new_playlist(lib, a.name, parent, True)
        return f"created folder {a.name!r}"
    if c == "playlist-add":
        parent = _parent_id(lib, a.parent)
        pl = _playlist(lib, a.name, parent)
        created = pl is None
        if created:
            pl = _new_playlist(lib, a.name, parent, False)
        elif pl.is_folder:
            raise LibraryError(f"{a.name!r} is a folder")
        for tid in a.ids:
            _track(lib, tid)
            pl.track_ids.append(tid)
        return f"{'created playlist ' + repr(a.name) + ' and a' if created else 'a'}dded {len(a.ids)} track(s)"
    if c in ("playlist-remove", "playlist-delete"):
        pl = _playlist(lib, a.name, _parent_id(lib, a.parent))
        if pl is None or pl.is_folder:
            raise LibraryError(f"no playlist named {a.name!r}")
        if c == "playlist-delete":
            lib.playlists.remove(pl)
            return f"deleted playlist {a.name!r}"
        pl.track_ids = [i for i in pl.track_ids if i not in set(a.ids)]
        return f"removed {len(a.ids)} track(s) from {a.name!r}"
    raise LibraryError(f"unknown edit command {c}")


def add_edit_parsers(sub, output_help: str):
    """Register the edit subcommands on an argparse subparsers object."""
    def common(p):
        p.add_argument("-o", "--output", help=output_help)
        p.add_argument("--in-place", action="store_true",
                       help="replace the input (a .bak copy of the original is kept)")
        p.set_defaults(is_edit=True)
        return p
    p = common(sub.add_parser("add-track", help="add a track"))
    p.add_argument("file_path", help="path on the drive, e.g. /Contents/Artist/Track.mp3")
    p.add_argument("--id", type=int, help="track id (default: next free)")
    p.add_argument("--title"); p.add_argument("--artist"); p.add_argument("--album")
    p.add_argument("--genre")
    p.add_argument("--musical-key", dest="musical_key", help="e.g. Am, Dbm")
    p.add_argument("--bpm", type=float); p.add_argument("--duration", type=int, help="seconds")
    p.add_argument("--tag", action="append", metavar="CATEGORY/TAG")
    p.add_argument("--from-file", metavar="LOCAL_FILE",
                   help="read file size (and, for WAV, duration/sample rate/bit depth) from a local file")
    p.add_argument("--set", action="append", metavar="FIELD=VALUE",
                   help="set any track field (repeatable)")
    p = common(sub.add_parser("remove-track", help="remove tracks (and their playlist entries)"))
    p.add_argument("ids", type=int, nargs="+")
    p = common(sub.add_parser("set", help="change fields of one track"))
    p.add_argument("id", type=int); p.add_argument("assignments", nargs="+", metavar="FIELD=VALUE")
    for name, h in (("tag", "apply My Tags to tracks"), ("untag", "remove My Tags from tracks")):
        p = common(sub.add_parser(name, help=h))
        p.add_argument("ids", type=int, nargs="+")
        p.add_argument("--tag", action="append", required=True, metavar="CATEGORY/TAG")
    p = common(sub.add_parser("folder-add", help="create a playlist folder"))
    p.add_argument("name"); p.add_argument("--parent", help="parent folder name")
    p = common(sub.add_parser("playlist-add", help="add tracks to a playlist (created if missing)"))
    p.add_argument("name"); p.add_argument("ids", type=int, nargs="+")
    p.add_argument("--parent", help="folder to create/find the playlist in")
    p = common(sub.add_parser("playlist-remove", help="remove tracks from a playlist"))
    p.add_argument("name"); p.add_argument("ids", type=int, nargs="+"); p.add_argument("--parent")
    p = common(sub.add_parser("playlist-delete", help="delete a playlist"))
    p.add_argument("name"); p.add_argument("--parent")


# --------------------------------------------------------------------------
# CLI:  python rblib.py template | validate LIB.json | build LIB.json -o OUTDIR
# --------------------------------------------------------------------------

def example_library() -> Library:
    lib = Library.new()
    lib.tracks = [
        LibTrack(id=1, title="Example Track One", subtitle="Original Mix", artist="Example Artist",
                 album="Example Album", genre="Techno", key="Am", bpm=128.0, duration=240,
                 year=2026, file_path="/Contents/Example Artist/Example Album/Track One.wav",
                 file_type="WAV", file_size=42336044, bitrate=1411, bit_depth=16,
                 sample_rate=44100,
                 analyze_path="/PIONEER/USBANLZ/P000/00000001/ANLZ0000.DAT",
                 tags=["Genre/Techno", "Situation/Peak Time"]),
        LibTrack(id=2, title="Example Track Two", artist="Example Artist", album="Example Album",
                 genre="Deep House", key="Fm", bpm=122.0, duration=300, year=2026, rating=4,
                 file_path="/Contents/Example Artist/Example Album/Track Two.mp3",
                 file_type="MP3", file_size=12000000, bitrate=320, sample_rate=44100,
                 analyze_path="/PIONEER/USBANLZ/P000/00000002/ANLZ0000.DAT",
                 tags=["Genre/Deep House"]),
    ]
    lib.playlists = [LibPlaylist(1, "Warm-up", 0, False, 0, [1, 2])]
    lib.history = [LibHistory(1, "HISTORY 001", 1, [1, 2])]
    return lib.finalize()


def main(argv=None):
    import argparse
    import os
    import sys
    ap = argparse.ArgumentParser(description="Neutral library description for rekordbox exports.")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("template", help="print an example library JSON")
    p = sub.add_parser("validate", help="check a library JSON")
    p.add_argument("library")
    p = sub.add_parser("build", help="write export.pdb, exportExt.pdb and exportLibrary.db")
    p.add_argument("library")
    p.add_argument("-o", "--output", required=True, help="output directory")
    p.add_argument("--key", help="OneLibrary key (default: ONELIB_KEY / pyrekordbox)")
    p.add_argument("--force", action="store_true")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "template":
            print(json.dumps(example_library().to_dict(), indent=1, ensure_ascii=False))
            return
        lib = Library.from_json(a.library).finalize()
        if a.cmd == "validate":
            print(f"OK: {len(lib.tracks)} tracks, {len(lib.playlists)} playlists, "
                  f"{len(lib.history)} history sessions, "
                  f"{sum(len(c.tags) for c in lib.tag_categories)} tags in "
                  f"{len(lib.tag_categories)} categories")
            return
        import onelibtool
        import pdbtool
        os.makedirs(a.output, exist_ok=True)
        for name, fn in (("export.pdb", pdbtool.build_export_pdb),
                         ("exportExt.pdb", pdbtool.build_export_ext_pdb)):
            dest = os.path.join(a.output, name)
            if os.path.exists(dest) and not a.force:
                sys.exit(f"error: {dest} exists (use --force)")
            with open(dest, "wb") as f:
                f.write(fn(lib))
            print(f"wrote {dest}")
        dest = os.path.join(a.output, "exportLibrary.db")
        if a.force and os.path.exists(dest):
            os.remove(dest)
        onelibtool.build_onelib(lib, dest, a.key)
        print(f"wrote {dest}")
    except (LibraryError, OSError, ValueError) as e:
        sys.exit(f"error: {e}")
    except Exception as e:  # OneLibError / PDBError without importing them at module level
        if type(e).__name__ in ("OneLibError", "PDBError"):
            sys.exit(f"error: {e}")
        raise


if __name__ == "__main__":
    main()
