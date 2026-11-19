# Credits and data sources

Guidelime Pathfinder is by Jag, licensed GPL-3.0-or-later (see `LICENSE.txt`). Since 0.8 its navigation (`Init.lua`,
`Compat.lua`, `Nav/`) is the same as Waywise's, by the same author. What is built into its data files comes from the
sources below, each with what was taken and the terms it comes under.

Some of that data is offered under the GPL **version 3** (not "or later"), so the add-on as a whole, with that data
inside it, can only be passed on under GPL-3.0. The code stays GPL-3.0-or-later on its own.

## Path data (`Guidelime_Pathfinder_Azeroth`, `_Kalimdor`, `_Zephras`)

Computed by `tools/` from the game's own geometry: the collision shapes of every map tile's terrain, buildings and
objects go through a Recast/Detour navigation mesh, which becomes a sparse walkable graph, a 2-yard walk grid of
ground heights and the steep ground beside it. Only that derived graph is shipped: points, heights, edges and tags
(indoors, deep water, road), plus flight paths, boats, lifts, the tram and portals from the client's tables. No
geometry, model or texture of the game is included. Tools used at build time, not shipped: Recast & Detour (zlib
licence), CascLib (MIT licence).

- **Mobs and NPC heights**: CMaNGOS classic-db (https://github.com/cmangos/classic-db), dump `ClassicDB_1_12_1_z2815`,
  GPL version 3 (its `LICENSE.md`; treated as GPL-3.0-only): hostile mobs (levels, aggro range, patrols) that routes
  go around, and where quest givers and town NPCs stand.
- **Roads**: which ground is road comes from the terrain's own texture layers in the client. The rule for telling
  road textures and two textures checked by hand are Polestar's (https://github.com/fitzforge/polestar,
  `data/road-textures.json`, `docs/forge/nav.md`; GPL-3.0); `tools/roads.py` adapts its
  `rust/crates/forge-navbuild/src/roads.rs` (GPL-3.0). The route styles' cost multipliers are Polestar's
  `addon/Polestar_Nav/Routing/Costs.lua` (GPL-3.0), refitted to this add-on's costs.

## Town services and dungeon entrances (`Services.lua`)

From Waywise's quest database, which is built from:

- **QuestieDB and Questie** (https://github.com/Questie/Questie): NPC and object spawns, the town services lists,
  dungeon entrances. Terms, from QuestieDB's own `LICENSE.md` (2026-11-10): the Questie team "is alright with others
  forking the repository or copying code from it under the GPLv3 terms", but cannot promise that every historic
  contributor is; content not covered "should be considered all rights reserved". So: GPL-3.0, with that reservation.
- **CMaNGOS classic-db** (above): exact spawn positions and heights.
- **Polestar's corrections** (`forever-db`, https://github.com/fitzforge/polestar, commit 19bd636, `corrections/*.json`,
  CC BY 4.0, https://creativecommons.org/licenses/by/4.0/; many checked by Polestar against EG Link output for World
  of Warcraft: Forever, data from Efficient Games, https://efficient.games, CC BY 4.0): where some NPCs and objects
  stand. Changed: taken only where the game backs them, and turned into world positions.
- **The game client**: map coordinates (UiMapAssignment), flight paths (TaxiNodes). World of Warcraft is (c)
  Blizzard Entertainment.

At run time the add-on also reads Questie (its town services by name, its map icons and its database for
Guidelime's steps) and Guidelime (its current step); nothing of them is shipped.

## Trips (`Nav/TownsData.lua`, `Nav/Transit*.lua`, `Nav/Trip.lua`)

- **Enemy towns** (`Nav/TownsData.lua`, written by `tools/towns.py`): a grouping of the guards and town NPCs of
  CMaNGOS classic-db (above), judged hostile by the client's FactionTemplate and named by its AreaPOI table. The idea
  (towns as disks round guards and service NPCs, priced 20 times for the other side) is Polestar's (GPL-3.0); its
  towns were only used to cross-check; nothing of them is shipped.
- **Boat and zeppelin departures** (`Nav/Transit.lua`, `Nav/TransitData.lua`): ported from Shortest Path Forever by
  Cillian Berragan (https://github.com/cjber/shortest-path-forever, GPL-3.0-or-later; Copyright (C) 2026 Cillian
  Berragan): its timetable arithmetic, sightings and ride observer, and its generated timetable (`Data/Routes.lua`,
  converted by `tools/transit.py`; its sources: the client's TaxiPathNode table, the CMaNGOS transport model and
  classic-db's periods).
- **Class teleports' landings** (`Nav/Trip.lua`): from Shortest Path Forever's `Data/Teleports.lua` (as above). The
  rule for when a teleport pays is Polestar's (`addon/Polestar/Nav/Travel.lua`, GPL-3.0), written anew.

## Art (`Media/`)

`dot.tga` and `pip.tga` are procedural. `marker-beacon.tga` and `pin-next.tga` come from Waywise's art kit: made with
an image model from prompts kept in Waywise's repository, then cut and packed by its scripts. No file was copied from
another add-on or from the game.

## Trademarks

World of Warcraft and Blizzard Entertainment are trademarks of Blizzard Entertainment. Guidelime and Questie are
their authors' projects; this add-on only works alongside them.
