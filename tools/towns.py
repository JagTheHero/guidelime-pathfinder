"""Enemy towns: where each side's guards and town NPCs stand, for routes that keep the other side out of them.

usage: towns.py <out.lua> [--check <Polestar Nav0.lua> <Polestar Nav1.lua>]

From the CMaNGOS classic database (tools/cmangos.py): every spawn on the Eastern Kingdoms and Kalimdor of a guard
(the template's guard flag, or a guard's name: "Southshore Guard", "Tarren Mill Deathguard", "Orgrimmar Grunt")
or of a town NPC (an innkeeper, a vendor, a trainer, a flight master, a banker, a stable master, an auctioneer)
that is hostile to one side only, by the client's FactionTemplate (data/client/factiontemplates.json, the rule
tools/mobs.py uses: enemy list, then friend list, then enemy group mask, against the side's player templates).
Spawns of one side within LINK yards of each other make one group; a group with a guard and a town NPC among at
least three spawns, or with at least POST guards, is a town (two or three guards by a road are not). Each town is a set of disks: GUARD yards round a guard, SERVICE round a town NPC
(disks inside another one left out); parts of one name within MERGE yards are one town. Named by the client's nearest AreaPOI (data/client/areapois.json: towns,
outposts) within NAME_REACH yards of its middle, else by the zone the quest database puts its NPCs in, else "an
enemy outpost".

Writes a Lua table in HereBeDragons world coordinates (x = world Y, y = world X), per instance:
  ns.TownsData = { [instance] = { { hostile = 1 | 2 (the side it is hostile to: 1 Alliance, 2 Horde), name,
                                    x, y, r (a circle round every disk), disks = { x, y, r, x, y, r, ... } }, ... } }

--check compares the towns with Polestar's hostile hubs (addon/Polestar_Nav/Nav/Nav<map>.lua, read as text, its
`hubs` tables; GPL-3.0-or-later): which of theirs no town of ours covers, and the other way round. Nothing of
theirs is written.
"""
import json
import math
import os
import re
import sys
from collections import Counter, defaultdict

sys.path.insert(0, os.path.dirname(__file__))
from cmangos import table

ROOT = os.path.join(os.path.dirname(__file__), "..")
CLIENT = os.path.join(ROOT, "data", "client")
DB = os.path.join(ROOT, "data", "db")
CONTINENTS = {0: "Eastern Kingdoms", 1: "Kalimdor"}
# player faction templates: Alliance, Horde (the last two: WoW: Forever's Skyborne)
RACES = {1: (1, 3, 4, 115, 3629), 2: (2, 5, 6, 116, 3628)}
GUARD_FLAG = 0x400  # ExtraFlags: CREATURE_EXTRA_FLAG_GUARD (set on few templates: the names say the rest)
GUARD_NAME = re.compile(r"\b(Guard|Guardsman|Grunt|Deathguard|Bluffwatcher|Sentinel|Protector|Watcher|Watchman|"
                        r"Mountaineer|Peacekeeper|Defender|Warden|Brave|Rifleman|Marine|Footman)\b")
NOT_GUARD = re.compile(r"\b(Captain|Commander|Lieutenant|Sergeant|Marshal|General|Patrol)\b")
# NpcFlags: vendor, flight master, trainer, innkeeper, banker, auctioneer, stable master, repair
SERVICE_FLAGS = 0x4 | 0x8 | 0x10 | 0x80 | 0x100 | 0x1000 | 0x2000 | 0x4000
INVISIBLE, CIVILIAN = 0x80, 0x10000  # ExtraFlags
LINK = 60         # yards: spawns this close are one town
GUARD, SERVICE = 40, 25  # yards round a guard (they see an enemy from about there) and a town NPC
NAME_REACH = 400  # yards from a town's middle to the AreaPOI it is named by
POST = 5          # guards that make a town without a town NPC
MERGE = 150       # yards between the disks of two parts of one town (same name)


def faction_templates():
    with open(os.path.join(CLIENT, "factiontemplates.json")) as f:
        return {int(k): v for k, v in json.load(f).items()}


def hostile(ft, mob, player):
    m, p = ft.get(mob), ft[player]
    if not m or mob == player:
        return False
    if p["faction"]:
        if p["faction"] in m["enemies"]:
            return True
        if p["faction"] in m["friends"]:
            return False
    return (m["enemyGroup"] & p["group"]) != 0


def templates(ft):
    """[entry] = (hostile side, is a guard) for the guards and town NPCs of one side."""
    out = {}
    for r in table("creature_template"):
        entry, name, faction, npcflags, extra, civilian = r[0], r[1], r[9], r[16], r[19], r[84]
        if extra & INVISIBLE:
            continue
        guard = bool(extra & GUARD_FLAG or GUARD_NAME.search(name)) and not NOT_GUARD.search(name) and not civilian
        if not guard and not npcflags & SERVICE_FLAGS:
            continue
        side = sum(bit for bit, races in RACES.items() if any(hostile(ft, faction, p) for p in races))
        if side in (1, 2):
            out[entry] = (side, guard)
    return out


def spawns(tpl):
    alt = {}
    for guid, entry in table("creature_spawn_entry"):
        alt.setdefault(guid, entry)
    out = []
    for r in table("creature"):
        entry, mapid = r[1] or alt.get(r[0]), r[2]
        t = tpl.get(entry)
        if mapid in CONTINENTS and t:
            out.append((mapid, t[0], r[5], r[4], t[1], entry))  # HBD x = world Y, y = world X
    return out


def groups(points):
    """Single-link groups of points (x, y) within LINK yards, through a grid."""
    parent = list(range(len(points)))

    def find(i):
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i

    cells = defaultdict(list)
    for i, p in enumerate(points):
        cells[(int(p[0] // LINK), int(p[1] // LINK))].append(i)
    for (cx, cy), members in cells.items():
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for j in cells.get((cx + dx, cy + dy), ()):
                    for i in members:
                        if i < j and math.dist(points[i][:2], points[j][:2]) <= LINK:
                            parent[find(i)] = find(j)
    out = defaultdict(list)
    for i in range(len(points)):
        out[find(i)].append(points[i])
    return list(out.values())


def disks(members):
    """A disk per spawn, guards first; one inside a kept disk is left out."""
    cand = sorted(((p[0], p[1], GUARD if p[2] else SERVICE) for p in members), key=lambda d: -d[2])
    kept = []
    for x, y, r in cand:
        if not any(math.hypot(x - k[0], y - k[1]) + r <= k[2] + 8 for k in kept):
            kept.append((x, y, r))
    return kept


def names_by_spot():
    with open(os.path.join(CLIENT, "areapois.json")) as f:
        pois = json.load(f)
    return [(p["spot"][0], p["spot"][1], p["spot"][2], p["name"]) for p in pois.values() if p.get("name")]


def zone_names():
    """The quest database's zone name for each NPC entry it knows."""
    with open(os.path.join(DB, "zones.json")) as f:
        zones = json.load(f)
    with open(os.path.join(DB, "npcs.json")) as f:
        npcs = json.load(f)
    zname = {int(k): v.get("name") for k, v in zones.items()}
    return {int(k): zname.get(v.get("zone")) for k, v in npcs.items() if zname.get(v.get("zone"))}


def merged(towns):
    """Towns of one side and name whose disks come within MERGE yards of each other are one town (a city's quarters,
    a camp's two gates): a route that starts in one part is exempt in all of them."""
    out = []
    for t in towns:
        hit = [o for o in out if o["hostile"] == t["hostile"] and o["name"] == t["name"] and any(
            math.hypot(a[0] - b[0], a[1] - b[1]) <= MERGE for a in o["disks"] for b in t["disks"])]
        for o in hit:
            out.remove(o)
            n = t["n"] + o["n"]
            t = dict(t, x=(t["x"] * t["n"] + o["x"] * o["n"]) / n, y=(t["y"] * t["n"] + o["y"] * o["n"]) / n,
                     disks=t["disks"] + o["disks"], n=n, guards=t["guards"] + o["guards"])
        if hit:
            t["r"] = max(math.hypot(d[0] - t["x"], d[1] - t["y"]) + d[2] for d in t["disks"])
        out.append(t)
    return out


def build():
    ft = faction_templates()
    tpl = templates(ft)
    pts = spawns(tpl)
    pois = names_by_spot()
    zone_of = zone_names()
    towns = defaultdict(list)
    for mapid in CONTINENTS:
        for side in (1, 2):
            members = [(p[2], p[3], p[4], p[5]) for p in pts if p[0] == mapid and p[1] == side]
            for g in groups(members):
                nguard = sum(1 for p in g if p[2])
                if nguard < POST and not (nguard >= 1 and len(g) > nguard and len(g) >= 3):
                    continue
                ds = disks(g)
                mx = sum(p[0] for p in g) / len(g)
                my = sum(p[1] for p in g) / len(g)
                r = max(math.hypot(d[0] - mx, d[1] - my) + d[2] for d in ds)
                near = [(math.hypot(px - mx, py - my), n) for (m, px, py, n) in pois if m == mapid]
                d, name = min(near) if near else (math.inf, None)
                if d > max(NAME_REACH, r):
                    zones = Counter(zone_of[p[3]] for p in g if p[3] in zone_of)
                    name = zones.most_common(1)[0][0] if zones else None
                towns[mapid].append(dict(hostile=side, name=name or "an enemy outpost", x=mx, y=my, r=r, disks=ds, n=len(g), guards=nguard))
        towns[mapid] = merged(towns[mapid])
        towns[mapid].sort(key=lambda t: (t["hostile"], t["name"], t["x"]))
    return towns


def lua(towns):
    out = ["-- Generated by tools/towns.py from the CMaNGOS classic database (GPL-3.0) and the client's FactionTemplate",
           "-- and AreaPOI tables. Do not edit: run `python3 tools/towns.py addon/Guidelime_Pathfinder/Nav/TownsData.lua`.",
           "-- Each side's towns, where the other side's walks cost more (Nav/Towns.lua): hostile = the side a town's",
           "-- guards attack (1 Alliance, 2 Horde); x, y, r a circle round all its disks; disks = { x, y, r, ... }.",
           "local _, ns = ...", "", "ns.TownsData = {"]
    for mapid in sorted(towns):
        out.append("\t[%d] = {" % mapid)
        for t in towns[mapid]:
            flat = ", ".join("%.0f, %.0f, %d" % d for d in t["disks"])
            out.append('\t\t{ hostile = %d, name = %s, x = %.0f, y = %.0f, r = %.0f, disks = { %s } },'
                       % (t["hostile"], json.dumps(t["name"], ensure_ascii=False), t["x"], t["y"], t["r"], flat))
        out.append("\t},")
    out.append("}")
    return "\n".join(out) + "\n"


def polestar_hubs(path):
    """Polestar's hubs from its Nav<map>.lua, as text: (side, name, [(x, y, r) in HBD]); theirs are world x, y."""
    hubs = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            m = re.match(r'\s*\{ id = "[^"]*", side = "(\w+)", name = "([^"]*)", areaId = \d+, disks = \{(.*)\} \},\s*$', line)
            if m:
                ds = [(float(y), float(x), float(r)) for x, y, r in re.findall(r"\{ (-?[\d.]+), (-?[\d.]+), (-?[\d.]+) \}", m.group(3))]
                hubs.append((2 if m.group(1) == "Alliance" else 1, m.group(2), ds))  # an Alliance hub is hostile to the Horde
    return hubs


def covered(x, y, town):
    return any(math.hypot(x - dx, y - dy) <= r for dx, dy, r in town["disks"])


def check(towns, paths):
    for mapid, path in zip(sorted(CONTINENTS), paths):
        hubs = polestar_hubs(path)
        ours = towns[mapid]
        missed = [h for h in hubs if not any(t["hostile"] == h[0] and any(covered(x, y, t) for x, y, _ in h[2]) for t in ours)]
        extra = [t for t in ours if not any(h[0] == t["hostile"] and any(covered(x, y, t) for x, y, _ in h[2]) for h in hubs)]
        print("%s: %d towns of ours, %d hubs of Polestar's; theirs no town of ours covers: %d, ours none of theirs touches: %d"
              % (CONTINENTS[mapid], len(ours), len(hubs), len(missed), len(extra)))
        for h in missed:
            print("   theirs only: %s (%s)" % (h[1], "hostile to the Alliance" if h[0] == 1 else "hostile to the Horde"))
        for t in extra:
            print("   ours only: %s (%d spawns, %d guards)" % (t["name"], t["n"], t["guards"]))


def main():
    out = sys.argv[1]
    towns = build()
    for mapid, ts in sorted(towns.items()):
        for side in (1, 2):
            n = sum(1 for t in ts if t["hostile"] == side)
            print("%s: %d towns hostile to the %s" % (CONTINENTS[mapid], n, "Alliance" if side == 1 else "Horde"))
    text = lua(towns)
    with open(out, "w") as f:
        f.write(text)
    print("%s: %.1f KB" % (out, len(text.encode()) / 1024))
    if "--check" in sys.argv:
        i = sys.argv.index("--check")
        check(towns, sys.argv[i + 1:i + 3])


if __name__ == "__main__":
    main()
