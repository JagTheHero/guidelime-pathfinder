# Adapted from Polestar rust/crates/forge-navbuild/src/roads.rs (GPL-3.0), 2026-11-14
"""The road layer: where the client paints the terrain with a road texture, per terrain column (a map tile cut into
256 x 256 columns of 2.08 yards), with the terrain's own height there, for tools/pack.py's road tag.

usage: roads.py <out dir> [workers] [map ...]          (maps: Azeroth Kalimdor Zephras; default all three)

Polestar's rule (its docs/forge/nav.md, "roads", and data/road-textures.json; its roads.rs rewritten in Python):
  - a column's road weight is how much of its ground road textures cover, 0-255, as the client's terrain shader
    blends the texture layers of a chunk (tex0 ADT: MCLY, MCAL): a layer above the base weighs its alpha, the base
    what they leave (255 less their sum, at least 0), divided by the sum of all, the column the mean of its 4 x 4
    alpha texels; a column is road from ROAD (128: half its ground);
  - road textures are the tileset textures (the _s and _h variants as their base, names from the community listfile)
    whose names match NAMED; one matching GROUND, or reviewed by hand (REVIEWED), only when it is laid out like a
    road: at least ROAD_SHARE of its weight in strips, pieces of columns >= ROAD (8-connected, per tile) at least
    LONG_YD long (their bounding box's diagonal), at most NARROW columns wide (area over half the perimeter) and at
    least ELONGATED long for their area (diagonal^2 / area, in columns).

Writes <out dir>/road-textures.json (the road textures, and the measures of every named, ground and reviewed one)
and <out dir>/<map>.roads.npz with, for the tiles that have road: tiles (N x 2: col, row), weight (N x 256 x 256 uint8,
[j, i] = column i towards -world Y, row j towards -world X, as the alpha maps run) and height (the same, int16: the
terrain's height at the column's centre in half yards, HOLE in a hole of the terrain). Reads the installed client
(tools/casc.py) and data/listfile/community-listfile.csv.
"""
import json
import multiprocessing as mp
import os
import re
import struct
import sys
import time

import numpy as np

from casc import Casc
from chunks import chunk_map, iter_chunks
from extract import MAPS

ROAD = 128
NAMED = "road|path|cobble|street|trail"
GROUND = "dirt|footprint|brick|gravel"
LONG_YD, NARROW, ELONGATED, ROAD_SHARE = 60.0, 6.0, 10.0, 0.5
# checked by a person to lie on known roads (Polestar's review, data/road-textures.json, 2026-10-16); still only road
# when laid out like one
REVIEWED = ["tileset/ironforge/ironforgerock09browncracks.blp", "tileset/desolace/desolacecracks.blp"]
TILE = 1600.0 / 3
CELL = TILE / 256  # a column, yards
UNIT = TILE / 128  # a terrain quad, yards (2 x 2 columns)
HOLE = -32768
BIG_ALPHA = 0x4 | 0x80  # MPHD flags: 8-bit alpha maps
LISTFILE = os.path.join(os.path.dirname(__file__), "..", "data", "listfile", "community-listfile.csv")


def texture_key(path):
    k = path.lower().replace("\\", "/")
    for suf in ("_s.blp", "_h.blp"):
        if k.endswith(suf):
            return k[:-len(suf)] + ".blp"
    return k


def kind_of(key):
    name = key[len("tileset/"):]
    if re.search(NAMED, name):
        return "name"
    if re.search(GROUND, name):
        return "ground"
    return "review" if key in REVIEWED else "other"


def big_alpha(casc, wdt):
    d = casc.read_fdid(wdt)
    off, _ = chunk_map(d)["MPHD"]
    return struct.unpack_from("<I", d, off)[0] & BIG_ALPHA != 0


def alpha_map(mcal, off, flags, big, fix):
    if flags & 0x200:  # run-length coded to 4096 bytes
        out, n, p = bytearray(4096), 0, off
        while n < 4096:
            b = mcal[p]
            p += 1
            count = min(b & 0x7F, 4096 - n)
            if b & 0x80:
                out[n:n + count] = bytes([mcal[p]]) * count
                p += 1
            else:
                out[n:n + count] = mcal[p:p + count]
                p += count
            n += count
        return np.frombuffer(bytes(out), np.uint8)
    if big:
        return np.frombuffer(mcal, np.uint8, 4096, off)
    b = np.frombuffer(mcal, np.uint8, 2048, off)
    a = np.empty(4096, np.uint8)
    a[0::2], a[1::2] = (b & 15) * 17, (b >> 4) * 17
    if fix:  # 63 x 63: the last column and row repeat the ones before
        a = a.reshape(64, 64).copy()
        a[:, 63] = a[:, 62]
        a[63] = a[62]
        a = a.reshape(-1)
    return a


def read_tex0(data, big, fixes):
    """(diffuse texture fdids, per chunk [(texture index, alpha 64 x 64 float or None)])"""
    top = chunk_map(data)
    off, size = top["MDID"]
    textures = list(struct.unpack_from("<%dI" % (size // 4), data, off))
    chunks = []
    for cid, off, size in iter_chunks(data):
        if cid != "MCNK":
            continue
        n = len(chunks)
        sub = chunk_map(data, off, off + size)
        layers = []
        if "MCLY" in sub:
            lo, ls = sub["MCLY"]
            mo, msz = sub.get("MCAL", (None, 0))
            mcal = data[mo:mo + msz] if mo is not None else b""
            for k in range(ls // 16):
                tex, flags, aoff = struct.unpack_from("<III", data, lo + k * 16)
                alpha = None
                if k > 0 and flags & 0x100 and mcal:
                    alpha = alpha_map(mcal, aoff, flags, big, fixes[n] if n < len(fixes) else True).reshape(64, 64).astype(np.float64)
                layers.append((tex, alpha))
        chunks.append(layers)
    assert len(chunks) == 256, len(chunks)
    return textures, chunks


def weights(textures, chunks, road):
    """The tile's road weights (256 x 256 uint8) for the set of fdids `road`."""
    out = np.zeros((256, 256), np.uint8)
    for n, layers in enumerate(chunks):
        is_road = [textures[t] in road if t < len(textures) else False for t, _ in layers]
        if not any(is_road):
            continue
        above, road_above = np.zeros((64, 64)), np.zeros((64, 64))
        for k in range(1, len(layers)):
            a = layers[k][1]
            if a is not None:
                above += a
                if is_road[k]:
                    road_above += a
        base = np.maximum(255 - above, 0)
        total = base + above
        rw = np.where(total > 0, 255 * (road_above + (base if is_road[0] else 0)) / np.where(total > 0, total, 1), 0)
        col = rw.reshape(16, 4, 16, 4).mean(axis=(1, 3))
        y0, x0 = (n // 16) * 16, (n % 16) * 16
        out[y0:y0 + 16, x0:x0 + 16] = np.floor(col + 0.5).astype(np.uint8)
    return out


def shapes(w):
    """The 8-connected pieces of the columns >= ROAD: [(area, weight, perimeter, rows, columns)] (Polestar's shapeOf)."""
    m = w >= ROAD
    if not m.any():
        return []
    parent = []

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x
    runs, prev = [], []  # runs: (row, start, end exclusive, label)
    for j in range(256):
        row = m[j]
        if not row.any():
            prev = []
            continue
        d = np.diff(np.concatenate([[0], row.astype(np.int8), [0]]))
        cur, k = [], 0
        for s, e in zip(np.flatnonzero(d == 1).tolist(), np.flatnonzero(d == -1).tolist()):
            lab = len(parent)
            parent.append(lab)
            while k < len(prev) and prev[k][1] < s:  # (8-connected: a run above touches when ps <= e and pe >= s)
                k += 1
            q = k
            while q < len(prev) and prev[q][0] <= e:
                a, b = find(prev[q][2]), find(lab)
                if a != b:
                    parent[b] = a
                q += 1
            cur.append((s, e, lab))
            runs.append((j, s, e, lab))
        prev = cur
    roots = np.array([find(r[3]) for r in runs])
    _, comp = np.unique(roots, return_inverse=True)
    lab = np.full((256, 256), -1, np.int64)
    rows0, rows1 = {}, {}
    cols0, cols1 = {}, {}
    for (j, s, e, _), c in zip(runs, comp.tolist()):
        lab[j, s:e] = c
        rows0[c] = min(rows0.get(c, 256), j)
        rows1[c] = max(rows1.get(c, -1), j)
        cols0[c] = min(cols0.get(c, 256), s)
        cols1[c] = max(cols1.get(c, -1), e - 1)
    pad = np.pad(m, 1)
    sides = 4 - (pad[:-2, 1:-1].astype(int) + pad[2:, 1:-1] + pad[1:-1, :-2] + pad[1:-1, 2:])
    nc = int(comp.max()) + 1
    area = np.bincount(lab[m], minlength=nc)
    weight = np.bincount(lab[m], w[m].astype(np.float64), minlength=nc)
    perim = np.bincount(lab[m], sides[m], minlength=nc)
    return [(int(area[c]), float(weight[c]), int(perim[c]), rows1[c] - rows0[c] + 1, cols1[c] - cols0[c] + 1) for c in range(nc)]


def verdict(parts):
    """(road by shape, share of the weight in strips, columns, pieces, median width)"""
    total = thin = 0.0
    cols = 0
    widths = []
    for area, weight, perim, rows, cols_ in parts:
        diag = np.hypot(rows, cols_)
        width = area / (perim / 2.0)
        total += weight
        cols += area
        widths.append((width, weight))
        if diag * CELL >= LONG_YD and width <= NARROW and diag * diag / area >= ELONGATED:
            thin += weight
    median, acc = None, 0.0
    for wd, wt in sorted(widths):
        acc += wt
        if acc >= total / 2:
            median = wd
            break
    share = thin / total if total else 0.0
    return share >= ROAD_SHARE, share, cols, len(parts), median


def terrain_heights(root):
    """The terrain's height at each column's centre (256 x 256, as the weights; NaN in a hole), and whether each
    chunk's 4-bit alpha maps need the 63 x 63 fix (root MCNK without flag 0x8000)."""
    h = np.full((256, 256), np.nan)
    fixes = []
    for cid, off, size in iter_chunks(root):
        if cid != "MCNK":
            continue
        flags, ix, iy = struct.unpack_from("<III", root, off)
        fixes.append(flags & 0x8000 == 0)
        holes_hi = struct.unpack_from("<Q", root, off + 0x14)[0] if flags & 0x10000 else None
        holes_lo = struct.unpack_from("<H", root, off + 0x3C)[0]
        pz = struct.unpack_from("<f", root, off + 0x70)[0]
        sub = chunk_map(root, off + 0x80, off + size)
        if "MCVT" not in sub:
            continue
        hts = np.frombuffer(root, "<f4", 145, sub["MCVT"][0]).astype(np.float64)
        outer = np.array([hts[r * 17:r * 17 + 9] for r in range(9)]) + pz       # [row along -X][col along -Y]
        inner = np.array([hts[r * 17 + 9:r * 17 + 17] for r in range(8)]) + pz
        # a column's centre lies on a quad's diagonal halfway between a corner and the centre vertex
        j, i = np.mgrid[0:16, 0:16]
        qj, qi = j // 2, i // 2
        col = (outer[qj + j % 2, qi + i % 2] + inner[qj, qi]) / 2
        hole = np.zeros((8, 8), bool)
        if holes_hi is not None:
            for r in range(8):
                for c in range(8):
                    hole[r, c] = bool((holes_hi >> (r * 8 + c)) & 1)
        elif holes_lo:
            for r in range(8):
                for c in range(8):
                    hole[r, c] = bool(holes_lo >> ((r // 2) * 4 + c // 2) & 1)
        col[hole[qj, qi]] = np.nan
        h[iy * 16:iy * 16 + 16, ix * 16:ix * 16 + 16] = col
    return h, fixes


_casc = None


def _open():
    global _casc
    if _casc is None:
        _casc = Casc()
    return _casc


def survey(job):
    """Pass 1, one tile: its tileset textures' pieces (for the shape test) by fdid of the candidates."""
    root_id, tex0_id, big, candidates = job
    casc = _open()
    fixes = [] if big else terrain_heights(casc.read_fdid(root_id))[1]
    data = casc.read_fdid(tex0_id)
    if not data:
        return {}, []
    textures, chunks = read_tex0(data, big, fixes)
    out = {}
    for key, fdids in candidates.items():
        if fdids & set(textures):
            out[key] = shapes(weights(textures, chunks, fdids))
    return out, textures


def build(job):
    """Pass 2, one tile: (col, row, weights, heights in half yards) where it has road, else None."""
    col, row, root_id, tex0_id, big, road = job
    casc = _open()
    root = casc.read_fdid(root_id)
    data = casc.read_fdid(tex0_id)
    if not data or not root:
        return None
    h, fixes = terrain_heights(root)
    textures, chunks = read_tex0(data, big, fixes)
    if not road & set(textures):
        return None
    w = weights(textures, chunks, road)
    if not w.any():
        return None
    hq = np.where(np.isnan(h), HOLE, np.clip(np.round(h * 2), -32767, 32767)).astype(np.int16)
    return col, row, w, hq


def main():
    args = sys.argv[1:]
    out = args[0]
    workers = int(args[1]) if len(args) > 1 else 6
    maps = args[2:] or list(MAPS)
    os.makedirs(out, exist_ok=True)
    casc = Casc()
    jobs = {}
    for name in maps:
        d = casc.read_fdid(MAPS[name])
        off, _ = chunk_map(d)["MAID"]
        ids = struct.unpack_from("<%dI" % (4096 * 8), d, off)
        big = big_alpha(casc, MAPS[name])
        jobs[name] = [(i % 64, i // 64, ids[i * 8], ids[i * 8 + 3], big) for i in range(4096) if ids[i * 8] and ids[i * 8 + 3]]
        print("%s: %d tiles, %s alpha maps" % (name, len(jobs[name]), "8-bit" if big else "4-bit"), flush=True)
    del casc
    # the tileset textures' names (the listfile is big: only tileset paths are kept)
    keys = {}
    with open(LISTFILE, encoding="utf-8", errors="replace") as f:
        for line in f:
            k = line.find(";")
            if k > 0 and "tileset/" in line[k + 1:k + 10].lower():
                key = texture_key(line[k + 1:].strip())
                if key.startswith("tileset/") and key.endswith(".blp"):
                    keys.setdefault(key, set()).add(int(line[:k]))
    candidates = {k: v for k, v in keys.items() if kind_of(k) != "other"}
    print("listfile: %d tileset textures, %d candidates" % (len(keys), len(candidates)), flush=True)

    t0 = time.time()
    parts, used = {}, {}
    fdid_key = {f: k for k, v in keys.items() for f in v}
    with mp.Pool(workers) as pool:
        for name in maps:
            for found, textures in pool.imap_unordered(survey, [(r, t, b, candidates) for _, _, r, t, b in jobs[name]], chunksize=4):
                for k, p in found.items():
                    parts.setdefault(k, []).extend(p)
                for k in {fdid_key.get(f) for f in textures} - {None}:
                    used[k] = used.get(k, 0) + 1
            print("%s surveyed, %.0f s" % (name, time.time() - t0), flush=True)
    rows = []
    for key in sorted(parts):
        road_shape, share, cols, pieces, median = verdict(parts[key])
        kind = kind_of(key)
        rows.append({"texture": key, "kind": kind, "tiles": used.get(key, 0), "columns": cols, "components": pieces,
                     "medianWidth": None if median is None else round(median, 2), "share": round(share, 3),
                     "road": kind == "name" or road_shape})
    textures = [r["texture"] for r in rows if r["road"]]
    with open(os.path.join(out, "road-textures.json"), "w") as f:
        json.dump({"maps": maps, "named": NAMED, "ground": GROUND, "longYd": LONG_YD, "narrow": NARROW,
                   "elongated": ELONGATED, "roadShare": ROAD_SHARE, "reviewed": REVIEWED, "textures": textures,
                   "shapes": rows}, f, indent=1)
    print("road textures: %d (%d by name, %d by shape)" % (len(textures), sum(r["kind"] == "name" for r in rows),
          sum(r["road"] and r["kind"] != "name" for r in rows)), flush=True)

    road = set()
    for k in textures:
        road |= keys[k]
    with mp.Pool(workers) as pool:
        for name in maps:
            got = [r for r in pool.imap_unordered(build, [(c, r, ro, t, b, road) for c, r, ro, t, b in jobs[name]], chunksize=4) if r]
            got.sort(key=lambda r: (r[1], r[0]))
            tiles = np.array([(r[0], r[1]) for r in got], np.int32).reshape(-1, 2)
            w = np.stack([r[2] for r in got]) if got else np.zeros((0, 256, 256), np.uint8)
            h = np.stack([r[3] for r in got]) if got else np.zeros((0, 256, 256), np.int16)
            np.savez_compressed(os.path.join(out, "%s.roads.npz" % name), tiles=tiles, weight=w, height=h)
            print("%s: %d tiles with road, %d road columns (%.2f%% of the tiles' columns), %.0f s" % (
                name, len(got), int((w >= ROAD).sum()), 100 * (w >= ROAD).sum() / max(1, len(jobs[name]) * 65536),
                time.time() - t0), flush=True)


if __name__ == "__main__":
    main()
