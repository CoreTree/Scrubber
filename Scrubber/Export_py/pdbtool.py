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
    python pdbtool.py export.pdb library -o library.json   # read -> neutral JSON
    python pdbtool.py build library.json -o out/           # JSON -> export.pdb + exportExt.pdb (no input db needed)
    python pdbtool.py new -o out/                          # empty library
    python pdbtool.py export.pdb add-track /Contents/A/B.mp3 --title "B" --artist A --bpm 128 -o out/
    python pdbtool.py export.pdb tag 1 2 --tag "Genre/Techno" --in-place   # keeps export.pdb.bak
    # also: remove-track, set ID FIELD=VALUE, untag, folder-add, playlist-add/-remove/-delete

Reading never modifies anything. Writing (`build`, build_export_pdb) only ever creates
NEW files from an rblib.Library; it cannot edit an existing .pdb in place.

The format is undocumented by Pioneer; the layout used here comes from community
reverse-engineering (Deep Symmetry's crate-digger docs) plus verification against
real exports. Writer status: output parses cleanly with the Deep Symmetry (Kaitai)
reference parser, whole pages of rekordbox-written tables are reproduced
byte-for-byte, and files round-trip losslessly through this tool, but NO CDJ/XDJ
HAS TESTED THEM. Table 11/12 = play history, 19 = a one-row properties table
(contents count, date, db version, device name); 17/18 are constant config tables
copied from a real export.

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
import shutil
import struct
import sys
from dataclasses import dataclass, field, asdict
from typing import Dict, Iterable, Iterator, List, Optional, Set, Tuple

PAGE_HEADER_SIZE = 0x28

TABLE_NAMES = {
    0: "tracks", 1: "genres", 2: "artists", 3: "albums", 4: "labels",
    5: "keys", 6: "colors", 7: "playlist_tree", 8: "playlist_entries",
    9: "unknown_9", 10: "unknown_10", 11: "history_playlists", 12: "history_entries",
    13: "artwork", 14: "unknown_14", 15: "unknown_15", 16: "columns",
    17: "unknown_17", 18: "unknown_18", 19: "properties",
}

# exportExt.pdb has its own, much smaller table set.
EXT_TABLE_NAMES = {3: "tags", 4: "tag_tracks", 7: "my_tag_master_id"}

# Order of the 21 string-offset slots at the end of a track row's fixed block.
TRACK_STRING_SLOTS = [
    "isrc", "texter", "unk_str2", "unk_str3", "unk_str4", "message",
    "kuvo_public", "autoload_hot_cues", "unk_str5", "unk_str6",
    "date_added", "release_date", "mix_name", "unk_str7", "analyze_path",
    "analyze_date", "comment", "title", "unk_str8", "filename", "file_path",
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
    # --- fields decoded by cross-checking against exportLibrary.db ---
    remixer: str = ""
    original_artist: str = ""
    composer: str = ""
    album_artist: str = ""
    isrc: str = ""
    kuvo_comment: str = ""             # "texter" string slot
    kuvo_deliver: bool = False         # "kuvo_public" == "ON"
    hot_cue_autoload: bool = False     # "autoload_hot_cues" == "ON"
    content_link: int = 0              # the u32 "bitmask" at 0x04
    master_content_id: int = 0         # u32 at 0x14
    master_db_id: int = 0              # u16+u16 at 0x18
    analysed_bits: int = 0             # u16 at 0x56
    file_type_code: int = 0            # u16 at 0x5a (1 MP3, 4 M4A, 5 FLAC, 11 WAV)
    cue_update_count: int = 0          # string slot unk_str4
    analysis_update_count: int = 0     # string slot unk_str3
    information_update_count: int = 0  # string slot unk_str2
    artwork_path: str = ""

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
        self.history: List[Playlist] = self._load_history()
        self.properties: dict = self._load_properties()

    def _load_history(self) -> List[Playlist]:
        """Play-history sessions (tables 11 and 12)."""
        sessions: Dict[int, Playlist] = {}
        for o in self.iter_rows(11):
            hid = self._u32(o)
            sessions[hid] = Playlist(hid, self.read_string(o + 4), 0, False, hid)
        entries = []
        for o in self.iter_rows(12):
            track_id, hid, idx = struct.unpack_from("<3I", self.data, o)
            entries.append((hid, idx, track_id))
        for hid, _i, tid in sorted(entries):
            if hid in sessions:
                sessions[hid].track_ids.append(tid)
        return sorted(sessions.values(), key=lambda h: h.id)

    def _load_properties(self) -> dict:
        """Table 19 holds one row: contents count, creation date, db version, device name."""
        for o in self.iter_rows(19):
            try:
                n = self._u32(o + 4)
                date = self.read_string(o + 12)
                p = 12 + (1 + len(date) if self.data[o + 12] & 1 else 0)
                version = self.read_string(o + self.data[o + p])
                device = self.read_string(o + self.data[o + p + 1])
                return {"number_of_contents": n, "created_date": date,
                        "db_version": version, "device_name": device}
            except (IndexError, struct.error):
                break
        return {}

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
            (_sub, _shift, mask, sample_rate, composer_id, file_size, u1, u2, u3,
             artwork_id, key_id, orig_artist, label_id, remixer_id, bitrate,
             track_no, tempo, genre_id, album_id, artist_id, track_id,
             disc, plays, year, depth, duration, u4, color_id, rating,
             u5, _u6) = f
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
                remixer=self.artists.get(remixer_id, ""),
                original_artist=self.artists.get(orig_artist, ""),
                composer=self.artists.get(composer_id, ""),
                album_artist=self.artists.get(self.album_artist.get(album_id, 0), ""),
                isrc=s["isrc"], kuvo_comment=s["texter"],
                kuvo_deliver=s["kuvo_public"] == "ON",
                hot_cue_autoload=s["autoload_hot_cues"] == "ON",
                content_link=mask, master_content_id=u1, master_db_id=u2 | (u3 << 16),
                analysed_bits=u4, file_type_code=u5,
                cue_update_count=int(s["unk_str4"] or 0),
                analysis_update_count=int(s["unk_str3"] or 0),
                information_update_count=int(s["unk_str2"] or 0),
                artwork_path=self.artwork.get(artwork_id, ""),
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

        # Table 7 holds a single row (subtype 0x0700) whose u32 at +0x18 equals
        # `property.myTagMasterDBID` in exportLibrary.db (confirmed by
        # comparing the two files of the same export).
        self.master_db_id: Optional[int] = None
        for o in self.iter_rows(7):
            if self._u16(o) == 0x0700:
                self.master_db_id = self._u32(o + 0x18)
                break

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
        # The Deep Symmetry spec documents tag_track rows as [u32, track_id, tag_id, u32].
        # `rows` words start at byte 4 of each row, so track_id is word 0 and tag_id is word 1.
        if all(r[0] in track_ids and r[1] in tag_ids for r in rows):
            return TagLinks("ok", [(r[0], r[1]) for r in rows], (4, 8), len(rows))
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
            "master_db_id": self.master_db_id,
        }



# --------------------------------------------------------------------------
# Writing: build export.pdb / exportExt.pdb from an rblib.Library
# --------------------------------------------------------------------------
#
# Layout conventions reproduced from a real rekordbox export (see the notes in
# the module docstring): every table is [index page][data page(s)][empty
# "candidate" page]; data pages hold rows from the top and a row index growing
# down from the end (groups of 16, 36 bytes per full group); rows start on
# 4-byte boundaries; UTF-16 strings start on 4-byte boundaries.
#
# NOT hardware-verified: the output parses cleanly with the Deep Symmetry
# (Kaitai) reference parser and round-trips through this tool, but no CDJ/XDJ
# was available to test it. Index pages follow rekordbox's observed layout.

PAGE_SIZE = 4096
_HEAP_CAP = PAGE_SIZE - PAGE_HEADER_SIZE          # 4056

# Constant tables lifted from a real export (browse columns, and two
# configuration tables whose meaning is not documented).
PDB_COLUMNS = [(1, 128, '\ufffaGENRE\ufffb'), (2, 129, '\ufffaARTIST\ufffb'), (3, 130, '\ufffaALBUM\ufffb'), (4, 131, '\ufffaTRACK\ufffb'), (5, 133, '\ufffaBPM\ufffb'), (6, 134, '\ufffaRATING\ufffb'), (7, 135, '\ufffaYEAR\ufffb'), (8, 136, '\ufffaREMIXER\ufffb'), (9, 137, '\ufffaLABEL\ufffb'), (10, 138, '\ufffaORIGINAL ARTIST\ufffb'), (11, 139, '\ufffaKEY\ufffb'), (12, 141, '\ufffaCUE\ufffb'), (13, 142, '\ufffaCOLOR\ufffb'), (14, 146, '\ufffaTIME\ufffb'), (15, 147, '\ufffaBITRATE\ufffb'), (16, 148, '\ufffaFILE NAME\ufffb'), (17, 132, '\ufffaPLAYLIST\ufffb'), (18, 152, '\ufffaHOT CUE BANK\ufffb'), (19, 149, '\ufffaHISTORY\ufffb'), (20, 145, '\ufffaSEARCH\ufffb'), (21, 150, '\ufffaCOMMENTS\ufffb'), (22, 140, '\ufffaDATE ADDED\ufffb'), (23, 151, '\ufffaDJ PLAY COUNT\ufffb'), (24, 144, '\ufffaFOLDER\ufffb'), (25, 161, '\ufffaDEFAULT\ufffb'), (26, 162, '\ufffaALPHABET\ufffb'), (27, 170, '\ufffaMATCHING\ufffb')]
PDB_T17_ROWS = ['0100010063010000', '0500060005010000', '0600070063010000', '0700080063010000', '0800090063010000', '09000a0063010000', '0a000b0063010000', '0d000f0063010000', '0e00130004010000', '0f00140006010000', '1000150063010000', '1200170063010000', '0200020002000100', '0300030003000200', '0400040001000300', '0b000c0063000400', '1100050063000500', '1300160063000600', '1400120063000700', '1b001a0063020800', '1800110063000900', '16001b0063000a00']
PDB_T18_ROWS = ['0100060001000000', '1500070001000000', '0e00080001000000', '0800090001000000', '09000a0001000000', '0a000b0001000000', '0f000d0001000000', '0d000f0001000000', '1700100001000000', '1600110001000000', '1900000000010000', '1a00010000020000', '0200020000030000', '0300030000040000', '0500040000050000', '0600050000060000', '0b000c0000070000']
EXT_T7_ROW_TEMPLATE = '000700000000000000000000000000000000000000000000d60f1cda0322232425260303030303000000000000000000000000000000000000000000'

# Tables whose index page lists the data pages ("active" index).
PDB_ACTIVE_INDEX = {0, 7, 8, 11, 12, 19}
EXT_ACTIVE_INDEX = {3, 4}


def _align4(n: int) -> int:
    return (n + 3) & ~3


def dstr(s: str) -> bytes:
    """Encode a DeviceSQL string."""
    if s.isascii():
        b = s.encode("ascii")
        if len(b) <= 126:
            return bytes([((len(b) + 1) << 1) | 1]) + b
        return b"\x40" + struct.pack("<H", len(b) + 4) + b"\x00" + b
    u = s.encode("utf-16-le")
    return b"\x90" + struct.pack("<H", len(u) + 4) + b"\x00" + u


def _row_size(end: int, utf16: bool) -> int:
    """Row size rule observed for rows with a trailing name string (artists, albums, tags)."""
    if utf16:
        return _align4(end) + 4
    return end + {0: 8, 1: 7, 2: 6, 3: 9}[end % 4]


def _pad_to(b: bytes, size: int) -> bytes:
    return b + b"\x00" * (size - len(b))


def _al4(b: bytes) -> bytes:
    return _pad_to(b, _align4(len(b)))


def _enc_id_name(i: int, name: str):
    return lambda shift: _al4(struct.pack("<I", i) + dstr(name))


def _enc_key(i: int, name: str):
    return lambda shift: _al4(struct.pack("<II", i, i) + dstr(name))


def _enc_artist(i: int, name: str):
    def f(shift):
        ds = dstr(name)
        u = ds[0] == 0x90
        ofs = 12 if u else 10
        b = struct.pack("<HHI", 0x60, shift, i) + bytes([3, ofs]) + (b"\0\0" if u else b"") + ds
        return _pad_to(b, _row_size(len(b), u))
    return f


def _enc_album(i: int, artist_id: int, name: str):
    def f(shift):
        ds = dstr(name)
        u = ds[0] == 0x90
        ofs = 24 if u else 22
        b = (struct.pack("<HHIIII", 0x80, shift, 0, artist_id, i, 0) + bytes([3, ofs])
             + (b"\0\0" if u else b"") + ds)
        return _pad_to(b, _row_size(len(b), u))
    return f


def _enc_color(i: int, name: str):
    return lambda shift: _al4(b"\0\0\0\0" + bytes([i]) + struct.pack("<H", i) + b"\0" + dstr(name))


def _enc_fixed(fmt: str, *vals):
    return lambda shift: struct.pack(fmt, *vals)


def _enc_playlist_node(pl):
    return lambda shift: _al4(struct.pack("<5I", pl.parent_id, 0, pl.sequence, pl.id,
                                          1 if pl.is_folder else 0) + dstr(pl.name))


def _enc_column(cid: int, kind: int, name: str):
    return lambda shift: _al4(struct.pack("<HH", cid, kind) + dstr(name))


def _enc_properties(n_contents: int, date: str, version: str, device: str):
    def f(shift):
        b = struct.pack("<HHII", 0x0280, shift, n_contents, 0) + dstr(date)
        p = len(b)
        v, d = dstr(version), dstr(device)
        b += bytes([p + 2, p + 2 + len(v)]) + v + d
        return _pad_to(b, _row_size(len(b), False))
    return f


def _enc_tag(parent: int, position: int, tid: int, name: str, is_category: bool):
    def f(shift):
        ds = dstr(name)
        u = ds[0] == 0x90
        ofs = 32 if u else 31
        head = (struct.pack("<HH", 0x0680, shift) + b"\0" * 8
                + struct.pack("<IIII", parent, position, tid, 0x01000000 if is_category else 0))
        body = (b"\0" if u else b"") + ds
        ofs2 = ofs + len(ds)
        b = head + bytes([3, ofs, ofs2]) + body + dstr("")
        return _pad_to(b, _row_size(len(b), u))
    return f


def _enc_track(t, R, shift: int) -> bytes:
    """Encode one track row from an rblib.LibTrack and its Resolved id tables."""
    def cnt(n):
        return str(n) if n else ""
    strings = [
        t.isrc, t.kuvo_comment, cnt(t.information_update_count), cnt(t.analysis_update_count),
        cnt(t.cue_update_count), "", "ON" if t.kuvo_deliver else "", "ON" if t.hot_cue_autoload else "",
        "", "", t.date_created, t.release_date, t.subtitle, "", t.analyze_path, t.date_added,
        t.comment, t.title, "", t.filename, t.file_path]
    album_key = (t.album, t.album_artist)
    fixed = struct.pack(
        "<HHIIIIIHHIIIIIIIIIIIIHHHHHHBBHH",
        0x24, shift, t.content_link, t.sample_rate, R.artists.get(t.composer, 0), t.file_size,
        t.master_content_id, t.master_db_id & 0xFFFF, (t.master_db_id >> 16) & 0xFFFF,
        R.images.get(t.artwork_path, 0), R.keys.get(t.key, 0), R.artists.get(t.original_artist, 0),
        R.labels.get(t.label, 0), R.artists.get(t.remixer, 0), t.bitrate, t.track_number,
        int(round(t.bpm * 100)), R.genres.get(t.genre, 0), R.albums.get(album_key, 0),
        R.artists.get(t.artist, 0), t.id, t.disc_number, t.play_count, t.year, t.bit_depth,
        t.duration, t.analysed_bits, R.colors.get(t.color, 0), t.rating, t.file_type_code, 3)
    offsets, blob, pos = [], b"", 0x88
    for s in strings:
        sb = dstr(s)
        if sb[0] == 0x90 and pos % 4:
            pad = 4 - pos % 4
            blob += b"\0" * pad
            pos += pad
        offsets.append(pos)
        blob += sb
        pos += len(sb)
    row = fixed + struct.pack("<21H", *offsets) + blob
    return _pad_to(row, _align4(len(row))) + b"\0" * 44


class _Table:
    def __init__(self, ttype: int, rows=None, active: bool = False):
        self.type, self.rows, self.active = ttype, rows or [], active


def _index_bytes(n: int) -> int:
    if n == 0:
        return 0
    g = (n - 1) // 16
    return 36 * g + 4 + 2 * (n - 16 * g)


def _paginate(sizes: List[int]) -> List[List[int]]:
    pages, cur, used = [], [], 0
    for i, sz in enumerate(sizes):
        if sz + _index_bytes(1) > _HEAP_CAP:
            raise PDBError(f"row {i} is too large for one page ({sz} bytes)")
        if cur and used + sz + _index_bytes(len(cur) + 1) > _HEAP_CAP:
            pages.append(cur)
            cur, used = [], 0
        cur.append(i)
        used += sz
    if cur:
        pages.append(cur)
    return pages


def _data_page(page_no: int, ttype: int, nxt: int, seq: int, rows: List[bytes]) -> bytes:
    n = len(rows)
    buf = bytearray(PAGE_SIZE)
    heap, offs = b"", []
    for r in rows:
        offs.append(len(heap))
        heap += r
    used = len(heap)
    struct.pack_into("<IIIII", buf, 0, 0, page_no, ttype, nxt, seq)
    buf[0x18:0x1B] = (n | (n << 13)).to_bytes(3, "little")
    buf[0x1B] = 0x24
    struct.pack_into("<HHHHHH", buf, 0x1C, _HEAP_CAP - used - _index_bytes(n), used, n, 0, 0, 0)
    buf[PAGE_HEADER_SIZE:PAGE_HEADER_SIZE + used] = heap
    for g in range((n + 15) // 16):
        base = PAGE_SIZE - 36 * g
        cnt = min(16, n - 16 * g)
        mask = (1 << cnt) - 1
        struct.pack_into("<HH", buf, base - 4, mask, mask)
        for r in range(cnt):
            struct.pack_into("<H", buf, base - 6 - 2 * r, offs[16 * g + r])
    return bytes(buf)


def _index_page(page_no: int, ttype: int, nxt: int, seq: int, first_data: Optional[int],
                entries: List[int]) -> bytes:
    buf = bytearray(PAGE_SIZE)
    struct.pack_into("<IIIII", buf, 0, 0, page_no, ttype, nxt, seq)
    buf[0x1B] = 0x64
    n = len(entries)
    struct.pack_into("<HHHHHH", buf, 0x1C, 0, 0, 0x1FFF, 0x1FFF, 0x3EC, n)
    hi = (n - 1) if n > 1 else 0x1FFF
    words = [page_no, first_data if first_data is not None else 0x03FFFFFF, 0x03FFFFFF, 0,
             (hi << 16) | n]
    words += [e << 3 for e in entries] + [0x1FFFFFF8] * (1004 - n) + [0] * 5
    struct.pack_into("<1014I", buf, PAGE_HEADER_SIZE, *words)
    return bytes(buf)


def _assemble(tables: List[_Table], header_unknown: int) -> bytes:
    """Lay out a list of tables into a complete .pdb file image."""
    pages: List[bytes] = [b""]            # page 0 is filled in last
    ptrs, seq = [], 2
    for tb in sorted(tables, key=lambda t: t.type):
        rows0 = [r(0) for r in tb.rows]
        groups = _paginate([len(r) for r in rows0])
        idx_no = len(pages)
        data_nos = [idx_no + 1 + i for i in range(len(groups))]
        cand = idx_no + 1 + len(groups)
        first_data = data_nos[0] if data_nos else None
        pages.append(b"")                 # placeholder for index page
        last_seq = 1
        for gi, grp in enumerate(groups):
            rows = [tb.rows[i](slot * 32) for slot, i in enumerate(grp)]
            nxt = data_nos[gi + 1] if gi + 1 < len(groups) else cand
            pages.append(_data_page(data_nos[gi], tb.type, nxt, seq, rows))
            last_seq = seq
            seq += 1
        pages.append(b"\0" * PAGE_SIZE)  # empty candidate page
        active = tb.active and bool(groups)
        if active and len(groups) > 1004:
            import warnings
            warnings.warn(
                f"table {tb.type} has {len(groups)} data pages; one index page holds at most "
                f"1004 entries and the multi-page index layout is unknown, so this table is "
                f"written with an empty index (the page chain is still complete).")
            active = False
        pages[idx_no] = _index_page(idx_no, tb.type, first_data if first_data else cand,
                                    last_seq if active else 1, first_data,
                                    data_nos if active else [])
        if not groups:                    # empty table: index page points at the candidate
            pages[idx_no] = _index_page(idx_no, tb.type, cand, 1, None, [])
        ptrs.append((tb.type, cand, idx_no, data_nos[-1] if data_nos else idx_no))
    hdr = bytearray(PAGE_SIZE)
    struct.pack_into("<7I", hdr, 0, 0, PAGE_SIZE, len(tables), len(pages), header_unknown, seq, 0)
    for i, p in enumerate(ptrs):
        struct.pack_into("<4I", hdr, 28 + 16 * i, *p)
    pages[0] = bytes(hdr)
    return b"".join(pages)


def build_export_pdb(lib) -> bytes:
    """Build export.pdb from an rblib.Library."""
    lib.finalize()
    R = lib.resolve()
    by_id = lambda d: sorted(d.items(), key=lambda kv: kv[1])
    tracks = [(lambda shift, t=t: _enc_track(t, R, shift)) for t in lib.tracks]
    pl_nodes = sorted(lib.playlists, key=lambda p: p.id)
    pl_entries = [(i, tid, p.id) for p in pl_nodes if not p.is_folder
                  for i, tid in enumerate(p.track_ids, 1)]
    hist_entries = [(tid, h.id, i) for h in lib.history for i, tid in enumerate(h.track_ids, 1)]
    p = lib.properties
    tables = [
        _Table(0, tracks, True),
        _Table(1, [_enc_id_name(i, n) for n, i in by_id(R.genres)]),
        _Table(2, [_enc_artist(i, n) for n, i in by_id(R.artists)]),
        _Table(3, [_enc_album(i, R.artists.get(a, 0), n)
                   for (n, a), i in sorted(R.albums.items(), key=lambda kv: kv[1])]),
        _Table(4, [_enc_id_name(i, n) for n, i in by_id(R.labels)]),
        _Table(5, [_enc_key(i, n) for n, i in by_id(R.keys)]),
        _Table(6, [_enc_color(i, n) for n, i in sorted(R.colors.items(), key=lambda kv: kv[1])]),
        _Table(7, [_enc_playlist_node(pl) for pl in pl_nodes], True),
        _Table(8, [_enc_fixed("<III", *e) for e in pl_entries], True),
        _Table(9), _Table(10),
        _Table(11, [_enc_id_name(h.id, h.name) for h in sorted(lib.history, key=lambda h: h.id)], True),
        _Table(12, [_enc_fixed("<III", *e) for e in hist_entries], True),
        _Table(13, [_enc_id_name(i, n) for n, i in by_id(R.images)]),
        _Table(14), _Table(15),
        _Table(16, [_enc_column(c, k, n) for c, k, n in PDB_COLUMNS]),
        _Table(17, [(lambda shift, b=bytes.fromhex(h): b) for h in PDB_T17_ROWS]),
        _Table(18, [(lambda shift, b=bytes.fromhex(h): b) for h in PDB_T18_ROWS]),
        _Table(19, [_enc_properties(len(lib.tracks), p["created_date"], p["db_version"],
                                    p["device_name"])], True),
    ]
    return _assemble(tables, 1)


def build_export_ext_pdb(lib) -> bytes:
    """Build exportExt.pdb (My Tags) from an rblib.Library."""
    lib.finalize()
    rows = []
    for c in lib.tag_categories:
        rows.append(_enc_tag(0, c.position, c.id, c.name, True))
    for c in lib.tag_categories:
        for t in c.tags:
            rows.append(_enc_tag(c.id, t.position, t.id, t.name, False))
    tag_ids = {f"{c.name}/{t.name}": t.id for c in lib.tag_categories for t in c.tags}
    links = [(0, tr.id, tag_ids[full], 3) for tr in lib.tracks for full in tr.tags]
    t7 = bytearray(bytes.fromhex(EXT_T7_ROW_TEMPLATE))
    struct.pack_into("<I", t7, 0x18, lib.properties["my_tag_master_id"])
    tables = [_Table(i) for i in range(9)]
    tables[3] = _Table(3, rows, True)
    tables[4] = _Table(4, [_enc_fixed("<IIII", *l) for l in links], True)
    tables[7] = _Table(7, [lambda shift, b=bytes(t7): b])
    return _assemble(tables, 4)


def library_from_pdb(pdb: "PDB", ext: Optional["ExtPDB"] = None):
    """Convert parsed PDB files into an rblib.Library (ids are pinned so they survive)."""
    import rblib
    lib = rblib.Library()
    per_track: Dict[int, List[str]] = {}
    if ext is not None:
        links = ext.tag_links({t.id for t in pdb.tracks})
        if links.status == "ok":
            for tid, gid in links.pairs:
                per_track.setdefault(tid, []).append(ext.tag_by_id[gid].full_name)
        lib.tag_categories = [
            rblib.TagCategory(c.name, c.id, c.position,
                              [rblib.TagDef(t.name, t.id, t.position) for t in ext.tags_in(c)])
            for c in ext.categories]
        lib.properties["my_tag_master_id"] = ext.master_db_id
    for t in pdb.tracks:
        lib.tracks.append(rblib.LibTrack(
            id=t.id, title=t.title, subtitle=t.mix_name, artist=t.artist, remixer=t.remixer,
            original_artist=t.original_artist, composer=t.composer, album=t.album,
            album_artist=t.album_artist, genre=t.genre, label=t.label, key=t.key, color=t.color,
            bpm=t.bpm, duration=t.duration, year=t.year, track_number=t.track_number,
            disc_number=t.disc_number, rating=t.rating, play_count=t.play_count,
            comment=t.comment, isrc=t.isrc, release_date=t.release_date,
            date_created=t.date_added, date_added=t.analyze_date, file_path=t.file_path,
            filename=t.filename, file_size=t.file_size,
            file_type=rblib.FILE_TYPE_NAMES.get(t.file_type_code, "WAV"), bitrate=t.bitrate,
            bit_depth=t.sample_depth, sample_rate=t.sample_rate, analyze_path=t.analyze_path,
            artwork_path=t.artwork_path, master_db_id=t.master_db_id,
            master_content_id=t.master_content_id, content_link=t.content_link,
            analysed_bits=t.analysed_bits, hot_cue_autoload=t.hot_cue_autoload,
            kuvo_deliver=t.kuvo_deliver, kuvo_comment=t.kuvo_comment,
            cue_update_count=t.cue_update_count, analysis_update_count=t.analysis_update_count,
            information_update_count=t.information_update_count,
            tags=sorted(per_track.get(t.id, []))))
    lib.playlists = [rblib.LibPlaylist(p.id, p.name, p.parent_id, p.is_folder, p.sort_order,
                                       list(p.track_ids)) for p in pdb.playlists]
    lib.history = [rblib.LibHistory(h.id, h.name, h.id, list(h.track_ids)) for h in pdb.history]
    pr = pdb.properties
    if pr:
        lib.properties.update(created_date=pr["created_date"], db_version=pr["db_version"],
                              device_name=pr["device_name"])
    res = rblib.Resolved(
        {n: i for i, n in pdb.artists.items()},
        {(n, pdb.artists.get(pdb.album_artist.get(i, 0), "")): i for i, n in pdb.albums.items()},
        {n: i for i, n in pdb.genres.items()}, {n: i for i, n in pdb.labels.items()},
        {n: i for i, n in pdb.keys.items()}, {p: i for i, p in pdb.artwork.items()}, {}, {}, {})
    lib.pin_ids(res)
    return lib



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
        print(f"My Tag master ID : {s['master_db_id']}")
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


def cmd_library(main, ext, a):
    if not isinstance(main, PDB):
        sys.exit("error: 'library' needs export.pdb (you gave an exportExt.pdb)")
    lib = library_from_pdb(main, ext)
    if a.output:
        lib.to_json(a.output)
        print(f"Wrote library description ({len(lib.tracks)} tracks) to {a.output}", file=sys.stderr)
    else:
        json.dump(lib.to_dict(), sys.stdout, indent=1, ensure_ascii=False)
        print()


def _atomic_write(dest: str, data: bytes):
    tmp = dest + ".tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, dest)


def cmd_edit(main, ext, a):
    """Read the database, apply one edit (see rblib.apply_edit), write the result."""
    import rblib
    if not isinstance(main, PDB):
        sys.exit("error: edit commands need export.pdb (you gave an exportExt.pdb)")
    if not a.output and not a.in_place:
        sys.exit("error: give -o OUTDIR to write the edited copy, or --in-place to replace "
                 "the input (a .bak backup is kept)")
    lib = library_from_pdb(main, ext)
    try:
        msg = rblib.apply_edit(lib, a)
        lib.finalize()
        blobs = [(build_export_pdb(lib), None), (build_export_ext_pdb(lib), None)]
    except (rblib.LibraryError, ValueError) as e:
        sys.exit(f"error: {e}")
    if a.in_place:
        src_dir = os.path.dirname(os.path.abspath(a.pdb))
        dests = [os.path.abspath(a.pdb),
                 os.path.abspath(ext.path) if ext else os.path.join(src_dir, "exportExt.pdb")]
    else:
        os.makedirs(a.output, exist_ok=True)
        dests = [os.path.join(a.output, "export.pdb"), os.path.join(a.output, "exportExt.pdb")]
    for d in dests:                                   # check everything before touching anything
        if os.path.exists(d) and not a.in_place:
            sys.exit(f"error: {d} already exists; choose another -o directory")
        if a.in_place and os.path.exists(d + ".bak"):
            sys.exit(f"error: backup {d}.bak already exists; move it away first")
    for d, (data, _) in zip(dests, blobs):
        if a.in_place and os.path.exists(d):
            shutil.copy2(d, d + ".bak")
        _atomic_write(d, data)
        print(f"wrote {d}" + (f" (backup: {d}.bak)" if a.in_place and os.path.exists(d + ".bak") else ""))
    print(msg)


def _main_new(argv):
    """`pdbtool.py new -o OUTDIR`: create an empty export.pdb + exportExt.pdb."""
    import rblib
    ap = argparse.ArgumentParser(prog="pdbtool.py new",
                                 description="Create an empty library (no tracks) as export.pdb "
                                             "and exportExt.pdb.")
    ap.add_argument("-o", "--output", required=True, help="output directory")
    ap.add_argument("--no-default-tags", action="store_true",
                    help="start with no My Tag categories")
    a = ap.parse_args(argv)
    lib = rblib.Library.new(default_tags=not a.no_default_tags).finalize()
    os.makedirs(a.output, exist_ok=True)
    for name, fn in (("export.pdb", build_export_pdb), ("exportExt.pdb", build_export_ext_pdb)):
        dest = os.path.join(a.output, name)
        if os.path.exists(dest):
            sys.exit(f"error: {dest} already exists")
        _atomic_write(dest, fn(lib))
        print(f"wrote {dest}")


def _main_build(argv):
    """`pdbtool.py build LIBRARY.json -o OUTDIR`: create export.pdb + exportExt.pdb from nothing."""
    import rblib
    ap = argparse.ArgumentParser(
        prog="pdbtool.py build",
        description="Create export.pdb and exportExt.pdb from a library JSON description "
                    "(see rblib.py; `python rblib.py template` prints an example).")
    ap.add_argument("library", help="library JSON (rblib format)")
    ap.add_argument("-o", "--output", default=".", help="output directory (default: .)")
    ap.add_argument("--force", action="store_true", help="overwrite existing files")
    a = ap.parse_args(argv)
    try:
        lib = rblib.Library.from_json(a.library).finalize()
    except (rblib.LibraryError, OSError, ValueError) as e:
        sys.exit(f"error: {e}")
    os.makedirs(a.output, exist_ok=True)
    for name, fn in (("export.pdb", build_export_pdb), ("exportExt.pdb", build_export_ext_pdb)):
        dest = os.path.join(a.output, name)
        if os.path.exists(dest) and not a.force:
            sys.exit(f"error: {dest} exists (use --force to overwrite)")
        data = fn(lib)
        with open(dest, "wb") as f:
            f.write(data)
        print(f"wrote {dest} ({len(data)} bytes)")


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv and argv[0] == "build":
        return _main_build(argv[1:])
    if argv and argv[0] == "new":
        return _main_new(argv[1:])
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

    p = sub.add_parser("library", help="write an rblib JSON description (input for `build`)")
    p.add_argument("-o", "--output")
    p.set_defaults(fn=cmd_library)

    import rblib as _rblib
    _rblib.add_edit_parsers(sub, "directory for the edited export.pdb + exportExt.pdb")
    for name in _rblib.EDIT_COMMANDS:
        sub.choices[name].set_defaults(fn=cmd_edit)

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
