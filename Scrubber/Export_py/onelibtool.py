#!/usr/bin/env python3
"""
onelibtool - read rekordbox "OneLibrary" exports (exportLibrary.db).

exportLibrary.db is the newer sibling of export.pdb / exportExt.pdb. It is a
SQLCipher 4 database (SQLite with page-level encryption, default settings), so
the stock `sqlite3` module and DB Browser for SQLite cannot open it directly.
This tool opens it, never modifies the original, and gives you the same kind of
commands as pdbtool.py.

Requirements
    pip install sqlcipher3-binary
    pip install pyrekordbox          # optional: supplies the database key

The key is not stored in this script. It is looked up in this order:
    1. --key KEY
    2. the ONELIB_KEY environment variable
    3. pyrekordbox's built-in key (if pyrekordbox is installed)

Library use:

    from onelibtool import OneLib
    lib = OneLib("exportLibrary.db")
    for t in lib.tracks:
        print(t.title, t.artist, t.bpm, [x.name for x in t.tags])

CLI:

    python onelibtool.py exportLibrary.db info
    python onelibtool.py exportLibrary.db tracks --sort bpm
    python onelibtool.py exportLibrary.db search skrillex
    python onelibtool.py exportLibrary.db show 34
    python onelibtool.py exportLibrary.db tags
    python onelibtool.py exportLibrary.db tagged "Genre/Techno"
    python onelibtool.py exportLibrary.db playlists
    python onelibtool.py exportLibrary.db history
    python onelibtool.py exportLibrary.db menu
    python onelibtool.py exportLibrary.db sql "select title, bpmx100 from content limit 5"
    python onelibtool.py exportLibrary.db decrypt -o plain.db      # unencrypted SQLite copy
    python onelibtool.py exportLibrary.db export -f json -o library.json
    python onelibtool.py exportLibrary.db compare export.pdb       # cross-check vs the PDB files
    python onelibtool.py exportLibrary.db library -o library.json  # read -> neutral JSON
    python onelibtool.py build library.json -o out/exportLibrary.db  # JSON -> new database (no input db needed)
    python onelibtool.py new -o out/exportLibrary.db                 # empty database
    python onelibtool.py exportLibrary.db add-track /Contents/A/B.mp3 --title B --bpm 128 -o new.db
    python onelibtool.py exportLibrary.db playlist-add "Warm-up" 1 2 3 --in-place   # keeps .bak
    # also: remove-track, set ID FIELD=VALUE, tag/untag, folder-add, playlist-remove/-delete

The database is opened from a temporary COPY (plus its -wal file if present),
so nothing is ever written to your USB stick.

Writing: `build` / build_onelib create a NEW database from an rblib.Library. A database
rebuilt from a real export was compared table by table with the original and is
identical (values, NULL-vs-empty types, schema, WAL mode). The cue / hot-cue tables are
not written (they stay empty); cues live in the ANLZ files (see anlztool.py).
"""

from __future__ import annotations

import argparse
import atexit
import csv
import json
import os
import shutil
import sys
import tempfile
from dataclasses import dataclass, field, asdict
from typing import Dict, List, Optional, Tuple

try:
    from sqlcipher3 import dbapi2 as sqlcipher
except ImportError:  # pragma: no cover
    sqlcipher = None

# fileType codes observed in a real export (extension cross-tab): 1=mp3,
# 4=m4a, 5=flac, 11=wav. 12=aiff comes from community docs and was not seen.
FILE_TYPES = {1: "MP3", 4: "M4A", 5: "FLAC", 11: "WAV", 12: "AIFF"}

# Display names in menuItem are wrapped in U+FFFA ... U+FFFB localisation markers.
_MARKERS = "\ufffa\ufffb"


class OneLibError(Exception):
    pass


# --------------------------------------------------------------------------
# Data classes
# --------------------------------------------------------------------------

@dataclass
class MyTag:
    id: int
    name: str
    parent_id: int
    position: int
    is_category: bool
    category: str = ""
    track_count: int = 0

    @property
    def full_name(self) -> str:
        return f"{self.category}/{self.name}" if self.category else self.name


@dataclass
class OneTrack:
    id: int
    title: str = ""
    subtitle: str = ""
    artist: str = ""
    remixer: str = ""
    original_artist: str = ""
    composer: str = ""
    lyricist: str = ""
    album: str = ""
    genre: str = ""
    label: str = ""
    key: str = ""
    color: str = ""
    bpm: float = 0.0
    duration: int = 0
    track_number: int = 0
    disc_number: int = 0
    rating: int = 0
    year: int = 0
    release_date: str = ""
    date_created: str = ""     # equals export.pdb's date_added
    date_added: str = ""       # equals export.pdb's analyze_date
    comment: str = ""
    file_path: str = ""
    filename: str = ""
    file_size: int = 0
    file_type: str = ""
    bitrate: int = 0
    bit_depth: int = 0
    sample_rate: int = 0
    isrc: str = ""
    play_count: int = 0
    analyze_path: str = ""
    artwork_path: str = ""
    master_db_id: int = 0
    master_content_id: int = 0
    hot_cue_autoload: bool = False
    album_artist: str = ""
    kuvo_deliver: bool = False
    kuvo_comment: str = ""
    content_link: int = 0
    analysed_bits: int = 0
    has_modified: int = 0
    cue_update_count: int = 0
    analysis_update_count: int = 0
    information_update_count: int = 0
    tags: List[MyTag] = field(default_factory=list)

    @property
    def duration_str(self) -> str:
        return f"{self.duration // 60}:{self.duration % 60:02d}"


@dataclass
class Playlist:
    id: int
    name: str
    parent_id: int
    sequence: int
    attribute: int
    track_ids: List[int] = field(default_factory=list)

    @property
    def is_folder(self) -> bool:
        # Assumed to follow master.db / myTag convention (1 = folder). No
        # playlists were present in the sample used to write this tool.
        return self.attribute == 1


@dataclass
class HistorySession:
    id: int
    name: str
    sequence: int
    track_ids: List[int] = field(default_factory=list)


# --------------------------------------------------------------------------
# Key handling
# --------------------------------------------------------------------------

def resolve_key(explicit: Optional[str] = None) -> str:
    if explicit:
        return explicit
    env = os.environ.get("ONELIB_KEY")
    if env:
        return env
    try:
        from pyrekordbox.onelibrary.database import BLOB
        from pyrekordbox.utils import deobfuscate
        return deobfuscate(BLOB)
        # Magic string is "PN_1dH8$oLJY)16j_RvM6qphWw`476>;C1cWmI#se(PG`j}~xAjlufj?`#0i{;=glh(SkW)y0>n?YEiD`l%t(" because it doesn't make sense
    except Exception:
        raise OneLibError(
            "No database key available. Install pyrekordbox "
            "(pip install pyrekordbox), set ONELIB_KEY, or pass --key.")


# --------------------------------------------------------------------------
# Reader
# --------------------------------------------------------------------------

_TRACK_SQL = """
SELECT c.*,
       a.name  AS _artist,  rm.name AS _remixer, oa.name AS _orig,
       cp.name AS _composer, ly.name AS _lyricist,
       al.name AS _album,   g.name  AS _genre,  l.name  AS _label,
       k.name  AS _key,     col.name AS _color, im.path AS _artwork,
       aa.name AS _album_artist
FROM content c
LEFT JOIN artist a   ON a.artist_id   = c.artist_id_artist
LEFT JOIN artist rm  ON rm.artist_id  = c.artist_id_remixer
LEFT JOIN artist oa  ON oa.artist_id  = c.artist_id_originalArtist
LEFT JOIN artist cp  ON cp.artist_id  = c.artist_id_composer
LEFT JOIN artist ly  ON ly.artist_id  = c.artist_id_lyricist
LEFT JOIN album  al  ON al.album_id   = c.album_id
LEFT JOIN artist aa  ON aa.artist_id  = al.artist_id
LEFT JOIN genre  g   ON g.genre_id    = c.genre_id
LEFT JOIN label  l   ON l.label_id    = c.label_id
LEFT JOIN key    k   ON k.key_id      = c.key_id
LEFT JOIN color  col ON col.color_id  = c.color_id
LEFT JOIN image  im  ON im.image_id   = c.image_id
ORDER BY c.content_id
"""


class OneLib:
    """Read-only view of an exportLibrary.db."""

    def __init__(self, path: str, key: Optional[str] = None):
        if sqlcipher is None:
            raise OneLibError("sqlcipher3 is not installed: "
                              "pip install sqlcipher3-binary")
        if not os.path.isfile(path):
            raise OneLibError(f"File not found: {path}")
        self.path = path
        self._tmp = tempfile.mkdtemp(prefix="onelib_")
        atexit.register(self.close)
        dst = os.path.join(self._tmp, "exportLibrary.db")
        shutil.copyfile(path, dst)
        if os.path.exists(path + "-wal"):       # recent, not-yet-checkpointed writes
            shutil.copyfile(path + "-wal", dst + "-wal")

        self.conn = sqlcipher.connect(dst)
        self.conn.row_factory = sqlcipher.Row
        k = resolve_key(key).replace("'", "''")
        self.conn.execute(f"PRAGMA key = '{k}'")
        try:
            self.conn.execute("SELECT count(*) FROM sqlite_master").fetchone()
        except sqlcipher.DatabaseError:
            self.close()
            raise OneLibError("Could not decrypt the file: wrong key, or this is "
                              "not an exportLibrary.db.")
        self._tracks: Optional[List[OneTrack]] = None
        self._tags: Optional[List[MyTag]] = None

    def close(self):
        try:
            self.conn.close()
        except Exception:
            pass
        if getattr(self, "_tmp", None) and os.path.isdir(self._tmp):
            shutil.rmtree(self._tmp, ignore_errors=True)
            self._tmp = None

    # ---- generic ----------------------------------------------------------

    def query(self, sql: str, params: tuple = ()) -> List[dict]:
        """Run a SELECT. The connection is switched to query_only first."""
        self.conn.execute("PRAGMA query_only = ON")
        cur = self.conn.execute(sql, params)
        return [dict(r) for r in cur.fetchall()]

    def table_counts(self) -> List[Tuple[str, int]]:
        names = [r["name"] for r in self.query(
            "SELECT name FROM sqlite_master WHERE type='table' "
            "AND name NOT LIKE 'sqlite_%' ORDER BY name")]
        return [(n, self.query(f'SELECT count(*) AS n FROM "{n}"')[0]["n"])
                for n in names]

    @property
    def properties(self) -> dict:
        rows = self.query("SELECT * FROM property")
        return rows[0] if rows else {}

    def export_plaintext(self, dest: str):
        """Write an unencrypted SQLite copy that any SQLite tool can open."""
        if os.path.exists(dest):
            raise OneLibError(f"{dest} already exists; refusing to overwrite")
        esc = dest.replace("'", "''")
        self.conn.execute(f"ATTACH DATABASE '{esc}' AS plaintext KEY ''")
        try:
            self.conn.execute("SELECT sqlcipher_export('plaintext')")
        finally:
            self.conn.execute("DETACH DATABASE plaintext")

    # ---- My Tags ----------------------------------------------------------

    @property
    def tags(self) -> List[MyTag]:
        """All My Tag rows: categories first (by position), tags under them."""
        if self._tags is None:
            rows = self.query("SELECT * FROM myTag")
            counts = {r["myTag_id"]: r["n"] for r in self.query(
                "SELECT myTag_id, count(*) AS n FROM myTag_content GROUP BY myTag_id")}
            cats = {r["myTag_id"]: r["name"] for r in rows if r["attribute"] == 1}
            out = []
            for r in rows:
                is_cat = r["attribute"] == 1
                out.append(MyTag(
                    id=r["myTag_id"], name=r["name"] or "",
                    parent_id=r["myTag_id_parent"] or 0,
                    position=r["sequenceNo"] or 0, is_category=is_cat,
                    category="" if is_cat else cats.get(r["myTag_id_parent"], ""),
                    track_count=counts.get(r["myTag_id"], 0)))
            cat_order = {c.id: i for i, c in enumerate(
                sorted((t for t in out if t.is_category), key=lambda t: t.position))}
            out.sort(key=lambda t: (
                cat_order.get(t.id if t.is_category else t.parent_id, 1 << 30),
                not t.is_category, t.position))
            self._tags = out
        return self._tags

    @property
    def categories(self) -> List[MyTag]:
        return [t for t in self.tags if t.is_category]

    def tags_in(self, category: MyTag) -> List[MyTag]:
        return [t for t in self.tags if not t.is_category and t.parent_id == category.id]

    def find_tags(self, query: str) -> List[MyTag]:
        q = query.strip().lower()
        return [t for t in self.tags if not t.is_category
                and (t.name.lower() == q or t.full_name.lower() == q)]

    # ---- tracks -----------------------------------------------------------

    @property
    def tracks(self) -> List[OneTrack]:
        if self._tracks is None:
            tag_by_id = {t.id: t for t in self.tags}
            per_track: Dict[int, List[MyTag]] = {}
            for r in self.query("SELECT myTag_id, content_id FROM myTag_content"):
                if r["myTag_id"] in tag_by_id:
                    per_track.setdefault(r["content_id"], []).append(tag_by_id[r["myTag_id"]])
            out = []
            for r in self.query(_TRACK_SQL):
                s = lambda k: r[k] or ""
                out.append(OneTrack(
                    id=r["content_id"], title=s("title"), subtitle=s("subtitle"),
                    artist=s("_artist"), remixer=s("_remixer"),
                    original_artist=s("_orig"), composer=s("_composer"),
                    lyricist=s("_lyricist"), album=s("_album"), genre=s("_genre"),
                    label=s("_label"), key=s("_key"), color=s("_color"),
                    bpm=(r["bpmx100"] or 0) / 100.0, duration=r["length"] or 0,
                    track_number=r["trackNo"] or 0, disc_number=r["discNo"] or 0,
                    rating=r["rating"] or 0, year=r["releaseYear"] or 0,
                    release_date=s("releaseDate"), date_created=s("dateCreated"),
                    date_added=s("dateAdded"), comment=s("djComment"),
                    file_path=s("path"), filename=s("fileName"),
                    file_size=r["fileSize"] or 0,
                    file_type=FILE_TYPES.get(r["fileType"], f"type{r['fileType']}"),
                    bitrate=r["bitrate"] or 0, bit_depth=r["bitDepth"] or 0,
                    sample_rate=r["samplingRate"] or 0, isrc=s("isrc"),
                    play_count=r["djPlayCount"] or 0,
                    analyze_path=s("analysisDataFilePath"),
                    artwork_path=s("_artwork"),
                    master_db_id=r["masterDbId"] or 0,
                    master_content_id=r["masterContentId"] or 0,
                    hot_cue_autoload=bool(r["isHotCueAutoLoadOn"]),
                    album_artist=s("_album_artist"),
                    kuvo_deliver=bool(r["isKuvoDeliverStatusOn"]),
                    kuvo_comment=s("kuvoDeliveryComment"),
                    content_link=r["contentLink"] or 0, analysed_bits=r["analysedBits"] or 0,
                    has_modified=r["hasModified"] or 0,
                    cue_update_count=r["cueUpdateCount"] or 0,
                    analysis_update_count=r["analysisDataUpdateCount"] or 0,
                    information_update_count=r["informationUpdateCount"] or 0,
                    tags=sorted(per_track.get(r["content_id"], []),
                                key=lambda t: (t.category, t.position))))
            self._tracks = out
        return self._tracks

    def track_by_id(self, track_id: int) -> Optional[OneTrack]:
        return next((t for t in self.tracks if t.id == track_id), None)

    # ---- playlists, history, menus ----------------------------------------

    @property
    def playlists(self) -> List[Playlist]:
        pls = {r["playlist_id"]: Playlist(
            r["playlist_id"], r["name"] or "", r["playlist_id_parent"] or 0,
            r["sequenceNo"] or 0, r["attribute"] or 0)
            for r in self.query("SELECT * FROM playlist")}
        for r in self.query("SELECT * FROM playlist_content ORDER BY playlist_id, sequenceNo"):
            if r["playlist_id"] in pls:
                pls[r["playlist_id"]].track_ids.append(r["content_id"])
        return sorted(pls.values(), key=lambda p: (p.parent_id, p.sequence))

    @property
    def history(self) -> List[HistorySession]:
        hs = {r["history_id"]: HistorySession(r["history_id"], r["name"] or "",
                                              r["sequenceNo"] or 0)
              for r in self.query("SELECT * FROM history")}
        for r in self.query("SELECT * FROM history_content ORDER BY history_id, sequenceNo"):
            if r["history_id"] in hs:
                hs[r["history_id"]].track_ids.append(r["content_id"])
        return sorted(hs.values(), key=lambda h: h.sequence)

    def menu(self) -> dict:
        """Browse categories and sort options as configured for the players."""
        names = {r["menuItem_id"]: (r["name"] or "").strip(_MARKERS)
                 for r in self.query("SELECT * FROM menuItem")}
        cats = [{"name": names.get(r["menuItem_id"], "?"), "order": r["sequenceNo"],
                 "visible": bool(r["isVisible"])}
                for r in self.query("SELECT * FROM category")]
        sorts = [{"name": names.get(r["menuItem_id"], "?"), "order": r["sequenceNo"],
                  "visible": bool(r["isVisible"]),
                  "sub_column": bool(r["isSelectedAsSubColumn"])}
                 for r in self.query("SELECT * FROM sort")]
        key = lambda d: (not d["visible"], d["order"], d["name"])
        return {"categories": sorted(cats, key=key), "sort_options": sorted(sorts, key=key)}



# --------------------------------------------------------------------------
# Writing: create exportLibrary.db from an rblib.Library
# --------------------------------------------------------------------------

# Schema and constant tables lifted verbatim from a real export.
ONELIB_SCHEMA = [('table', 'content', 'CREATE TABLE content(content_id integer primary key, title varchar, titleForSearch varchar, subtitle varchar, bpmx100 integer, length integer, trackNo integer, discNo integer, artist_id_artist integer, artist_id_remixer integer, artist_id_originalArtist integer, artist_id_composer integer, artist_id_lyricist integer, album_id integer, genre_id integer, label_id integer, key_id integer, color_id integer, image_id integer, djComment varchar, rating integer, releaseYear integer, releaseDate varchar, dateCreated varchar, dateAdded varchar, path varchar, fileName varchar, fileSize integer, fileType integer, bitrate integer, bitDepth integer, samplingRate integer, isrc varchar, djPlayCount integer, isHotCueAutoLoadOn integer, isKuvoDeliverStatusOn integer, kuvoDeliveryComment varchar, masterDbId integer, masterContentId integer, analysisDataFilePath varchar, analysedBits integer, contentLink integer, hasModified integer, cueUpdateCount integer, analysisDataUpdateCount integer, informationUpdateCount integer)'), ('table', 'genre', 'CREATE TABLE genre(genre_id integer primary key, name varchar)'), ('table', 'artist', 'CREATE TABLE artist(artist_id integer primary key, name varchar, nameForSearch varchar)'), ('table', 'album', 'CREATE TABLE album(album_id integer primary key, name varchar, artist_id integer, image_id integer, isComplation integer, nameForSearch varchar)'), ('table', 'label', 'CREATE TABLE label(label_id integer primary key, name varchar)'), ('table', 'key', 'CREATE TABLE key(key_id integer primary key, name varchar)'), ('table', 'color', 'CREATE TABLE color(color_id integer primary key, name varchar)'), ('table', 'playlist', 'CREATE TABLE playlist(playlist_id integer primary key, sequenceNo integer, name varchar, image_id integer, attribute integer, playlist_id_parent integer)'), ('table', 'playlist_content', 'CREATE TABLE playlist_content(playlist_id integer, content_id integer, sequenceNo integer)'), ('table', 'hotCueBankList', 'CREATE TABLE hotCueBankList(hotCueBankList_id integer primary key, sequenceNo integer, name varchar, image_id integer, attribute integer, hotCueBankList_id_parent integer)'), ('table', 'hotCueBankList_cue', 'CREATE TABLE hotCueBankList_cue(hotCueBankList_id integer, cue_id integer, sequenceNo integer)'), ('table', 'history', 'CREATE TABLE history(history_id integer primary key, sequenceNo integer, name varchar, attribute integer, history_id_parent integer)'), ('table', 'history_content', 'CREATE TABLE history_content(history_id integer, content_id integer, sequenceNo integer)'), ('table', 'image', 'CREATE TABLE image(image_id integer primary key, path varchar)'), ('table', 'cue', 'CREATE TABLE cue(cue_id integer primary key, content_id integer, kind integer, colorTableIndex integer, cueComment varchar, isActiveLoop integer, beatLoopNumerator integer, beatLoopDenominator integer, inUsec integer, outUsec integer, in150FramePerSec integer, out150FramePerSec integer, inMpegFrameNumber integer, outMpegFrameNumber integer, inMpegAbs integer, outMpegAbs integer, inDecodingStartFramePosition integer, outDecodingStartFramePosition integer, inFileOffsetInBlock integer, OutFileOffsetInBlock integer, inNumberOfSampleInBlock integer, outNumberOfSampleInBlock integer)'), ('table', 'menuItem', 'CREATE TABLE menuItem(menuItem_id integer primary key, kind integer, name varchar)'), ('table', 'category', 'CREATE TABLE category(category_id integer primary key, menuItem_id integer, sequenceNo integer, isVisible integer)'), ('table', 'sort', 'CREATE TABLE sort(sort_id integer primary key, menuItem_id integer, sequenceNo integer, isVisible integer, isSelectedAsSubColumn integer)'), ('table', 'property', 'CREATE TABLE property(deviceName varchar, dbVersion varchar, numberOfContents integer, createdDate varchar, backGroundColorType integer, myTagMasterDBID integer, appName varchar, appVersion varchar)'), ('table', 'recommendedLike', 'CREATE TABLE recommendedLike(content_id_1 integer, content_id_2 integer, rating integer, createdDate integer)'), ('table', 'myTag', 'CREATE TABLE myTag(myTag_id integer primary key, sequenceNo integer, name varchar, attribute integer, myTag_id_parent integer)'), ('table', 'myTag_content', 'CREATE TABLE myTag_content(myTag_id integer, content_id integer)'), ('index', 'index_playlist_content_playlist_id', 'CREATE INDEX index_playlist_content_playlist_id on playlist_content(playlist_id)'), ('index', 'index_myTag_content_myTag_id', 'CREATE INDEX index_myTag_content_myTag_id on myTag_content(myTag_id)'), ('index', 'index_myTag_content_content_id', 'CREATE INDEX index_myTag_content_content_id on myTag_content(content_id)'), ('index', 'index_hotCueBankList_cue_hotCueBankList_id', 'CREATE INDEX index_hotCueBankList_cue_hotCueBankList_id on hotCueBankList_cue(hotCueBankList_id)')]
ONELIB_MENU_ITEMS = [(1, 128, '\ufffaGENRE\ufffb'), (2, 129, '\ufffaARTIST\ufffb'), (3, 130, '\ufffaALBUM\ufffb'), (4, 131, '\ufffaTRACK\ufffb'), (5, 133, '\ufffaBPM\ufffb'), (6, 134, '\ufffaRATING\ufffb'), (7, 135, '\ufffaYEAR\ufffb'), (8, 136, '\ufffaREMIXER\ufffb'), (9, 137, '\ufffaLABEL\ufffb'), (10, 138, '\ufffaORIGINAL ARTIST\ufffb'), (11, 139, '\ufffaKEY\ufffb'), (12, 141, '\ufffaCUE\ufffb'), (13, 142, '\ufffaCOLOR\ufffb'), (14, 146, '\ufffaTIME\ufffb'), (15, 147, '\ufffaBITRATE\ufffb'), (16, 148, '\ufffaFILE NAME\ufffb'), (17, 132, '\ufffaPLAYLIST\ufffb'), (18, 152, '\ufffaHOT CUE BANK\ufffb'), (19, 149, '\ufffaHISTORY\ufffb'), (20, 145, '\ufffaSEARCH\ufffb'), (21, 150, '\ufffaCOMMENTS\ufffb'), (22, 140, '\ufffaDATE ADDED\ufffb'), (23, 151, '\ufffaDJ PLAY COUNT\ufffb'), (24, 144, '\ufffaFOLDER\ufffb'), (25, 161, '\ufffaDEFAULT\ufffb'), (26, 162, '\ufffaALPHABET\ufffb'), (27, 170, '\ufffaMATCHING\ufffb')]
ONELIB_CATEGORY_ROWS = [(1, 1, 0, 0), (2, 2, 1, 1), (3, 3, 2, 1), (4, 4, 3, 1), (5, 17, 5, 1), (6, 5, 0, 0), (7, 6, 0, 0), (8, 7, 0, 0), (9, 8, 0, 0), (10, 9, 0, 0), (11, 10, 0, 0), (12, 11, 4, 1), (15, 13, 0, 0), (17, 24, 9, 1), (18, 20, 7, 1), (19, 14, 0, 0), (20, 15, 0, 0), (21, 16, 0, 0), (22, 19, 6, 1), (23, 18, 0, 0), (26, 27, 8, 1), (27, 22, 10, 0)]
ONELIB_SORT_ROWS = [(0, 25, 1, 1, 0), (1, 26, 2, 1, 0), (2, 2, 3, 1, 0), (3, 3, 4, 1, 0), (4, 5, 5, 1, 0), (5, 6, 6, 1, 0), (6, 1, 0, 0, 0), (7, 21, 0, 0, 0), (8, 14, 0, 0, 0), (9, 8, 0, 0, 0), (10, 9, 0, 0, 0), (11, 10, 0, 0, 0), (12, 11, 7, 1, 0), (13, 15, 0, 0, 0), (15, 13, 0, 0, 0), (16, 23, 0, 0, 0), (17, 22, 0, 0, 0)]


def build_onelib(lib, path: str, key: Optional[str] = None):
    """Create a new, encrypted exportLibrary.db at `path` from an rblib.Library."""
    if sqlcipher is None:
        raise OneLibError("sqlcipher3 is not installed: pip install sqlcipher3-binary")
    if os.path.exists(path):
        raise OneLibError(f"{path} already exists; refusing to overwrite")
    lib.finalize()
    R = lib.resolve()
    p = lib.properties
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    conn = sqlcipher.connect(path)
    try:
        k = resolve_key(key).replace("'", "''")
        conn.execute(f"PRAGMA key = '{k}'")
        conn.execute("PRAGMA journal_mode = WAL")
        for typ, _name, sql in ONELIB_SCHEMA:
            conn.execute(sql)
        ins = lambda table, rows: [conn.execute(
            f"INSERT INTO {table} VALUES ({','.join('?' * len(r))})", r) for r in rows]
        ins("artist", [(i, n, "") for n, i in sorted(R.artists.items(), key=lambda kv: kv[1])])
        ins("album", [(i, n, R.artists.get(a, 0), 0, 0, "")
                      for (n, a), i in sorted(R.albums.items(), key=lambda kv: kv[1])])
        ins("genre", [(i, n) for n, i in sorted(R.genres.items(), key=lambda kv: kv[1])])
        ins("label", [(i, n) for n, i in sorted(R.labels.items(), key=lambda kv: kv[1])])
        ins("key", [(i, n) for n, i in sorted(R.keys.items(), key=lambda kv: kv[1])])
        ins("color", [(i, n) for n, i in sorted(R.colors.items(), key=lambda kv: kv[1])])
        ins("image", [(i, n) for n, i in sorted(R.images.items(), key=lambda kv: kv[1])])
        rows = []
        for t in lib.tracks:
            rows.append((
                t.id, t.title, "", t.subtitle, int(round(t.bpm * 100)), t.duration,
                t.track_number, t.disc_number, R.artists.get(t.artist, 0),
                R.artists.get(t.remixer, 0), R.artists.get(t.original_artist, 0),
                R.artists.get(t.composer, 0), R.artists.get(t.lyricist, 0),
                R.albums.get((t.album, t.album_artist), 0), R.genres.get(t.genre, 0),
                R.labels.get(t.label, 0), R.keys.get(t.key, 0), R.colors.get(t.color, 0),
                R.images.get(t.artwork_path, 0), t.comment, t.rating, t.year, t.release_date,
                t.date_created, t.date_added, t.file_path, t.filename, t.file_size,
                t.file_type_code, t.bitrate, t.bit_depth, t.sample_rate, t.isrc, t.play_count,
                int(t.hot_cue_autoload), int(t.kuvo_deliver), t.kuvo_comment, t.master_db_id,
                t.master_content_id, t.analyze_path, t.analysed_bits, t.content_link,
                t.has_modified, t.cue_update_count, t.analysis_update_count,
                t.information_update_count))
        ins("content", rows)
        ins("playlist", [(pl.id, pl.sequence, pl.name, 0, 1 if pl.is_folder else 0, pl.parent_id)
                         for pl in lib.playlists])
        ins("playlist_content", [(pl.id, tid, i) for pl in lib.playlists if not pl.is_folder
                                 for i, tid in enumerate(pl.track_ids, 1)])
        ins("history", [(h.id, h.sequence, h.name, 0, 0) for h in lib.history])
        ins("history_content", [(h.id, tid, i) for h in lib.history
                                for i, tid in enumerate(h.track_ids, 1)])
        mt = []
        for c in lib.tag_categories:
            mt.append((c.id, c.position, c.name, 1, 0))
            mt += [(t.id, t.position, t.name, 0, c.id) for t in c.tags]
        ins("myTag", mt)
        ins("myTag_content", [(R.tag_ids[full], t.id) for t in lib.tracks for full in t.tags])
        ins("menuItem", ONELIB_MENU_ITEMS)
        ins("category", ONELIB_CATEGORY_ROWS)
        ins("sort", ONELIB_SORT_ROWS)
        ins("property", [(p["device_name"], p["db_version"], len(lib.tracks), p["created_date"],
                          p["background_color_type"], p["my_tag_master_id"], p["app_name"],
                          p["app_version"])])
        conn.commit()
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    finally:
        conn.close()
    for suffix in ("-wal", "-shm"):          # leave a single clean file
        if os.path.exists(path + suffix) and os.path.getsize(path + suffix) == 0:
            os.remove(path + suffix)


def library_from_onelib(lib: "OneLib"):
    """Convert an opened exportLibrary.db into an rblib.Library (ids pinned)."""
    import rblib
    out = rblib.Library()
    for t in lib.tracks:
        out.tracks.append(rblib.LibTrack(
            id=t.id, title=t.title, subtitle=t.subtitle, artist=t.artist, remixer=t.remixer,
            original_artist=t.original_artist, composer=t.composer, lyricist=t.lyricist,
            album=t.album, album_artist=t.album_artist, genre=t.genre, label=t.label, key=t.key,
            color=t.color, bpm=t.bpm, duration=t.duration, year=t.year,
            track_number=t.track_number, disc_number=t.disc_number, rating=t.rating,
            play_count=t.play_count, comment=t.comment, isrc=t.isrc,
            release_date=t.release_date, date_created=t.date_created, date_added=t.date_added,
            file_path=t.file_path, filename=t.filename, file_size=t.file_size,
            file_type=t.file_type if t.file_type in rblib.FILE_TYPE_CODES else "WAV",
            bitrate=t.bitrate, bit_depth=t.bit_depth, sample_rate=t.sample_rate,
            analyze_path=t.analyze_path, artwork_path=t.artwork_path,
            master_db_id=t.master_db_id, master_content_id=t.master_content_id,
            content_link=t.content_link, analysed_bits=t.analysed_bits,
            hot_cue_autoload=t.hot_cue_autoload, kuvo_deliver=t.kuvo_deliver,
            kuvo_comment=t.kuvo_comment, has_modified=t.has_modified,
            cue_update_count=t.cue_update_count, analysis_update_count=t.analysis_update_count,
            information_update_count=t.information_update_count,
            tags=sorted(x.full_name for x in t.tags)))
    out.playlists = [rblib.LibPlaylist(p.id, p.name, p.parent_id, p.is_folder, p.sequence,
                                       list(p.track_ids)) for p in lib.playlists]
    out.history = [rblib.LibHistory(h.id, h.name, h.sequence, list(h.track_ids))
                   for h in lib.history]
    out.tag_categories = [
        rblib.TagCategory(c.name, c.id, c.position,
                          [rblib.TagDef(t.name, t.id, t.position) for t in lib.tags_in(c)])
        for c in lib.categories]
    pr = lib.properties
    out.properties = {
        "created_date": pr.get("createdDate", ""), "device_name": pr.get("deviceName", ""),
        "db_version": pr.get("dbVersion", "1000"), "app_name": pr.get("appName", "rekordbox"),
        "app_version": pr.get("appVersion", "70300"),
        "background_color_type": pr.get("backGroundColorType", 0),
        "my_tag_master_id": pr.get("myTagMasterDBID", 0)}
    q = lambda sql: lib.query(sql)
    out.ids = {
        "artist": {r["name"]: r["artist_id"] for r in q("SELECT * FROM artist")},
        "genre": {r["name"]: r["genre_id"] for r in q("SELECT * FROM genre")},
        "label": {r["name"]: r["label_id"] for r in q("SELECT * FROM label")},
        "key": {r["name"]: r["key_id"] for r in q("SELECT * FROM key")},
        "image": {r["path"]: r["image_id"] for r in q("SELECT * FROM image")},
        "album": [{"name": r["name"], "id": r["album_id"], "artist": r["artist_name"] or ""}
                  for r in q("SELECT al.*, a.name AS artist_name FROM album al "
                             "LEFT JOIN artist a ON a.artist_id = al.artist_id")],
    }
    return out


# --------------------------------------------------------------------------
# CLI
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


def cmd_info(lib: OneLib, a):
    p = lib.properties
    print(f"File             : {os.path.basename(lib.path)}")
    print(f"Encryption       : SQLCipher {lib.query('PRAGMA cipher_version')[0]['cipher_version']}")
    for k in ("appName", "appVersion", "dbVersion", "createdDate", "deviceName",
              "numberOfContents", "myTagMasterDBID", "backGroundColorType"):
        if k in p:
            print(f"{k:<17}: {p[k]!r}")
    print()
    _print_table([[n, str(c)] for n, c in lib.table_counts()], ["table", "rows"])


def cmd_tracks(lib: OneLib, a):
    ts = list(lib.tracks)
    keyfn = {
        "id": lambda t: t.id, "title": lambda t: t.title.lower(),
        "artist": lambda t: t.artist.lower(), "bpm": lambda t: t.bpm,
        "key": lambda t: t.key, "year": lambda t: t.year,
        "duration": lambda t: t.duration, "added": lambda t: t.date_added,
        "plays": lambda t: t.play_count, "type": lambda t: t.file_type,
    }[a.sort]
    ts.sort(key=keyfn, reverse=a.reverse)
    if a.limit:
        ts = ts[:a.limit]
    headers = ["id", "title", "artist", "bpm", "key", "len", "type", "genre"]
    rows = [[str(t.id), t.title[:40], t.artist[:28], f"{t.bpm:.1f}", t.key,
             t.duration_str, t.file_type, t.genre[:20]] for t in ts]
    if any(t.tags for t in lib.tracks):
        headers.append("tags")
        for r, t in zip(rows, ts):
            r.append(", ".join(x.name for x in t.tags))
    _print_table(rows, headers)
    print(f"\n{len(ts)} track(s)")


def cmd_search(lib: OneLib, a):
    q = a.query.lower()
    hits = [t for t in lib.tracks if any(
        q in (getattr(t, f) or "").lower()
        for f in ("title", "artist", "remixer", "album", "genre", "comment",
                  "filename", "label"))]
    _print_table([[str(t.id), t.title[:40], t.artist[:28], t.album[:24],
                   f"{t.bpm:.1f}", t.key] for t in hits],
                 ["id", "title", "artist", "album", "bpm", "key"])
    print(f"\n{len(hits)} match(es)")


def cmd_show(lib: OneLib, a):
    t = lib.track_by_id(a.id)
    if not t:
        sys.exit(f"No track with id {a.id}")
    for k, v in asdict(t).items():
        if k == "tags":
            v = ", ".join(x.full_name for x in t.tags)
        print(f"{k:>18} : {v}")
    print(f"{'duration_str':>18} : {t.duration_str}")


def cmd_tags(lib: OneLib, a):
    if a.json:
        out = [{"id": c.id, "name": c.name, "position": c.position,
                "tags": [{"id": t.id, "name": t.name, "position": t.position,
                          "track_count": t.track_count} for t in lib.tags_in(c)]}
               for c in lib.categories]
        json.dump(out, sys.stdout, indent=2, ensure_ascii=False)
        print()
        return
    cats = lib.categories
    n_tags = sum(1 for t in lib.tags if not t.is_category)
    print(f"{len(cats)} categories, {n_tags} tags\n")
    for c in cats:
        kids = lib.tags_in(c)
        print(f"{c.name}  (category id {c.id}, {len(kids)} tag{'s' if len(kids) != 1 else ''})")
        for t in kids:
            print(f"  {t.position:>2}  {t.name:<22} id={t.id:<11} tracks: {t.track_count}")
        print()
    if not any(t.track_count for t in lib.tags):
        print("(No track has any My Tag applied: myTag_content is empty.)")


def cmd_tagged(lib: OneLib, a):
    matches = lib.find_tags(a.tag)
    if not matches:
        sys.exit(f"No tag named '{a.tag}'. Known tags: "
                 + ", ".join(t.full_name for t in lib.tags if not t.is_category))
    exact = [m for m in matches if m.full_name.lower() == a.tag.lower()]
    if len(matches) > 1 and not exact:
        sys.exit("Name is ambiguous; use Category/Tag. Matches: "
                 + ", ".join(m.full_name for m in matches))
    ids = {m.id for m in (exact or matches)}
    hits = [t for t in lib.tracks if any(x.id in ids for x in t.tags)]
    if not hits:
        print("No tracks carry that tag.")
        return
    _print_table([[str(t.id), t.title[:40], t.artist[:28], f"{t.bpm:.1f}", t.key]
                  for t in hits], ["id", "title", "artist", "bpm", "key"])
    print(f"\n{len(hits)} track(s)")


def _label(lib, tid):
    t = lib.track_by_id(tid)
    if not t:
        return f"<missing track {tid}>"
    return f"{t.artist} - {t.title}" if t.artist else t.title


def cmd_playlists(lib: OneLib, a):
    pls = lib.playlists
    if not pls:
        print("No playlists in this export.")
        return
    by_parent: Dict[int, List[Playlist]] = {}
    for p in pls:
        by_parent.setdefault(p.parent_id, []).append(p)

    def walk(pid, depth):
        for p in by_parent.get(pid, []):
            kind = "[folder]" if p.is_folder else f"({len(p.track_ids)} tracks)"
            print("  " * depth + f"- {p.name} {kind}")
            if not p.is_folder:
                for tid in p.track_ids:
                    print("  " * (depth + 1) + f"· {_label(lib, tid)}")
            walk(p.id, depth + 1)
    walk(0, 0)


def cmd_history(lib: OneLib, a):
    sessions = lib.history
    if not sessions:
        print("No history sessions in this export.")
        return
    if a.id is None:
        _print_table([[str(h.id), h.name, str(len(h.track_ids))] for h in sessions],
                     ["id", "name", "tracks"])
        return
    h = next((x for x in sessions if x.id == a.id), None)
    if not h:
        sys.exit(f"No history session with id {a.id}")
    print(f"{h.name}  ({len(h.track_ids)} tracks)\n")
    for i, tid in enumerate(h.track_ids, 1):
        print(f"{i:>3}. [{tid}] {_label(lib, tid)}")


def cmd_menu(lib: OneLib, a):
    m = lib.menu()
    for title, key in (("Browse categories", "categories"), ("Sort options", "sort_options")):
        print(title)
        _print_table([[d["name"], "yes" if d["visible"] else "no", str(d["order"])]
                      for d in m[key]], ["name", "shown", "order"])
        print()


def cmd_sql(lib: OneLib, a):
    try:
        rows = lib.query(a.statement)
    except Exception as e:
        sys.exit(f"SQL error: {e}")
    if not rows:
        print("(no rows)")
        return
    shown = rows[:a.limit] if a.limit else rows
    _print_table([[("" if v is None else str(v))[:60] for v in r.values()] for r in shown],
                 list(rows[0].keys()))
    print(f"\n{len(shown)} of {len(rows)} row(s)")


def cmd_decrypt(lib: OneLib, a):
    lib.export_plaintext(a.output)
    print(f"Wrote unencrypted SQLite copy to {a.output}", file=sys.stderr)


def cmd_export(lib: OneLib, a):
    rows = []
    for t in lib.tracks:
        d = asdict(t)
        d["tags"] = [x.full_name for x in t.tags]
        rows.append(d)
    out = open(a.output, "w", newline="", encoding="utf-8") if a.output else sys.stdout
    try:
        if a.format == "json":
            json.dump({
                "properties": lib.properties,
                "tracks": rows,
                "tag_categories": [{"name": c.name, "tags": [t.name for t in lib.tags_in(c)]}
                                   for c in lib.categories],
                "playlists": [asdict(p) for p in lib.playlists],
                "history": [asdict(h) for h in lib.history],
            }, out, indent=2, ensure_ascii=False, default=str)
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


# (label, PDB Track attribute, OneTrack attribute)
_COMPARE_FIELDS = [
    ("title", "title", "title"), ("artist", "artist", "artist"),
    ("album", "album", "album"), ("genre", "genre", "genre"),
    ("label", "label", "label"), ("key", "key", "key"), ("color", "color", "color"),
    ("bpm", "bpm", "bpm"), ("duration", "duration", "duration"),
    ("year", "year", "year"), ("track number", "track_number", "track_number"),
    ("disc number", "disc_number", "disc_number"), ("rating", "rating", "rating"),
    ("play count", "play_count", "play_count"), ("comment", "comment", "comment"),
    ("bitrate", "bitrate", "bitrate"), ("sample rate", "sample_rate", "sample_rate"),
    ("bit depth", "sample_depth", "bit_depth"), ("file size", "file_size", "file_size"),
    ("file path", "file_path", "file_path"), ("filename", "filename", "filename"),
    ("analysis path", "analyze_path", "analyze_path"),
    ("pdb date_added = db dateCreated", "date_added", "date_created"),
    ("pdb analyze_date = db dateAdded", "analyze_date", "date_added"),
]


def cmd_compare(lib: OneLib, a):
    try:
        import pdbtool
    except ImportError:
        sys.exit("error: 'compare' needs pdbtool.py in the same folder")
    pdb = pdbtool.PDB(a.pdb)
    ext_path = a.ext or pdbtool.find_ext_file(a.pdb)
    ext = pdbtool.ExtPDB(ext_path) if ext_path else None

    P = {t.id: t for t in pdb.tracks}
    O = {t.id: t for t in lib.tracks}
    both = sorted(set(P) & set(O))
    print(f"Tracks: {os.path.basename(a.pdb)}={len(P)}  "
          f"{os.path.basename(lib.path)}={len(O)}  shared ids={len(both)}")
    only_p, only_o = sorted(set(P) - set(O)), sorted(set(O) - set(P))
    if only_p:
        print(f"  only in PDB: {only_p}")
    if only_o:
        print(f"  only in DB : {only_o}")
    print(f"\nField agreement across {len(both)} shared tracks:")
    for label, pa, oa in _COMPARE_FIELDS:
        bad = []
        for i in both:
            x, y = getattr(P[i], pa), getattr(O[i], oa)
            if isinstance(x, float) or isinstance(y, float):
                x, y = round(x, 2), round(y, 2)
            if x != y:
                bad.append((i, x, y))
        status = "all match" if not bad else f"{len(bad)} DIFFER"
        print(f"  {label:<34} {len(both) - len(bad):>3}/{len(both)}  {status}")
        for i, x, y in bad[:3]:
            print(f"      id {i}: pdb={x!r} db={y!r}")

    print("\nMy Tags:")
    if ext is None:
        print("  (no exportExt.pdb found; pass --ext PATH)")
        return
    ptags = {t.id: (t.name, t.parent_id, t.position, t.is_category) for t in ext._live}
    otags = {t.id: (t.name, t.parent_id, t.position, t.is_category) for t in lib.tags}
    print(f"  rows: pdb={len(ptags)} db={len(otags)}  "
          f"identical (id, name, parent, position, is-category): {ptags == otags}")
    pm = ext.master_db_id
    om = lib.properties.get("myTagMasterDBID")
    print(f"  My Tag master ID: pdb={pm} db={om}  match: {pm == om}")
    n_db = sum(t.track_count for t in lib.tags)
    print(f"  track-tag links: db={n_db} pdb rows={ext.summary()['tag_track_rows']}")


def cmd_library(lib: OneLib, a):
    out = library_from_onelib(lib)
    if a.output:
        out.to_json(a.output)
        print(f"Wrote library description ({len(out.tracks)} tracks) to {a.output}", file=sys.stderr)
    else:
        json.dump(out.to_dict(), sys.stdout, indent=1, ensure_ascii=False)
        print()


def cmd_edit(lib: OneLib, a):
    """Read the database, apply one edit (see rblib.apply_edit), write the result."""
    import rblib
    if not a.output and not a.in_place:
        sys.exit("error: give -o FILE to write the edited copy, or --in-place to replace the "
                 "input (a .bak backup is kept)")
    out = library_from_onelib(lib)
    try:
        msg = rblib.apply_edit(out, a)
        out.finalize()
    except (rblib.LibraryError, ValueError) as e:
        sys.exit(f"error: {e}")
    dest = a.db if a.in_place else a.output
    sidecars = ("-wal", "-shm")
    if a.in_place:
        if os.path.exists(dest + ".bak"):
            sys.exit(f"error: backup {dest}.bak already exists; move it away first")
    elif os.path.exists(dest):
        sys.exit(f"error: {dest} already exists; choose another -o")
    tmp = dest + ".new"
    for suf in ("",) + sidecars:
        if os.path.exists(tmp + suf):
            os.remove(tmp + suf)
    build_onelib(out, tmp, a.key)
    if a.in_place:
        os.replace(dest, dest + ".bak")
        for suf in sidecars:      # a stale -wal beside a new file would be replayed onto it
            if os.path.exists(dest + suf):
                os.replace(dest + suf, dest + ".bak" + suf)
    os.replace(tmp, dest)
    print(f"wrote {dest}" + (f" (backup: {dest}.bak)" if a.in_place else ""))
    print(msg)


def _main_new(argv):
    """`onelibtool.py new -o exportLibrary.db`: create an empty database."""
    import rblib
    ap = argparse.ArgumentParser(prog="onelibtool.py new",
                                 description="Create an empty encrypted exportLibrary.db.")
    ap.add_argument("-o", "--output", default="exportLibrary.db")
    ap.add_argument("--key", help="database key (default: ONELIB_KEY env var, then pyrekordbox)")
    ap.add_argument("--no-default-tags", action="store_true")
    a = ap.parse_args(argv)
    try:
        build_onelib(rblib.Library.new(default_tags=not a.no_default_tags), a.output, a.key)
    except (OneLibError, OSError) as e:
        sys.exit(f"error: {e}")
    print(f"wrote {a.output}")


def _main_build(argv):
    """`onelibtool.py build LIBRARY.json -o exportLibrary.db`: create the database from nothing."""
    import rblib
    ap = argparse.ArgumentParser(
        prog="onelibtool.py build",
        description="Create an encrypted exportLibrary.db from a library JSON description.")
    ap.add_argument("library", help="library JSON (rblib format; see `python rblib.py template`)")
    ap.add_argument("-o", "--output", default="exportLibrary.db")
    ap.add_argument("--key", help="database key (default: ONELIB_KEY env var, then pyrekordbox)")
    a = ap.parse_args(argv)
    try:
        lib = rblib.Library.from_json(a.library)
        build_onelib(lib, a.output, a.key)
    except (rblib.LibraryError, OneLibError, OSError, ValueError) as e:
        sys.exit(f"error: {e}")
    print(f"wrote {a.output} ({os.path.getsize(a.output)} bytes, {len(lib.tracks)} tracks)")


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv and argv[0] == "build":
        return _main_build(argv[1:])
    if argv and argv[0] == "new":
        return _main_new(argv[1:])
    ap = argparse.ArgumentParser(description="Read rekordbox exportLibrary.db (OneLibrary).")
    ap.add_argument("db", help="path to exportLibrary.db")
    ap.add_argument("--key", help="database key (default: ONELIB_KEY env var, "
                                  "then pyrekordbox's built-in key)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("info", help="properties and table row counts").set_defaults(fn=cmd_info)

    p = sub.add_parser("tracks", help="list tracks")
    p.add_argument("--sort", default="id",
                   choices=["id", "title", "artist", "bpm", "key", "year", "duration",
                            "added", "plays", "type"])
    p.add_argument("--reverse", action="store_true")
    p.add_argument("--limit", type=int, default=0)
    p.set_defaults(fn=cmd_tracks)

    p = sub.add_parser("search", help="search title/artist/album/genre/comment/filename")
    p.add_argument("query")
    p.set_defaults(fn=cmd_search)

    p = sub.add_parser("show", help="show every field of one track")
    p.add_argument("id", type=int)
    p.set_defaults(fn=cmd_show)

    p = sub.add_parser("tags", help="My Tag categories and tags with track counts")
    p.add_argument("--json", action="store_true")
    p.set_defaults(fn=cmd_tags)

    p = sub.add_parser("tagged", help="tracks carrying a tag (name or Category/Tag)")
    p.add_argument("tag")
    p.set_defaults(fn=cmd_tagged)

    sub.add_parser("playlists", help="playlist tree").set_defaults(fn=cmd_playlists)

    p = sub.add_parser("history", help="play-history sessions")
    p.add_argument("id", type=int, nargs="?", help="show one session's tracks")
    p.set_defaults(fn=cmd_history)

    sub.add_parser("menu", help="browse categories and sort options").set_defaults(fn=cmd_menu)

    p = sub.add_parser("sql", help="run a read-only SELECT against the decrypted data")
    p.add_argument("statement")
    p.add_argument("--limit", type=int, default=200)
    p.set_defaults(fn=cmd_sql)

    p = sub.add_parser("decrypt", help="write an unencrypted SQLite copy")
    p.add_argument("-o", "--output", required=True)
    p.set_defaults(fn=cmd_decrypt)

    p = sub.add_parser("library", help="write an rblib JSON description (input for `build`)")
    p.add_argument("-o", "--output")
    p.set_defaults(fn=cmd_library)

    import rblib as _rblib
    _rblib.add_edit_parsers(sub, "path of the edited database to write")
    for name in _rblib.EDIT_COMMANDS:
        sub.choices[name].set_defaults(fn=cmd_edit)

    p = sub.add_parser("export", help="dump the library to CSV or JSON")
    p.add_argument("-f", "--format", choices=["csv", "json"], default="csv")
    p.add_argument("-o", "--output")
    p.set_defaults(fn=cmd_export)

    p = sub.add_parser("compare", help="cross-check against export.pdb / exportExt.pdb")
    p.add_argument("pdb", help="path to export.pdb")
    p.add_argument("--ext", help="path to exportExt.pdb (default: look beside export.pdb)")
    p.set_defaults(fn=cmd_compare)

    args = ap.parse_args(argv)
    try:
        lib = OneLib(args.db, args.key)
    except (OneLibError, OSError) as e:
        sys.exit(f"error: {e}")
    try:
        args.fn(lib, args)
    except OneLibError as e:
        sys.exit(f"error: {e}")
    except BrokenPipeError:
        pass
    finally:
        lib.close()


if __name__ == "__main__":
    main()
