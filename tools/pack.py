"""Pack a navbuild .graph into the addon's Lua data files (format documented in Graph.lua).

usage: pack.py <graph> <instance id> <map name> <out.lua> [min component nodes] [--walk <file.hgt3>] [--links <links.json>]
               [--mobs <file.mobs>] [--roads <map.roads.npz>]

The data goes into <out>_1.lua, <out>_2.lua, ... (out without .lua; write_parts), listed in the .toc of their folder.

Coordinates go to HereBeDragons world space (x = world Y, y = world X). Small disconnected pieces
(mountain ledges, roofs) and swim nodes far out at sea are dropped. With --walk, the walk grid (navbuild walkgrid:
ground every 2 yards, every layer, where it ends and its tags (indoors, deep water), tools/walkpack.py) and the steep
grid beside it, of the cells near the kept nodes, are packed too. With --links, this
continent's flight paths, boats, lifts and portals (tools/links.py) are written as a plain table. With --mobs,
the hostile mobs and patrol points (tools/mobs.py) in the kept cells and around them, by cell. With --roads (and
--walk), the road layer (tools/roads.py): the walk grid's road tag (road_tags) and each edge's ground (edge_ground).
"""
import bisect
import datetime
import json
import os
import re
import sys

import numpy as np

from graphio import read_graph
from walkpack import PER, TAG_BITS, TAG_DRAW, TAG_OPEN, TAG_ROAD, drawable, pack_tags, pack_walk, read_grid

ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
OFFSET_XY, OFFSET_Z, Q = 17100, 4000, 4
CS = 64  # lookup cell size, yards
HEIGHT_REACH = 2  # height cells are kept within this many cells of a kept node (edges are up to 143 yd long)
SEA_RANGE = 120  # swim nodes farther than this from any ground node are dropped
NODE_INDOOR, NODE_SWIM, NODE_POI = 1, 2, 4
# a data file's size at most: far under GitHub's 50 MiB warning, and the game reads and parses one file at a time.
# Not compressed: zlib would halve the files on disk, but a zip and git compress them as well already, and in the
# game the inflating costs more time than the shorter parse saves (docs/ARCHITECTURE.md, "Path data files")
PART_BYTES = 20_000_000
ALPHA_DEC = {c: i for i, c in enumerate(ALPHA)}
EDGE_FLAGS = 3  # 1 swims, 2 crosses a narrow walkway (navbuild F_SWIM, F_NARROW)
AREA_SWIM, AREA_INDOOR = 2, 3


def b64(values, width):
    """Encode non-negative ints as fixed-width base-64 strings, concatenated."""
    v = np.asarray(values, np.int64)
    assert v.min(initial=0) >= 0 and v.max(initial=0) < 64 ** width, (v.min(), v.max(), width)
    digits = np.stack([(v >> (6 * (width - 1 - k))) & 63 for k in range(width)], 1)
    table = np.frombuffer(ALPHA.encode(), np.uint8)
    return table[digits].tobytes().decode()


def components(n, a, b):
    parent = np.arange(n)
    def find(x):
        root = x
        while parent[root] != root:
            root = parent[root]
        while parent[x] != root:
            parent[x], x = root, parent[x]
        return root
    for u, v in zip(a.tolist(), b.tolist()):
        ru, rv = find(u), find(v)
        if ru != rv:
            parent[ru] = rv
    return np.array([find(i) for i in range(n)])


def keep_mask(hx, hy, area, a, b, min_comp):
    n = len(hx)
    keep = np.ones(n, bool)
    # swim nodes far from any ground node
    ground = area != AREA_SWIM
    G = 128.0
    cells = {}
    for i in np.nonzero(ground)[0].tolist():
        cells.setdefault((int(hx[i] // G), int(hy[i] // G)), []).append(i)
    for i in np.nonzero(~ground)[0].tolist():
        cx, cy = int(hx[i] // G), int(hy[i] // G)
        near = False
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for j in cells.get((cx + dx, cy + dy), ()):
                    if (hx[j] - hx[i]) ** 2 + (hy[j] - hy[i]) ** 2 < SEA_RANGE ** 2:
                        near = True
                        break
                if near:
                    break
            if near:
                break
        keep[i] = near
    # small components (after the sea cut)
    m = keep[a] & keep[b]
    comp = components(n, a[m], b[m])
    _, inv, cnt = np.unique(comp, return_inverse=True, return_counts=True)
    keep &= cnt[inv] >= min_comp
    return keep


def near_cells(node_keys):
    """The cells within HEIGHT_REACH of a cell with kept nodes."""
    near = set()
    for k in node_keys:
        cx, cy = k % 1024, k // 1024
        for dx in range(-HEIGHT_REACH, HEIGHT_REACH + 1):
            for dy in range(-HEIGHT_REACH, HEIGHT_REACH + 1):
                near.add((cx + dx) + (cy + dy) * 1024)
    return near


def pack_mobs(path, node_keys):
    """Mobs (tools/mobs.py) in HBD coordinates, sorted by 64-yard cell, in cells with path nodes or next to them:
    mobs: m records of 14 chars x(3) y(3) z(3) minLevel(1) maxLevel(1) detection(1) wander(1) flags(1);
    mcells: records of 10 chars cellKey(4) firstMob(3) count(3)."""
    rows = np.loadtxt(path, ndmin=2)
    x, y, z = rows[:, 1], rows[:, 0], rows[:, 2]  # HBD x = world Y, y = world X
    cx = np.floor((x + OFFSET_XY) / CS).astype(np.int64)
    cy = np.floor((y + OFFSET_XY) / CS).astype(np.int64)
    near = set()
    for k in node_keys:
        for d in (-1025, -1024, -1023, -1, 0, 1, 1023, 1024, 1025):
            near.add(k + d)
    key = cx + cy * 1024
    keep = np.isin(key, list(near))
    rows, x, y, z, key = rows[keep], x[keep], y[keep], z[keep], key[keep]
    o = np.argsort(key, kind="stable")
    rows, x, y, z, key = rows[o], x[o], y[o], z[o], key[o]
    cols = [b64(np.round((x + OFFSET_XY) * Q), 3), b64(np.round((y + OFFSET_XY) * Q), 3),
            b64(np.round((np.clip(z, -OFFSET_Z, 60000) + OFFSET_Z) * Q), 3)]
    cols += [b64(np.clip(rows[:, k], 0, 63), 1) for k in range(3, 8)]
    widths = [3, 3, 3, 1, 1, 1, 1, 1]
    mob_str = "".join("".join(c[i * w:(i + 1) * w] for c, w in zip(cols, widths)) for i in range(len(rows)))
    ukeys, ufirst, ucount = np.unique(key, return_index=True, return_counts=True)
    c0, c1, c2 = b64(ukeys, 4), b64(ufirst, 3), b64(ucount, 3)
    mcell_str = "".join(c0[i * 4:i * 4 + 4] + c1[i * 3:i * 3 + 3] + c2[i * 3:i * 3 + 3] for i in range(len(ukeys)))
    return len(rows), mob_str, mcell_str


TILE = 1600.0 / 3
ROAD, ROAD_FIT = 128, 2.0  # roads.py's weight from which a column is road; yards a layer may be off the terrain
GENTLE, STEEP = np.tan(np.radians(30)), np.tan(np.radians(40))  # a stretch's grade from which it is gentle, steep


class Roads:
    """tools/roads.py's road layer: the road weight and the terrain's height of the column at world X, Y."""

    def __init__(self, path):
        d = np.load(path)
        self.weight, self.height = d["weight"], d["height"]
        self.lut = np.full((64, 64), -1, np.int64)
        for k, (col, row) in enumerate(d["tiles"].tolist()):
            self.lut[col, row] = k

    def at(self, wx, wy):
        """(weight 0-255, terrain height in yards or NaN) per point."""
        col, row = np.floor(32 - wy / TILE).astype(np.int64), np.floor(32 - wx / TILE).astype(np.int64)
        inside = (col >= 0) & (col < 64) & (row >= 0) & (row < 64)
        k = np.where(inside, self.lut[np.clip(col, 0, 63), np.clip(row, 0, 63)], -1)
        ci = np.clip(np.floor(((32 - col) * TILE - wy) / (TILE / 256)), 0, 255).astype(np.int64)
        cj = np.clip(np.floor(((32 - row) * TILE - wx) / (TILE / 256)), 0, 255).astype(np.int64)
        has = k >= 0
        w = np.where(has, self.weight[np.maximum(k, 0), cj, ci], 0)
        h = self.height[np.maximum(k, 0), cj, ci]
        return w, np.where(has & (h != -32768), h / 2.0, np.nan)


def road_tags(grid, tags, roads):
    """Adds TAG_ROAD to tags ({key: per layer}): a layer is road where road textures cover at least half the column
    at its grid square's middle (the square from its point towards +x, +y), the layer is the terrain's (within
    ROAD_FIT of the terrain's height at its point: not a bridge, a floor or a roof over it), dry and outdoors.
    Returns (road layers, dry outdoor layers)."""
    road = land = 0
    jj, ii = np.divmod(np.arange(PER * PER), PER)
    for key, tg in tags.items():
        n, h = grid[key][0], grid[key][1]
        cx, cy = key % 1024, key // 1024
        x = (cx * PER + ii) * 2.0 - OFFSET_XY  # HBD x = world Y
        y = (cy * PER + jj) * 2.0 - OFFSET_XY  # HBD y = world X
        w, _ = roads.at(y + 1, x + 1)
        _, terrain = roads.at(y, x)
        owner = np.repeat(np.arange(PER * PER), n.astype(np.int64))
        dry = tg & 3 == 0
        on = (w[owner] >= ROAD) & (np.abs(h - terrain[owner]) <= ROAD_FIT) & dry
        tags[key] = tg | np.where(on, TAG_ROAD, 0).astype(np.uint8)
        road, land = road + int(on.sum()), land + int(dry.sum())
    return road, land


def edge_ground(ex, ey, ez, efl, grid, tags):
    """Per edge (end points ex, ey, ez: 2 x m; flags efl) its ground as a code of 12 bits: the shares of its yards on
    road, on gentle and on steep ground in fifteenths (share * 15 rounded; road * 256 + gentle * 16 + steep). A
    sample every 2 yards along it on the walk grid's layer nearest the line (the square from that point's grid point
    towards +x, +y): steep where the grade along the edge (its layers' heights) is STEEP or more, else road on a road
    square, else gentle from GENTLE; indoors, on the water and where the grid has no ground none of these. Swims and
    narrow walkways: 0 (their own costs stay)."""
    keys = sorted(k for k in tags if k in grid)
    lut = np.full(1024 * 1024, -1, np.int64)
    lut[keys] = np.arange(len(keys))
    starts = np.zeros((len(keys), PER * PER), np.int32)
    counts = np.zeros((len(keys), PER * PER), np.int32)
    hs, ts, at = [], [], 0
    for s, k in enumerate(keys):
        n = grid[k][0].astype(np.int64)
        counts[s] = n
        starts[s] = at + np.concatenate([[0], np.cumsum(n)[:-1]])
        hs.append(grid[k][1])
        ts.append(tags[k])
        at += int(n.sum())
    H, T = np.concatenate(hs).astype(np.float64), np.concatenate(ts)
    del hs, ts
    m = ex.shape[1]
    out = np.zeros(m, np.int64)
    for c0 in range(0, m, 100000):
        c1 = min(m, c0 + 100000)
        ax, bx, ay, by, az, bz = ex[0, c0:c1], ex[1, c0:c1], ey[0, c0:c1], ey[1, c0:c1], ez[0, c0:c1], ez[1, c0:c1]
        length = np.hypot(bx - ax, by - ay)
        ns = np.maximum(1, np.ceil(length / 2)).astype(np.int64)
        edge = np.repeat(np.arange(c1 - c0), ns)
        k = np.arange(len(edge)) - np.concatenate([[0], np.cumsum(ns)[:-1]])[edge]  # (the sample's number on its edge)
        head, tail = k == 0, k == ns[edge] - 1
        t = (k + 0.5) / ns[edge]
        px, py, pz = ax[edge] + (bx - ax)[edge] * t, ay[edge] + (by - ay)[edge] * t, az[edge] + (bz - az)[edge] * t
        sx, sy = np.floor((px + OFFSET_XY) / 2).astype(np.int64), np.floor((py + OFFSET_XY) / 2).astype(np.int64)
        slot = lut[(sx // PER) + (sy // PER) * 1024]
        pt = (sy % PER) * PER + sx % PER
        cnt = np.where(slot >= 0, counts[np.maximum(slot, 0), pt], 0)
        st = starts[np.maximum(slot, 0), pt]
        best, bestd = st.copy(), np.full(len(pz), np.inf)
        for k in range(int(cnt.max(initial=0))):
            has = cnt > k
            d = np.where(has, np.abs(H[np.where(has, st + k, 0)] - pz), np.inf)
            better = d < bestd
            best, bestd = np.where(better, st + k, best), np.where(better, d, bestd)
        ground = np.isfinite(bestd)
        z = np.where(ground, H[np.where(ground, best, 0)], pz)
        tag = np.where(ground, T[np.where(ground, best, 0)], 1)
        # the grade at a sample: the mean of the grades to the samples (or the edge's ends) on either side
        prev, nxt = np.where(head, az[edge], np.roll(z, 1)), np.where(tail, bz[edge], np.roll(z, -1))
        step = (length / ns)[edge]
        dprev, dnext = np.where(head, step / 2, step), np.where(tail, step / 2, step)
        grade = (np.abs(z - prev) / np.maximum(dprev, 1e-6) + np.abs(nxt - z) / np.maximum(dnext, 1e-6)) / 2
        plain = ground & (tag & 3 == 0)
        steep = plain & (grade >= STEEP)
        road = plain & ~steep & (tag & TAG_ROAD != 0)
        gentle = plain & ~steep & ~road & (grade >= GENTLE)
        nn = ns.astype(np.float64)
        r = np.round(15 * np.bincount(edge, road, c1 - c0) / nn).astype(np.int64)
        g = np.round(15 * np.bincount(edge, gentle, c1 - c0) / nn).astype(np.int64)
        s = np.round(15 * np.bincount(edge, steep, c1 - c0) / nn).astype(np.int64)
        over = np.maximum(0, r + g + s - 15)  # (rounding past the whole: off the biggest)
        big = np.argmax(np.stack([r, g, s]), 0)
        r, g, s = r - over * (big == 0), g - over * (big == 1), s - over * (big == 2)
        out[c0:c1] = np.where(efl[c0:c1] & EDGE_FLAGS != 0, 0, r * 256 + g * 16 + s)
    return out


def lua_value(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, str):
        return '"%s"' % v.replace("\\", "\\\\").replace('"', '\\"')
    return repr(v)


def lua_links(d, instance, piece_at):
    """The links table (a Lua table constructor); each flight master and ride end on this continent also gets its
    walkable piece (the piece of a ride's far end on another continent is left false: the far continent's reverse
    ride has it)."""
    if not d:
        return ""
    out = ["{\n", "\t\ttaxi = {\n"]
    for node, pos in sorted(d["taxi"].items(), key=lambda kv: int(kv[0])):
        out.append("\t\t\t[%s] = { %s },\n" % (node, ", ".join(map(lua_value, pos + [piece_at(*pos)]))))
    out.append("\t\t},\n\t\tflights = {\n")
    for f in d["flights"]:
        out.append("\t\t\t%s,\n" % ", ".join(map(lua_value, f)))
    out.append("\t\t},\n\t\trides = {\n")
    for r in d["rides"]:
        far = piece_at(*r[6:9]) if r[5] == instance else False
        out.append("\t\t\t{ %s },\n" % ", ".join(map(lua_value, r + [piece_at(*r[2:5]), far])))
    out.append("\t\t},\n\t}")
    return "".join(out)


def cell_starts(index):
    """The offsets the cells' data start at, from a cell index (records of 9 chars: cellKey(4) offset(5))."""
    out = []
    for r in range(0, len(index), 9):
        v = 0
        for c in index[r + 4:r + 9]:
            v = v * 64 + ALPHA_DEC[c]
        out.append(v)
    return out


def layout(fields, size):
    """Per file [(key, piece number, start, end)]: the fields in order, on in a new file when the next one does not
    fit in what is left of `size`; a field with cuts (the offsets its cells start at) is cut at the last cut that
    fits instead."""
    parts, room = [[]], size
    for key, s, cuts in fields:
        p, k = 0, 0
        while p < len(s) or k == 0:
            end = len(s)
            if end - p > room:
                i = bisect.bisect_right(cuts or [], p + room) - 1
                end = cuts[i] if i >= 0 and cuts[i] > p else p
                if end == p and parts[-1]:  # (nothing of it fits here)
                    parts.append([])
                    room = size
                    continue
                if end == p:  # (a file of its own is too small for it: the field whole, or up to its next cut)
                    i = bisect.bisect_right(cuts or [], p)
                    end = cuts[i] if cuts and i < len(cuts) else len(s)
            k += 1
            parts[-1].append((key, k, p, end))
            room -= end - p
            p = end
    return parts


def write_parts(out, name, instance, head, fields, links):
    """Writes the data add-on's files, <out>_1.lua, _2.lua, ... (out without its .lua): as few as keep each under
    PART_BYTES. head: the scalars, [(key, int or str)]; fields: the strings, [(key, str, None or the offsets its
    cells start at)]: a field too big for what is left of a file goes on in the next one, a field of cells cut
    between two cells. The first file starts the graph's table in the add-on's own table (the `...` every file of an
    add-on is given), each file adds its fields and pieces, and the last adds the links (a table constructor, or "")
    and registers it. A field in pieces stays a list of them, `at` the offsets they start at (Graph.lua reads a cell
    in its piece): nothing is joined, so loading takes no more memory than the data. A missing file (an install half
    done, a TOC the game read before an update) registers nothing, and Graph.lua says the data did not load. The
    files are listed in the folder's TOC in place of the old ones, and the files of an older build (<out>.lua, parts
    past the last) are removed. Returns [(path, bytes)]."""
    folder = os.path.dirname(out) or "."
    stem = os.path.splitext(os.path.basename(out))[0]
    total = sum(len(s) for _, s, _ in fields) + len(links)
    count = max(1, -(-total // PART_BYTES))
    while True:  # (cut evenly: as many files as needed, the same size each but for whole fields)
        parts = layout(fields, -(-total // count))
        sizes = [sum(e - b for _, _, b, e in part) for part in parts]
        if len(parts) <= count and max(sizes[:-1] + [sizes[-1] + len(links)]) <= PART_BYTES:
            break
        count += 1
    count = len(parts)
    text = {key: s for key, s, _ in fields}
    starts = {}
    for part in parts:
        for key, _, b, _ in part:
            starts.setdefault(key, []).append(b)
    names = ["%s_%d.lua" % (stem, i + 1) for i in range(count)]
    written = []
    for i, part in enumerate(parts):
        path = os.path.join(folder, names[i])
        with open(path, "w") as f:
            f.write("-- Pathfinding graph for %s, file %d of %d, generated by tools/pack.py from the game's terrain and "
                    "buildings. Do not edit.\n" % (name, i + 1, count))
            f.write("local _, d = ...\n")
            if i == 0:
                f.write("d.files, d.g = 1, { %s }\n" % ", ".join("%s = %s" % (k, lua_value(v)) for k, v in head))
            else:
                f.write("if not d.g then return end -- (the first file did not load)\n")
                f.write("d.files = d.files + 1\n")
            f.write("local g = d.g\n")
            for key, k, b, e in part:
                if len(starts[key]) == 1:
                    f.write('g.%s = "%s"\n' % (key, text[key]))
                elif k == 1:
                    f.write('g.%s = { at = { %s }, "%s" }\n' % (key, ", ".join(map(str, starts[key])), text[key][b:e]))
                else:
                    f.write('g.%s[%d] = "%s"\n' % (key, k, text[key][b:e]))
            if i == count - 1:
                if links:
                    f.write("g.links = %s\n" % links)
                f.write("if d.files == %d then GuidelimePathfinder.Graph.Register(%d, g) end -- (else a file is missing: no graph)\n"
                        % (count, instance))
                f.write("d.g = nil\n")
        written.append((path, os.path.getsize(path)))
    stale = re.compile(r"%s(_\d+)?\.lua$" % re.escape(stem))
    for f in os.listdir(folder):
        if stale.match(f) and f not in names:
            os.remove(os.path.join(folder, f))
    for toc in (f for f in os.listdir(folder) if f.endswith(".toc")):
        path = os.path.join(folder, toc)
        with open(path) as f:
            lines = [ln for ln in f.read().split("\n") if not stale.match(ln.strip())]
        while lines and not lines[-1].strip():
            lines.pop()
        with open(path, "w") as f:
            f.write("\n".join(lines + [""] + names) + "\n")
    return written


def main():
    args = sys.argv[1:]
    walk = links = None
    if "--walk" in args:
        i = args.index("--walk")
        walk = args[i + 1]
        del args[i:i + 2]
    if "--links" in args:
        i = args.index("--links")
        links = args[i + 1]
        del args[i:i + 2]
    mobs = None
    if "--mobs" in args:
        i = args.index("--mobs")
        mobs = args[i + 1]
        del args[i:i + 2]
    roads = None
    if "--roads" in args:
        i = args.index("--roads")
        roads = Roads(args[i + 1])
        del args[i:i + 2]
    path, instance, name, out = args[0], int(args[1]), args[2], args[3]
    min_comp = int(args[4]) if len(args) > 4 else 25
    nodes, edges = read_graph(path)
    hx = nodes['y'].astype(np.float64)  # HBD x = world Y
    hy = nodes['x'].astype(np.float64)  # HBD y = world X
    hz = nodes['z'].astype(np.float64)
    area = nodes['area'] & 0x7f
    poi = nodes['area'] >> 7  # navbuild's high bit: where a quest giver, quest object or town service stands
    a, b, ef = edges['a'].astype(np.int64), edges['b'].astype(np.int64), edges['flags']

    keep = keep_mask(hx, hy, area, a, b, min_comp)
    em = keep[a] & keep[b]
    print("%s: %d -> %d nodes, %d -> %d edges" % (name, len(hx), keep.sum(), len(a), em.sum()))

    old = np.nonzero(keep)[0]
    cx = np.floor((hx[old] + OFFSET_XY) / CS).astype(np.int64)
    cy = np.floor((hy[old] + OFFSET_XY) / CS).astype(np.int64)
    assert cx.max() < 1024 and cy.max() < 1024
    key = cx + cy * 1024
    order = np.lexsort((hy[old], hx[old], key))
    old = old[order]
    key = key[order]
    new_id = np.full(len(hx), -1, np.int64)
    new_id[old] = np.arange(len(old))

    # directed adjacency, sorted by source then neighbour
    ea, eb, efl = new_id[a[em]], new_id[b[em]], ef[em].astype(np.int64)
    src = np.concatenate([ea, eb])
    dst = np.concatenate([eb, ea])
    fl = np.concatenate([efl, efl]) & EDGE_FLAGS
    o = np.lexsort((dst, src))
    src, dst, fl = src[o], dst[o], fl[o]
    first = np.searchsorted(src, np.arange(len(old)))

    n = len(old)
    # an edge's neighbour: 18 bits in 3 chars, the rest in its flag char above the 2 flag bits
    if n > 64 ** 3 * 16:
        raise SystemExit("%d nodes: an edge's neighbour has 22 bits (at most %d nodes)" % (n, 64 ** 3 * 16))
    flags = (np.where(area[old] == AREA_INDOOR, NODE_INDOOR, 0) | np.where(area[old] == AREA_SWIM, NODE_SWIM, 0)
             | np.where(poi[old] > 0, NODE_POI, 0))
    qx = np.round((hx[old] + OFFSET_XY) * Q).astype(np.int64)
    qy = np.round((hy[old] + OFFSET_XY) * Q).astype(np.int64)
    qz = np.round((np.clip(hz[old], -OFFSET_Z, 60000) + OFFSET_Z) * Q).astype(np.int64)
    rec = [b64(qx, 3), b64(qy, 3), b64(qz, 3), b64(flags, 1), b64(first, 4)]
    node_str = "".join("".join(r[i * w:(i + 1) * w] for r, w in zip(rec, (3, 3, 3, 1, 4))) for i in range(n))
    edge_rec = [b64(dst & (64 ** 3 - 1), 3), b64(fl | (dst >> 18) << 2, 1)]
    edge_str = "".join(edge_rec[0][i * 3:i * 3 + 3] + edge_rec[1][i] for i in range(len(dst)))

    # walkable pieces: 0 for the biggest, then by size; links tell which piece a dock or landing is on
    comp = components(n, ea, eb)
    _, inv, cnt = np.unique(comp, return_inverse=True, return_counts=True)
    rank = np.empty(len(cnt), np.int64)
    rank[np.argsort(-cnt, kind="stable")] = np.arange(len(cnt))
    comp_str = b64(rank[inv], 2)

    ukeys, ufirst, ucount = np.unique(key, return_index=True, return_counts=True)
    c0, c1, c2 = b64(ukeys, 4), b64(ufirst, 4), b64(ucount, 2)
    cell_str = "".join(c0[i * 4:i * 4 + 4] + c1[i * 4:i * 4 + 4] + c2[i * 2:i * 2 + 2] for i in range(len(ukeys)))

    windex = wdata = sindex = sdata = tindex = tdata = ground_str = ""
    wcount = scount = tcount = 0
    if walk:
        grid = read_grid(walk)
        near = near_cells(set(ukeys.tolist()))
        devs = {}
        windex, wdata, wcount, share = pack_walk({k: c[:2] for k, c in grid.items()}, near,
                                                 {k: c[2] for k, c in grid.items() if c[2] is not None}, devs)
        print("walk grid: %d cells, %.0f%% of 8-yard blocks in full, %.1f MB" % (wcount, 100 * share, (len(windex) + len(wdata)) / 1e6))
        steep = {k: c[3:5] for k, c in grid.items() if c[3].any()}
        sindex, sdata, scount, share = pack_walk(steep, near)
        print("steep grid: %d cells, %.0f%% of 8-yard blocks in full, %.1f MB" % (scount, 100 * share, (len(sindex) + len(sdata)) / 1e6))
        tags = {k: c[5] for k, c in grid.items() if c[5] is not None}
        draw = drawable({k: (c[0], c[6]) for k, c in grid.items() if c[6] is not None}, devs)
        layers = land = drawn = opened = 0
        for k, ok in draw.items():
            if k in tags:
                dry = tags[k] & 2 == 0
                layers, land, drawn = layers + len(ok), land + int(dry.sum()), drawn + int((ok & dry).sum())
                opened += int(((tags[k] & TAG_OPEN != 0) & dry).sum())
                tags[k] = tags[k] | np.where(ok, TAG_DRAW, 0).astype(np.uint8)
        if roads:
            kept = {k: tags[k] for k in near if k in tags and k in grid}
            on, dry = road_tags(grid, kept, roads)
            tags.update(kept)
            print("road: %.2f%% of the walk grid's dry outdoor squares near the path nodes (%d)" % (100 * on / max(1, dry), on))
            ends = np.stack([ea, eb])
            code = edge_ground(hx[old][ends], hy[old][ends], hz[old][ends], efl, grid, kept)
            ground_str = b64(np.concatenate([code, code])[o], 2)
            length = np.hypot(*(hx[old][ends][1] - hx[old][ends][0], hy[old][ends][1] - hy[old][ends][0]))
            print("edges, by length: %.1f%% on road, %.1f%% gentle, %.1f%% steep" % tuple(
                100 * (length * part).sum() / length.sum() / 15 for part in (code // 256, code // 16 % 16, code % 16)))
        tindex, tdata, tcount = pack_tags(tags, near)
        print("layer tags: %d cells, %.2f MB; ground dots may be drawn in %.1f%% of the grid squares on land, %.1f%% are open ground%s" % (
            tcount, (len(tindex) + len(tdata)) / 1e6, 100 * drawn / max(1, land), 100 * opened / max(1, land),
            "" if opened else " (the grid has no open-ground tags: run `navbuild clear` on it first)"))

    head = [("n", n), ("e", len(dst)), ("c", len(ukeys)), ("cs", CS), ("built", datetime.date.today().isoformat())]
    # (the walk grid's, the steep grid's and the tags' data may be cut between cells: Graph.lua reads them by cell)
    fields = [("nodes", node_str, None), ("edges", edge_str, None), ("cells", cell_str, None)]
    if ground_str:
        fields.append(("ground", ground_str, None))
    if wcount:
        head.append(("wc", wcount))
        fields += [("wcells", windex, None), ("walk", wdata, cell_starts(windex))]
    if scount:
        head.append(("sc", scount))
        fields += [("scells", sindex, None), ("steep", sdata, cell_starts(sindex))]
    if tcount:
        head += [("tc", tcount), ("tb", TAG_BITS)]
        fields += [("tcells", tindex, None), ("tags", tdata, cell_starts(tindex))]
    fields.append(("comps", comp_str, None))
    if mobs:
        m, mob_str, mcell_str = pack_mobs(mobs, set(ukeys.tolist()))
        head.append(("m", m))
        fields += [("mobs", mob_str, None), ("mcells", mcell_str, None)]
        print("mobs: %d, %.2f MB" % (m, (len(mob_str) + len(mcell_str)) / 1e6))
    tail = ""
    if links:
        kx, ky, kz, kp = hx[old], hy[old], hz[old], rank[inv]

        def piece_at(x, y, z):
            d2 = np.hypot(kx - x, ky - y)
            d3 = np.where((d2 < 60) & (kz <= z + 5), np.sqrt(d2 ** 2 + (kz - z) ** 2), np.inf)
            j = int(d3.argmin())
            return int(kp[j]) if np.isfinite(d3[j]) else False  # not on the ground (a ship route's node)
        with open(links) as lf:
            tail = lua_links(json.load(lf).get(str(instance)), instance, piece_at)
    files = write_parts(out, name, instance, head, fields, tail)
    print("wrote %s: %d nodes, %d directed edges, %d cells, %.1f MB of graph; %d files of %s MB" % (
        ", ".join(os.path.basename(f) for f, _ in files), n, len(dst), len(ukeys),
        (len(node_str) + len(edge_str) + len(cell_str)) / 1e6, len(files), ", ".join("%.1f" % (s / 1e6) for _, s in files)))


if __name__ == "__main__":
    main()
