"""Hostile creatures on the continents and Zephras Isle, for routes that go around mobs near the player's level.

usage: mobs.py <out_dir> [map names]    writes <out_dir>/<map>.mobs (default: Azeroth, Kalimdor and Zephras), one
                                        line per mob or patrol point:
                                        worldX worldY worldZ minLevel maxLevel detection wander flags

From the CMaNGOS classic database (tools/cmangos.py): spawns, levels, detection range (the aggro radius at the
player's level; CMaNGOS's Unit::GetAttackDistance takes 1 yard off per level the player is above the mob, down to
5) and wander radius. Hostility comes from the client's FactionTemplate: a mob counts as hostile to a side when
it is to any of that side's races, by the client's rule (enemy list, then friend list, then enemy group mask).
flags: 1 hostile to the Alliance, 2 to the Horde, 4 elite, 8 a point on a patrol path (the patrol's spawn and
its waypoints, at least PATROL_STEP yards apart).

Zephras Isle (map 2991, WoW: Forever's own) has no CMaNGOS spawns: its mobs come from the quest database
(data/db/npcs.json: spawns, levels, rank, react per side), with the default DETECTION range, no wander, and the
height of the walk grid layer (data/graph/Zephras.hgt3) that the most graph nodes nearby stand on.
"""
import json
import math
import os
import sys

import numpy as np
from casc import Casc
from cmangos import table
from db2 import WDC5
from graphio import read_graph
from walkpack import read_grid

FACTION_TEMPLATE = 1361579
# player faction templates: Alliance, Horde (the last: WoW: Forever's Skyborne, High Order and Windshaper)
RACES = {1: (1, 3, 4, 115, 3629), 2: (2, 5, 6, 116, 3628)}
CONTINENTS = {0: "Azeroth", 1: "Kalimdor"}
DB_MAPS = {2991: "Zephras"}  # maps whose mobs come from data/db/npcs.json
ROOT = os.path.join(os.path.dirname(__file__), "..")
DETECTION = 20  # yards, a same-level mob's aggro radius when the data has none
WG_OFF, WG_CELL, WG_STEP, WG_PER = 17100.0, 64.0, 2.0, 32  # the walk grid: 2-yard points, 32 per 64-yard cell
PATROL_STEP = 15
NO_AGGRO, INVISIBLE, CIVILIAN = 0x2, 0x80, 0x10000  # ExtraFlags
NON_ATTACKABLE, NOT_SELECTABLE = 0x2, 0x2000000      # UnitFlags


def faction_templates():
    t = WDC5(Casc().read_fdid(FACTION_TEMPLATE))
    out = {}
    for rid, r in t.records:
        faction, _flags, group, _friend_group, enemy_group, enemies, friends = (t.field(r, i, rid) for i in range(7))
        out[rid] = dict(faction=faction, group=group, enemy_group=enemy_group, enemies=enemies, friends=friends)
    return out


def hostile(ft, mob, player):
    m, p = ft.get(mob), ft[player]
    if not m or mob == player:
        return False
    if p["faction"]:
        if p["faction"] in m["enemies"]:
            return True
        if p["faction"] in m["friends"]:
            return False
    return (m["enemy_group"] & p["group"]) != 0


def row(x, y, z, stats, wander, flags):
    return "%.1f %.1f %.1f %s %d %d" % (x, y, z, stats, min(wander, 63), flags)


def db_rows(mapid, name):
    """Hostile mobs of a map from the quest database's NPCs, heights from the walk grid."""
    with open(os.path.join(ROOT, "data", "db", "npcs.json")) as f:
        npcs = json.load(f)
    grid = read_grid(os.path.join(ROOT, "data", "graph", name + ".hgt3"))
    nodes, _ = read_graph(os.path.join(ROOT, "data", "graph", name + ".graph"))
    gx, gy, gz = nodes["x"].astype(float), nodes["y"].astype(float), nodes["z"].astype(float)

    def layers(hx, hy):
        i, j = round((hx + WG_OFF) / WG_STEP), round((hy + WG_OFF) / WG_STEP)
        c = grid.get(i // WG_PER + (j // WG_PER) * 1024)
        if c is None:
            return []
        n, h = c[0], c[1]
        idx = (j % WG_PER) * WG_PER + (i % WG_PER)
        start = int(n[:idx].sum())
        return [float(v) for v in h[start:start + int(n[idx])]]

    rows, no_ground = [], 0
    for rec in npcs.values():
        side = (1 if rec["react"].get("A") == -1 else 0) | (2 if rec["react"].get("H") == -1 else 0)
        if not side or not rec.get("minLevel") or rec["minLevel"] > 63:
            continue
        stats = f"{rec['minLevel']} {rec.get('maxLevel') or rec['minLevel']} {DETECTION}"
        flags = side | (4 if rec.get("rank") in (1, 2, 3) else 0)
        for s in rec.get("spawns", ()):
            if s[0] != mapid:
                continue
            hx, hy, z = s[1], s[2], s[3]  # HBD x = world Y
            if z is None:
                ls = layers(hx, hy)
                if not ls:
                    no_ground += 1
                    near = np.hypot(gx - hy, gy - hx) < 30
                    if not near.any():
                        continue
                    ls = [float(np.median(gz[near]))]
                near = np.hypot(gx - hy, gy - hx) < 30
                z = max(ls, key=lambda h: (int((near & (np.abs(gz - h) < 8)).sum()), -h))
            rows.append(row(hy, hx, z, stats, 0, flags))
    print(f"{name}: {no_ground} spawns off the walk grid")
    return rows


def main():
    out_dir = sys.argv[1]
    only = sys.argv[2:]
    for mapid, name in DB_MAPS.items():
        if not only or name in only:
            path = os.path.join(out_dir, name + ".mobs")
            rows = db_rows(mapid, name)
            with open(path, "w") as f:
                f.write("\n".join(rows) + "\n")
            print(f"{path}: {len(rows)} mobs")
    if only and not any(name in only for name in CONTINENTS.values()):
        return
    ft = faction_templates()
    tpl = {}
    for r in table("creature_template"):
        entry, name, minl, maxl, faction, unit_flags, extra = r[0], r[1], r[3], r[4], r[9], r[17], r[19]
        detection, rank, civilian = r[27], r[33], r[84]
        if extra & (NO_AGGRO | INVISIBLE | CIVILIAN) or civilian or unit_flags & (NON_ATTACKABLE | NOT_SELECTABLE) or not detection:
            continue
        side = sum(bit for bit, races in ((1, RACES[1]), (2, RACES[2])) if any(hostile(ft, faction, p) for p in races))
        if side:
            tpl[entry] = (minl, maxl, detection, side | (4 if rank in (1, 2, 3) else 0))
    alt = {}
    for guid, entry in table("creature_spawn_entry"):
        alt.setdefault(guid, entry)
    paths = {}
    for r in table("creature_movement"):
        paths.setdefault(("guid", r[0]), []).append((r[1], r[2], r[3], r[4]))
    for r in table("creature_movement_template"):
        if r[1] == 0:
            paths.setdefault(("entry", r[0]), []).append((r[2], r[3], r[4], r[5]))
    rows = {m: [] for m in CONTINENTS}
    patrols = 0
    for r in table("creature"):
        guid, entry, mapid, x, y, z, wander, movement = r[0], r[1] or alt.get(r[0]), r[2], r[4], r[5], r[6], r[10], r[11]
        t = tpl.get(entry)
        if mapid not in CONTINENTS or not t:
            continue
        minl, maxl, detection, flags = t
        stats = "%d %d %d" % (minl, maxl, min(detection, 63))
        path = movement == 2 and (paths.get(("guid", guid)) or paths.get(("entry", entry)))
        if path:
            patrols += 1
            last = (x, y)
            rows[mapid].append(row(x, y, z, stats, 0, flags | 8))
            for _, px, py, pz in sorted(path):
                if math.dist(last, (px, py)) >= PATROL_STEP:
                    rows[mapid].append(row(px, py, pz, stats, 0, flags | 8))
                    last = (px, py)
        else:
            rows[mapid].append(row(x, y, z, stats, round(wander) if movement == 1 else 0, flags))
    print("hostile creature templates: %d, patrols: %d" % (len(tpl), patrols))
    for mapid, name in CONTINENTS.items():
        if only and name not in only:
            continue
        path = os.path.join(out_dir, name + ".mobs")
        with open(path, "w") as f:
            f.write("\n".join(rows[mapid]) + "\n")
        print("%s: %d mobs and patrol points" % (path, len(rows[mapid])))


if __name__ == "__main__":
    main()
