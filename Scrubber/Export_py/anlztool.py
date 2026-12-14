#!/usr/bin/env python3
"""
anlztool - read, edit and create rekordbox ANLZ analysis files
(ANLZ0000.DAT / .EXT / .2EX), the per-track files under PIONEER/USBANLZ/.

Design: every file is parsed into typed sections, then re-serialised and compared
byte-for-byte with the input. A section that does not round-trip exactly (or that
the tool does not understand) is kept as a RawSection, so reading and writing a
file can never silently change data. All values are big-endian.

File layout
    'PMAI' u32 len_header(28) u32 len_file  + 16 header bytes
    then tagged sections:  fourcc  u32 len_header  u32 len_tag  <header extra>  <body>

Sections understood
    .DAT  PPTH path   PVBR vbr index   PQTZ beat grid   PWAV/PWV2 waveform previews
          PCOB memory / hot cues
    .EXT  PPTH   PWV3 waveform detail   PWV5 colour detail   PWV4 colour preview
          PCOB   PCO2 extended cues (comments, colours)
    .2EX  PPTH   PWV7 3-band detail   PWV6 3-band preview   PWVC (3 x u16)
          PVDI vocal-detection confidence
    anything else (e.g. PSSI song structure, PVB2) is preserved verbatim.

Library use
    from anlztool import AnlzFile, new_analysis
    f = AnlzFile.read("ANLZ0000.DAT")
    for b in f.get("PQTZ")[0].beats: print(b.beat, b.bpm, b.time_ms)
    files = new_analysis("/Contents/Artist/Track.wav", bpm=128, duration_s=210)
    files["DAT"].write("ANLZ0000.DAT")

CLI
    python anlztool.py info ANLZ0000.DAT
    python anlztool.py dump ANLZ0000.EXT --json > ext.json      # lossless, editable
    python anlztool.py build ext.json -o out/ANLZ0000.EXT
    python anlztool.py verify ANLZ0000.DAT ANLZ0000.EXT ANLZ0000.2EX
    python anlztool.py new --path /Contents/A/B.wav --bpm 128 --duration 210 -o out/ANLZ0000
    python anlztool.py new --wav track.wav --path /Contents/A/B.wav --bpm 128 -o out/ANLZ0000

What `new` produces: correct structure with a constant-tempo beat grid and
waveforms computed from a WAV (needs numpy for the 3-band colours; without a WAV,
a flat placeholder). The colour/3-band waveform encodings follow community
documentation and were checked against a real export, but their *visual* quality
is an approximation of rekordbox's own analysis.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import struct
import sys
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

try:  # optional, only for waveform generation from audio
    import numpy as np
except ImportError:  # pragma: no cover
    np = None

DEFAULT_HEADER_TAIL = bytes.fromhex("00000001000100000001000000000000")
FILE_KINDS = ("DAT", "EXT", "2EX")


class AnlzError(Exception):
    pass


# --------------------------------------------------------------------------
# Section base + registry
# --------------------------------------------------------------------------

TYPES: Dict[str, type] = {}


def register(cls):
    TYPES[cls.FOURCC] = cls
    return cls


class Section:
    FOURCC = "????"

    def __init__(self, fourcc: Optional[str] = None):
        self.fourcc = fourcc or self.FOURCC

    # -- serialisation ------------------------------------------------------
    def encode_parts(self) -> Tuple[bytes, bytes]:
        raise NotImplementedError

    def to_bytes(self) -> bytes:
        he, body = self.encode_parts()
        lh = 12 + len(he)
        return self.fourcc.encode("ascii") + struct.pack(">II", lh, lh + len(body)) + he + body

    @classmethod
    def from_parts(cls, fourcc: str, he: bytes, body: bytes) -> "Section":
        raise NotImplementedError

    # -- human / JSON -------------------------------------------------------
    def summary(self) -> str:
        return ""

    def to_dict(self) -> dict:
        raise NotImplementedError

    @classmethod
    def from_dict(cls, d: dict) -> "Section":
        raise NotImplementedError


class RawSection(Section):
    """Any section the tool does not model: preserved byte-for-byte."""

    def __init__(self, fourcc: str, header_extra: bytes = b"", body: bytes = b""):
        super().__init__(fourcc)
        self.header_extra, self.body = header_extra, body

    def encode_parts(self):
        return self.header_extra, self.body

    @classmethod
    def from_parts(cls, fourcc, he, body):
        return cls(fourcc, he, body)

    def summary(self):
        return f"{len(self.body)} body bytes (not decoded, preserved verbatim)"

    def to_dict(self):
        return {"fourcc": self.fourcc, "raw": True,
                "header_extra": self.header_extra.hex(), "body": self.body.hex()}

    @classmethod
    def from_dict(cls, d):
        return cls(d["fourcc"], bytes.fromhex(d["header_extra"]), bytes.fromhex(d["body"]))


# --------------------------------------------------------------------------
# PPTH / PVBR / PQTZ / PVDI / PWVC
# --------------------------------------------------------------------------

@register
class PathSection(Section):
    FOURCC = "PPTH"

    def __init__(self, path: str = "", nul: bool = True):
        super().__init__()
        self.path, self.nul = path, nul

    def encode_parts(self):
        raw = (self.path + ("\0" if self.nul else "")).encode("utf-16-be")
        return struct.pack(">I", len(raw)), raw

    @classmethod
    def from_parts(cls, fourcc, he, body):
        (n,) = struct.unpack(">I", he)
        if n != len(body) or n % 2:
            raise ValueError("bad PPTH length")
        txt = body.decode("utf-16-be")
        return cls(txt.rstrip("\0"), txt.endswith("\0"))

    def summary(self):
        return self.path

    def to_dict(self):
        return {"fourcc": self.fourcc, "path": self.path, "nul": self.nul}

    @classmethod
    def from_dict(cls, d):
        return cls(d["path"], d.get("nul", True))


@register
class VbrSection(Section):
    FOURCC = "PVBR"

    def __init__(self, index: Optional[List[int]] = None, u1: int = 0, u2: int = 0):
        super().__init__()
        self.index = list(index) if index is not None else [0] * 400
        self.u1, self.u2 = u1, u2

    def encode_parts(self):
        return struct.pack(">I", self.u1), struct.pack(">400II", *self.index, self.u2)

    @classmethod
    def from_parts(cls, fourcc, he, body):
        if len(he) != 4 or len(body) != 1604:
            raise ValueError("bad PVBR size")
        vals = struct.unpack(">401I", body)
        return cls(list(vals[:400]), struct.unpack(">I", he)[0], vals[400])

    def summary(self):
        return f"400-entry seek index ({'all zero (CBR)' if not any(self.index) else 'populated'})"

    def to_dict(self):
        return {"fourcc": self.fourcc, "u1": self.u1, "u2": self.u2,
                "index": self.index if any(self.index) else "zeros"}

    @classmethod
    def from_dict(cls, d):
        idx = d.get("index", "zeros")
        return cls(None if idx == "zeros" else idx, d.get("u1", 0), d.get("u2", 0))


@dataclass
class Beat:
    beat: int            # position within the bar, 1..4
    tempo: int           # BPM x 100
    time_ms: int

    @property
    def bpm(self) -> float:
        return self.tempo / 100.0


@register
class BeatGridSection(Section):
    FOURCC = "PQTZ"

    def __init__(self, beats: Optional[List[Beat]] = None, u1: int = 0, u2: int = 0x80000):
        super().__init__()
        self.beats = beats or []
        self.u1, self.u2 = u1, u2

    def encode_parts(self):
        he = struct.pack(">III", self.u1, self.u2, len(self.beats))
        return he, b"".join(struct.pack(">HHI", b.beat, b.tempo, b.time_ms) for b in self.beats)

    @classmethod
    def from_parts(cls, fourcc, he, body):
        u1, u2, n = struct.unpack(">III", he)
        if len(body) != 8 * n:
            raise ValueError("bad PQTZ size")
        beats = [Beat(*struct.unpack_from(">HHI", body, 8 * i)) for i in range(n)]
        return cls(beats, u1, u2)

    def summary(self):
        if not self.beats:
            return "no beats"
        t = sorted({b.tempo for b in self.beats})
        return (f"{len(self.beats)} beats, {self.beats[0].time_ms}..{self.beats[-1].time_ms} ms, "
                f"tempo {', '.join(f'{x / 100:g}' for x in t[:4])}{'...' if len(t) > 4 else ''} BPM")

    def to_dict(self):
        return {"fourcc": self.fourcc, "u1": self.u1, "u2": self.u2,
                "beats": [[b.beat, b.tempo, b.time_ms] for b in self.beats]}

    @classmethod
    def from_dict(cls, d):
        return cls([Beat(*x) for x in d["beats"]], d.get("u1", 0), d.get("u2", 0x80000))


@register
class VocalSection(Section):
    """PVDI: vocal-detection confidence values (per pyrekordbox)."""
    FOURCC = "PVDI"

    def __init__(self, confidence: bytes = b"", u1: int = 0x80000400, u2: int = 0x56220001):
        super().__init__()
        self.confidence, self.u1, self.u2 = confidence, u1, u2

    def encode_parts(self):
        return struct.pack(">III", self.u1, self.u2, len(self.confidence)), self.confidence

    @classmethod
    def from_parts(cls, fourcc, he, body):
        u1, u2, n = struct.unpack(">III", he)
        if n != len(body):
            raise ValueError("bad PVDI size")
        return cls(body, u1, u2)

    def summary(self):
        return f"{len(self.confidence)} confidence bytes, u1=0x{self.u1:08x} u2=0x{self.u2:08x}"

    def to_dict(self):
        return {"fourcc": self.fourcc, "u1": self.u1, "u2": self.u2,
                "confidence": self.confidence.hex()}

    @classmethod
    def from_dict(cls, d):
        return cls(bytes.fromhex(d["confidence"]), d.get("u1", 0x80000400), d.get("u2", 0x56220001))


@register
class PwvcSection(Section):
    """PWVC: one u16 header word and three u16 values (meaning undocumented)."""
    FOURCC = "PWVC"

    def __init__(self, values: Tuple[int, int, int] = (0, 0, 0), unknown: int = 0):
        super().__init__()
        self.values, self.unknown = tuple(values), unknown

    def encode_parts(self):
        return struct.pack(">H", self.unknown), struct.pack(">3H", *self.values)

    @classmethod
    def from_parts(cls, fourcc, he, body):
        if len(he) != 2 or len(body) != 6:
            raise ValueError("bad PWVC size")
        return cls(struct.unpack(">3H", body), struct.unpack(">H", he)[0])

    def summary(self):
        return f"values {self.values}"

    def to_dict(self):
        return {"fourcc": self.fourcc, "unknown": self.unknown, "values": list(self.values)}

    @classmethod
    def from_dict(cls, d):
        return cls(d["values"], d.get("unknown", 0))


# --------------------------------------------------------------------------
# Waveforms
# --------------------------------------------------------------------------

class WaveSection(Section):
    """Fixed-entry-size waveform sections (PWV3/4/5/6/7)."""
    EB = 1            # bytes per entry
    HAS_UNK = True    # a trailing u32 in the header
    DEFAULT_UNK = 0

    def __init__(self, entries: bytes = b"", unk: Optional[int] = None):
        super().__init__()
        self.entries = entries
        self.unk = self.DEFAULT_UNK if unk is None else unk

    @property
    def count(self) -> int:
        return len(self.entries) // self.EB

    def encode_parts(self):
        he = struct.pack(">II", self.EB, self.count)
        if self.HAS_UNK:
            he += struct.pack(">I", self.unk)
        return he, self.entries

    @classmethod
    def from_parts(cls, fourcc, he, body):
        want = 12 if cls.HAS_UNK else 8
        if len(he) != want:
            raise ValueError("bad waveform header")
        eb, n = struct.unpack_from(">II", he)
        unk = struct.unpack_from(">I", he, 8)[0] if cls.HAS_UNK else None
        if eb != cls.EB or len(body) != eb * n:
            raise ValueError("bad waveform size")
        return cls(body, unk)

    def summary(self):
        return f"{self.count} entries x {self.EB} bytes" + (f", unk=0x{self.unk:08x}" if self.HAS_UNK else "")

    def to_dict(self):
        d = {"fourcc": self.fourcc, "entries": self.entries.hex()}
        if self.HAS_UNK:
            d["unk"] = self.unk
        return d

    @classmethod
    def from_dict(cls, d):
        return cls(bytes.fromhex(d["entries"]), d.get("unk"))


@register
class Pwv3(WaveSection):
    """Blue waveform detail (150 columns/s). byte = whiteness<<5 | height(0-31)."""
    FOURCC, EB, DEFAULT_UNK = "PWV3", 1, 0x00960000


@register
class Pwv4(WaveSection):
    """Colour preview (1200 columns x 6 bytes: d0?, d1 lum, d2 blue-wave, d3 low, d4 mid, d5 high)."""
    FOURCC, EB, DEFAULT_UNK = "PWV4", 6, 0


@register
class Pwv5(WaveSection):
    """Colour detail (150/s). u16 = low<<13 | mid<<10 | high<<7 | height<<2  (3/3/3/5 bits)."""
    FOURCC, EB, DEFAULT_UNK = "PWV5", 2, 0x00960305


@register
class Pwv6(WaveSection):
    """3-band preview (1200 columns x [low, mid, high])."""
    FOURCC, EB, HAS_UNK = "PWV6", 3, False


@register
class Pwv7(WaveSection):
    """3-band detail (150/s x [low, mid, high])."""
    FOURCC, EB, DEFAULT_UNK = "PWV7", 3, 0x00960000


class PreviewSection(Section):
    """PWAV (400 bytes: whiteness<<5 | height) and PWV2 (100 bytes: 4-bit height)."""

    def __init__(self, data: bytes = b"", unk: int = 0x10000):
        super().__init__()
        self.data, self.unk = data, unk

    def encode_parts(self):
        return struct.pack(">II", len(self.data), self.unk), self.data

    @classmethod
    def from_parts(cls, fourcc, he, body):
        n, unk = struct.unpack(">II", he)
        if n != len(body):
            raise ValueError("bad preview size")
        return cls(body, unk)

    def summary(self):
        return f"{len(self.data)} bytes"

    def to_dict(self):
        return {"fourcc": self.fourcc, "unk": self.unk, "data": self.data.hex()}

    @classmethod
    def from_dict(cls, d):
        return cls(bytes.fromhex(d["data"]), d.get("unk", 0x10000))


@register
class Pwav(PreviewSection):
    FOURCC = "PWAV"


@register
class Pwv2(PreviewSection):
    FOURCC = "PWV2"


# --------------------------------------------------------------------------
# Cues
# --------------------------------------------------------------------------

@dataclass
class Cue:
    """One PCPT entry (DAT/EXT memory or hot cue). hot_cue is 0 for memory cues,
    1..n for hot cues A.. ; type 1 = cue point, 2 = loop; times in ms."""
    hot_cue: int = 0
    time_ms: int = 0
    loop_ms: int = 0xFFFFFFFF
    type: int = 1
    status: int = 1
    order_first: int = 0xFFFF
    order_last: int = 0xFFFF
    unk: int = 0x10000
    pad3: bytes = b"\x00\x03\xe8"
    tail: bytes = b"\x00" * 16

    def to_bytes(self) -> bytes:
        return (b"PCPT" + struct.pack(">II", 0x1C, 0x38)
                + struct.pack(">III", self.hot_cue, self.status, self.unk)
                + struct.pack(">HH", self.order_first, self.order_last)
                + bytes([self.type]) + self.pad3
                + struct.pack(">II", self.time_ms, self.loop_ms) + self.tail)

    @classmethod
    def from_bytes(cls, b: bytes) -> "Cue":
        if b[:4] != b"PCPT" or len(b) != 0x38:
            raise ValueError("bad PCPT")
        lh, le = struct.unpack_from(">II", b, 4)
        if (lh, le) != (0x1C, 0x38):
            raise ValueError("unexpected PCPT lengths")
        hot, status, unk = struct.unpack_from(">III", b, 12)
        of, ol = struct.unpack_from(">HH", b, 24)
        t, loop = struct.unpack_from(">II", b, 32)
        return cls(hot, t, loop, b[28], status, of, ol, unk, b[29:32], b[40:56])

    def to_dict(self):
        return {"hot_cue": self.hot_cue, "time_ms": self.time_ms, "loop_ms": self.loop_ms,
                "type": self.type, "status": self.status, "order_first": self.order_first,
                "order_last": self.order_last, "unk": self.unk,
                "pad3": self.pad3.hex(), "tail": self.tail.hex()}

    @classmethod
    def from_dict(cls, d):
        d = dict(d)
        d["pad3"] = bytes.fromhex(d.get("pad3", "0003e8"))
        d["tail"] = bytes.fromhex(d.get("tail", "00" * 16))
        return cls(**d)


@register
class CueListSection(Section):
    """PCOB: a list of memory cues (list_type 0) or hot cues (list_type 1)."""
    FOURCC = "PCOB"

    def __init__(self, list_type: int = 0, cues: Optional[List[Cue]] = None,
                 memory_count: int = 0xFFFFFFFF, unk2: bytes = b"\x00\x00"):
        super().__init__()
        self.list_type, self.cues = list_type, cues or []
        self.memory_count, self.unk2 = memory_count, unk2

    def encode_parts(self):
        he = struct.pack(">I", self.list_type) + self.unk2 + struct.pack(">HI", len(self.cues), self.memory_count)
        return he, b"".join(c.to_bytes() for c in self.cues)

    @classmethod
    def from_parts(cls, fourcc, he, body):
        if len(he) != 12:
            raise ValueError("bad PCOB header")
        (lt,) = struct.unpack_from(">I", he, 0)
        n, mc = struct.unpack_from(">HI", he, 6)
        if len(body) != 0x38 * n:
            raise ValueError("bad PCOB size")
        cues = [Cue.from_bytes(body[0x38 * i:0x38 * (i + 1)]) for i in range(n)]
        return cls(lt, cues, mc, he[4:6])

    def summary(self):
        return f"{'hot' if self.list_type == 1 else 'memory'} cues: {len(self.cues)}"

    def to_dict(self):
        return {"fourcc": self.fourcc, "list_type": self.list_type, "memory_count": self.memory_count,
                "unk2": self.unk2.hex(), "cues": [c.to_dict() for c in self.cues]}

    @classmethod
    def from_dict(cls, d):
        return cls(d["list_type"], [Cue.from_dict(c) for c in d["cues"]],
                   d.get("memory_count", 0xFFFFFFFF), bytes.fromhex(d.get("unk2", "0000")))


@dataclass
class Cue2:
    """One PCP2 entry (EXT): adds comment text and colours. Layout per the
    Deep Symmetry spec; no populated sample was available when this was written."""
    hot_cue: int = 0
    time_ms: int = 0
    loop_ms: int = 0xFFFFFFFF
    type: int = 1
    color_id: int = 0
    loop_numerator: int = 0
    loop_denominator: int = 0
    comment: str = ""
    comment_nul: bool = False       # comment bytes end with a UTF-16 NUL terminator
    color_code: Optional[int] = 0
    red: int = 0
    green: int = 0
    blue: int = 0
    pad3: bytes = b"\x00\x03\xe8"
    pad7: bytes = b"\x00" * 7
    tail: bytes = b""
    has_comment_field: bool = True

    def _comment_bytes(self) -> bytes:
        return (self.comment + ("\0" if self.comment_nul else "")).encode("utf-16-be")

    def to_bytes(self) -> bytes:
        cb = self._comment_bytes()
        body = (struct.pack(">I", self.hot_cue) + bytes([self.type]) + self.pad3
                + struct.pack(">II", self.time_ms, self.loop_ms)
                + bytes([self.color_id]) + self.pad7
                + struct.pack(">HH", self.loop_numerator, self.loop_denominator))
        if self.has_comment_field:
            body += struct.pack(">I", len(cb)) + cb
            if self.color_code is not None:
                body += bytes([self.color_code, self.red, self.green, self.blue])
            body += self.tail
        le = 12 + len(body)
        return b"PCP2" + struct.pack(">II", 0x10, le) + body

    @classmethod
    def from_bytes(cls, b: bytes) -> "Cue2":
        if b[:4] != b"PCP2":
            raise ValueError("bad PCP2")
        lh, le = struct.unpack_from(">II", b, 4)
        if lh != 0x10 or le != len(b):
            raise ValueError("unexpected PCP2 lengths")
        (hot,) = struct.unpack_from(">I", b, 12)
        t = b[16]
        pad3 = b[17:20]
        time_ms, loop = struct.unpack_from(">II", b, 20)
        color_id = b[28]
        pad7 = b[29:36]
        num, den = struct.unpack_from(">HH", b, 36)
        c = cls(hot, time_ms, loop, t, color_id, num, den, pad3=pad3, pad7=pad7,
                color_code=None, has_comment_field=le > 43)
        if le > 43:
            (lc,) = struct.unpack_from(">I", b, 40)
            raw = b[44:44 + lc]
            if len(raw) != lc or lc % 2:
                raise ValueError("bad comment")
            txt = raw.decode("utf-16-be")
            c.comment_nul = txt.endswith("\0")
            c.comment = txt.rstrip("\0")
            pos = 44 + lc
            if le - pos >= 4:
                c.color_code, c.red, c.green, c.blue = b[pos], b[pos + 1], b[pos + 2], b[pos + 3]
                pos += 4
            c.tail = b[pos:]
        return c

    def to_dict(self):
        d = {k: getattr(self, k) for k in ("hot_cue", "time_ms", "loop_ms", "type", "color_id",
                                           "loop_numerator", "loop_denominator", "comment",
                                           "comment_nul", "color_code", "red", "green", "blue",
                                           "has_comment_field")}
        d.update(pad3=self.pad3.hex(), pad7=self.pad7.hex(), tail=self.tail.hex())
        return d

    @classmethod
    def from_dict(cls, d):
        d = dict(d)
        for k, default in (("pad3", "0003e8"), ("pad7", "00" * 7), ("tail", "")):
            d[k] = bytes.fromhex(d.get(k, default))
        return cls(**d)


@register
class ExtCueListSection(Section):
    """PCO2: extended memory (0) / hot (1) cue list."""
    FOURCC = "PCO2"

    def __init__(self, list_type: int = 0, cues: Optional[List[Cue2]] = None, unk: int = 0):
        super().__init__()
        self.list_type, self.cues, self.unk = list_type, cues or [], unk

    def encode_parts(self):
        return (struct.pack(">IHH", self.list_type, len(self.cues), self.unk),
                b"".join(c.to_bytes() for c in self.cues))

    @classmethod
    def from_parts(cls, fourcc, he, body):
        lt, n, unk = struct.unpack(">IHH", he)
        cues, pos = [], 0
        for _ in range(n):
            if body[pos:pos + 4] != b"PCP2":
                raise ValueError("bad PCP2 magic")
            (le,) = struct.unpack_from(">I", body, pos + 8)
            cues.append(Cue2.from_bytes(body[pos:pos + le]))
            pos += le
        if pos != len(body):
            raise ValueError("trailing PCO2 bytes")
        return cls(lt, cues, unk)

    def summary(self):
        return f"{'hot' if self.list_type == 1 else 'memory'} cues (extended): {len(self.cues)}"

    def to_dict(self):
        return {"fourcc": self.fourcc, "list_type": self.list_type, "unk": self.unk,
                "cues": [c.to_dict() for c in self.cues]}

    @classmethod
    def from_dict(cls, d):
        return cls(d["list_type"], [Cue2.from_dict(c) for c in d["cues"]], d.get("unk", 0))


# --------------------------------------------------------------------------
# File
# --------------------------------------------------------------------------

def _parse_section(buf: bytes, o: int) -> Tuple[Section, int]:
    fc, lh, lt = struct.unpack_from(">4sII", buf, o)
    if lt < lh or lh < 12 or o + lt > len(buf):
        raise AnlzError(f"bad section header at 0x{o:x}")
    fourcc = fc.decode("latin-1")
    he, body = buf[o + 12:o + lh], buf[o + lh:o + lt]
    raw = buf[o:o + lt]
    cls = TYPES.get(fourcc)
    if cls is not None:
        try:
            sec = cls.from_parts(fourcc, he, body)
            if sec.to_bytes() == raw:          # only trust a typed parse that round-trips
                return sec, o + lt
        except (ValueError, struct.error, UnicodeDecodeError):
            pass
    return RawSection(fourcc, he, body), o + lt


class AnlzFile:
    def __init__(self, sections: Optional[List[Section]] = None,
                 header_tail: bytes = DEFAULT_HEADER_TAIL, trailer: bytes = b""):
        self.sections = sections or []
        self.header_tail = header_tail
        self.trailer = trailer           # any bytes after len_file (normally none)

    # -- io -----------------------------------------------------------------
    @classmethod
    def from_bytes(cls, buf: bytes) -> "AnlzFile":
        if buf[:4] != b"PMAI":
            raise AnlzError("not an ANLZ file (missing PMAI magic)")
        lh, lf = struct.unpack_from(">II", buf, 4)
        if lh < 12 or lh > len(buf):
            raise AnlzError("bad file header")
        end = min(lf, len(buf))
        o, secs = lh, []
        while o + 12 <= end:
            sec, o = _parse_section(buf, o)
            secs.append(sec)
        return cls(secs, buf[12:lh], buf[o:])

    @classmethod
    def read(cls, path: str) -> "AnlzFile":
        with open(path, "rb") as f:
            return cls.from_bytes(f.read())

    def to_bytes(self) -> bytes:
        body = b"".join(s.to_bytes() for s in self.sections)
        lh = 12 + len(self.header_tail)
        return b"PMAI" + struct.pack(">II", lh, lh + len(body)) + self.header_tail + body + self.trailer

    def write(self, path: str):
        d = os.path.dirname(path)
        if d:
            os.makedirs(d, exist_ok=True)
        with open(path, "wb") as f:
            f.write(self.to_bytes())

    # -- access -------------------------------------------------------------
    def get(self, fourcc: str) -> List[Section]:
        return [s for s in self.sections if s.fourcc == fourcc]

    @property
    def path(self) -> str:
        p = self.get("PPTH")
        return p[0].path if p else ""

    def to_dict(self) -> dict:
        return {"header_tail": self.header_tail.hex(),
                "sections": [s.to_dict() for s in self.sections]}

    @classmethod
    def from_dict(cls, d: dict) -> "AnlzFile":
        secs = []
        for sd in d["sections"]:
            cls_ = RawSection if sd.get("raw") else TYPES.get(sd["fourcc"], RawSection)
            secs.append(cls_.from_dict(sd))
        return cls(secs, bytes.fromhex(d.get("header_tail", DEFAULT_HEADER_TAIL.hex())))


# --------------------------------------------------------------------------
# Waveform helpers (encoding)
# --------------------------------------------------------------------------

def pack_blue(height: int, whiteness: int) -> int:
    return (min(7, max(0, whiteness)) << 5) | min(31, max(0, height))


def pack_color5(low: int, mid: int, high: int, height: int) -> int:
    """PWV5 entry: 3-bit low (red), mid (green), high (blue), 5-bit height."""
    return ((min(7, low) << 13) | (min(7, mid) << 10) | (min(7, high) << 7)
            | (min(31, height) << 2))


def unpack_color5(v: int) -> Tuple[int, int, int, int]:
    return (v >> 13) & 7, (v >> 10) & 7, (v >> 7) & 7, (v >> 2) & 31


@dataclass
class Waveform:
    """Normalised (0..1) per-column analysis at `rate` columns/second."""
    peak: List[float]
    low: List[float]
    mid: List[float]
    high: List[float]
    rate: int = 150

    def resample(self, n: int) -> "Waveform":
        """Max-pool (peak) / mean-pool (bands) to exactly n columns."""
        def pool(v, fn):
            m = len(v)
            if m == 0:
                return [0.0] * n
            out = []
            for i in range(n):
                a, b = i * m // n, max((i + 1) * m // n, i * m // n + 1)
                out.append(fn(v[a:min(b, m)] or [v[min(a, m - 1)]]))
            return out
        return Waveform(pool(self.peak, max), pool(self.low, max), pool(self.mid, max),
                        pool(self.high, max), self.rate)


def flat_waveform(duration_s: float, level: float = 0.5, rate: int = 150) -> Waveform:
    n = max(1, math.ceil(duration_s * rate))
    return Waveform([level] * n, [level * .8] * n, [level * .5] * n, [level * .3] * n, rate)


def waveform_from_wav(path: str, rate: int = 150) -> Tuple[Waveform, float]:
    """Compute a Waveform from a PCM WAV. Needs numpy for the 3-band analysis; without it
    the bands are scaled copies of the peak envelope."""
    import wave
    try:
        w = wave.open(path, "rb")
    except wave.Error as e:
        raise AnlzError(f"cannot read WAV (only PCM is supported): {e}")
    with w:
        ch, sw, sr, nf = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        raw = w.readframes(nf)
    dur = nf / sr
    win = max(1, sr // rate)
    ncol = max(1, math.ceil(nf / win))
    if np is None:
        step = max(1, win // 8)
        peaks = []
        scale = float(1 << (8 * sw - 1))
        for c in range(ncol):
            best = 0
            for f in range(c * win, min(nf, (c + 1) * win), step):
                o = (f * ch) * sw
                if sw == 1:
                    v = abs(raw[o] - 128) * 256
                else:
                    v = abs(int.from_bytes(raw[o:o + sw], "little", signed=True)) / (1 << (8 * (sw - 2)))
                best = max(best, v)
            peaks.append(min(1.0, best / (scale / (1 << (8 * (sw - 2))) if sw > 1 else 32768)))
        m = max(peaks) or 1.0
        peaks = [p / m for p in peaks]
        return Waveform(peaks, [p * .8 for p in peaks], [p * .5 for p in peaks],
                        [p * .3 for p in peaks], rate), dur
    if sw == 1:
        a = (np.frombuffer(raw, np.uint8).astype(np.float32) - 128) / 128
    elif sw == 2:
        a = np.frombuffer(raw, "<i2").astype(np.float32) / 32768
    elif sw == 3:
        b = np.frombuffer(raw, np.uint8).reshape(-1, 3).astype(np.int32)
        v = b[:, 0] | (b[:, 1] << 8) | (b[:, 2] << 16)
        v = np.where(v & 0x800000, v - 0x1000000, v)
        a = v.astype(np.float32) / 8388608
    elif sw == 4:
        a = np.frombuffer(raw, "<i4").astype(np.float32) / 2147483648
    else:
        raise AnlzError(f"unsupported sample width {sw}")
    a = a.reshape(-1, ch).mean(axis=1) if ch > 1 else a
    pad = ncol * win - len(a)
    a = np.pad(a, (0, pad))
    cols = a.reshape(ncol, win)
    peak = np.abs(cols).max(axis=1)
    spec = np.abs(np.fft.rfft(cols * np.hanning(win), axis=1))
    freqs = np.fft.rfftfreq(win, 1.0 / sr)
    bands = []
    for lo, hi in ((0, 250), (250, 2500), (2500, sr / 2 + 1)):
        sel = (freqs >= lo) & (freqs < hi)
        bands.append(np.sqrt((spec[:, sel] ** 2).mean(axis=1)) if sel.any() else np.zeros(ncol))

    def norm(x):
        top = np.percentile(x, 99) or x.max() or 1.0
        return np.clip(x / top, 0, 1).tolist()
    return Waveform(norm(peak), norm(bands[0]), norm(bands[1]), norm(bands[2]), rate), dur


def build_waveform_sections(wf: Waveform, duration_s: float) -> Dict[str, Section]:
    """Turn a Waveform into every waveform section (PWAV, PWV2, PWV3, PWV4, PWV5, PWV6, PWV7)."""
    n_detail = max(1, math.ceil(duration_s * 150))
    det = wf.resample(n_detail)
    pre = wf.resample(400)
    tiny = wf.resample(100)
    col = wf.resample(1200)

    def h5(p): return int(round(p * 31))
    pwav = bytes(pack_blue(min(31, h5(p)), int(round(p * 5))) for p in pre.peak)
    pwv2 = bytes(max(1, int(round(p * 15))) for p in tiny.peak)
    pwv3 = bytes(pack_blue(h5(p), int(round(p * 7))) for p in det.peak)
    pwv5 = b"".join(struct.pack(">H", pack_color5(int(round(l * 7)), int(round(m * 7)),
                                                  int(round(h * 7)), h5(p)))
                    for p, l, m, h in zip(det.peak, det.low, det.mid, det.high))
    pwv7 = bytes(b for l, m, h in zip(det.low, det.mid, det.high)
                 for b in (int(round(l * 63)), int(round(m * 63)), int(round(h * 63))))
    pwv6 = bytes(b for l, m, h in zip(col.low, col.mid, col.high)
                 for b in (int(round(l * 63)), int(round(m * 63)), int(round(h * 63))))
    pwv4 = b"".join(bytes([0, 224, max(a, b, c), a, b, c])
                    for a, b, c in ((int(round(l * 76)), int(round(m * 28)), int(round(h * 28)))
                                    for l, m, h in zip(col.low, col.mid, col.high)))
    return {"PWAV": Pwav(pwav), "PWV2": Pwv2(pwv2), "PWV3": Pwv3(pwv3), "PWV4": Pwv4(pwv4),
            "PWV5": Pwv5(pwv5), "PWV6": Pwv6(pwv6), "PWV7": Pwv7(pwv7)}


# --------------------------------------------------------------------------
# Creating analysis from nothing
# --------------------------------------------------------------------------

def constant_beat_grid(bpm: float, duration_ms: float, first_beat_ms: float = 0.0) -> List[Beat]:
    if bpm <= 0:
        raise AnlzError("bpm must be positive")
    period = 60000.0 / bpm
    beats, i = [], 0
    while True:
        t = first_beat_ms + i * period
        if t > duration_ms + 0.5:
            break
        beats.append(Beat(i % 4 + 1, int(round(bpm * 100)), int(round(t))))
        i += 1
    return beats


def new_analysis(track_path: str, bpm: float, duration_s: float, first_beat_ms: float = 0.0,
                 waveform: Optional[Waveform] = None,
                 memory_cues_ms: Optional[List[int]] = None,
                 hot_cues_ms: Optional[Dict[int, int]] = None,
                 pwvc: Tuple[int, int, int] = (81, 228, 130)) -> Dict[str, AnlzFile]:
    """Build the three analysis files (DAT, EXT, 2EX) for one track.
    `track_path` is the track's path *on the drive* (e.g. /Contents/Artist/Track.wav)."""
    wf = waveform or flat_waveform(duration_s)
    wv = build_waveform_sections(wf, duration_s)
    beats = constant_beat_grid(bpm, duration_s * 1000.0, first_beat_ms)
    mem = [Cue(0, int(t), 0xFFFFFFFF, 1, 1) for t in (memory_cues_ms or [])]
    hot = [Cue(slot, int(t), 0xFFFFFFFF, 1, 1) for slot, t in sorted((hot_cues_ms or {}).items())]
    hot_dat = [c for c in hot if c.hot_cue <= 3]       # DAT carries A-C; EXT carries all
    mem2 = [Cue2(0, c.time_ms) for c in mem]
    hot2 = [Cue2(c.hot_cue, c.time_ms) for c in hot]

    def cl(t, cues):
        return CueListSection(t, cues, len(cues) if cues else 0xFFFFFFFF)
    dat = AnlzFile([PathSection(track_path), VbrSection(), BeatGridSection(beats), wv["PWAV"],
                    wv["PWV2"], cl(1, hot_dat), cl(0, mem)])
    ext = AnlzFile([PathSection(track_path), wv["PWV3"], cl(1, hot), cl(0, mem),
                    ExtCueListSection(1, hot2), ExtCueListSection(0, mem2), wv["PWV5"], wv["PWV4"]])
    x2 = AnlzFile([PathSection(track_path), wv["PWV7"], wv["PWV6"], PwvcSection(pwvc)])
    return {"DAT": dat, "EXT": ext, "2EX": x2}


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def _kind_of(path: str) -> str:
    return os.path.splitext(path)[1].lstrip(".").upper()


def cmd_info(a):
    for p in a.files:
        f = AnlzFile.read(p)
        raw = f.to_bytes()
        print(f"{p}: {os.path.getsize(p)} bytes, {len(f.sections)} sections, "
              f"{'round-trips exactly' if raw == open(p, 'rb').read() else 'DOES NOT round-trip'}")
        for s in f.sections:
            kind = "raw " if isinstance(s, RawSection) else "    "
            print(f"  {s.fourcc}{kind}{s.summary()}")


def cmd_dump(a):
    f = AnlzFile.read(a.file)
    if a.json:
        json.dump(f.to_dict(), sys.stdout, indent=1)
        print()
        return
    print(f"path: {f.path}")
    for s in f.sections:
        print(f"{s.fourcc}: {s.summary()}")
        if isinstance(s, BeatGridSection):
            for b in s.beats[:a.limit]:
                print(f"    beat {b.beat}  {b.bpm:7.2f} BPM  {b.time_ms:>8} ms")
            if len(s.beats) > a.limit:
                print(f"    ... {len(s.beats) - a.limit} more")
        if isinstance(s, (CueListSection, ExtCueListSection)):
            for c in s.cues:
                print(f"    cue slot={c.hot_cue} type={c.type} time={c.time_ms} ms loop_end={c.loop_ms}"
                      + (f" comment={c.comment!r}" if isinstance(c, Cue2) and c.comment else ""))


def cmd_build(a):
    with open(a.json) as fh:
        f = AnlzFile.from_dict(json.load(fh))
    f.write(a.output)
    print(f"wrote {a.output} ({len(f.to_bytes())} bytes)")


def cmd_verify(a):
    bad = 0
    for p in a.files:
        data = open(p, "rb").read()
        f = AnlzFile.from_bytes(data)
        ok = f.to_bytes() == data
        j = AnlzFile.from_dict(json.loads(json.dumps(f.to_dict()))).to_bytes() == data
        print(f"{p}: binary round-trip {'OK' if ok else 'FAIL'}, JSON round-trip {'OK' if j else 'FAIL'}"
              f", raw sections: {sum(isinstance(s, RawSection) for s in f.sections)}")
        bad += (not ok) + (not j)
    sys.exit(1 if bad else 0)


def cmd_new(a):
    wf, dur = None, a.duration
    if a.wav:
        wf, wdur = waveform_from_wav(a.wav)
        dur = dur or wdur
    if not dur:
        sys.exit("error: give --duration (seconds) or --wav")
    hot = {}
    for spec in a.hot_cue or []:
        slot, ms = spec.split(":")
        hot[int(slot)] = int(ms)
    files = new_analysis(a.path, a.bpm, dur, a.first_beat, wf, a.memory_cue, hot)
    for kind, f in files.items():
        out = f"{a.output}.{kind}"
        f.write(out)
        print(f"wrote {out} ({len(f.to_bytes())} bytes)")


def main(argv=None):
    ap = argparse.ArgumentParser(description="Read, edit and create rekordbox ANLZ files.")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("info"); p.add_argument("files", nargs="+"); p.set_defaults(fn=cmd_info)
    p = sub.add_parser("dump"); p.add_argument("file"); p.add_argument("--json", action="store_true")
    p.add_argument("--limit", type=int, default=16); p.set_defaults(fn=cmd_dump)
    p = sub.add_parser("build", help="write an ANLZ file from a dump --json file")
    p.add_argument("json"); p.add_argument("-o", "--output", required=True); p.set_defaults(fn=cmd_build)
    p = sub.add_parser("verify"); p.add_argument("files", nargs="+"); p.set_defaults(fn=cmd_verify)
    p = sub.add_parser("new", help="create DAT/EXT/2EX for a track")
    p.add_argument("--path", required=True, help="track path on the drive, e.g. /Contents/A/B.wav")
    p.add_argument("--bpm", type=float, required=True)
    p.add_argument("--duration", type=float, help="seconds (default: from --wav)")
    p.add_argument("--wav", help="PCM WAV to compute waveforms from")
    p.add_argument("--first-beat", type=float, default=0.0, help="ms offset of beat 1")
    p.add_argument("--memory-cue", type=int, action="append", metavar="MS")
    p.add_argument("--hot-cue", action="append", metavar="SLOT:MS", help="SLOT 1..8 = A..H")
    p.add_argument("-o", "--output", required=True, help="output prefix, e.g. out/ANLZ0000")
    p.set_defaults(fn=cmd_new)
    a = ap.parse_args(argv)
    try:
        a.fn(a)
    except (AnlzError, OSError) as e:
        sys.exit(f"error: {e}")


if __name__ == "__main__":
    main()
