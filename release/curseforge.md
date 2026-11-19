# CurseForge upload: Guidelime Pathfinder

## Project form

- Game: World of Warcraft
- Name: Guidelime Pathfinder
- Summary: Walks you to Guidelime's current step along real walkable paths, flights and boats.
- Categories: Map & Minimap (main), Quests & Leveling
- License: GNU General Public License version 3 (GPLv3)
- Description: everything under "Description" below (Markdown)
- Logo: `release/logo-draft.png` (1024x1024)
- Gallery: 2-3 in-game screenshots of the marker, the ground dots and the map trail

## File upload

- File: `dist/Guidelime_Pathfinder-0.8.0.zip` (made by `tools/package.sh`): four add-on folders, the add-on and its
  path data for the Eastern Kingdoms, Kalimdor and Zephras Isle (load-on-demand add-ons it loads itself)
- Display name: Guidelime Pathfinder 0.8.0
- Release type: Beta
- Game version: Forever (1.60.1; the TOC says `## Interface: 16001`)
- Changelog: the 0.8.0 section of `addon/Guidelime_Pathfinder/CHANGELOG.md`
- Related projects (both **Required Dependency**):
  - Guidelime: https://www.curseforge.com/wow/addons/guidelime
  - Questie: https://www.curseforge.com/wow/addons/questie

## Description

**Guidelime Pathfinder** walks you to [Guidelime](https://www.curseforge.com/wow/addons/guidelime)'s current step
along real walkable paths, not a straight line through the mountain in the way.

### What it does

- **Real paths.** Routes go around cliffs, through city gates and down the right ramp, worked out from the
  world's own ground in the Eastern Kingdoms, Kalimdor and Zephras Isle. When you cut a corner or wander off,
  it leads you back onto the way you were on unless a new one is clearly shorter.
- **Waypoint marker.** The game's own in-world waypoint marker moves from corner to corner along the path, with
  the path drawn on the world map and the minimap. Experimental: dots on the ground ahead of you.
- **Floors and tunnels.** Ironforge's halls under the mountain, bridges over rivers, buildings with upper
  floors: the route stays on the level you are on, and only moves to another once it is sure (`/gpath floor`
  tells it where it cannot know). No routes up slopes the game won't let you climb, or under lava and deep water.
- **Route styles.** `/gpath style fastest`, `balanced` (the default: the road where it costs little) or `roads`.
- **Long straight runs.** Where the shortest walk runs straight, so does the route: few, long legs you can
  line up with and run.
- **Around mob camps.** Hostile mobs near your level count like a traffic jam: the route skirts their aggro
  range when the way around is not much longer.
- **Flights, boats and more.** Takes the flight paths you have found (it learns them when you open a flight
  master's map, and highlights where to fly on it), boats, zeppelins, Thunder Bluff's lifts, the Deeprun Tram
  and the Teldrassil portal, and tells you what to do at each stop: when the next boat leaves, where a class
  teleport saves time, and a way round the other faction's towns.
- **Forever's own quests.** When Guidelime's step has no map position, it heads for
  [Questie](https://www.curseforge.com/wow/addons/questie)'s nearest map icon for the quest the step names
  (keep Guidelime's window open).
- **Nearest bank, inn or vendor.** `/gpath go bank` heads for the bank you can reach quickest, counting flights
  and boats, then goes back to your Guidelime step once you get there. Also `ah`, `inn`, `mail`, `repair`,
  `flight`, `trainer`, `food`, `drink`, `ammo`, `reagents`, profession trainers like `mining`, and
  everything else in Questie's town services list.
- **Dungeons.** `/gpath go deadmines` (any dungeon or battleground, Forever's own too, like the Ruins of Lordaeron)
  heads for its entrance, on the right floor.
- **Your own map pins.** Ctrl-click the world map to drop a pin, and the route takes you there.
- **Corpse runs.** While dead it heads for your corpse.

### Needs

- WoW: Forever
- [Guidelime](https://www.curseforge.com/wow/addons/guidelime) and a guide for it
- [Questie](https://www.curseforge.com/wow/addons/questie)

### Commands

| Command | What it does |
| --- | --- |
| `/gpath` | turn it on or off |
| `/gpath go bank` | head for the nearest bank (or `ah`, `inn`, `mail`, `repair`, `trainer`, ...); `/gpath go` alone stops |
| `/gpath go deadmines` | head for a dungeon's or battleground's entrance |
| `/gpath marker`, `dots`, `minimap`, `worldmap` | turn one part on or off |
| `/gpath status` | what it is doing and why |
| `/gpath reroute` | work the route out again (`/gpath replan` too) |
| `/gpath style roads` | the route style: `fastest`, `balanced` or `roads` |
| `/gpath floor` | say which floor you are on where it cannot tell (a cave of several levels) |
| `/gpath beacon` | the beacon over the next corner on or off |
| `/gpath debug` | debug messages, and the ground dot tuning commands in `/gpath help` |

### Good to know

- This is a beta. Paths exist for the Eastern Kingdoms, Kalimdor and Zephras Isle; anywhere else the marker
  points straight at the step.
- After updating from 0.7, restart the game (there are new files); your settings and flight paths carry over.
- Don't run it together with Waywise: both move the same map pin.
- Boat and zeppelin times are estimates, and a ship that has just left means a wait.
- It never changes Guidelime or Questie; it only reads where they point.
- Found a spot where the route goes wrong? Note the zone, where you stood and where it tried to send you, and
  post it in the comments.
