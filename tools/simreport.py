"""Summarise tools/simdots.lua and navbuild simtruth output: the navigation accuracy benchmark.

usage: simreport.py <sim.tsv> <truth.tsv> [worst N] [walk grid .hgt3/.hgt4/.hgt5, to say why dots are off]
       simreport.py --bench <sim.tsv> <truth.tsv> [...]   only the benchmark block
What counts as accurate (the benchmark block):
  floor     the tracked height is within WRONG_FLOOR yards of the true one; "sure and wrong" is the share of steps
            where it is not while the add-on says it is sure (it then draws dots: this must be near zero)
  dots      a drawn dot is within DOT_OFF yards of the true surface, relative to the player (the camera is solved
            from the player's height, so that is the error on screen); under = into the ground, over = floating.
            "route covered": drawn dots over the dots a fully known route ahead would have.
            "relative"/"absolute" compare with the surface a walk along the route line is on; "off any surface" with
            the collision surface nearest the dot (a dot in the ground or in the air, whatever the level)
  marker    the add-on's beacon: its foot within MARKER_OFF yards of the surface at the route corner it stands for
            (before the beacon: the game's marker, drawn at the player's own height)
"""
import sys
from collections import defaultdict

import numpy as np


WRONG_FLOOR, DOT_OFF, MARKER_OFF = 3.0, 0.5, 1.0
DOT_SPACING, DOT_RANGE = 4, 60
AFTER = (0, 10, 25, 50, 100, 200)  # yards walked from a cold start


def bench(sim, truth):
    """The benchmark block from the T, M, D lines of the sim file and the truth file."""
    T, M, drawn, first_b = [], [], defaultdict(int), {}
    no_marker = 0
    walk_of, walk = {}, 0
    for line in open(sim):
        c = line[0]
        if c == "T":
            f = line.split()
            T.append((int(f[1]), int(f[2]), float(f[3]), float(f[4]), float(f[5]), float(f[6]), int(f[7]), float(f[8]), int(f[9])))
        elif c == "D":
            f = line.split(None, 3)
            drawn[(walk_of.get(int(f[1]), 0), int(f[2]))] += 1
        elif c == "M":
            M.append(float(line.split()[5]))
        elif c == "N":
            no_marker += 1
        elif c == "W":
            walk = int(line.split()[1])
        elif c == "R":
            walk_of[int(line.split()[1])] = walk
        elif c == "B":
            f = line.split()
            first_b.setdefault(int(f[1]), int(f[2]))
    if not T:
        return
    T = np.array(T)
    pz, th, sure = T[:, 3], T[:, 4], T[:, 6] == 1
    none = np.isnan(pz)
    wrong = ~none & (np.abs(pz - th) > WRONG_FLOOR)
    told = T[:, 8] == 1

    def line(name, m):
        n = int(m.sum())
        if n:
            print("  %-34s steps %7d | wrong floor %5.2f%% | sure and wrong %5.2f%% | not sure %5.2f%% | no height %5.2f%%" % (
                name, n, 100 * wrong[m].mean(), 100 * (wrong & sure)[m].mean(), 100 * (~sure)[m].mean(), 100 * none[m].mean()))
    print("floor (wrong: over %.0f yd off the true height)" % WRONG_FLOOR)
    line("all steps", np.ones(len(T), bool))
    line("after being told the height", told)
    cold = ~told
    if cold.any():
        line("from a cold start, all steps", cold)
        walked = T[:, 2]
        for a, b in zip(AFTER, AFTER[1:] + (1e9,)):
            line("  cold, %3d to %s yd walked" % (a, "%3d" % b if b < 1e9 else "end"), cold & (walked >= a) & (walked < b))
        firsts = cold & (T[:, 1] == 1)
        line("  cold, the first step", firsts)
    expect = np.floor(np.minimum(DOT_RANGE, T[:, 7]) / DOT_SPACING)
    got = np.array([min(drawn.get((int(w), int(st)), 0), e) for w, st, e in zip(T[:, 0], T[:, 1], expect)])
    print("dots: route covered %.1f%% (%d of %d dots a fully known route ahead would have)" % (100 * got.sum() / max(1, expect.sum()), got.sum(), expect.sum()))
    P, rel, ab, off = {}, [], [], []
    for l in open(truth):
        f = l.split()
        if f[0] == "P":
            P[(int(f[1]), int(f[2]))] = (float(f[6]), float(f[7]))
        else:
            k = (int(f[1]), int(f[2]))
            z, zt = float(f[6]), float(f[7])
            if k in P and zt == zt and P[k][0] == P[k][0]:
                ab.append(z - zt)
                if len(f) > 8 and float(f[8]) == float(f[8]):
                    off.append(z - float(f[8]))
                rel.append((z - zt) - (P[k][0] - P[k][1]))
    rel, ab, off = np.array(rel), np.array(ab), np.array(off)
    for name, v in (("relative to the player", rel), ("absolute", ab), ("off any surface", off)):
        if len(v):
            print("  drawn dots, %-23s n %8d | under by over %.1f yd %5.2f%% | over %5.2f%% | off by over 1 yd %5.2f%% | 3 yd %5.2f%%" % (
                name, len(v), DOT_OFF, 100 * (v < -DOT_OFF).mean(), 100 * (v > DOT_OFF).mean(), 100 * (np.abs(v) > 1).mean(), 100 * (np.abs(v) > 3).mean()))
    if M:
        M = np.array(M)
        print("marker: n %d | foot under the ground by over %.0f yd %5.2f%% | over it %5.2f%% | median off %.2f yd | none drawn %d looks (%.0f%%)" % (
            len(M), MARKER_OFF, 100 * (M < -MARKER_OFF).mean(), 100 * (M > MARKER_OFF).mean(), np.median(np.abs(M)),
            no_marker, 100 * no_marker / max(1, no_marker + len(M))))
    print()


def main():
    only = sys.argv[1] == "--bench"
    if only:
        del sys.argv[1]
    bench(sys.argv[1], sys.argv[2])
    if only:
        return
    names, inst, unsure, dots, blocked = {}, {}, 0, 0, 0
    for line in open(sys.argv[1]):
        if line[0] == "R":
            f = line.split()
            names[int(f[1])], inst[int(f[1])] = f[3], int(f[2])
        elif line[0] == "U":
            unsure += 1
        elif line[0] == "D":
            dots += 1
        elif line[0] == "B":
            blocked += 1
    P, D = {}, []
    for line in open(sys.argv[2]):
        f = line.split()
        if f[0] == "P":
            P[(int(f[1]), int(f[2]))] = (float(f[3]), float(f[4]), float(f[6]), float(f[7]), float(f[5]), int(f[8]) if len(f) > 8 else 0)
        else:
            D.append((int(f[1]), int(f[2]), float(f[3]), float(f[4]), float(f[5]), float(f[6]), float(f[7]), float(f[8])))
    worstN = int(sys.argv[3]) if len(sys.argv) > 3 else 15
    walk = sys.argv[4] if len(sys.argv) > 4 else None
    perr = np.array([v[2] - v[3] for v in P.values() if v[2] == v[2] and v[3] == v[3]])
    solved = sum(1 for v in P.values() if v[5] > 0)
    print("steps %d, of them with the dots' own way around something to the end of the leg: %d (%.1f%%)" % (len(P), solved, 100 * solved / max(1, len(P))))
    rows = []
    print("dots left out over no known ground: %d (%.2f%% of %d)" % (unsure, 100 * unsure / max(1, unsure + dots), unsure + dots))
    print("steps where a player could not walk the route line: %d (%.2f%%)" % (blocked, 100 * blocked / max(1, len(P))))
    for r, s, a, x, y, z, zt, zn in D:
        if (r, s) not in P:
            continue
        px, py, pz, pt, along, nlc = P[(r, s)]
        if zt != zt or pz != pz:
            continue
        rows.append((abs(z - zt), abs((z - zt) - (pz - pt)), r, s, a, x, y, z, zt, zn, pz, pt))
    A = np.array([(r[0], r[1]) for r in rows])

    def pct(v, name):
        qs = np.percentile(v, [50, 90, 99, 99.9]) if len(v) else [0] * 4
        print("%-34s n %7d | median %.2f  90%% %.2f  99%% %.2f  99.9%% %.2f  max %.2f | over 0.3 yd %.2f%%  0.5 %.2f%%  1 %.2f%%  3 %.2f%%" % (
            name, len(v), *qs, v.max() if len(v) else 0, *(100 * np.mean(v > t) if len(v) else 0 for t in (0.3, 0.5, 1, 3))))

    pct(np.abs(perr), "player height")
    pct(A[:, 0], "dot height")
    pct(A[:, 1], "dot height relative to the player")
    zn = np.array([r[9] for r in rows]); zd = np.array([r[7] for r in rows])
    off = np.where(zn == zn, np.abs(zd - zn), 99)
    pct(off, "dot off any surface (99: none near)")
    if walk:
        # why a dot is off: no ground in the walk grid near its height (the walk kept its height over a hole or a
        # slope too steep for the navmesh), or walk grid ground the real one is not under (past an edge)
        sys.path.insert(0, __file__.rsplit("/", 1)[0])
        from walkpack import PER, read_hgt2
        cells = read_hgt2(walk)

        def grid_fits(x, y, z):
            gx, gy = (x + 17100) / 2, (y + 17100) / 2
            for sy in (int(gy), int(gy) + 1):
                for sx in (int(gx), int(gx) + 1):
                    c = cells.get(sx // PER + (sy // PER) * 1024)
                    if c is None:
                        continue
                    n, h = c
                    idx = (sy % PER) * PER + sx % PER
                    st = int(n[:idx].astype(np.int64).sum())
                    if any(abs(float(v) - z) < 2 for v in h[st:st + int(n[idx])]):
                        return True
            return False
        kinds = defaultdict(int)
        big = [(o, r) for o, r in zip(off, rows) if o > 1]
        for o, r in big:
            kinds[("no walk grid ground" if not grid_fits(r[5], r[6], r[7]) else "walk grid ground, none real") + (" (over 3 yd)" if o > 3 else "")] += 1
        print("\ndots off any surface by more than a yard, by cause (share of all dots):")
        for k, v in sorted(kinds.items()):
            print("  %-45s %7d  %.2f%%" % (k, v, 100 * v / len(rows)))
    by = defaultdict(list)
    for r in rows:
        by[r[2]].append(r[1])
    print("\nroutes by share of dots off by more than half a yard (relative):")
    ranked = sorted(by.items(), key=lambda kv: -np.mean(np.array(kv[1]) > 0.5))
    for rid, v in ranked[:12]:
        v = np.array(v)
        print("  %4d %-55s dots %5d  over 0.5 yd %5.1f%%  worst %.1f" % (rid, names.get(rid, "?")[:55], len(v), 100 * np.mean(v > 0.5), v.max()))
    print("\nplaces with the most dots off any surface by more than a yard (16-yard squares): count, median off | where | route")
    places = defaultdict(list)
    for r, o in zip(rows, off):
        if o > 1:
            places[(inst.get(r[2], -1), round(r[5] / 16), round(r[6] / 16))].append((o, r))
    for key, v in sorted(places.items(), key=lambda kv: -len(kv[1]))[:worstN]:
        o = np.array([e[0] for e in v])
        r = v[len(v) // 2][1]
        print("  %6d  %6.1f | %d %9.2f %9.2f  z %7.2f near %7.2f | %s" % (len(v), np.median(o), key[0], r[5], r[6], r[7], r[9], names.get(r[2], "?")[:40]))
    print("\nworst dots (relative error): route step along | dot x y | addon z, true z, nearest ground to addon z | player addon, true")
    seen = set()
    for r in sorted(rows, key=lambda r: -r[1]):
        key = (r[2], round(r[5] / 8), round(r[6] / 8))
        if key in seen:
            continue
        seen.add(key)
        print("  %4d %4d %5.1f | %9.2f %9.2f | %7.2f %7.2f %7.2f | %7.2f %7.2f  %s" % (r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9], r[10], r[11], names.get(r[2], "?")[:40]))
        if len(seen) >= worstN:
            break


if __name__ == "__main__":
    main()
