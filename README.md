# Guidelime Pathfinder

A WoW: Forever add-on that walks you to [Guidelime](https://www.curseforge.com/wow/addons/guidelime)'s current
step along real walkable paths instead of a straight line: the game's waypoint marker moves from corner to corner,
the route is drawn on the world map and minimap and (experimental) as dots on the ground. Routes run in long
straight legs where the ground allows and go around mob camps near your level. It takes the flight
paths you have found, boats, zeppelins, lifts, the Deeprun Tram and the Teldrassil portal, falls back to
[Questie](https://www.curseforge.com/wow/addons/questie)'s map icons for Forever's own quests, and
`/gpath go bank` heads for the nearest bank, inn, vendor or trainer (`/gpath go deadmines`: a dungeon's entrance).
A map pin you place is a goal too. Since 0.8 the navigation is the same as in Waywise, by the same author (copied here
by its `tools/backport_pathfinder.py`); this add-on's own part is `Guidelime.lua`: Guidelime's step as the goal. See
[addon/Guidelime_Pathfinder/CHANGELOG.md](addon/Guidelime_Pathfinder/CHANGELOG.md) for everything it does.

Needs Guidelime and Questie. Paths exist for the Eastern Kingdoms, Kalimdor and Zephras Isle.

## Install

Copy the four folders in `addon/` (`Guidelime_Pathfinder` and its three path data add-ons,
`Guidelime_Pathfinder_Azeroth`, `Guidelime_Pathfinder_Kalimdor` and `Guidelime_Pathfinder_Zephras`) into `World of Warcraft/_forever_/Interface/AddOns/`,
or run `tools/install.sh` (set the path in it to your install first), then restart the game (a `/reload` is enough
for later updates that add no files). `/gpath help` lists the
commands.

## Layout

- `addon/Guidelime_Pathfinder/`: the add-on. `Guidelime.lua` makes Guidelime's step (or Questie's map icons for it)
  the goal; `Init.lua`, `Compat.lua` and `Nav/` are the navigation (routes, floors, trips, the marker, the dots and
  the trails); `Services.lua` lists the town services and dungeon entrances (generated). The path data
  (`addon/Guidelime_Pathfinder_Azeroth`, `_Kalimdor`, `_Zephras`: files `<Map>_1.lua` ... of at most 20 MB each,
  generated, below) are load-on-demand add-ons the main one loads when you are on that continent or heading there.
- `tools/`: the data pipeline (Python and C++) and route/navmesh debug renders (`check_*.py`).
- `tests/`: the add-on run against a mock WoW API, on the real path data.
- `release/`: the CurseForge page text; `tools/package.sh` makes the upload zip in `dist/`.

## Tests

Build Lua 5.1 (below), then:

```sh
for t in guidelime addon graph ground churn; do ext/lua51/lua51 tests/test_$t.lua addon/Guidelime_Pathfinder; done
```

`test_guidelime.lua` is this add-on's own (Guidelime's arrow and window, Questie's icons and services); the others
are the navigation's, copied from Waywise with it. `test_churn.lua` walks five routes cutting corners and drifting
off the line and counts how often the route goes another way.

## Rebuilding the path data

The paths come from the game's own collision geometry: every map tile's terrain, buildings and doodads go
through a Recast/Detour navmesh, which becomes a sparse walkable graph plus a 2-yard walk grid (every walkable
layer's ground height, snapped to the collision surfaces, and where it ends) and a steep grid (the ground beside it
too steep to walk), packed into the Lua data files. You need Linux, a WoW: Forever install, `cmake`, `ninja`, `g++`, and Python 3 with
`numpy` and `Pillow` (`scipy` for `tools/probe_fit.py`). The full extract is about 5 GB.

1. Dependencies, in `ext/`:

   ```sh
   git clone https://github.com/ladislav-zezula/CascLib.git ext/CascLib                 # tested at 6b889ec
   git clone https://github.com/recastnavigation/recastnavigation.git ext/recastnavigation  # tested at 9f4ce64
   git clone --branch v5.1 https://github.com/lua/lua.git ext/lua51
   mkdir -p ext/cmangos && curl -L -o ext/cmangos/ClassicDB_1_12_1_z2815.sql.gz \
     https://raw.githubusercontent.com/cmangos/classic-db/master/Full_DB/ClassicDB_1_12_1_z2815.sql.gz
   ```

2. Build them and `navbuild`:

   ```sh
   mkdir -p build && cd build
   cmake -S ../ext/CascLib -B casclib -G Ninja -DCMAKE_BUILD_TYPE=Release -DCASC_BUILD_SHARED_LIB=ON \
     -DCASC_BUILD_STATIC_LIB=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 && ninja -C casclib
   cmake -S ../ext/recastnavigation -B recast -G Ninja -DCMAKE_BUILD_TYPE=Release -DRECASTNAVIGATION_DEMO=OFF \
     -DRECASTNAVIGATION_TESTS=OFF -DRECASTNAVIGATION_EXAMPLES=OFF -DRECASTNAVIGATION_DT_POLYREF64=ON \
     -DCMAKE_POSITION_INDEPENDENT_CODE=ON && ninja -C recast
   R=../ext/recastnavigation
   g++ -O2 -std=c++17 -DDT_POLYREF64 -include functional -include array -I$R/Recast/Include -I$R/Detour/Include \
     ../tools/navbuild.cpp recast/Detour/libDetour.a recast/Recast/libRecast.a -lpthread -o navbuild
   cd ../ext/lua51 && gcc -O2 -DLUA_USE_POSIX -o lua51 $(ls *.c | grep -v -E '^(luac|print)\.c$') -lm
   ```

3. Set `WOW_DIR` in `tools/casc.py` to your World of Warcraft folder, then run the pipeline from the repo root
   (`Azeroth` is instance 0, `Kalimdor` 1, `Zephras` 2991):

   ```sh
   python3 tools/extract.py 8                       # collision geometry -> data/geo (8 workers)
   tools/build_tiles.sh 12                          # navmesh tiles -> data/nav
   mkdir -p data/graph build/wg5
   python3 tools/pois.py data/graph                 # where quest givers, quest objects and services stand
   python3 tools/mobs.py data/graph                 # hostile mobs: levels, aggro ranges, patrols
   python3 tools/roads.py data/graph 8              # the road layer, from the ground's textures
   python3 tools/links.py data/graph/links.json     # flight paths, boats, zeppelins, lifts, tram, portal
   for m in Azeroth Kalimdor Zephras; do
     build/navbuild walkgrid data/nav/$m build/wg5/$m.raw.hgt5 12 data/geo/$m
     build/navbuild clear data/nav/$m build/wg5/$m.raw.hgt5 build/wg5/$m.hgt5 12
     build/navbuild graph data/nav/$m data/graph/$m.graph 12 data/graph/$m.pois data/geo/$m
   done
   python3 tools/pack.py data/graph/Azeroth.graph 0 Azeroth addon/Guidelime_Pathfinder_Azeroth/Azeroth \
     --walk build/wg5/Azeroth.hgt5 --links data/graph/links.json --mobs data/graph/Azeroth.mobs \
     --roads data/graph/Azeroth.roads.npz          # and the same for Kalimdor (1) and Zephras (2991)
   python3 tools/towns.py addon/Guidelime_Pathfinder/Nav/TownsData.lua     # the other side's towns (CMaNGOS)
   python3 tools/transit.py <Shortest Path Forever's Data/Routes.lua> addon/Guidelime_Pathfinder/Nav/TransitData.lua
   ```

   `tools/build_tiles.sh` runs `navbuild` in a memory-capped systemd scope (16 GB); drop the `systemd-run`
   prefix if you have no user systemd. `tools/pois.py` reads the installed QuestieDB add-on and the CMaNGOS
   database: routes end on a graph node where a player can stand to talk to an NPC, on the level it stands on (a
   pier's deck, not the sea beside it) and in front of its counter. `tools/mobs.py` still reads the older
   `<map>.hgt3` walk grid; until it is moved to the `.hgt5`, keep the `.mobs` files of an earlier build.
   `Services.lua` and these tools come from Waywise (its quest database is not part of this repository).

## Checking the ground dots

The world's ground and how a player walks on it are both known, so the dots can be checked on simulated walks:
`tools/simroutes.py` picks routes (random ones, half of them indoors or on stacked floors, plus fixed ones such as
Ironforge's Great Forge down to the Hall of Thanes), `tools/simdots.lua` walks them through the add-on's own code
with a player that walks on the collision surfaces like a real one (`navbuild geoserve`: not through walls, not up
slopes too steep, not off big drops; on the route line, or a few yards beside it) and writes the player's true and
tracked heights and every dot, `navbuild simtruth` walks the dots' lines on the collision surfaces, and
`tools/simreport.py` says how far off the add-on is:

```sh
python3 tools/simroutes.py build/routes.txt 100
awk '$1 == 0' build/routes.txt > build/routes_0.txt                                                   # one map at a time
ext/lua51/lua51 tools/simdots.lua addon/Guidelime_Pathfinder build/routes_0.txt build/sim.tsv data/geo/Azeroth  # add 6: 6 yd beside
build/navbuild simtruth data/geo/Azeroth build/sim.tsv 12 build/truth.tsv
python3 tools/simreport.py build/sim.tsv build/truth.tsv 20 data/graph/Azeroth.hgt3
```

`tools/render_walk.py` draws the walk grid around a route from above.

## License

Copyright (c) 2026 JagTheHero. GNU General Public License version 3 or later, see [LICENSE](LICENSE). The path
and height data is computed from World of Warcraft's map geometry. NPC heights and the hostile mobs (levels,
aggro ranges, patrols) come from the [CMaNGOS classic database](https://github.com/cmangos/classic-db) (GPL-3.0),
whose game content is shared for non-commercial use. World of Warcraft is a trademark of Blizzard
Entertainment, Inc. Not made or endorsed by Blizzard, or by the authors of Guidelime, Questie or CMaNGOS.
