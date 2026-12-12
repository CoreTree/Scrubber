#!/usr/bin/env python3
"""
pdbtool - read rekordbox / DeviceSQL export.pdb and exportExt.pdb files
(CDJ / XDJ USB exports).

Library use:

    from pdbtool import PDB, ExtPDB, open_pdb

    db = PDB("export.pdb")                      # tracks, artists, playlists...
    for t in db.tracks:
        print(t.title, t.artist, t.bpm, t.key)

    ext = ExtPDB("exportExt.pdb")               # My Tag categories and tags
    for cat in ext.categories:
        print(cat.name, [t.name for t in ext.tags_in(cat)])

    links = ext.tag_links({t.id for t in db.tracks})   # which tracks have which tags

CLI:

    python pdbtool.py export.pdb info
    python pdbtool.py export.pdb tracks --sort bpm
    python pdbtool.py export.pdb search "skrillex"
    python pdbtool.py export.pdb show 34
    python pdbtool.py export.pdb playlists
    python pdbtool.py export.pdb tags                 # auto-finds exportExt.pdb beside it
    python pdbtool.py export.pdb tags --stale         # also show leftover/removed rows
    python pdbtool.py export.pdb tagged "Genre/Techno"
    python pdbtool.py exportExt.pdb tags --json       # works on the Ext file alone too
    python pdbtool.py export.pdb raw 3 --in ext -n 5  # hex dump rows of any table
    python pdbtool.py export.pdb export -f csv -o tracks.csv

This tool is READ-ONLY. The format is undocumented by Pioneer; the layout used
here comes from community reverse-engineering (Deep Symmetry's crate-digger
docs) plus verification against real exports.

File layout (little-endian): 4096-byte pages. Page 0 is the file header with one
pointer per table. Each table is a linked list of pages. Each page has a
0x28-byte header, a row heap growing up, and a row index growing down from the
end of the page (groups of 16 rows, 36 bytes per group, with a presence bitmask).
"""

from __future__ import annotations

import argparse
import csv
import itertools
import json
import os
import struct
import sys
from dataclasses import dataclass, field, asdict
from typing import Dict, Iterable, Iterator, List, Optional, Set, Tuple

PAGE_HEADER_SIZE = 0x28

TABLE_NAMES = {
    0: "tracks",
    1: "genres",
    2: "artists",
    3: "albums",
    4: "labels",
    5: "keys",
    6: "colors",
    7: "playlist_tree",
    8: "playlist_entries",
    9: "unknown_9",
    10: "unknown_10",
    11: "unknown_11",
    12: "unknown_12",
    13: "artwork",
    14: "unknown_14",
    15: "unknown_15",
    16: "columns",
    17: "history_playlists",
    18: "history_entries",
    19: "history",
}

# exportExt.pdb has its own, much smaller table set.
EXT_TABLE_NAMES = {
    3: "tags",
    4: "tag_tracks"
}

# Order of the 21 string-offset slots at the end of a track row's fixed block.
TRACK_STRING_SLOTS = [
    "isrc",
    "texter",
    "unk_str2",
    "unk_str3",
    "unk_str4",
    "message",
    "kuvo_public",
    "autoload_hot_cues",
    "unk_str5",
    "unk_str6",
    "date_added",
    "release_date",
    "mix_name",
    "unk_str7",
    "analyze_path",
    "analyze_date",
    "comment",
    "title",
    "unk_str8",
    "filename",
    "file_path",
]

TAG_ROW_SUBTYPE = 0x0680

class PDBError(Exception):
    pass

# --------------------------------------------------------------------------
# Data classes
# --------------------------------------------------------------------------

@dataclass
class Track:
    id: int
    title: str = ""
    artist: str = ""
    album: str = ""
    genre: str = ""
    key: str = ""
    label: str = ""
    color: str = ""
    bpm: float = 0.0
    duration: int = 0          # seconds
    year: int = 0
    bitrate: int = 0           # kbps
    sample_rate: int = 0
    sample_depth: int = 0
    file_size: int = 0
    track_number: int = 0
    disc_number: int = 0
    play_count: int = 0
    rating: int = 0            # 0-5 stars
    artist_id: int = 0
    album_id: int = 0
    genre_id: int = 0
    key_id: int = 0
    label_id: int = 0
    color_id: int = 0
    artwork_id: int = 0
    date_added: str = ""
    release_date: str = ""
    mix_name: str = ""
    comment: str = ""
    filename: str = ""
    file_path: str = ""
    analyze_path: str = ""
    analyze_date: str = ""

    @property
    def duration_str(self) -> str:
        return f"{self.duration // 60}:{self.duration % 60:02d}"


@dataclass
class Playlist:
    id: int
    name: str
    parent_id: int
    is_folder: bool
    sort_order: int
    track_ids: List[int] = field(default_factory=list)


@dataclass
class Tag:
    """A My Tag category or tag (one row of exportExt.pdb table 3).

    Categories (is_category=True) have parent_id == 0. A tag's parent_id is the
    `id` of its category. `id` is a unique 32-bit value (categories use small
    numbers 1..n, tags use large hash-like values). `position` is the display
    order within the parent.
    """
    id: int
    name: str
    parent_id: int
    position: int
    is_category: bool
    category: str = ""         # name of the owning category (tags only)
    stale: bool = False        # True if parsed from a deleted (leftover) row

    @property
    def full_name(self) -> str:
        return f"{self.category}/{self.name}" if self.category else self.name


@dataclass
class TagLinks:
    """Result of joining exportExt.pdb's tag_tracks table to tracks and tags."""
    status: str                # empty | ok | ambiguous | unrecognised
    pairs: List[Tuple[int, int]] = field(default_factory=list)  # (track_id, tag_id)
    layout: Optional[Tuple[int, int]] = None   # byte offsets of (track_id, tag_id) in a row
    row_count: int = 0


# --------------------------------------------------------------------------
# Shared low-level parser
# --------------------------------------------------------------------------

class _PDBBase:
    TABLE_NAMES: Dict[int, str] = {}

    def __init__(self, path: str):
        self.path = path
        with open(path, "rb") as f:
            self.data = f.read()
        if len(self.data) < 28:
            raise PDBError("File too small to be a PDB")

        (_zero, self.page_size, self.num_tables, self.next_unused_page,
         self.unknown, self.sequence, _gap) = struct.unpack_from("<7I", self.data, 0)

        if self.page_size not in (512, 1024, 2048, 4096, 8192) or self.num_tables > 64:
            raise PDBError(
                f"Header looks wrong (page_size={self.page_size}, "
                f"tables={self.num_tables}); is this a rekordbox .pdb file?"
            )

        self.num_pages = len(self.data) // self.page_size
        self.table_ptrs: Dict[int, Tuple[int, int, int]] = {}
        for i in range(self.num_tables):
            t, empty, first, last = struct.unpack_from("<4I", self.data, 28 + 16 * i)
            self.table_ptrs[t] = (empty, first, last)

    # ---- pages and rows ---------------------------------------------------

    def _page_header(self, page: int) -> dict:
        o = page * self.page_size
        if o + PAGE_HEADER_SIZE > len(self.data):
            raise PDBError(f"Page {page} is out of range")
        (_z, idx, typ, nxt) = struct.unpack_from("<4I", self.data, o)
        packed = int.from_bytes(self.data[o + 0x18:o + 0x1B], "little")
        return {
            "index": idx,
            "type": typ,
            "next": nxt,
            "num_rows": packed & 0x1FFF,
            "flags": self.data[o + 0x1B],
        }

    def table_pages(self, table_type: int) -> List[int]:
        """Page numbers of a table, following the next-page chain."""
        if table_type not in self.table_ptrs:
            return []
        _, first, last = self.table_ptrs[table_type]
        pages, seen, p = [], set(), first
        while p not in seen and p < self.num_pages:
            seen.add(p)
            pages.append(p)
            if p == last:
                break
            p = self._page_header(p)["next"]
        return pages

    def iter_rows(self, table_type: int, include_deleted: bool = False
                  ) -> Iterator[int]:
        """Yield absolute file offsets of each row in a table."""
        for p in self.table_pages(table_type):
            h = self._page_header(p)
            if h["flags"] & 0x40:        # index page, no row data
                continue
            if h["type"] != table_type:  # stale / reused page
                continue
            base = p * self.page_size
            for i in range(h["num_rows"]):
                g, r = divmod(i, 16)
                gend = base + self.page_size - 36 * g
                present_flags, = struct.unpack_from("<H", self.data, gend - 4)
                off, = struct.unpack_from("<H", self.data, gend - 4 - 2 * (r + 1))
                present = bool(present_flags >> r & 1)
                if present or include_deleted:
                    yield base + PAGE_HEADER_SIZE + off

    def read_string(self, o: int) -> str:
        """Decode a DeviceSQL string at absolute offset o."""
        b = self.data[o]
        if b & 1:                                   # short ASCII
            n = (b >> 1) - 1
            return self.data[o + 1:o + 1 + n].decode("latin-1")
        n, = struct.unpack_from("<H", self.data, o + 1)
        if b == 0x40:                               # long ASCII
            return self.data[o + 4:o + n].decode("latin-1")
        if b == 0x90:                               # long UTF-16LE
            return self.data[o + 4:o + n].decode("utf-16le", errors="replace")
        return ""

    def _u8(self, o): return self.data[o]
    def _u16(self, o): return struct.unpack_from("<H", self.data, o)[0]
    def _u32(self, o): return struct.unpack_from("<I", self.data, o)[0]

    def row_bytes(self, offset: int, length: int = 64) -> bytes:
        """Raw bytes starting at a row offset (clipped to its page)."""
        page_end = (offset // self.page_size + 1) * self.page_size
        return self.data[offset:min(offset + length, page_end)]

    # ---- diagnostics ------------------------------------------------------

    def table_summary(self) -> List[dict]:
        rows = []
        for t in sorted(self.table_ptrs):
            live = sum(1 for _ in self.iter_rows(t))
            total = sum(1 for _ in self.iter_rows(t, include_deleted=True))
            rows.append({
                "type": t,
                "name": self.TABLE_NAMES.get(t, f"unknown_{t}"),
                "pages": len(self.table_pages(t)),
                "live_rows": live,
                "deleted_rows": total - live,
            })
        return rows


# --------------------------------------------------------------------------
# export.pdb
# --------------------------------------------------------------------------

class PDB(_PDBBase):
    """The main library database (tracks, artists, albums, playlists...)."""
    TABLE_NAMES = TABLE_NAMES

    def __init__(self, path: str):
        super().__init__(path)
        self._build_lookups()
        self.tracks: List[Track] = self._load_tracks()
        self.playlists: List[Playlist] = self._load_playlists()

    def _name_near_far(self, o: int, near_ofs: int, far_ofs: int) -> str:
        """Artist/album rows store the name offset as u8 (near) or u16 (far)."""
        if self._u16(o) & 0x04:   # far variant (0x64 artists, 0x84 albums)
            return self.read_string(o + self._u16(o + far_ofs))
        return self.read_string(o + self._u8(o + near_ofs))

    def _build_lookups(self):
        d = self
        self.genres = {d._u32(o): d.read_string(o + 4) for o in d.iter_rows(1)}
        self.labels = {d._u32(o): d.read_string(o + 4) for o in d.iter_rows(4)}
        self.keys = {d._u32(o): d.read_string(o + 8) for o in d.iter_rows(5)}
        self.colors = {d._u16(o + 5): d.read_string(o + 8) for o in d.iter_rows(6)}
        self.artwork = {d._u32(o): d.read_string(o + 4) for o in d.iter_rows(13)}
        self.artists = {d._u32(o + 4): d._name_near_far(o, 9, 10)
                        for o in d.iter_rows(2)}
        self.albums = {}
        self.album_artist = {}
        for o in d.iter_rows(3):
            aid = d._u32(o + 12)
            self.albums[aid] = d._name_near_far(o, 21, 22)
            self.album_artist[aid] = d._u32(o + 8)

    def _load_tracks(self) -> List[Track]:
        out = []
        for o in self.iter_rows(0):
            f = struct.unpack_from("<HHIIIIIHHIIIIIIIIIIIIHHHHHHBBHH", self.data, o)
            (_sub, _shift, _mask, sample_rate, _composer, file_size, _u1, _u2, _u3,
             artwork_id, key_id, _orig_artist, label_id, _remixer, bitrate,
             track_no, tempo, genre_id, album_id, artist_id, track_id,
             disc, plays, year, depth, duration, _u4, color_id, rating,
             _u5, _u6) = f
            offs = struct.unpack_from("<21H", self.data, o + 0x5E)
            s = {k: self.read_string(o + v) for k, v in zip(TRACK_STRING_SLOTS, offs)}
            out.append(Track(
                id=track_id, title=s["title"],
                artist=self.artists.get(artist_id, ""),
                album=self.albums.get(album_id, ""),
                genre=self.genres.get(genre_id, ""),
                key=self.keys.get(key_id, ""),
                label=self.labels.get(label_id, ""),
                color=self.colors.get(color_id, ""),
                bpm=tempo / 100.0, duration=duration, year=year,
                bitrate=bitrate, sample_rate=sample_rate, sample_depth=depth,
                file_size=file_size, track_number=track_no, disc_number=disc,
                play_count=plays, rating=rating, artist_id=artist_id,
                album_id=album_id, genre_id=genre_id, key_id=key_id,
                label_id=label_id, color_id=color_id, artwork_id=artwork_id,
                date_added=s["date_added"], release_date=s["release_date"],
                mix_name=s["mix_name"], comment=s["comment"],
                filename=s["filename"], file_path=s["file_path"],
                analyze_path=s["analyze_path"], analyze_date=s["analyze_date"],
            ))
        return out

    def track_by_id(self, track_id: int) -> Optional[Track]:
        return next((t for t in self.tracks if t.id == track_id), None)

    # NOTE: playlist layouts follow the community docs; they could not be
    # checked against real rows if your export has no playlists.
    def _load_playlists(self) -> List[Playlist]:
        pls: Dict[int, Playlist] = {}
        for o in self.iter_rows(7):
            parent, _unk, sort, pid, is_folder = struct.unpack_from("<5I", self.data, o)
            pls[pid] = Playlist(pid, self.read_string(o + 0x14), parent,
                                bool(is_folder), sort)
        entries = []
        for o in self.iter_rows(8):
            idx, track_id, pid = struct.unpack_from("<3I", self.data, o)
            entries.append((pid, idx, track_id))
        for pid, _idx, tid in sorted(entries):
            if pid in pls:
                pls[pid].track_ids.append(tid)
        return sorted(pls.values(), key=lambda p: (p.parent_id, p.sort_order))

# --------------------------------------------------------------------------
# exportExt.pdb
# --------------------------------------------------------------------------

class ExtPDB(_PDBBase):
    """The extension database: rekordbox My Tag categories, tags, and
    (when tracks have been tagged) the track-to-tag links.

    Tag row layout (table 3, verified against a real export):
        0x00 u16  subtype (0x0680)
        0x02 u16  index_shift
        0x04 u32  unknown (0)
        0x08 u32  unknown (0)
        0x0C u32  parent_id   (0 for categories; a category's id for tags)
        0x10 u32  position    (display order within the parent, 0..n-1)
        0x14 u32  id          (unique; categories 1..n, tags hash-like)
        0x18 u32  flags       (byte at 0x1B == 1 marks a category)
        0x1C u8   unknown (3)
        0x1D u8   offset of name string (relative to row start)
        0x1E u8   offset of a second string (empty in every sample seen)
    """
    TABLE_NAMES = EXT_TABLE_NAMES

    def __init__(self, path: str):
        super().__init__(path)
        live = list(self.iter_rows(3))
        live_set = set(live)
        stale = [o for o in self.iter_rows(3, include_deleted=True)
                 if o not in live_set]
        self.skipped_rows = 0
        self._live = self._parse_tags(live, stale=False)
        self.stale_rows: List[Tag] = self._parse_tags(stale, stale=True)

        self.categories: List[Tag] = sorted(
            (t for t in self._live if t.is_category), key=lambda t: t.position)
        cat_by_id = {c.id: c for c in self.categories}
        cat_order = {c.id: i for i, c in enumerate(self.categories)}
        for t in self._live + self.stale_rows:
            if not t.is_category and t.parent_id in cat_by_id:
                t.category = cat_by_id[t.parent_id].name
        self.tags: List[Tag] = sorted(
            (t for t in self._live if not t.is_category),
            key=lambda t: (cat_order.get(t.parent_id, 1 << 30), t.position))
        self.tag_by_id: Dict[int, Tag] = {t.id: t for t in self.tags}

    def _parse_tags(self, offsets: Iterable[int], stale: bool) -> List[Tag]:
        out = []
        for o in offsets:
            try:
                sub = self._u16(o)
                if sub != TAG_ROW_SUBTYPE:
                    self.skipped_rows += 1
                    continue
                _u1, _u2, parent, pos, tid = struct.unpack_from("<5I", self.data, o + 4)
                is_cat = bool(self.data[o + 0x1B])
                name = self.read_string(o + self.data[o + 0x1D])
            except (struct.error, IndexError):
                self.skipped_rows += 1
                continue
            out.append(Tag(id=tid, name=name, parent_id=parent, position=pos,
                           is_category=is_cat, stale=stale))
        return out

    # ---- queries ----------------------------------------------------------

    def tags_in(self, category: Tag) -> List[Tag]:
        return [t for t in self.tags if t.parent_id == category.id]

    def find_tags(self, query: str) -> List[Tag]:
        """Case-insensitive match on tag name or 'Category/Tag'."""
        q = query.strip().lower()
        return [t for t in self.tags
                if t.name.lower() == q or t.full_name.lower() == q]

    def removed_tags(self) -> List[Tag]:
        """Stale rows whose id has no live counterpart: tags/categories that
        existed in an earlier export but have since been deleted."""
        live_ids = {t.id for t in self._live}
        seen, out = set(), []
        for t in self.stale_rows:
            if t.id not in live_ids and t.id not in seen:
                seen.add(t.id)
                out.append(t)
        return out

    # ---- track <-> tag links ---------------------------------------------
    # The tag_tracks table (type 4) is empty in exports where no track has a
    # My Tag. Its row layout is NOT confirmed, so instead of assuming one, we
    # look at the first six u32 words of each row and find which two word
    # positions hold (track id, tag id) by checking every row against the known
    # track ids and tag ids. A layout is only accepted if exactly one candidate
    # fits all rows.

    def _tag_track_words(self) -> List[Tuple[int, ...]]:
        rows = []
        for o in self.iter_rows(4):
            raw = self.row_bytes(o + 4, 24)
            if len(raw) == 24:
                rows.append(struct.unpack("<6I", raw))
        return rows

    def tag_links(self, track_ids: Optional[Set[int]] = None) -> TagLinks:
        rows = self._tag_track_words()
        if not rows:
            return TagLinks("empty")
        if not track_ids:
            return TagLinks("unrecognised", row_count=len(rows))
        tag_ids = set(self.tag_by_id)
        fits = []
        for ti, gi in itertools.permutations(range(6), 2):
            if all(r[ti] in track_ids and r[gi] in tag_ids for r in rows):
                fits.append((ti, gi))
        if not fits:
            return TagLinks("unrecognised", row_count=len(rows))
        # Tag ids are large hash-like values, so the tag column is only
        # accepted if it is unique. A small unrelated field (a constant 1 or 3)
        # can look like a valid track id, so when several track columns fit,
        # drop the ones that never change from row to row.
        if len({gi for _, gi in fits}) > 1:
            return TagLinks("ambiguous", row_count=len(rows))
        if len(fits) > 1 and len(rows) > 1:
            varying = [f for f in fits if len({r[f[0]] for r in rows}) > 1]
            if varying:
                fits = varying
        if len(fits) != 1:
            return TagLinks("ambiguous", row_count=len(rows))
        ti, gi = fits[0]
        return TagLinks("ok", [(r[ti], r[gi]) for r in rows],
                        (4 + 4 * ti, 4 + 4 * gi), len(rows))

    def summary(self) -> dict:
        return {
            "categories": len(self.categories),
            "tags": len(self.tags),
            "stale_rows": len(self.stale_rows),
            "removed_tags": len(self.removed_tags()),
            "tag_track_rows": len(self._tag_track_words()),
        }

def open_pdb(path: str):
    """Open a .pdb and return a PDB or ExtPDB depending on what it is."""
    probe = _PDBBase(path)
    if (os.path.basename(path).lower() == "exportext.pdb"
            or probe.num_tables <= 9):
        return ExtPDB(path)
    return PDB(path)

def find_ext_file(main_path: str) -> Optional[str]:
    """Look for exportExt.pdb beside the given file (case-insensitive)."""
    folder = os.path.dirname(os.path.abspath(main_path))
    try:
        for name in os.listdir(folder):
            if name.lower() == "exportext.pdb":
                cand = os.path.join(folder, name)
                if os.path.abspath(cand) != os.path.abspath(main_path):
                    return cand
    except OSError:
        pass
    return None

# --------------------------------------------------------------------------
# CLI helpers
# --------------------------------------------------------------------------

def _print_table(rows: List[List[str]], headers: List[str]):
    widths = [len(h) for h in headers]
    for r in rows:
        for i, c in enumerate(r):
            widths[i] = max(widths[i], len(c))
    print("  ".join(h.ljust(w) for h, w in zip(headers, widths)))
    print("  ".join("-" * w for w in widths))
    for r in rows:
        print("  ".join(c.ljust(w) for c, w in zip(r, widths)))

def _need_main(main, what: str) -> PDB:
    if not isinstance(main, PDB):
        sys.exit(f"error: '{what}' needs export.pdb (you gave an exportExt.pdb)")
    return main

def _links_and_map(main, ext):
    """Return (TagLinks or None, {track_id: [Tag, ...]})."""
    if not isinstance(main, PDB) or ext is None:
        return None, {}
    links = ext.tag_links({t.id for t in main.tracks})
    per_track: Dict[int, List[Tag]] = {}
    if links.status == "ok":
        for track_id, tag_id in links.pairs:
            per_track.setdefault(track_id, []).append(ext.tag_by_id[tag_id])
    return links, per_track

def _link_note(links: Optional[TagLinks]):
    if links is None:
        return
    if links.status == "empty":
        print("(No track has any My Tag applied: the tag_tracks table is empty.)")
    elif links.status in ("ambiguous", "unrecognised"):
        print(f"(Warning: {links.row_count} tag_tracks rows found, but their layout "
              f"could not be determined safely [{links.status}]. "
              f"Inspect them with: raw 4 --in ext)")

def _print_header(db: _PDBBase):
    print(f"File             : {os.path.basename(db.path)}")
    print(f"Page size        : {db.page_size}")
    print(f"Pages in file    : {db.num_pages}")
    print(f"Tables           : {db.num_tables}")
    print(f"Next unused page : {db.next_unused_page}")
    print(f"Sequence number  : {db.sequence}")

def _print_summary_table(db: _PDBBase):
    _print_table(
        [[str(s["type"]), s["name"], str(s["pages"]), str(s["live_rows"]),
          str(s["deleted_rows"])] for s in db.table_summary()],
        ["type", "name", "pages", "live", "deleted"],
    )


# ---- commands -------------------------------------------------------------

def cmd_info(main, ext, a):
    _print_header(main)
    if isinstance(main, PDB):
        print(f"Tracks           : {len(main.tracks)}")
        print(f"Artists / Albums : {len(main.artists)} / {len(main.albums)}")
        print(f"Playlists        : {len(main.playlists)}")
    else:
        s = main.summary()
        print(f"Tag categories   : {s['categories']}")
        print(f"Tags             : {s['tags']}")
    print()
    _print_summary_table(main)
    if isinstance(main, PDB) and ext is not None:
        print()
        print(f"--- {os.path.basename(ext.path)} (My Tags) ---")
        s = ext.summary()
        print(f"Categories: {s['categories']}   Tags: {s['tags']}   "
              f"Stale rows: {s['stale_rows']}   Track-tag links: {s['tag_track_rows']}")

def cmd_tracks(main, ext, a):
    db = _need_main(main, "tracks")
    _, per_track = _links_and_map(db, ext)
    ts = list(db.tracks)
    keyfn = {
        "id": lambda t: t.id, "title": lambda t: t.title.lower(),
        "artist": lambda t: t.artist.lower(), "bpm": lambda t: t.bpm,
        "key": lambda t: t.key, "year": lambda t: t.year,
        "duration": lambda t: t.duration, "added": lambda t: t.date_added,
        "plays": lambda t: t.play_count,
    }[a.sort]
    ts.sort(key=keyfn, reverse=a.reverse)
    if a.limit:
        ts = ts[:a.limit]
    headers = ["id", "title", "artist", "bpm", "key", "len", "genre"]
    rows = [[str(t.id), t.title[:40], t.artist[:28], f"{t.bpm:.1f}", t.key,
             t.duration_str, t.genre[:20]] for t in ts]
    if per_track:
        headers.append("tags")
        for r, t in zip(rows, ts):
            r.append(", ".join(x.name for x in per_track.get(t.id, [])))
    _print_table(rows, headers)
    print(f"\n{len(ts)} track(s)")

def cmd_search(main, ext, a):
    db = _need_main(main, "search")
    q = a.query.lower()
    hits = [t for t in db.tracks if any(
        q in (getattr(t, f) or "").lower()
        for f in ("title", "artist", "album", "genre", "comment", "filename", "label"))]
    _print_table(
        [[str(t.id), t.title[:40], t.artist[:28], t.album[:24], f"{t.bpm:.1f}", t.key]
         for t in hits],
        ["id", "title", "artist", "album", "bpm", "key"],
    )
    print(f"\n{len(hits)} match(es)")

def cmd_show(main, ext, a):
    db = _need_main(main, "show")
    t = db.track_by_id(a.id)
    if not t:
        sys.exit(f"No track with id {a.id}")
    for k, v in asdict(t).items():
        print(f"{k:>14} : {v}")
    print(f"{'duration_str':>14} : {t.duration_str}")
    _, per_track = _links_and_map(db, ext)
    if per_track.get(t.id):
        print(f"{'tags':>14} : " + ", ".join(x.full_name for x in per_track[t.id]))

def cmd_playlists(main, ext, a):
    db = _need_main(main, "playlists")
    if not db.playlists:
        print("No playlists in this export.")
        return
    by_parent: Dict[int, List[Playlist]] = {}
    for p in db.playlists:
        by_parent.setdefault(p.parent_id, []).append(p)

    def walk(pid, depth):
        for p in by_parent.get(pid, []):
            kind = "[folder]" if p.is_folder else f"({len(p.track_ids)} tracks)"
            print("  " * depth + f"- {p.name} {kind}")
            if not p.is_folder:
                for tid in p.track_ids:
                    t = db.track_by_id(tid)
                    label = f"{t.artist} - {t.title}" if t else f"<missing track {tid}>"
                    print("  " * (depth + 1) + f"· {label}")
            walk(p.id, depth + 1)
    walk(0, 0)


def cmd_tags(main, ext, a):
    if ext is None:
        sys.exit("error: no exportExt.pdb found beside the file; "
                 "pass one with --ext-file PATH")
    links, per_track = _links_and_map(main, ext)
    counts: Dict[int, int] = {}
    for tags in per_track.values():
        for t in tags:
            counts[t.id] = counts.get(t.id, 0) + 1
    have_counts = links is not None and links.status == "ok"

    if a.json:
        out = {
            "categories": [
                {"id": c.id, "name": c.name, "position": c.position,
                 "tags": [{"id": t.id, "name": t.name, "position": t.position,
                           **({"track_count": counts.get(t.id, 0)} if have_counts else {})}
                          for t in ext.tags_in(c)]}
                for c in ext.categories],
            "orphan_tags": [asdict(t) for t in ext.tags
                            if t.parent_id not in {c.id for c in ext.categories}],
        }
        if a.stale:
            out["stale_rows"] = len(ext.stale_rows)
            out["removed_tags"] = [asdict(t) for t in ext.removed_tags()]
        json.dump(out, sys.stdout, indent=2, ensure_ascii=False)
        print()
        return

    s = ext.summary()
    print(f"{os.path.basename(ext.path)}: {s['categories']} categories, "
          f"{s['tags']} tags")
    print()
    for c in ext.categories:
        kids = ext.tags_in(c)
        print(f"{c.name}  (category id {c.id}, "
              f"{len(kids)} tag{'s' if len(kids) != 1 else ''})")
        for t in kids:
            extra = f"  tracks: {counts.get(t.id, 0)}" if have_counts else ""
            print(f"  {t.position:>2}  {t.name:<22} id=0x{t.id:08x}{extra}")
        print()
    known = {c.id for c in ext.categories}
    orphans = [t for t in ext.tags if t.parent_id not in known]
    if orphans:
        print("Tags whose category is missing:")
        for t in orphans:
            print(f"  {t.name}  (parent id {t.parent_id}, id=0x{t.id:08x})")
        print()
    if a.stale:
        print(f"Stale (deleted, not yet overwritten) tag rows: {len(ext.stale_rows)}")
        removed = ext.removed_tags()
        if removed:
            print("Tags/categories that existed earlier but are gone now:")
            for t in removed:
                kind = "category" if t.is_category else "tag"
                print(f"  {kind}: {t.full_name}  (id 0x{t.id:08x})")
        else:
            print("Every stale row is an older copy of a tag that still exists "
                  "(nothing has been removed).")
        print()
    if ext.skipped_rows:
        print(f"(Skipped {ext.skipped_rows} rows with an unrecognised layout.)")
    _link_note(links if isinstance(main, PDB) else None)

def cmd_tagged(main, ext, a):
    db = _need_main(main, "tagged")
    if ext is None:
        sys.exit("error: no exportExt.pdb found beside the file; "
                 "pass one with --ext-file PATH")
    matches = ext.find_tags(a.tag)
    if not matches:
        names = ", ".join(t.full_name for t in ext.tags)
        sys.exit(f"No tag named '{a.tag}'. Known tags: {names}")
    if len(matches) > 1 and not any(m.full_name.lower() == a.tag.lower() for m in matches):
        print("Name is ambiguous; use Category/Tag. Matches: "
              + ", ".join(m.full_name for m in matches))
        return
    links, per_track = _links_and_map(db, ext)
    _link_note(links)
    if links is None or links.status != "ok":
        return
    ids = {m.id for m in matches}
    hits = sorted((t for t in db.tracks
                   if any(x.id in ids for x in per_track.get(t.id, []))),
                  key=lambda t: t.id)
    _print_table(
        [[str(t.id), t.title[:40], t.artist[:28], f"{t.bpm:.1f}", t.key] for t in hits],
        ["id", "title", "artist", "bpm", "key"],
    )
    print(f"\n{len(hits)} track(s) tagged {', '.join(m.full_name for m in matches)}")

def _hexdump(buf: bytes, base: int):
    for i in range(0, len(buf), 16):
        chunk = buf[i:i + 16]
        hx = " ".join(f"{b:02x}" for b in chunk)
        asc = "".join(chr(b) if 32 <= b < 127 else "." for b in chunk)
        print(f"    {base + i:08x}  {hx:<47}  |{asc}|")

def cmd_raw(main, ext, a):
    src = ext if a.which == "ext" else main
    if src is None:
        sys.exit("error: no exportExt.pdb available (use --ext-file PATH)")
    if a.table not in src.table_ptrs:
        sys.exit(f"error: table {a.table} not in {os.path.basename(src.path)}; "
                 f"available: {sorted(src.table_ptrs)}")
    live = set(src.iter_rows(a.table))
    n = 0
    for o in src.iter_rows(a.table, include_deleted=a.deleted):
        state = "live" if o in live else "DELETED"
        print(f"row @ 0x{o:08x}  [{state}]")
        _hexdump(src.row_bytes(o, a.bytes), o)
        n += 1
        if a.count and n >= a.count:
            break
    if n == 0:
        print("(no rows)")

def cmd_export(main, ext, a):
    db = _need_main(main, "export")
    links, per_track = _links_and_map(db, ext)
    rows = [asdict(t) for t in db.tracks]
    for r in rows:
        r["tags"] = [x.full_name for x in per_track.get(r["id"], [])]
    out = open(a.output, "w", newline="", encoding="utf-8") if a.output else sys.stdout
    try:
        if a.format == "json":
            payload = {"tracks": rows, "playlists": [asdict(p) for p in db.playlists]}
            if ext is not None:
                payload["tag_categories"] = [
                    {"name": c.name, "tags": [t.name for t in ext.tags_in(c)]}
                    for c in ext.categories]
            json.dump(payload, out, indent=2, ensure_ascii=False)
            out.write("\n")
        else:
            if not rows:
                sys.exit("No tracks to export")
            for r in rows:
                r["tags"] = "; ".join(r["tags"])
            w = csv.DictWriter(out, fieldnames=list(rows[0].keys()))
            w.writeheader()
            w.writerows(rows)
    finally:
        if a.output:
            out.close()
            print(f"Wrote {len(rows)} tracks to {a.output}", file=sys.stderr)

def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Read rekordbox export.pdb / exportExt.pdb files.")
    ap.add_argument("pdb", help="path to export.pdb (or exportExt.pdb)")
    ap.add_argument("--ext-file", metavar="PATH",
                    help="exportExt.pdb to use (default: look beside the main file)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("info", help="header and per-table row counts").set_defaults(fn=cmd_info)

    p = sub.add_parser("tracks", help="list tracks")
    p.add_argument("--sort", default="id",
                   choices=["id", "title", "artist", "bpm", "key", "year",
                            "duration", "added", "plays"])
    p.add_argument("--reverse", action="store_true")
    p.add_argument("--limit", type=int, default=0)
    p.set_defaults(fn=cmd_tracks)

    p = sub.add_parser("search", help="search title/artist/album/genre/comment/filename")
    p.add_argument("query")
    p.set_defaults(fn=cmd_search)

    p = sub.add_parser("show", help="show every field of one track")
    p.add_argument("id", type=int)
    p.set_defaults(fn=cmd_show)

    sub.add_parser("playlists", help="print playlist tree").set_defaults(fn=cmd_playlists)

    p = sub.add_parser("tags", help="My Tag categories and tags (from exportExt.pdb)")
    p.add_argument("--stale", action="store_true",
                   help="also report leftover rows and tags that were removed")
    p.add_argument("--json", action="store_true", help="machine-readable output")
    p.set_defaults(fn=cmd_tags)

    p = sub.add_parser("tagged", help="list tracks that carry a given tag")
    p.add_argument("tag", help="tag name, or Category/Tag")
    p.set_defaults(fn=cmd_tagged)

    p = sub.add_parser("raw", help="hex-dump the rows of any table")
    p.add_argument("table", type=int, help="table type number (see 'info')")
    p.add_argument("--in", dest="which", choices=["main", "ext"], default="main",
                   help="which file to read (default: the file you passed)")
    p.add_argument("-n", "--count", type=int, default=5, help="rows to show (0 = all)")
    p.add_argument("-b", "--bytes", type=int, default=64, help="bytes per row")
    p.add_argument("--deleted", action="store_true", help="include deleted rows")
    p.set_defaults(fn=cmd_raw)

    p = sub.add_parser("export", help="dump the library to CSV or JSON")
    p.add_argument("-f", "--format", choices=["csv", "json"], default="csv")
    p.add_argument("-o", "--output", help="output file (default: stdout)")
    p.set_defaults(fn=cmd_export)

    args = ap.parse_args(argv)
    try:
        main_db = open_pdb(args.pdb)
        ext = None
        if isinstance(main_db, ExtPDB):
            ext = main_db
        else:
            ext_path = args.ext_file or find_ext_file(args.pdb)
            if ext_path:
                ext = ExtPDB(ext_path)
    except (OSError, PDBError) as e:
        sys.exit(f"error: {e}")
    try:
        args.fn(main_db, ext, args)
    except BrokenPipeError:
        pass


if __name__ == "__main__":
    main()
