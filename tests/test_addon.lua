-- Runs Guidelime Pathfinder against the mock API. Usage: lua51 tests/test_addon.lua <addon dir>
local print = function(...) io.write(table.concat({...}, " "), "\n") end
package.path = arg[0]:gsub("[^/]+$", "") .. "?.lua;" .. package.path
local M = require("mock_wow")
M.only = { Nav = true } -- navigation alone: Init.lua and Nav/
local dir = arg[1]
local fails = 0
local function check(cond, msg)
	if cond then print("ok   " .. msg) else fails = fails + 1; print("FAIL " .. msg) end
end

local ns = M.LoadAddon(dir, "Guidelime_Pathfinder")
-- a goal with one spot (what the guide sets for a step)
local function setGoal(x, y, instance)
	local g = { spots = { { instance, x, y } }, label = "test goal" }
	ns.Nav.SetGoal(g)
	return g
end
local messages = {}
for _, m in ipairs({ "WW_READY", "WW_GOAL_CHANGED", "WW_ROUTE_CHANGED", "WW_POSITION", "WW_ERROR" }) do
	ns.On(m, function(name) messages[name] = (messages[name] or 0) + 1 end)
end
-- a target 300 yards north and 40 west of the player
setGoal(40, 300, 1)
-- the world's ground is the packed height map (tests/test_ground.lua checks it against the build's heights)
M.ground = function(x, y)
	local z, guess = ns.Graph.GroundZ(M.instance, x, y, M.pz, 1)
	return z or guess
end
-- and the game's camera runs into it
M.cameraGround = function(x, y, reach) return (ns.Graph.GroundZ(M.instance, x, y, M.pz, reach)) end
M.Fire("ADDON_LOADED", "Guidelime_Pathfinder")
-- (first with the game's own marker shown, on the route's corners; the hidden anchor and the beacon further down)
ns.db.gameMarker = true
M.Fire("PLAYER_LOGIN")
for _ = 1, 5 do M.Step(0.05) end

	-- the data add-ons: a failed load is said once and tried again later, none in combat, each load recorded
	do
		M.loadFail.Guidelime_Pathfinder_Zephras = "DISABLED"
		local G, n0 = ns.Graph, #M.prints
		local calls = M.loadCalls
		local has1, has2 = G.Has(2991), G.HasGround(2991)
		local saidLoad = 0
		for i = n0 + 1, #M.prints do if M.prints[i]:find("Guidelime_Pathfinder_Zephras", 1, true) and M.prints[i]:find("disabled", 1, true) then saidLoad = saidLoad + 1 end end
		local info = G.LoadInfo()[2991]
		check(not has1 and not has2 and saidLoad == 1 and M.loadCalls == calls + 1 and info.failed and info.reason == "DISABLED",
			"a disabled data add-on: said once, not asked for again at once")
		M.loadFail.Guidelime_Pathfinder_Zephras = nil
		M.now = M.now + 30
		M.lockdown = true
		check(not G.Preload(2991) and info.queued and M.loadCalls == calls + 1, "in combat no data loads: it waits")
		M.lockdown = false
		M.Fire("PLAYER_REGEN_ENABLED")
		check(info.loaded and not info.failed and info.ms and info.kb > 100 and ns.db.loads.Guidelime_Pathfinder_Zephras and ns.db.loads.Guidelime_Pathfinder_Zephras.tries == 2,
			string.format("after the fight it loads (enabled meanwhile): %.0f ms, %.1f MB, recorded in GuidelimePathfinderDB.loads", info.ms or -1, (info.kb or 0) / 1024))
		check(not G.LoadInfo()[0] or G.LoadInfo()[0].loaded, "a continent not asked for yet is not loaded (or is, behind the loading screen)")
	end


check(GuidelimePathfinder == ns and ns.db == GuidelimePathfinderDB and ns.chardb == GuidelimePathfinderCharDB and ns.db.enabled == true, "namespace and saved variables (with defaults)")
check(messages.WW_READY == 1 and messages.WW_GOAL_CHANGED == 1 and (messages.WW_ROUTE_CHANGED or 0) >= 1,
	"WW_READY once, WW_GOAL_CHANGED and WW_ROUTE_CHANGED on the bus")
-- (the target is on a mountain top, a walkable piece of its own: no walk, flight or ride gets there)
local p0 = ns.Nav.path
check(p0 ~= nil and p0.n == 2 and p0.fallback and not p0.graph and ns.Nav.Route() == p0,
	"a goal no walk reaches: a straight line, flagged as a fallback (Nav.Route().fallback)")
check(not M.waypoint and next(M.pins.mini) == nil and next(M.pins.map) == nil, "  nothing drawn for it: no waypoint, no trail on the map or minimap")
local island = ns.Graph.Piece(1, 40, 300)
check(island and island > 0 and p0 and p0.why and p0.why:find("trip planner", 1, true) and p0.why:find("goal 40.0, 300.0 piece " .. island, 1, true)
	and p0.why:find("floors tried", 1, true) and messages.WW_ERROR == 1, "  WW_ERROR once with the reason: " .. tostring(p0 and p0.why))
for _ = 1, 5 do M.Step(0.1) end
check(messages.WW_ERROR == 1, "  and not again while the goal stays")
-- (a goal with no path node near it, the nearest ones on islands like that: known at once, not after a search of
-- the whole continent the player is on)
setGoal(-150, 300, 1)
for _ = 1, 4 do M.Step(0.05) end
local p1 = ns.Nav.path
check(ns.Graph.Piece(1, -150, 300) == nil and p1 ~= nil and p1.n == 2 and p1.fallback and not ns.Nav.planning and p1.why and p1.why:find("route search", 1, true)
	and messages.WW_ERROR == 2, "a goal far from every path node, none of them reachable: the fallback within 0.2 s: " .. tostring(p1 and p1.why))
-- the camera from here on: no path data on instance 5, where a straight line is the way; a flat plane to draw on
ns.Dots.flat = true
M.instance, M.pz = 5, 0
setGoal(-150, 300, 5)
for _ = 1, 3 do M.Step(0.1) end
check(ns.Nav.path ~= nil and ns.Nav.path.n == 2 and not ns.Nav.path.fallback and ns.Nav.Route() == ns.Nav.path, "with no path data: a straight-line path to the goal")
local wx, wy = M.WaypointWorld()
check(wx and math.abs(wx + 150) < 1 and math.abs(wy - 300) < 1, "waypoint placed on the target")
check(M.superTracking, "waypoint is super-tracked")

-- ground dots: the solved camera must reproduce the true camera's projection
local function dotError()
	ns.Dots.record = {}
	M.Step(1 / 60)
	local worst, count = 0, 0
	for _, r in ipairs(ns.Dots.record) do
		local tx, ty = M.TrueProject(r[1], r[2], r[3])
		if tx then
			count = count + 1
			worst = math.max(worst, math.sqrt((tx - r[4]) ^ 2 + (ty - r[5]) ^ 2))
		end
	end
	ns.Dots.record = nil
	return worst, count
end

M.trueYaw, M.truePitch, M.facing = 0.1, 0.45, 0.4
local worst, count = 0, 0
for _ = 1, 10 do worst, count = dotError() end
check(count > 5, "dots drawn (" .. count .. ")")
check(worst < 1.5, string.format("dots match the true projection with the right fov (worst %.2f px)", worst))

-- the field of view follows the cameraFov CVar
M.cvarFov, M.truePitch = 75, 0.25
for _ = 1, 3 do worst, count = dotError() end
check(count > 5 and worst < 1.5, string.format("dots match with cameraFov 75 (worst %.2f px)", worst))
M.cvarFov = 90

-- A marker nearer than the camera: two cameras put it on the same spot, the real one and its mirror looking
-- back from the far side of the player. The real one wins, also right after the camera looked the other way.
ns.Dots.flat = true -- (no ground data on instance 5: no dots there but for this, a flat plane to test the camera on)
local function ahead(dist, ang) -- a straight-line path (no path data on instance 5)
	local a = M.facing + math.rad(ang)
	setGoal(M.px + dist * math.sin(a), M.py + dist * math.cos(a), 5)
	for _ = 1, 3 do M.Step(0.1) end
end
M.instance, M.pz = 5, 0
M.facing, M.trueYaw, M.truePitch, M.zoom = 3.79, 3.79, 0.28, 15
ahead(11.6, 3)
for _ = 1, 3 do worst, count = dotError() end
check(count > 0 and worst < 1.5, string.format("marker 11.6 yd ahead, camera 15 yd behind: the real camera (worst %.2f px)", worst))
M.trueYaw, M.truePitch = M.facing + math.pi - 0.2, 0.35 -- the camera swung round to the front
for _ = 1, 3 do dotError() end
M.trueYaw, M.truePitch = M.facing + 0.1, 0.28 -- and back behind
for _ = 1, 2 do worst, count = dotError() end
check(count > 0 and worst < 1.5, string.format("after looking at the character from the front: the real camera again (worst %.2f px)", worst))
local cases, bad, sweepWorst = 0, 0, 0
for _, zoom in ipairs({ 5, 12, 25 }) do
	for _, pitch in ipairs({ -0.1, 0.15, 0.35, 0.7, 1.1 }) do
		for _, off in ipairs({ -50, -20, 0, 20, 50 }) do
			for _, mk in ipairs({ { 7, 0 }, { 12, 30 }, { 20, -35 }, { 40, 10 } }) do
				if 1.9 + zoom * math.sin(pitch) > -0.5 then -- the game keeps the camera over the floor
					M.zoom, M.truePitch, M.trueYaw = zoom, pitch, M.facing + math.rad(off)
					ahead(mk[1], off + mk[2])
					worst, count = dotError()
					worst, count = dotError()
					if count > 0 then
						cases = cases + 1
						sweepWorst = math.max(sweepWorst, worst)
						if worst > 2 then bad = bad + 1 end
					end
				end
			end
		end
	end
end
check(cases > 150 and bad == 0, string.format("cameras turned up to 50 degrees from the facing, at any pitch and zoom: %d of %d off (worst %.1f px)", bad, cases, sweepWorst))
-- the camera swung round the character fast (mouse look), 20 degrees a frame
M.zoom, M.truePitch, M.trueYaw = 12, 0.35, M.facing
ahead(30, 0)
local swingBad, swingN, swingWorst = 0, 0, 0
for k = 1, 36 do
	M.trueYaw = M.facing + math.rad(20 * k)
	worst, count = dotError()
	if count > 0 then
		swingN, swingWorst = swingN + 1, math.max(swingWorst, worst)
		if worst > 2 then swingBad = swingBad + 1 end
	end
end
check(swingN >= 8 and swingBad == 0, string.format("camera swung round the character 20 degrees a frame: %d of %d frames off (worst %.1f px)", swingBad, swingN, swingWorst))
M.instance, M.trueYaw, M.truePitch, M.facing, M.zoom = 1, -0.2, 0.3, 0.4, 12
setGoal(-150, 300, 1)
for _ = 1, 3 do M.Step(0.1) end

-- looking up from low down: the ground behind the player pulls the game's camera in nearer than the zoom, and the
-- solved one with it (the Crossroads)
do
	local zone = M.zone
	M.instance, M.px, M.py, M.zoom = 1, -2650, -450, 20
	M.zone = { id = 1411, left = M.px + 2000, top = M.py + 2000, w = 4000, h = 4000 }
	M.pz = select(1, ns.Graph.GroundZ(1, M.px, M.py, ns.Graph.LikelyZ(1, M.px, M.py), 6)) or 0
	ns.Track.Set(1, M.px, M.py, M.pz)
	M.facing, M.trueYaw, M.truePitch = 0.4, 0.4, -0.1
	local tx, ty = M.px + 60 * math.sin(M.facing), M.py + 60 * math.cos(M.facing)
	setGoal(tx, ty, 1)
	for _ = 1, 2000 do
		M.Step(0.05)
		local p = ns.Nav.path
		if p and not ns.Nav.planning and math.abs(p.x[p.n] - tx) < 1 and math.abs(p.y[p.n] - ty) < 1 then break end
	end
	for _ = 1, 3 do worst, count = dotError() end
	check(M.camDist < M.zoom - 2 and count > 0 and worst < 2, string.format(
		"camera pulled in by the ground to %.1f of %d yd: %d dots match (worst %.2f px)", M.camDist, M.zoom, count, worst))
	M.zone = zone
end
-- (on instance 5 again: no path data, a straight line is the way; on Kalimdor these goals are out of reach)
M.instance, M.px, M.py, M.pz, M.trueYaw, M.truePitch, M.facing, M.zoom = 5, 0, 0, 0, -0.2, 0.3, 0.4, 12
setGoal(-150, 300, 5)
for _ = 1, 3 do M.Step(0.1) end

-- zoomed in to first person
M.zoom = 0
for _ = 1, 5 do worst, count = dotError() end
check(count > 0 and worst < 1.5, string.format("first-person camera (worst %.2f px)", worst))
M.zoom = 12

-- a map pin the player places is the goal: the route goes there and the marker (taking the pin over) leads the way
C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(1411, 0.1, 0.1))
local pinX, pinY = M.zone.left - 0.1 * M.zone.w, M.zone.top - 0.1 * M.zone.h
for _ = 1, 3 do M.Step(0.1) end
check(ns.Nav.service and ns.Nav.service.pin and math.abs(ns.Nav.target.x - pinX) < 1 and math.abs(ns.Nav.target.y - pinY) < 1 and ns.Marker.IsActive()
	and M.prints[#M.prints]:find("heading for your map pin", 1, true), "a map pin the player places becomes the goal, the marker leads there")
setGoal(50, 500, 5)
for _ = 1, 3 do M.Step(0.1) end
check(ns.Nav.service and ns.Nav.service.pin and math.abs(ns.Nav.target.x - pinX) < 1, "a new goal does not take over from the pin")
C_Map.ClearUserWaypoint() -- the player removes the marker: the pin is dropped
for _ = 1, 3 do M.Step(0.1) end
wx, wy = M.WaypointWorld()
check(not ns.Nav.service and wx and math.abs(wx - 50) < 1 and math.abs(wy - 500) < 1, "removing the marker drops the pin: back to the goal")
C_Map.ClearUserWaypoint() -- and on the goal: it stays away until the next one
for _ = 1, 3 do M.Step(0.1) end
check(M.waypoint == nil, "removing the marker on a goal: it stays away")
setGoal(60, 520, 5)
for _ = 1, 3 do M.Step(0.1) end
wx, wy = M.WaypointWorld()
check(wx and math.abs(wx - 60) < 1 and math.abs(wy - 520) < 1, "the next goal brings the marker back")
-- Blizzard clears the waypoint at the route's end ("destination reached"): arriving, not the player removing it
SuperTrackedFrame = { OnDestinationReached = function() C_Map.ClearUserWaypoint() end, UpdateDistanceText = function() end }
M.Fire("ADDON_LOADED", "Blizzard_ObjectiveTracker")
local tx, ty = M.px + 20, M.py + 20
C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(M.zone.id, (M.zone.left - tx) / M.zone.w, (M.zone.top - ty) / M.zone.h))
for _ = 1, 3 do M.Step(0.1) end
M.px, M.py = tx - 8, ty - 8 -- 11 yd short of it: the marker on the route's last corner
for _ = 1, 3 do M.Step(0.1) end
local saidBefore = #M.prints
SuperTrackedFrame:OnDestinationReached(true)
for _ = 1, 3 do M.Step(0.1) end
check(ns.Nav.service and ns.Nav.service.pin and M.waypoint == nil and #M.prints == saidBefore, "destination reached near the pin: the marker stands back quietly, the pin stays the goal")
M.px, M.py = tx - 3, ty - 2
for _ = 1, 3 do M.Step(0.1) end
wx, wy = M.WaypointWorld()
check(not ns.Nav.service and (M.prints[#M.prints - 1] or ""):find("here: your map pin", 1, true) or (M.prints[#M.prints] or ""):find("here: your map pin", 1, true),
	"at the pin it says so (" .. (M.prints[#M.prints] or "") .. ")")
check(wx and math.abs(wx - 60) < 1 and math.abs(wy - 520) < 1, "then back to the goal")

-- target gone: marker cleared
ns.Nav.SetGoal(nil)
for _ = 1, 3 do M.Step(0.1) end
check(M.waypoint == nil, "marker cleared when there is no goal")

-- a goal with several spots (the spawns of the mobs a step wants killed): nav heads for the nearest, keeps it while
-- another is only a little closer, and switches when one is much closer. Spots may be positional or named.
local function goalAt(x, y) return ns.Nav.target.x and math.abs(ns.Nav.target.x - x) < 1 and math.abs(ns.Nav.target.y - y) < 1 and ns.Nav.path ~= nil end
local kobolds = { label = "Kobold Vermin", kind = "npc", id = 6, radius = 20,
	spots = { { 1, 100, 200 }, { instance = 1, x = -300, y = 50 }, { 5, 0, 0 } } }
M.instance, M.px, M.py = 1, 0, 0
local changed = messages.WW_GOAL_CHANGED
-- (the route search is told who it is for: level, side, and the levels of care the player's measured strength and
-- the easier route he asked for come to, rounded as the planner rounds them)
local threatArgs
local realThreat, hadStrength = ns.Graph.SetThreat, ns.Strength
ns.Graph.SetThreat = function(level, side, care, ghost) threatArgs = { level, side, care, ghost } return realThreat(level, side, care, ghost) end
ns.Strength = ns.Strength or {}
local realForPlan = ns.Strength.ForPlan
ns.Strength.ForPlan = function() return { lv = 0.5, margin = 2 } end
ns.Nav.SetGoal(kobolds)
check(ns.Nav.Goal() == kobolds and messages.WW_GOAL_CHANGED == changed + 1, "SetGoal: Goal() is the new goal, WW_GOAL_CHANGED fired")
for _ = 1, 12 do M.Step(0.1) end
check(goalAt(100, 200) and ns.Nav.source == "goal", "several spots: heads for the nearest on this continent")
check(threatArgs and threatArgs[2] == 1 and threatArgs[3] == 3, "the route search is told the care an easier route asks for (" .. tostring(threatArgs and threatArgs[3]) .. " levels)")
check(threatArgs and not threatArgs[4], "and that the player is alive")
-- a ghost heads for his corpse, and the search is told so (no mob sees him, he walks on the water); the trip there
-- takes no flight (no flight master speaks to a ghost)
do
	local realTrip, realKnown, flights = ns.Graph.PlanTrip, ns.Nav.KnownTaxi, nil
	ns.Nav.KnownTaxi = function() return { [2] = "Stormwind" }, 1 end
	ns.Graph.PlanTrip = function(s, t, opts) flights = next(opts.known) ~= nil return realTrip(s, t, opts) end
	M.ghost, M.corpse = true, { x = 0.485, y = 0.455 } -- (the mock's zone: world 60, 180)
	for _ = 1, 12 do M.Step(0.1) end
	check(ns.Nav.Goal().kind == "corpse" and ns.Nav.source == "corpse" and goalAt(60, 180), "a ghost: heads for his corpse")
	check(threatArgs and threatArgs[4] == true, "a ghost: the route search is told he is one")
	check(flights == false, "a ghost: the trip to the corpse takes no flight")
	M.ghost, M.corpse = nil, nil
	for _ = 1, 12 do M.Step(0.1) end
	check(goalAt(100, 200) and ns.Nav.source == "goal" and threatArgs and not threatArgs[4], "alive again: back to the goal, mobs and all")
	check(flights == true, "alive again: the trip may take the flights the player knows")
	ns.Graph.PlanTrip, ns.Nav.KnownTaxi = realTrip, realKnown
end
ns.Graph.SetThreat = realThreat
ns.Strength.ForPlan = realForPlan
if not hadStrength then ns.Strength = nil end
M.prints = {}
SlashCmdList.GUIDELIMEPATHFINDER("status")
said = table.concat(M.prints, "\n")
check(said:find("goal: Kobold Vermin (the nearest of 3 places)", 1, true), "status names the goal (" .. said:gsub("\n", " / ") .. ")")
M.px, M.py = -100, 125
for _ = 1, 12 do M.Step(0.1) end
check(goalAt(100, 200), "the pick stays put while another spot is only a little closer")
M.px, M.py = -250, 60
for _ = 1, 12 do M.Step(0.1) end
check(goalAt(-300, 50), "switches when another spot is much closer")
check(ns.Nav.Arrived() == false, "not arrived 51 yd away")
M.px, M.py = -290, 55
for _ = 1, 3 do M.Step(0.1) end
check(ns.Nav.Arrived() == true, "arrived within the goal's radius")
-- a goal on another continent with no way there
ns.Nav.SetGoal({ label = "far away", spots = { { 5, 10, 10 } } })
for _ = 1, 12 do M.Step(0.1) end
check(ns.Nav.path == nil and ns.Nav.WhyNoTarget():find("on another continent", 1, true), "goal on another continent with no way there: no path, and status says why")
ns.Nav.SetGoal({ label = "nowhere", spots = {} })
for _ = 1, 3 do M.Step(0.1) end
check(ns.Nav.path == nil and ns.Nav.WhyNoTarget():find("has no place on the map", 1, true), "goal without spots: no path, and status says why")
-- estimates: off the walkable graph, the straight line at walking speed
local secs = ns.Nav.Estimate({ 5, 0, 0 }, { instance = 5, x = 30, y = 40 }, { speed = 10 })
check(secs and math.abs(secs - 5) < 1e-6, string.format("Estimate off the graph: straight line at walking speed (%.2f s)", secs or -1))
check(ns.Nav.Estimate({ 5, 0, 0 }, { 6, 0, 0 }) == nil, "Estimate: nothing for another continent with no way there")
check((messages.WW_POSITION or 0) > 0, "WW_POSITION is sent as the player moves")
ns.Nav.SetGoal(nil)
check(ns.Nav.Goal() == nil, "SetGoal(nil): no goal")
for _ = 1, 12 do M.Step(0.1) end
-- a goal the player chose (/gpath way, a quest clicked in the tracker): the guide setting its next goal does not take
-- it over (2026-11-15: "it will undo my waypoint to point back to what the guide is doing"); it ends there, or
-- with /gpath go
do
	local guide1 = { label = "guide step", spots = { { 1, -100, 100 } } }
	ns.Nav.SetGoal(guide1)
	local mine = { label = "my spot", radius = 8, spots = { { 1, 200, 200 } } }
	ns.Nav.HoldGoal(mine)
	check(ns.Nav.Goal() == mine, "held goal: headed for")
	local guide2 = { label = "next guide step", spots = { { 1, -150, 120 } } }
	ns.Nav.SetGoal(guide2)
	for _ = 1, 12 do M.Step(0.1) end
	check(ns.Nav.Goal() == mine and ns.Nav.target.x == 200, "held goal: kept when the guide sets its next goal")
	M.px, M.py = 203, 198
	for _ = 1, 12 do M.Step(0.1) end
	check(ns.Nav.Held() == nil and ns.Nav.Goal() == guide2, "held goal: let go on arrival, back to the guide's goal")
	ns.Nav.HoldGoal(mine)
	ns.Nav.GoService("")
	check(ns.Nav.Held() == nil and ns.Nav.Goal() == guide2, "held goal: /gpath go stops it")
	ns.Nav.SetGoal(nil)
	M.px, M.py = 0, 0
	for _ = 1, 12 do M.Step(0.1) end
end

-- real graph data: Northshire Abbey to Goldshire, then walk the route corner by corner
if ns.Graph.Has(0) then
	M.instance = 0
	M.zone = { id = 1429, left = 1000, top = -8000, w = 3000, h = 3000 }
	M.px, M.py = -133, -8914
	setGoal(62, -9465, 0)
	for _ = 1, 200 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph then break end
	end
	for _ = 1, 3 do M.Step(0.1) end
	local p = ns.Nav.path
	check(p and p.graph and p.n > 3, "graph route planned (" .. (p and p.n or 0) .. " corners)")
	if p and p.graph then
		-- the marker is on corner k: or, where the ground at the corner is not level with the player (the game draws
		-- the marker at the player's height: under the ground there, or over it), on the way to it where it is
		local function markerOn(q, k)
			local mx, my = M.WaypointWorld()
			if math.abs(mx - q.x[k]) < 1 and math.abs(my - q.y[k]) < 1 then return not ns.Marker.partial end
			local at = ns.Marker.at
			local toCorner = math.sqrt((q.x[k] - M.px) ^ 2 + (q.y[k] - M.py) ^ 2)
			return ns.Marker.partial and math.abs(at[3] - ns.Track.Z()) <= 2.01 and math.sqrt((mx - M.px) ^ 2 + (my - M.py) ^ 2) < toCorner + 1
		end
		check(markerOn(p, p.k), "marker on the next corner (or the level way to it), not the target")

		local function mapDots() local n = 0 for _ in pairs(M.pins.map) do n = n + 1 end return n end
		local dotsBefore = mapDots()
		WorldMapFrame = M.NewFrame()
		WorldMapFrame:Show()
		local onCorner = true
		for i = 2, p.n - 1 do
			M.px, M.py = p.x[i], p.y[i]
			for _ = 1, 3 do M.Step(0.1) end
			for _ = 1, 10 do M.Step(0.1) end
			if ns.Nav.path ~= p or not markerOn(p, i + 1) then onCorner = false end
		end
		check(onCorner, "marker steps to each next corner as the player walks")
		-- (the last leg can be a long one over open ground now, to a goal that is not level with the last corner: the
		-- marker is then on the level way to it, as for any other corner)
		check(p.x[p.n] == 62 and p.y[p.n] == -9465 and markerOn(p, p.n), "the last corner is the goal, and the marker is on it (or the level way to it)")
		for _ = 1, 11 do M.Step(0.1) end
		local last = p.len[p.n] - p.len[p.n - 1]
		check(mapDots() < dotsBefore and mapDots() <= math.ceil(last / 12) + 1, string.format(
			"world map trail: %d dots for the whole way, %d once at the last corner (%.0f yd to go)", dotsBefore, mapDots(), last))
		WorldMapFrame = nil

		-- dots on a slope: the corners ahead are higher or lower than the player, the marker is not
		local q = ns.Nav.path
		local j = math.max(2, q.k - 2)
		M.px, M.py = q.x[j], q.y[j]
		for _ = 1, 3 do M.Step(0.1) end
		local yaw = math.atan2(q.x[q.k] - M.px, q.y[q.k] - M.py)
		M.trueYaw, M.facing, M.truePitch = yaw, yaw, 0.4
		worst, count = 0, 0
		for _ = 1, 5 do worst, count = dotError() end
		check(count > 3 and worst < 1.5, string.format("dots on a slope match (worst %.2f px, %d dots, next corner %.1f yd higher)", worst, count, q.z[q.k] - M.pz))

		-- the dots sit on the ground under them, not on the straight line between corners
		ns.Dots.record = {}
		M.Step(1 / 60)
		local onGround, offLine, nd = 0, 0, #ns.Dots.record
		for _, r in ipairs(ns.Dots.record) do
			local z = r[3] - 0.05
			local fit, plain = ns.Graph.GroundZ(M.instance, r[1], r[2], z, 0)
			plain = fit or plain
			if plain and math.abs(plain - z) < 0.3 then onGround = onGround + 1 end
			offLine = math.max(offLine, math.abs(z - r[6]))
		end
		ns.Dots.record = nil
		check(nd > 3 and onGround == nd, string.format("dots are on the ground (%d of %d; up to %.1f yd off the straight line between corners)", onGround, nd, offLine))

		-- camera probe: walk back a bit so a path is active, then measure
		M.px, M.py = p.x[p.n - 2], p.y[p.n - 2]
		M.trueYaw, M.truePitch, M.facing = 2.4, 0.4, 2.4
		for _ = 1, 3 do M.Step(0.1) end
		local before = M.waypoint
		SlashCmdList.GUIDELIMEPATHFINDER("probe")
		for _ = 1, 400 do M.Step(1 / 60) end
		local pr = ns.db.probes and ns.db.probes[#ns.db.probes]
		check(pr and pr.result == "done" and #pr.points == 25 and M.screenshots == 1, "probe ran: 25 points and a screenshot")
		local worst, seen = 0, 0
		for _, pt in ipairs(pr and pr.points or {}) do
			local s = pt.s[#pt.s]
			local tx, ty = M.TrueProject(pt.w[1], pt.w[2], M.pz)
			if s and tx and s[3] == 1 and s[4] == 0 then
				seen = seen + 1
				worst = math.max(worst, math.sqrt((s[1] - tx) ^ 2 + (s[2] - ty) ^ 2))
			end
		end
		check(seen >= 10 and worst < 0.5, string.format("probe samples match where the game drew the marker (%d on screen)", seen))
		check(pr and pr.capture and #pr.capture.dots > 0, "probe captured the dots frame")
		wx, wy = M.WaypointWorld()
		local q = ns.Nav.path
		for _ = 1, 12 do M.Step(0.1) end
		check(q and markerOn(q, q.k) and not ns.Marker.probing, "marker back on the path after the probe")

		-- probe with no guide target: height comes from the nearest path point
		ns.Nav.SetGoal(nil)
		for _ = 1, 3 do M.Step(0.1) end
		SlashCmdList.GUIDELIMEPATHFINDER("probe")
		for _ = 1, 400 do M.Step(1 / 60) end
		pr = ns.db.probes[#ns.db.probes]
		check(pr.result == "done" and pr.player.graphZ and math.abs(pr.points[1].w[3] - M.pz) < 5 and M.waypoint == nil,
			string.format("probe works without a guide target (height %.1f vs %.1f) and clears the marker after", pr.player.graphZ or -1, M.pz))
	end

	-- running a freshly planned route, the camera swinging round behind at each corner, and the game showing the
	-- marker at the last corner for a frame after it moves on: every frame's dots on the true projection
	ns.Nav.SetGoal(nil)
	for _ = 1, 3 do M.Step(0.1) end
	M.px, M.py = -133, -8914
	-- (the route this was measured on: Fastest's, which is the routes as they were before the route styles; Balanced's
	-- turns harder at one corner, where the camera, swinging round, is solved 170 px off for a second)
	ns.Graph.SetRouteStyle("fastest")
	setGoal(62, -9465, 0)
	for _ = 1, 200 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph then break end
	end
	local r = ns.Nav.path
	M.navLag, M.zoom, M.truePitch, M.trueYaw = true, 15, 0.35, nil
	local s, frames, shown, walkWorst, walkOff, i0 = 0, 0, 0, 0, 0, 1
	local function turn(a) return (a + math.pi) % (2 * math.pi) - math.pi end
	while r and s < math.min(r.len[r.n] - 5, 300) do
		s = s + 7 / 60
		while r.len[i0 + 1] < s do i0 = i0 + 1 end
		local u = (s - r.len[i0]) / (r.len[i0 + 1] - r.len[i0])
		M.px, M.py = r.x[i0] + (r.x[i0 + 1] - r.x[i0]) * u, r.y[i0] + (r.y[i0 + 1] - r.y[i0]) * u
		M.facing = math.atan2(r.x[i0 + 1] - r.x[i0], r.y[i0 + 1] - r.y[i0])
		M.trueYaw = M.trueYaw or M.facing
		M.trueYaw = M.trueYaw + math.max(-0.06, math.min(0.06, turn(M.facing - M.trueYaw) * 0.1))
		-- the camera alone (heights are tools/simdots.lua's to check): the player stands where the dots think
		M.ground = function(x, y) local z = ns.Track.Z() return z and (ns.Graph.GroundZ(M.instance, x, y, z, 1) or z) end
		local w, c = dotError()
		frames = frames + 1
		if c > 0 and s > 3 then
			shown = shown + 1
			if w > 2 then walkOff = walkOff + 1 end
			walkWorst = math.max(walkWorst, w)
			if w > 2 and os.getenv("WALK_DEBUG") then print(string.format("  s %.1f err %.1f dots %d k %d pz %.2f est %.2f camera %.0f deg off the facing", s, w, c, ns.Nav.path.k, M.pz, ns.Track.Z() or -1, math.deg(turn(M.trueYaw - M.facing)))) end
		end
	end
	-- (a frame where the tracked height jumps is off by that jump: tools/simdots.lua checks heights)
	check(r and shown > frames * 0.8 and walkOff <= shown * 0.01, string.format("running the route: dots on the true projection in %d of %d frames, %d frames over 2 px (worst %.1f px)", shown, frames, walkOff, walkWorst))
	ns.Graph.SetRouteStyle(ns.db.routeStyle)
	M.navLag, M.zoom = false, 12
	M.ground = function(x, y)
		local z, guess = ns.Graph.GroundZ(M.instance, x, y, M.pz, 1)
		return z or guess
	end
end

-- Ironforge: the halls lie under walkable mountainside, and a walkway crosses over the Great Forge. With no
-- height to go on, the likely one is in the halls; after a /reload on the forge floor the player's height is the
-- floor, the route leaves through the halls, and the dots stay on the floor.
if ns.Graph.HasGround(0) then
	M.instance = 0
	M.zone = { id = 1455, left = 0, top = -4000, w = 3000, h = 3000 }
	M.px, M.py, M.pz = -1166.4, -4808.5, 502.5
	local likely = ns.Graph.LikelyZ(0, M.px, M.py)
	check(likely and likely < 600, string.format("Ironforge: the likely height is in the halls, not on the mountainside (%.1f)", likely or -1))
	-- the Military Ward by the Hot Coals: the mountainside over it has more path nodes close by (picked until 0.7.1)
	likely = ns.Graph.LikelyZ(0, -1216.9, -4961.1)
	check(likely and math.abs(likely - 501.8) < 3, string.format("Ironforge's Military Ward: the likely height is its floor (%.1f, the floor 501.8)", likely or -1))
	ns.Track.Set(0, M.px, M.py, M.pz) -- on the floor at the /reload
	M.Fire("PLAYER_LOGOUT")
	ns.Track.Reset()
	setGoal(-830, -5030, 0) -- the city's gates (nothing walks up the mountainside over it: its slopes are over 50 degrees)
	for _ = 1, 200 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph then break end
	end
	for _ = 1, 3 do M.Step(0.1) end
	local q = ns.Nav.path
	check(ns.Track.Z() and math.abs(ns.Track.Z() - 502.5) < 3, string.format("Ironforge: the player's height is the forge floor (%.1f)", ns.Track.Z() or -1))
	check(q and q.graph and math.abs(q.z[1] - 502.5) < 8, string.format("Ironforge: the route starts in the halls (first corner at %.1f)", q and q.z and q.z[1] or -1))
	if q and q.graph then
		local yaw = math.atan2(q.x[q.k] - M.px, q.y[q.k] - M.py)
		M.trueYaw, M.facing, M.truePitch = yaw, yaw, 0.4
		local nd, worst = 0, 0
		ns.Dots.Ground(q, 0, M.px, M.py, function(_, _, z, _, hidden)
			if not hidden then nd, worst = nd + 1, math.max(worst, math.abs(z - M.pz)) end
		end)
		check(nd > 3 and worst < 15, string.format("Ironforge: the dots stay in the halls (%d dots, at most %.1f yd from the floor)", nd, worst))
	end
	-- a height saved by another version is not restored after the /reload (0.7.1 put players in the Military Ward on
	-- the mountainside over it, and kept them there)
	M.px, M.py, M.pz = -1216.9, -4961.1, 501.8
	ns.db.ground = { 0, M.px, M.py, 684.2, "0.7.1" }
	ns.Track.Reset()
	for _ = 1, 3 do M.Step(0.1) end
	check(ns.Track.Z() and math.abs(ns.Track.Z() - 501.8) < 3, string.format("a height saved by an older version is not restored (%.1f, the floor 501.8)", ns.Track.Z() or -1))
end

-- trips: walk to where a lift, portal, boat, zeppelin or flight starts, say what to do there, wait out the ride,
-- then plan the rest from where it ends
if ns.Graph.Has(0) and ns.Graph.Has(1) then
	local function goTo(inst, x, y, z)
		M.instance, M.px, M.py, M.pz = inst, x, y, z or M.pz
		M.zone = { id = 1411, left = x + 2000, top = y + 2000, w = 4000, h = 4000 }
		-- walked there on this layer (z given) or arrived out of nowhere (a teleport: height from scratch)
		if z then ns.Track.Set(inst, x, y, z) else ns.Track.Reset() end
	end
	-- (the new goal is taken up on the next updates and its route searched over some frames more: the route there
	-- before is not the answer)
	local function settle()
		for _ = 1, 3 do M.Step(0.1) end
		for _ = 1, 200 do
			if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning then break end
			M.Step(0.05)
		end
		for _ = 1, 3 do M.Step(0.1) end
	end
	local function near(p, q, r) return p and q and math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2) < r end
	local function lastHint() return M.hints and M.hints[#M.hints] or "" end
	local function routeEnd() local p = ns.Nav.path return p and { x = p.x[p.n], y = p.y[p.n] } end

	-- Thunder Bluff: the city's mesas are reached only by lift
	M.faction = "Horde"
	goTo(1, -400, -1300)
	setGoal(29.9, -1197.0, 1) -- the flight master on the mesa
	settle()
	local l = ns.Nav.trip and ns.Nav.trip.next
	check(l and l.kind == "lift" and l.name == "up", "Thunder Bluff: up the lift (" .. (l and ns.Nav.TripText(ns.Nav.trip) or "no trip") .. ")")
	check(l and near(routeEnd(), l.from, 3) and ns.Nav.path.graph, "Thunder Bluff: the route walks to the lift")
	if l then
		goTo(1, l.from.x, l.from.y, l.from.z)
		for _ = 1, 3 do M.Step(0.1) end
		check(lastHint() == "take the lift up", "Thunder Bluff: at the lift it says to take it up (" .. lastHint() .. ")")
		goTo(1, l.to.x, l.to.y, l.to.z) -- the ride up: the height jumps to the top landing
		settle()
		local p = ns.Nav.path
		check(not ns.Nav.trip.next and p and p.graph and math.abs(p.z[1] - l.to.z) < 15,
			string.format("Thunder Bluff: at the top the route goes on across the mesa (starts at %.0f)", p and p.z[1] or -1))
	end

	-- Teldrassil to Darkshore: the portal down to Rut'theran Village, then the boat
	M.faction = "Alliance"
	goTo(1, 960, 9850)
	setGoal(558.4, 6341.5, 1) -- Auberdine's flight master
	settle()
	l = ns.Nav.trip and ns.Nav.trip.next
	check(l and l.kind == "portal" and ns.Nav.path and ns.Nav.path.graph, "Teldrassil: the route walks to the portal (" .. (l and ns.Nav.TripText(ns.Nav.trip) or "no trip") .. ")")
	if l then
		goTo(1, l.to.x, l.to.y) -- through the portal
		settle()
		l = ns.Nav.trip.next
		check(l and l.kind == "boat" and l.name == "Auberdine" and near(routeEnd(), l.from, 3), "Rut'theran Village: on to the boat to Auberdine")
	end
	if l and l.kind == "boat" then
		goTo(1, l.from.x, l.from.y, l.from.z)
		for _ = 1, 3 do M.Step(0.1) end
		check(lastHint() == "take the boat to Auberdine", "at the dock it says to take the boat")
		goTo(1, l.from.x - 150, l.from.y - 300) -- out at sea
		for _ = 1, 20 do M.Step(0.1) end
		check(ns.Nav.riding and not ns.Nav.path and not M.waypoint, "on the boat: no route or marker, the trip waits")
		goTo(1, l.to.x, l.to.y)
		settle()
		check(ns.Nav.trip and not ns.Nav.trip.next and ns.Nav.path and ns.Nav.path.graph and not ns.Nav.riding, "off the boat: the route walks on to the goal")
	end

	-- a flight: from Crossroads to Orgrimmar once both flight masters are found
	M.faction = "Horde"
	goTo(1, -2570, -470)
	setGoal(-4330, 1660, 1)
	settle()
	check(ns.Nav.trip and not ns.Nav.trip.next, "no flight masters found: the way is walked")
	-- WoW: Forever's world map says every flight master is found (isUndiscovered = false), the other faction's too
	M.taxiNodes = { [1414] = {
		{ nodeID = 25, name = "Crossroads, The Barrens", faction = 1, isUndiscovered = false },
		{ nodeID = 23, name = "Orgrimmar, Durotar", faction = 1, isUndiscovered = false },
		{ nodeID = 22, name = "Thunder Bluff, Mulgore", faction = 1, isUndiscovered = false },
	} }
	M.Fire("TAXI_NODE_STATUS_CHANGED")
	settle()
	check(ns.Nav.trip and not ns.Nav.trip.next, "the world map's flight masters do not count as found")
	-- the flight map does know: the player opens it at the Crossroads
	M.taxiAll = {
		{ nodeID = 25, name = "Crossroads, The Barrens", state = 0 },
		{ nodeID = 23, name = "Orgrimmar, Durotar", state = 1 },
		{ nodeID = 22, name = "Thunder Bluff, Mulgore", state = 2 },
	}
	M.taxiOpen = true
	M.Fire("TAXIMAP_OPENED", 1)
	M.taxiOpen = false
	M.Fire("TAXIMAP_CLOSED")
	local saved = ns.db.flights and ns.db.flights[UnitGUID("player")]
	check(saved and saved[25] and saved[23] and not saved[22], "the flight map's found flight masters are kept for this character")
	settle()
	l = ns.Nav.trip and ns.Nav.trip.next
	check(l and l.kind == "flight" and l.to.node == 23 and near(routeEnd(), l.from, 3), "both found: walk to the flight master, fly to Orgrimmar")
	M.guid = "Player-1-00000002"
	ns.Nav.KnownTaxi() -- (cached for a few seconds)
	check(not (ns.db.flights[M.guid]), "another character starts with none")
	-- the older taxi frame: no flight map nodes, slots by name and type
	local getAll = C_TaxiMap.GetAllTaxiNodes
	C_TaxiMap.GetAllTaxiNodes = nil
	M.taxiSlots, M.taxiTypes = { "Crossroads, The Barrens", "Orgrimmar, Durotar", "Thunder Bluff, Mulgore" }, { "CURRENT", "REACHABLE", "NONE" }
	M.taxiOpen = true
	M.Fire("TAXIMAP_OPENED", 1)
	M.taxiOpen = false
	M.Fire("TAXIMAP_CLOSED")
	saved = ns.db.flights[M.guid]
	check(saved and saved[25] and saved[23] and not saved[22], "the older taxi frame's found flight masters are kept too")
	C_TaxiMap.GetAllTaxiNodes, M.taxiSlots, M.taxiTypes, M.guid = getAll, nil, nil, nil
	M.Fire("TAXI_NODE_STATUS_CHANGED") -- with no flight map open: nothing read, nothing lost
	saved = ns.db.flights[UnitGUID("player")]
	check(saved and saved[25] and saved[23], "nothing is read while no flight map is open")
	if l then
		goTo(1, l.from.x, l.from.y, l.from.z)
		for _ = 1, 3 do M.Step(0.1) end
		check(lastHint() == "fly to Orgrimmar, Durotar: talk to the flight master", "at the flight master it says where to fly (" .. lastHint() .. ")")
	end
	M.taxiSlots = { "Crossroads, The Barrens", "Orgrimmar, Durotar" }
	TaxiButton2 = { LockHighlight = function(b) b.lit = true end, UnlockHighlight = function(b) b.lit = false end }
	M.Fire("TAXIMAP_OPENED", 1)
	check(TaxiButton2.lit, "the taxi map highlights Orgrimmar")
	M.Fire("TAXIMAP_CLOSED")
	check(not TaxiButton2.lit, "and lets go when it closes")
	M.onTaxi = true
	for _ = 1, 3 do M.Step(0.1) end
	check(ns.Nav.flying and not ns.Nav.path, "flying: no route")
	M.onTaxi = false
	goTo(1, -4315.6, 1678.5)
	settle()
	check(ns.Nav.trip and not ns.Nav.trip.next and ns.Nav.path and ns.Nav.path.graph, "landed: the route walks on to the goal")

	-- another continent: the zeppelin from Orgrimmar to the Undercity
	goTo(1, -4600, 1450)
	setGoal(269, 1568, 0) -- the Undercity's flight master
	settle()
	l = ns.Nav.trip and ns.Nav.trip.next
	check(l and l.kind == "zeppelin" and l.name == "Undercity" and near(routeEnd(), l.from, 3), "goal on another continent: walk to the zeppelin to the Undercity")
	if l then
		goTo(1, l.from.x, l.from.y, l.from.z)
		for _ = 1, 3 do M.Step(0.1) end
		goTo(0, l.to.x + 400, l.to.y - 300) -- over the Eastern Kingdoms
		for _ = 1, 20 do M.Step(0.1) end
		check(ns.Nav.riding and not ns.Nav.path, "riding: the new continent does not start a new plan")
		goTo(0, l.to.x, l.to.y)
		settle()
		local nx = ns.Nav.trip and ns.Nav.trip.next
		check(ns.Nav.trip and nx and nx.kind == "lift" and ns.Nav.path and ns.Nav.path.graph and ns.Nav.dest.instance == 0,
			"off the zeppelin: on to the goal, the flight master down in the city, by a lift" .. (nx and string.format(" (next: %s %s)", nx.kind, nx.name or "") or ""))
	end
	M.faction, M.taxiNodes, M.taxiSlots = nil, nil, nil

	-- town services: /gpath go bank heads for the quickest banker the database knows (of the player's faction)
	-- instead of the goal, until there
	M.zones = { -- zones on the continent map (parent 1415) are what the messages name
		[1432] = { left = -1993.750, top = -4487.500, w = 2758.333, h = 1839.583, instance = 0, name = "Loch Modan", parent = 1415 },
		[1453] = { left = 1722.920, top = -7995.830, w = 1737.504, h = 1158.340, instance = 0, name = "Stormwind City", parent = 1415 },
		[1455] = { left = -713.591, top = -4569.241, w = 790.625, h = 527.604, instance = 0, name = "Ironforge", parent = 1415 },
		[1458] = { left = 873.193, top = 1877.945, w = 959.375, h = 640.104, instance = 0, name = "Undercity" },
		[1436] = { left = 3016.667, top = -9400.000, w = 3500.000, h = 2333.333, instance = 0, name = "Westfall", parent = 1415 },
		[1415] = { left = 16000.000, top = 7466.600, w = 35199.900, h = 23466.600, instance = 0, name = "Eastern Kingdoms" },
		[1420] = { left = 3033.333, top = 3837.500, w = 4518.750, h = 3012.500, instance = 0, name = "Tirisfal Glades", parent = 1415 },
	}
	-- a database Spot from a zone map's percent coordinates
	local function at(map, x, y) local z = M.zones[map] return { z.instance, z.left - x / 100 * z.w, z.top - y / 100 * z.h } end
	local npcs = { -- name, side, spots
		[2455] = { "Olivia Burnside", "A", { at(1453, 64.3, 80.8) } },
		[2460] = { "Barnum Stonemantle", "A", { at(1455, 35.0, 58.4) } },
		[9001] = { "Horde Teller", "H", { at(1432, 36.0, 48.0) } }, -- made up: a Horde banker in Thelsamar
		[8671] = { "Auctioneer Buckler", "A", { at(1455, 23.8, 71.8) } },
		[6734] = { "Innkeeper Hearthstove", "A", { at(1432, 35.5, 48.4) } },
	}
	local services = { bank = { 2455, 2460, 9001 }, auction = { 8671 }, inn = { 6734 } }
	local dbStub = { -- ns.DB as the contract has it (docs/ARCHITECTURE.md)
		Services = function(kind, side)
			local out = {}
			for _, id in ipairs(services[kind] or {}) do
				if npcs[id][2] == side then out[#out + 1] = { kind = "npc", id = id, spots = npcs[id][3] } end
			end
			if kind == "flight" and side ~= "H" then -- a flight point without a flight master (DB's serviceSpots)
				out[#out + 1] = { kind = "spot", node = 3276, side = "A", name = "Farholde Keep", spots = { { 0, -4830.5, -9104.1, 23.2 } } }
			end
			return out
		end,
		Npc = function(id) return npcs[id] and { name = npcs[id][1] } end,
		Dungeons = function()
			return {
				["Ruins of Lordaeron"] = { areaId = 16611, entrances = { at(1458, 72.48, 11.33) } }, -- WoW: Forever's own
				["The Deadmines"] = { areaId = 1581, entrances = { at(1436, 42.6, 71.8) } },
				["Ruins of Ahn'Qiraj"] = { areaId = 3429, entrances = { { 1, 1504, -8414 } } },
			}
		end,
	}
	local function said() return M.prints[#M.prints] or "" end
	local go = SlashCmdList.GUIDELIMEPATHFINDER

	M.faction = "Alliance"
	goTo(0, -2985, -5390) -- Thelsamar, Loch Modan
	setGoal(-2950, -5420, 0)
	settle()
	ns.DB = dbStub
	go("go bank")
	local sv = ns.Nav.service
	check(sv and sv.name == "Barnum Stonemantle" and said():find("nearest banker: Barnum Stonemantle in Ironforge, about %d+ min away"),
		"Thelsamar: the nearest bank for the Alliance is Ironforge's (" .. said() .. ")")
	for _ = 1, 2000 do -- a long search: about 2000 yards to the bank
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning and near(routeEnd(), sv, 15) then break end
	end
	local p = ns.Nav.path
	check(ns.Nav.source == "service" and p and p.graph and near(routeEnd(), sv, 15) and math.abs(p.z[p.n] - 504) < 10,
		string.format("the route walks to the banker, in Ironforge's halls (ends at height %.0f, the bank's floor 504)", p and p.z and p.z[p.n] or -1))
	go("go auction house")
	check(ns.Nav.service and ns.Nav.service.name == "Auctioneer Buckler", "go auction house: Ironforge's auctioneer (" .. said() .. ")")
	go("go ah")
	check(ns.Nav.service and ns.Nav.service.name == "Auctioneer Buckler", "go ah: the same")
	go("go fi")
	check(said():find("fi could be: first aid trainer, fishing trainer", 1, true), "a word that starts several names asks which (" .. said() .. ")")
	go("go banana")
	check(said():find("no banana in the town services or dungeons; there are: alchemy trainer, auctioneer, banker,", 1, true), "an unknown word lists them (" .. said() .. ")")
	go("go")
	check(not ns.Nav.service and said():find("back to your goal", 1, true), "go alone stops")
	M.faction = "Horde"
	go("go bank")
	check(ns.Nav.service and ns.Nav.service.name == "Horde Teller", "the Horde gets the Horde banker")
	M.faction = "Alliance"
	go("go inn")
	sv = ns.Nav.service
	check(sv and sv.name == "Innkeeper Hearthstove" and said():find("under a minute away", 1, true), "go inn: Thelsamar's inn (" .. said() .. ")")
	settle()
	goTo(0, sv.x + 4, sv.y + 3, M.pz)
	for _ = 1, 3 do M.Step(0.1) end
	check(not ns.Nav.service and lastHint() == "here: Innkeeper Hearthstove (innkeeper)" and ns.Nav.source == "goal",
		"at the inn it says so and goes back to the goal (" .. lastHint() .. ")")
	-- Stormwind's bankers stand behind their counter, on ground too small for path nodes and over a sealed space
	-- under the floor: the route ends in front of the counter, in the bank's hall
	goTo(0, 600, -8860) -- the Trade District
	settle()
	go("go bank")
	sv = ns.Nav.service
	check(sv and sv.name == "Olivia Burnside" and said():find("in Stormwind City", 1, true), "Stormwind: its own bank, not Ironforge's (" .. said() .. ")")
	for _ = 1, 400 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning and near(routeEnd(), sv, 1) then break end
	end
	p = ns.Nav.path
	local stand = p and p.n > 1 and { x = p.x[p.n - 1], y = p.y[p.n - 1] }
	check(ns.Nav.source == "service" and p and p.graph and near(stand, sv, 6) and math.abs(p.z[p.n] - 99.5) < 3,
		string.format("the route ends within talking range of the banker, on the bank's floor (height %.1f, the floor 99.5)", p and p.z and p.z[p.n] or -1))

	-- a flight point the data knows only by its position (no flight master record: DB.Services kind "spot")
	goTo(0, -4800, -9080) -- next to Farholde Keep's flight point
	settle()
	go("go flight")
	sv = ns.Nav.service
	check(sv and sv.name == "Farholde Keep" and ns.Nav.Goal().kind == "area" and said():find("nearest flight master: Farholde Keep", 1, true),
		"go flight: a position-only flight point is offered by its name (" .. said() .. ")")
	go("go")
	goTo(0, 600, -8860) -- back to the Trade District
	settle()

	-- dungeons and battlegrounds: /gpath go <name> heads for the entrance
	go("go ruins")
	check(said():find("ruins could be: ruins of ahn'qiraj, ruins of lordaeron", 1, true), "go ruins: which ruins (" .. said() .. ")")
	go("go ruins of lordaeron")
	sv = ns.Nav.service
	check(sv and sv.label == "the Ruins of Lordaeron entrance" and math.abs(sv.x - 177.8) < 1 and math.abs(sv.y - 1805.4) < 1
		and said():find("Ruins of Lordaeron: the entrance in Tirisfal Glades, about %d+ min away"), "go ruins of lordaeron: its entrance, up over the Undercity in Tirisfal (" .. said() .. ")")
	settle()
	local nxt = ns.Nav.trip and ns.Nav.trip.next
	check(nxt and nxt.kind == "tram", "from Stormwind: the tram to Ironforge first (" .. (nxt and nxt.kind or "no trip") .. ")")
	go("go deadmines")
	sv = ns.Nav.service
	check(sv and sv.label == "The Deadmines entrance" and said():find("The Deadmines: the entrance in Westfall", 1, true), "go deadmines: The Deadmines (" .. said() .. ")")
	goTo(0, sv.x + 60, sv.y + 40) -- Moonbrook
	settle()
	p = ns.Nav.path
	local last = p and p.n > 1 and { x = p.x[p.n - 1], y = p.y[p.n - 1] }
	check(ns.Nav.source == "service" and p and p.graph and near(last, sv, 15), "the route ends at the Deadmines' door")
	goTo(0, sv.x + 3, sv.y + 2, M.pz)
	for _ = 1, 3 do M.Step(0.1) end
	check(not ns.Nav.service and lastHint() == "here: The Deadmines entrance", "at the door it says so (" .. lastHint() .. ")")
	ns.Nav.GoService("ruins of lordaeron")
	check(said():find("no ruins of lordaeron in the town services", 1, true), "GoService looks among the services only (" .. said() .. ")")
	ns.Nav.GoDungeon("ruins of lordaeron")
	check(ns.Nav.service and ns.Nav.service.dungeon and ns.Nav.Goal().kind == "area", "GoDungeon heads for a dungeon")
	go("go")
	check(not ns.Nav.service and said():find("stopped heading for the Ruins of Lordaeron entrance", 1, true), "go alone stops it (" .. said() .. ")")
	M.faction, M.zones, ns.DB = nil, nil, nil
end

-- The floor under the player ------------------------------------------------------------------------------------
-- The game gives no height: ns.Track keeps a belief over the floors at the spot and must never be sure of a wrong
-- one. The player here walks on the packed walk grid's own layers (tools/simdots.lua walks the game's collision
-- surfaces: the numbers are its).
if ns.Graph.HasGround(0) and ns.Graph.HasGround(1) then
	local T, G = ns.Track, ns.Graph
	ns.Nav.SetGoal(nil)
	for _ = 1, 3 do M.Step(0.1) end
	-- what the game says of a player on the layer at height z: indoors and swimming as the layer is tagged; in
	-- Ironforge its own map inside (and outdoors even there: probe data), the zone's map on the mountainside over it
	local function flags(inst, x, y, z)
		local tin, twater = G.LayerTag(inst, x, y, z)
		local city = inst == 0 and x > -1504 and x < -714 and y > -5097 and y < -4569
		M.indoors, M.swimming, M.zone.id = tin and not city or false, twater or false, city and tin and 1455 or 1411
	end
	-- the player appears at (x, y) on the layer at height z out of nowhere (a teleport); returns the tracked height
	local function appear(inst, x, y, z)
		M.instance, M.px, M.py, M.falling = inst, x, y, false
		M.zone = { id = 1411, left = x + 2000, top = y + 2000, w = 4000, h = 4000 }
		flags(inst, x, y, z)
		ns.db.ground = nil
		T.Reset()
		M.now = M.now + 1
		return T.Update(x, y, inst)
	end
	-- how far the layer at height z goes on from (x, y) in direction a, up to max yards
	local function reach(inst, x, y, z, a, max)
		local d = 0
		while d < max do
			local nx, ny = x + math.sin(a) * 0.7, y + math.cos(a) * 0.7
			local g = G.GroundZ(inst, nx, ny, z, 0)
			if not g or math.abs(g - z) > 1.2 then break end
			x, y, z, d = nx, ny, g, d + 0.7
		end
		return d
	end
	-- walks the player from where they are on the layer at height z, up to `yards` in the direction it goes on
	-- farthest: returns the true height at the end, the yards walked, and the updates in which the tracker said it was
	-- sure of a height over 3 yards off the true one
	local function walkOn(z, yards)
		local inst, x, y = M.instance, M.px, M.py
		local a, far = 0, -1
		for k = 0, 15 do
			local d = reach(inst, x, y, z, k * math.pi / 8, yards)
			if d > far then a, far = k * math.pi / 8, d end
		end
		local d, bad = 0, 0
		while d < far do
			x, y = x + math.sin(a) * 0.7, y + math.cos(a) * 0.7
			z = G.GroundZ(inst, x, y, z, 0) or z
			d = d + 0.7
			M.px, M.py, M.now = x, y, M.now + 0.1
			flags(inst, x, y, z)
			local tz = T.Update(x, y, inst)
			if T.Sure() and math.abs(tz - z) > 3 then bad = bad + 1 end
		end
		return z, d, bad
	end
	local function near(z, want) return z ~= nil and math.abs(z - want) < 3 end

	local tin, twater = G.LayerTag(0, 536.7, -8859.8, 106.4)
	local din, dwater = G.LayerTag(0, 430, -14440, 0)
	check(tin == true and twater == false and din == false and dwater == true,
		"the walk grid's layers are tagged: a Stormwind room indoors, the sea under Booty Bay's decks deep water")

	-- Ironforge's Military Ward (a probe in 0.7.1 had the player on the mountainside 180 yd over it). The game's map
	-- there is Ironforge's own, which it is not on the mountainside.
	local z = appear(0, -1216.9, -4961.1, 501.9)
	-- (the city's map rules the mountainside out, but nothing yet speaks against the city's other floor there: the
	-- hall's floor is tracked, and sure only once the walk tells)
	check(near(z, 501.9) and T.Confidence() > 0.9 and not T.Sure(), string.format("Ironforge's Military Ward, out of nowhere: the hall's floor, not sure before the walk tells (%.1f, %d%%, %d floors)", z or -1, T.Confidence() * 100, #T.Floors()))
	local tz, d, bad = walkOn(501.9, 60)
	check(d > 30 and bad == 0 and T.Sure() and near(T.Z(), tz), string.format("  walking the hall %d yd: sure and right all the way (%.1f)", d, T.Z() or -1))
	z = appear(0, -1216.9, -4961.1, 684.2) -- the same spot's mountainside (Dun Morogh's map)
	check(not T.Sure(), string.format("the mountainside over it, out of nowhere: not sure which floor (%.1f, %d%%)", z or -1, T.Confidence() * 100))
	tz, d, bad = walkOn(684.2, 60)
	check(d > 30 and bad == 0, string.format("  walking the mountainside %d yd: never sure of the hall under it (ends %.1f, %s; true %.1f)", d, T.Z() or -1,
		T.Sure() and "sure" or "not sure", tz))

	-- the Great Forge's floor, under the walkway across it
	z = appear(0, -1166.4, -4808.5, 502.2)
	tz, d, bad = walkOn(502.2, 60)
	check(near(z, 502.2) and bad == 0 and T.Sure() and near(T.Z(), tz), string.format("the Great Forge's floor: converges on it (%d yd, %.1f)", d, T.Z() or -1))

	-- Stormwind's Trade District, where 0.8.0's first run in the game stood (self-test: tracked 59.5 and sure, no
	-- route to the inn 64 yd away nor the flight master 153 yd away). Two floors: the street (94.2, tagged indoor:
	-- the city model's groups are interior, yet the game says outdoors there) and the ground 35 yd under it (59.5,
	-- a piece of its own, sealed under the street). Walking the street, the outdoors flag took share from the street
	-- look after look, and the sealed ground won.
	do
		local SX, SY, STREET, UNDER = 641.6, -8812.2, 94.25, 59.5
		local INN, FM = { 0, 673.7, -8867.8, 98.0 }, { 0, 490.1, -8835.8, 109.7 } -- Innkeeper Allison, Dungar Longdrink
		local zs, ps, cut = {}, {}, {}
		local n = G.Floors(0, SX, SY, zs, ps, cut)
		local sealed = false
		for i = 1, n do sealed = sealed or (near(zs[i], UNDER) and cut[i] == "sealed") end
		check(n == 2 and sealed and G.Reachable(0, G.Piece(0, SX, SY, STREET)) and not G.Reachable(0, G.Piece(0, SX, SY, UNDER)),
			"Stormwind's Trade District: the street and the ground sealed 35 yd under it (Graph.Floors' cut, Graph.Reachable)")
		local function share(want)
			local s = 0
			for _, f in ipairs(T.Floors()) do if near(f[1], want) then s = s + f[2] end end
			return s
		end
		-- the player there out of nowhere (a login), the game saying outdoors as it did, with a height saved or not
		local function swAppear(saved)
			M.instance, M.px, M.py, M.falling, M.indoors, M.swimming = 0, SX, SY, false, false, false
			M.zone = { id = 1453, left = SX + 2000, top = SY + 2000, w = 4000, h = 4000 }
			T.Reset()
			ns.db.ground = saved
			M.now = M.now + 1
			local h = T.Update(SX, SY, 0)
			for _ = 1, 5 do
				M.now = M.now + 0.1
				h = T.Update(SX, SY, 0)
			end
			return h
		end
		-- the street walked on, the game saying outdoors all the way
		local function walkStreet(yards)
			local x, y, h = SX, SY, STREET
			local a, far = 0, -1
			for k = 0, 15 do
				local r = reach(0, x, y, h, k * math.pi / 8, yards)
				if r > far then a, far = k * math.pi / 8, r end
			end
			local walked, wrong, underSure = 0, 0, 0
			while walked < far do
				x, y = x + math.sin(a) * 0.7, y + math.cos(a) * 0.7
				h = G.GroundZ(0, x, y, h, 0) or h
				walked = walked + 0.7
				M.px, M.py, M.now = x, y, M.now + 0.1
				local tz = T.Update(x, y, 0)
				if T.Sure() and math.abs(tz - h) > 3 then wrong = wrong + 1 end
				if tz < 80 then underSure = underSure + 1 end
			end
			return walked, wrong, underSure, h
		end
		z = swAppear(nil)
		check(near(z, STREET) and T.Sure() and T.Source() == "prior", string.format(
			"  cold: the street, sure (the sealed ground no one walks on does not count against it) (%.1f, %s, from %s)", z or -1, T.Sure() and "sure" or "not sure", tostring(T.Source())))
		local walked, wrong, under, h = walkStreet(40)
		check(walked > 30 and wrong == 0 and under == 0 and T.Sure() and near(T.Z(), h), string.format(
			"  walking the street %d yd, the game saying outdoors: never the ground under it (%d updates wrong, %d under; ends %.1f)", walked, wrong, under, T.Z() or -1))
		z = swAppear({ 0, SX, SY, UNDER, ns.VERSION }) -- what that run saved at its logout
		check(near(z, STREET) and not (T.Sure() and near(T.Z(), UNDER)), string.format(
			"  with that run's saved height (59.5, on the sealed ground): not restored (%.1f, %s)", z or -1, T.Sure() and "sure" or "not sure"))
		-- the rule, whatever speaks against the street (here: no route from it, ten times over): the sealed ground under
		-- it gets at most a quarter of the belief while the street has ground, and is never the floor tracked
		swAppear(nil)
		for _ = 1, 10 do T.NoWay(STREET) end
		check(near(T.Z(), STREET) and not T.Sure() and share(UNDER) <= 0.26, string.format(
			"  evidence against the street never makes the sealed ground likeliest (%.1f, the ground under it %d%%)", T.Z() or -1, share(UNDER) * 100))
		-- a cold start on the walkway over Ironforge's Great Forge (a piece of its own in the path data, over the forge
		-- floor: cut but not sealed) still counts it
		local wz, wps, wcut = {}, {}, {}
		local wn = G.Floors(0, -1166.4, -4808.5, wz, wps, wcut)
		local walkway
		for i = 1, wn do if near(wz[i], 540.5) then walkway = wcut[i] end end
		check(walkway == "cut", "  Ironforge's walkway over the Great Forge: cut, not sealed (" .. tostring(walkway) .. ")")

		-- routes to the inn and the flight master
		local opts = { speed = 7, faction = "A", known = {} }
		swAppear(nil)
		local secs = ns.Nav.Estimate({ 0, SX, SY, T.Z() }, INN, opts)
		local fsecs = ns.Nav.Estimate({ 0, SX, SY, T.Z() }, FM, opts)
		check(secs and secs < 30 and fsecs and fsecs < 60, string.format("  Nav.Estimate from the tracked floor: the inn %.0f s, the flight master %.0f s", secs or -1, fsecs or -1))
		local s2, trip = ns.Nav.Estimate({ 0, SX, SY, UNDER }, INN, opts)
		check(s2 and type(trip) == "table" and trip.from and trip.from.how == "floor" and near(trip.from.z, STREET), string.format(
			"  from the sealed ground (a wrong belief): from the street over it instead (%.0f s, from %s)", s2 or -1, tostring(type(trip) == "table" and trip.from and trip.from.z)))

		-- Nav, the floor believed is the sealed ground (as if an NPC said so): the route goes from the street, the
		-- tracking hears that no way went from the sealed ground, and nothing is drawn for a straight line
		swAppear(nil)
		T.Observe(UNDER, 3, 3000)
		local wasZ, wasConf = T.Z(), T.Confidence()
		local errors = messages.WW_ERROR or 0
		ns.Nav.SetGoal({ spots = { INN }, label = "Innkeeper Allison" })
		for _ = 1, 200 do
			M.Step(0.05)
			if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning then break end
		end
		local p = ns.Nav.path
		check(near(wasZ, UNDER) and p and p.graph and not p.fallback and p.from and near(p.from.z, STREET) and near(p.z[2], STREET) and (messages.WW_ERROR or 0) == errors,
			string.format("  Nav, believing the sealed ground: the route goes from the street (from %s, first corner %.1f)", tostring(p and p.from and p.from.z), p and p.z and p.z[2] or -1))
		check(not (T.Sure() and near(T.Z(), UNDER)) and (not near(T.Z(), UNDER) or T.Confidence() < wasConf - 0.1), string.format(
			"  and the tracking counts the sealed ground less: no route went from it (%.1f, %s, %d%% from %d%%)", T.Z() or -1, T.Sure() and "sure" or "not sure", T.Confidence() * 100, wasConf * 100))
		ns.Nav.SetGoal(nil)
		for _ = 1, 3 do M.Step(0.1) end

	end

	-- Booty Bay's decks, one over the other over the sea
	z = appear(0, 430, -14440, 15.5)
	check(not T.Sure() and #T.Floors() >= 4, string.format("Booty Bay's decks, out of nowhere: not sure (%d floors, the likeliest %d%%)", #T.Floors(), T.Confidence() * 100))
	for _, deck in ipairs({ 4.2, 15.5, 20.2, 27.5 }) do
		appear(0, 430, -14440, deck)
		tz, d, bad = walkOn(deck, 40)
		check(bad == 0, string.format("  walking the deck at %.1f for %d yd: never sure of another (ends %.1f, %s; true %.1f)", deck, d, T.Z() or -1, T.Sure() and "sure" or "not sure", tz))
	end
	appear(0, 430, -14440, 0) -- swimming under them
	tz, d, bad = walkOn(0, 20)
	check(bad == 0 and T.Sure() and near(T.Z(), 0), string.format("  swimming under the decks: the water, sure after %d yd", d))

	-- Undercity under the ruins of Lordaeron
	z = appear(0, 240, 1596, -52.2)
	check(near(z, -52.2) and not T.Sure(), string.format("Undercity's Trade Quarter, out of nowhere: the likeliest is its floor, not sure (%.1f, %d%%)", z or -1, T.Confidence() * 100))
	tz, d, bad = walkOn(-52.2, 60)
	check(bad == 0, string.format("  walking it %d yd: never sure of a wrong floor (ends %.1f, %s; true %.1f)", d, T.Z() or -1, T.Sure() and "sure" or "not sure", tz))

	-- a cave under a hill (Duskwood): the game says indoors in the cave
	z = appear(0, 150.4, -10276.0, 1.5)
	check(near(z, 1.5), string.format("a cave under a hill, indoors: the cave (%.1f)", z or -1))
	tz, d, bad = walkOn(1.5, 60)
	check(bad == 0, string.format("  walking the cave %d yd: never sure of the hill (ends %.1f, %s)", d, T.Z() or -1, T.Sure() and "sure" or "not sure"))
	z = appear(0, 150.4, -10276.0, 38.5)
	tz, d, bad = walkOn(38.5, 60)
	check(near(z, 38.5) and bad == 0 and T.Sure() and near(T.Z(), tz), string.format("  on the hill over it, outdoors: the hill, sure after the walk (%.1f)", T.Z() or -1))

	-- a teleport: from scratch at the new place
	local epoch = T.Epoch()
	M.px, M.py, M.now = -2776.6, -5649.6, M.now + 0.1
	M.zone = { id = 1432, left = M.px + 2000, top = M.py + 2000, w = 4000, h = 4000 }
	z = T.Update(M.px, M.py, 0)
	check(near(z, 364.1) and T.Sure() and T.Epoch() > epoch, string.format("a teleport (Loch Modan's road): the ground there, sure, and the floor counts as picked anew (%.1f)", z or -1))

	-- a fall: off the walkway over the Great Forge. The game says falling for as long as the drop takes.
	local function offTheWalkway(falls)
		M.instance, M.px, M.py, M.indoors, M.falling = 0, -1166.4, -4808.5, false, false
		M.zone = { id = 1455, left = M.px + 2000, top = M.py + 2000, w = 4000, h = 4000 }
		T.Set(0, M.px, M.py, 540.5)
		-- the nearest way off it onto the forge's floor
		local a, short = nil, 99
		for k = 0, 15 do
			local dir = k * math.pi / 8
			local r = reach(0, M.px, M.py, 540.5, dir, 40)
			local ex, ey = M.px + math.sin(dir) * (r + 4), M.py + math.cos(dir) * (r + 4)
			local under = G.GroundZ(0, ex, ey, 503, 0)
			-- (and where the walk below ends, up to 5.7 yards past the edge: not the forge itself, in the middle)
			local last = G.GroundZ(0, M.px + math.sin(dir) * (r + 5.7), M.py + math.cos(dir) * (r + 5.7), 503, 0)
			if r < short and under and math.abs(under - 502) < 4 and last and math.abs(last - 502) < 4 and not G.GroundZ(0, ex, ey, 540.5, 0) then a, short = dir, r end
		end
		if not a then return end
		local d = 0
		while d < short + 5 do
			d = d + 0.7
			M.px, M.py, M.now = M.px + math.sin(a) * 0.7, M.py + math.cos(a) * 0.7, M.now + 0.1
			M.falling = falls and d > short + 0.7
			T.Update(M.px, M.py, 0)
		end
		for _ = 1, 14 do -- the rest of the two seconds in the air, then on the ground
			M.now = M.now + 0.1
			T.Update(M.px, M.py, 0)
		end
		M.falling = false
		for _ = 1, 10 do
			M.now = M.now + 0.1
			T.Update(M.px, M.py, 0)
		end
		return true
	end
	local found = offTheWalkway(true)
	check(found and near(T.Z(), 502) and T.Sure(), string.format("a fall off the walkway over the Great Forge: on the floor under it, sure (%.1f, %d%%)", T.Z() or -1, T.Confidence() * 100))
	offTheWalkway(false)
	check(found and not (T.Sure() and near(T.Z(), 502)), string.format("the same steps with no fall (the game never says falling): not sure of the floor under it (%.1f, %s)",
		T.Z() or -1, T.Sure() and "sure" or "not sure"))

	-- an NPC the player talks to stands within reach: its height (the database's) is the player's floor
	local realDB = ns.DB
	ns.DB = { Spots = function(kind, id) return kind == "npc" and id == 1234 and { { 0, -1164.4, -4808.5, 540.5 } } or {} end }
	appear(0, -1166.4, -4808.5, 540.5)
	M.npcGuid = "Creature-0-4444-0-55-1234-0000ABCDEF"
	M.Fire("GOSSIP_SHOW")
	check(near(T.Z(), 540.5) and T.Sure(), string.format("talking to an NPC on the walkway: the player is on the walkway (%.1f)", T.Z() or -1))
	M.npcGuid, ns.DB = nil, realDB

	-- a lift: either end from where the player comes onto it; the walk off it tells
	local lift = G.Lifts(1)[1]
	check(lift ~= nil, "Thunder Bluff's lifts are in the data")
	if lift then
		local lo, hi = lift[3] < lift[6] and 0 or 3, lift[3] < lift[6] and 3 or 0
		M.instance, M.px, M.py, M.indoors = 1, lift[1 + lo], lift[2 + lo], false
		M.zone = { id = 1456, left = M.px + 2000, top = M.py + 2000, w = 4000, h = 4000 }
		T.Set(1, M.px + 9, M.py, lift[3 + lo]) -- walked up to it at the bottom
		M.now = M.now + 0.1
		T.Update(M.px, M.py, 1)
		local hasTop = false
		for _, f in ipairs(T.Floors()) do hasTop = hasTop or math.abs(f[1] - lift[3 + hi]) < 6 end
		check(not T.Sure() and hasTop, "on a lift: both its ends are candidates, and the floor is not sure")
		M.px, M.py, M.now = lift[1 + hi], lift[2 + hi], M.now + 8 -- the ride up, and off at the top landing
		T.Update(M.px, M.py, 1)
		local top = G.GroundZ(1, M.px, M.py, lift[3 + hi], 6) or lift[3 + hi]
		tz, d, bad = walkOn(top, 30)
		check(d > 8 and bad == 0 and T.Sure() and near(T.Z(), tz), string.format("  after the ride up, %d yd on from the top landing: on the mesa, sure (%.1f, the landing %.1f)", d, T.Z() or -1, lift[3 + hi]))
	end

	-- unsure: nothing is drawn
	appear(0, 240, 1596, -52.2)
	M.pz, M.facing, M.trueYaw, M.truePitch, M.zoom = -52.2, 0, 0, 0.5, 6
	setGoal(240, 1650, 0)
	for _ = 1, 60 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning then break end
	end
	ns.Dots.record = {}
	M.Step(1 / 60)
	local drawn = #ns.Dots.record
	ns.Dots.record = nil
	check(not T.Sure() and ns.Nav.path ~= nil and drawn == 0 and ns.Dots.Ground(ns.Nav.path, 0, M.px, M.py, function() end) == false and not ns.Marker.partial,
		string.format("not sure of the floor (Undercity, out of nowhere): no dots (%d), the marker on the route's corner", drawn))

	-- the goal on another floor: the route says so, and being under it is not being there
	M.instance, M.px, M.py, M.pz = 0, -1166.4, -4808.5, 502.2
	M.zone = { id = 1455, left = M.px + 2000, top = M.py + 2000, w = 4000, h = 4000 }
	T.Set(0, M.px, M.py, 502.2)
	local up = { spots = { { 0, M.px + 3, M.py, 540.5 } }, radius = 5, label = "on the walkway" }
	ns.Nav.SetGoal(up)
	for _ = 1, 40 do M.Step(0.05) end
	local r = ns.Nav.Route()
	check(r and r.floor == "up" and r.floorDz > 30 and ns.Nav.Arrived() == false, string.format("a goal on the walkway overhead: route.floor is %s, and under it is not arrived", tostring(r and r.floor)))
	ns.Nav.SetGoal({ spots = { { 0, M.px + 3, M.py, 502.2 } }, radius = 5, label = "on the floor" })
	for _ = 1, 40 do M.Step(0.05) end
	r = ns.Nav.Route()
	check(r and r.floor == nil and ns.Nav.Arrived() == true, "a goal on the player's own floor: no floor hint, arrived (" .. tostring(r and r.floor) .. ", " .. tostring(ns.Nav.Arrived()) .. ", " .. tostring(T.Sure()) .. ")")

	-- in combat the restricted client hides values (secret: computing with one is an error): everything holds, and
	-- goes on after
	M.px, M.py = -2776.6, -5649.6
	M.zone = { id = 1432, left = M.px + 2000, top = M.py + 2000, w = 4000, h = 4000 }
	M.pz = 364.1
	T.Reset()
	setGoal(-2784, -5749.5, 0)
	for _ = 1, 3 do M.Step(0.1) end -- (the goal is taken up, its route asked for)
	for _ = 1, 200 do
		if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning then break end
		M.Step(0.05)
	end
	for _ = 1, 5 do M.Step(1 / 60) end
	local before, route, said = T.Z(), ns.Nav.path, #M.prints
	M.combat = true
	local ok, err = pcall(function()
		for _ = 1, 30 do
			M.px = M.px + 0.1 -- (the fight moves the player a little)
			M.Step(0.05)
		end
		SlashCmdList.GUIDELIMEPATHFINDER("status")
		M.Fire("GOSSIP_SHOW")
	end)
	local quiet = true
	for i = said + 1, #M.prints do quiet = quiet and not M.prints[i]:find("error", 1, true) end
	check(ok and quiet and T.Z() == before and ns.Nav.path == route, "in combat with the position and flags hidden: no error, the height and the route are held" .. (ok and "" or " (" .. tostring(err) .. ")"))
	M.combat = false
	for _ = 1, 10 do M.Step(0.05) end
	ns.Dots.record = {}
	M.facing, M.trueYaw, M.truePitch, M.zoom = math.pi, math.pi, 0.4, 10
	for _ = 1, 3 do M.Step(1 / 60) end
	drawn = #ns.Dots.record
	ns.Dots.record = nil
	check(T.Sure() and near(T.Z(), 364.1) and ns.Nav.path ~= nil and drawn > 0, string.format("after combat: tracking goes on (%.1f) and the dots are back (%d)", T.Z() or -1, drawn))
	ns.Nav.SetGoal(nil)
	for _ = 1, 3 do M.Step(0.1) end

	-- Round two -----------------------------------------------------------------------------------------------------
	-- priors alone never make a floor sure where there is another floor at all: with the game's flags off, Ironforge's
	-- hall (far likelier than the mountainside over it, which no walk reaches) is a guess
	for k in pairs(T.use) do T.use[k] = false end
	local floorSaid = {}
	ns.On("WW_FLOOR_CHANGED", function(_, sure, list) floorSaid[#floorSaid + 1] = { sure, #list } end)
	z = appear(0, -1216.9, -4961.1, 501.9)
	check(near(z, 501.9) and not T.Sure() and #T.Floors() >= 2,
		string.format("with no flags, where the path nodes are makes no floor sure (%d floors, the likeliest %d%%)", #T.Floors(), T.Confidence() * 100))
	-- the player says which: Candidates, Choose, /gpath floor, and the message
	local cands = T.Candidates()
	local hall
	for i, c in ipairs(cands) do if math.abs(c.z - 501.9) < 3 then hall = i end end
	check(#cands >= 2 and cands[1].name == "upper" and cands[#cands].name == "lower" and cands[1].z > cands[#cands].z and hall and cands[hall].current,
		string.format("Track.Candidates: %d floors, highest first, named, the tracked one marked", #cands))
	local other = hall == 1 and 2 or 1
	local picked = T.Choose(other)
	check(picked and T.Sure() and math.abs(T.Z() - cands[other].z) < 0.1 and floorSaid[#floorSaid] and floorSaid[#floorSaid][1] == true,
		"Track.Choose: the floor picked is tracked and sure, WW_FLOOR_CHANGED says so")
	T.Choose(hall)
	local n0 = #M.prints
	SlashCmdList.GUIDELIMEPATHFINDER("floor list")
	local listed = table.concat(M.prints, "\n", n0 + 1)
	check(near(T.Z(), 501.9) and listed:find("the one tracked", 1, true) and listed:find("to pick from", 1, true), "/gpath floor list names the floors")
	SlashCmdList.GUIDELIMEPATHFINDER("floor")
	check(not near(T.Z(), 501.9), "/gpath floor goes to the next floor")
	SlashCmdList.GUIDELIMEPATHFINDER("floor " .. hall)
	tz, d, bad = walkOn(501.9, 30)
	check(d > 15 and bad == 0 and T.Sure() and near(T.Z(), tz), string.format("  the picked floor is kept on the walk (%d yd, %d bad, %s, %.1f of %.1f)", d, bad, T.Sure() and "sure" or "not sure", T.Z() or -1, tz))
	check(T.Choose(99) == nil, "Track.Choose: nil for no such floor")
	for k in pairs(T.use) do T.use[k] = true end

	-- exact ground: Graph.DrawZ says a height only where the data was checked against the surface, and it is the grid's
	do
		local got, off, on, g = 0, 0, 0, 364.1
		for i = 0, 400 do -- down the road south
			local x, y = -2776.6 - 7.4 * i / 400, -5649.6 - 99.9 * i / 400
			g = G.GroundZ(0, x, y, g, 2) or g
			local dz = G.DrawZ(0, x, y, g)
			on = on + 1
			if dz then
				got = got + 1
				if math.abs(dz - g) > 0.5 then off = off + 1 end
			end
		end
		check(got > 200 and off == 0 and G.DrawZ(0, -2776.6, -5649.6, 300) == nil, string.format("Graph.DrawZ: %d of 401 points on a road are on checked ground, none off the walk grid's height; none 60 yd under it", got))
	end
	-- the hidden anchor and the beacon (the default: the game's picture of the waypoint is not shown)
	ns.db.gameMarker = nil
	M.instance, M.px, M.py, M.pz = 0, -2776.6, -5649.6, 364.1
	M.zone = { id = 1432, left = M.px + 2000, top = M.py + 2000, w = 4000, h = 4000 }
	T.Set(0, M.px, M.py, 364.1)
	setGoal(-2784, -5749.5, 0)
	for _ = 1, 60 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning then break end
	end
	M.facing, M.trueYaw, M.truePitch, M.zoom = math.pi, math.pi, 0.4, 10
	for _ = 1, 5 do M.Step(1 / 60) end
	do
		local p = ns.Nav.path
		local wx, wy = M.WaypointWorld()
		local wd = wx and math.sqrt((wx - M.px) ^ 2 + (wy - M.py) ^ 2) or 0
		check(ns.Marker.IsActive() and wd > 18 and wd < 70 and M.navIcon.alpha == 0 and M.navText.alpha == 0 and ns.Marker.GameVisualHidden(),
			string.format("the game's waypoint is an anchor %.0f yd ahead on the route, its picture hidden", wd))
		local bx, by, bz = ns.Dots.Beacon(p, 0, M.px, M.py)
		local g = bx and G.GroundZ(0, bx, by, p.z[p.k], 1)
		check(bx and math.sqrt((bx - p.x[p.k]) ^ 2 + (by - p.y[p.k]) ^ 2) < 2.3 and g and math.abs(bz - g) < 0.5,
			string.format("Dots.Beacon: on the next corner's ground (%.1f yd off the walk grid's height)", bx and g and math.abs(bz - g) or -1))
		local b = ns.Dots.beaconAt
		local tx, ty = nil, nil
		if b then tx, ty = M.TrueProject(b[1], b[2], b[3]) end
		check(b and (b[6] or (tx and math.abs(tx - b[4]) < 2 and math.abs(ty - b[5]) < 2)), "the beacon is drawn where the true camera sees its foot (or as a pin at the screen's edge)")
		-- walking on: the anchor keeps ahead (the game never counts it reached), and the camera solved from each new
		-- anchor agrees with the one before (the self-check)
		local ck = ns.Dots.check
		local n1, bad1, nearest, sets = ck.n, ck.bad, 1e9, M.waypointSets
		local a = math.atan2(p.x[p.k] - M.px, p.y[p.k] - M.py)
		for _ = 1, 600 do
			if ns.Nav.path ~= p or p.k >= p.n then break end
			a = math.atan2(p.x[p.k] - M.px, p.y[p.k] - M.py)
			M.px, M.py = M.px + math.sin(a) * 0.12, M.py + math.cos(a) * 0.12
			M.pz = G.GroundZ(0, M.px, M.py, M.pz, 1) or M.pz
			M.Step(1 / 60)
			wx, wy = M.WaypointWorld()
			if wx then nearest = math.min(nearest, math.sqrt((wx - M.px) ^ 2 + (wy - M.py) ^ 2)) end
		end
		check(M.waypoint ~= nil and nearest > 14 and M.waypointSets > sets, string.format("  walking on: the anchor moves on ahead (never nearer than %.0f yd)", nearest))
		check(ck.n > n1 and ck.bad == bad1 and not ck.off, string.format("  camera self-check: %d looks as the anchor moved, %d apart", ck.n - n1, ck.bad - bad1))
		-- a camera the model does not fit (its height two and a half yards off): one look that misses hides nothing,
		-- the marker moves the anchor again for a second look, and after two misses in a row nothing is drawn
		local h = ns.db.focusHeight
		local bad0, afterFirst, sets0 = ck.bad, nil, M.waypointSets
		local function frame(dt)
			ns.Dots.record = {}
			M.Step(dt)
			if afterFirst == nil and ck.bad == bad0 + 1 then afterFirst = { #ns.Dots.record, ck.off, M.waypointSets } end
			ns.Dots.record = nil
		end
		ns.db.focusHeight = h + 2.5
		M.px, M.py, M.pz = -2776.6, -5649.6, 364.1
		T.Set(0, M.px, M.py, 364.1)
		setGoal(-2784, -5749.5, 0)
		for _ = 1, 60 do
			frame(0.05)
			if ns.Nav.path and ns.Nav.path ~= p and ns.Nav.path.graph and not ns.Nav.planning then break end
		end
		p = ns.Nav.path
		for _ = 1, 900 do
			if ns.Nav.path ~= p or p.k >= p.n or ck.off then break end
			a = math.atan2(p.x[p.k] - M.px, p.y[p.k] - M.py)
			M.px, M.py = M.px + math.sin(a) * 0.12, M.py + math.cos(a) * 0.12
			M.pz = G.GroundZ(0, M.px, M.py, M.pz, 1) or M.pz
			frame(1 / 60)
		end
		check(afterFirst and afterFirst[1] > 0 and not afterFirst[2], "  a camera two and a half yards off the model: the first look apart hides nothing")
		ns.Dots.record = {}
		M.Step(1 / 60)
		local hiddenDots = #ns.Dots.record
		ns.Dots.record = nil
		check(ck.bad >= bad0 + 2 and ck.off and hiddenDots == 0 and ns.Dots.beaconAt == nil and ns.db.navSense.camera and ns.db.navSense.camera[2] >= 2
			and tostring(ns.Dots.why):find("does not fit", 1, true),
			string.format("  the marker asks for a second look (%d anchor moves); two apart in a row: nothing is drawn, and Dots.why says so (%s)",
				M.waypointSets - (afterFirst and afterFirst[3] or sets0), tostring(ns.Dots.why)))
		-- the camera fits again: standing still, the anchor keeps moving for another look, and the dots are back
		ns.db.focusHeight = h
		local back
		for i = 1, 600 do
			ns.Dots.record = {}
			M.Step(1 / 60)
			local n = #ns.Dots.record
			ns.Dots.record = nil
			if n > 0 then back = i / 60 break end
		end
		check(back and back <= 5 and not ck.off and ns.Dots.why == nil,
			string.format("  the camera fits again: the dots are back %.1f s later without a step walked", back or -1))
		ck.off, ck.streak = false, 0
		for i = #ck.recent, 1, -1 do ck.recent[i] = nil end
		-- a low frame rate with the camera turning slowly: no look is taken for a miss (the turn between two frames is
		-- many pixels there, which is no fault of the camera model)
		M.px, M.py, M.pz = -2776.6, -5649.6, 364.1
		T.Set(0, M.px, M.py, 364.1)
		setGoal(-2784, -5749.4, 0)
		for _ = 1, 60 do
			M.Step(0.05)
			if ns.Nav.path and ns.Nav.path ~= p and ns.Nav.path.graph and not ns.Nav.planning then break end
		end
		p = ns.Nav.path
		local n2, bad2, shown, frames = ck.n, ck.bad, 0, 0
		for i = 1, 240 do
			if ns.Nav.path ~= p or p.k >= p.n then break end
			a = math.atan2(p.x[p.k] - M.px, p.y[p.k] - M.py)
			M.px, M.py = M.px + math.sin(a) * 0.58, M.py + math.cos(a) * 0.58 -- 7 yards a second at 12 frames a second
			M.pz = G.GroundZ(0, M.px, M.py, M.pz, 1) or M.pz
			local turn = 0.25 / 12 -- a quarter of a radian a second, to and fro
			if i % 80 >= 40 then turn = -turn end
			M.trueYaw = M.trueYaw + turn
			ns.Dots.record = {}
			M.Step(1 / 12)
			frames, shown = frames + 1, shown + (#ns.Dots.record > 0 and 1 or 0)
			ns.Dots.record = nil
		end
		check(ck.bad == bad2 and not ck.off and shown >= frames * 0.6,
			string.format("  12 frames a second, the camera turning slowly: %d looks, %d apart, dots on %d of %d frames", ck.n - n2, ck.bad - bad2, shown, frames))
		-- the camera read backwards (the nameplate probe's line of sight): the line through the point on screen where the
		-- game draws its waypoint passes through the waypoint's spot in the world
		do
			for _ = 1, 3 do M.Step(1 / 60) end
			local camNow = ns.Dots.Camera()
			local navF = C_Navigation.GetFrame()
			local nx, ny = navF:GetCenter()
			local k = navF:GetEffectiveScale() / UIParent:GetEffectiveScale()
			local ox, oy, oz, dx, dy, dz = ns.Dots.Ray(nx * k, ny * k)
			local mx, my = M.WaypointWorld()
			local mz = camNow and camNow.pz or 0
			local off = -1
			if ox then
				local t = (mx - ox) * dx + (my - oy) * dy + (mz - oz) * dz
				off = math.sqrt((ox + dx * t - mx) ^ 2 + (oy + dy * t - my) ^ 2 + (oz + dz * t - mz) ^ 2)
			end
			check(camNow and ox and off >= 0 and off < 0.3 and math.abs(dx * dx + dy * dy + dz * dz - 1) < 1e-6,
				string.format("  Dots.Ray: the line of sight through the waypoint's place on screen passes %.2f yd from the waypoint", off))
		end
		M.trueYaw = math.pi
		ck.off, ck.streak = false, 0
		for i = #ck.recent, 1, -1 do ck.recent[i] = nil end
		-- the anchor has to be on screen: with the camera turned so far that the route's point 35 yards ahead is off
		-- it, the marker takes a point of the route the camera can see, and the dots stay
		M.px, M.py, M.pz = -2776.6, -5649.6, 364.1
		T.Set(0, M.px, M.py, 364.1)
		setGoal(-2784, -5749.3, 0)
		for _ = 1, 60 do
			M.Step(0.05)
			if ns.Nav.path and ns.Nav.path ~= p and ns.Nav.path.graph and not ns.Nav.planning then break end
		end
		p = ns.Nav.path
		for _ = 1, 30 do M.Step(1 / 60) end
		local wx0, wy0 = M.WaypointWorld()
		local far = wx0 and math.sqrt((wx0 - M.px) ^ 2 + (wy0 - M.py) ^ 2) or 0
		local toAnchor = wx0 and math.atan2(wx0 - M.px, wy0 - M.py) or 0
		local turned
		for _, deg in ipairs({ 56, 60, 64, -56, -60, -64 }) do -- far enough that the anchor is off screen, the route nearer by is not
			M.trueYaw = toAnchor + math.rad(deg)
			M.UpdateNav()
			local nearX, nearY = M.px + (wx0 - M.px) * 19 / far, M.py + (wy0 - M.py) * 19 / far
			local sx = M.TrueProject(nearX, nearY, M.pz)
			if M.navClamped and sx and sx > M.W * 0.03 and sx < M.W * 0.97 then turned = deg break end
		end
		local seenDots, moved = 0, false
		if turned then
			for _ = 1, 240 do
				ns.Dots.record = {}
				M.Step(1 / 60)
				seenDots = math.max(seenDots, #ns.Dots.record)
				ns.Dots.record = nil
				if seenDots > 0 then break end
			end
			local wx1, wy1 = M.WaypointWorld()
			moved = wx1 and math.sqrt((wx1 - wx0) ^ 2 + (wy1 - wy0) ^ 2) > 3 and not M.navClamped
		end
		check(turned and moved and seenDots > 0, string.format("  the anchor %.0f yd ahead is off screen (the camera %s degrees round): the marker takes a spot the camera can show, %d dots",
			far, tostring(turned), seenDots))
		M.trueYaw = math.pi
		ck.off, ck.streak = false, 0
		for i = #ck.recent, 1, -1 do ck.recent[i] = nil end
	end
	-- the player's own height: on checked ground its height; beside a wall or a kerb, where the square under the feet
	-- cannot be checked, the tracked height when checked ground a step away is level with it; else nothing is drawn
	do
		local exact, level, none
		for dy = -60, 60, 1.5 do
			for dx = -60, 60, 1.5 do
				local x, y = -2776.6 + dx, -5649.6 + dy
				local z = G.GroundZ(0, x, y, 364.1, 40)
				if z then
					local dz = G.DrawZ(0, x, y, z)
					local near = false
					for k = 1, 8 do
						local d = G.DrawZ(0, x + 1.5 * math.sin(k * math.pi / 4), y + 1.5 * math.cos(k * math.pi / 4), z)
						near = near or (d and math.abs(d - z) <= 0.35)
					end
					if dz and math.abs(dz - z) <= 1 then exact = exact or { x, y, z, dz }
					elseif near then level = level or { x, y, z }
					else none = none or { x, y, z } end
				end
			end
		end
		local function feet(c)
			T.Set(0, c[1], c[2], c[3])
			return ns.Dots.PlayerZ(0, c[1], c[2])
		end
		check(exact and feet(exact) == exact[4], "Dots.PlayerZ: on checked ground, its height")
		check(level and feet(level) == level[3], "  beside checked ground that is level with the tracked height: the tracked height")
		check(none and feet(none) == nil, "  on ground that is not checked with none level beside it: nothing is drawn")
		M.px, M.py, M.pz = -2776.6, -5649.6, 364.1
		T.Set(0, M.px, M.py, 364.1)
	end
	-- what kept the dots off, for /gpath status and the report
	do
		local lines = ns.Dots.Lines()
		check(#lines == 2 and lines[1]:find("^ground path: ") and lines[1]:find("camera self%-check %d+ looks, %d+ apart") and lines[2]:find("drawn %d+%%"),
			"Dots.Lines: drawn or why not, the self-check, and the session's tally (" .. tostring(lines[2]) .. ")")
		local t, sum = ns.Dots.tally, 0
		for _, v in pairs(t) do sum = sum + v end
		check(t.drawn > 5 and sum > t.drawn and t["switched off"] == nil and t["no route"] == nil, string.format("  the tally counts seconds on a route: %.0f drawn of %.0f", t.drawn, sum))
	end
	-- an error while drawing: a pause, WW_ERROR on the bus, and drawing again after
	do
		local errs = {}
		ns.On("WW_ERROR", function(_, where, msg) errs[#errs + 1] = where .. ": " .. tostring(msg) end)
		local getFrame = C_Navigation.GetFrame
		C_Navigation.GetFrame = function() error("boom") end
		for _ = 1, 5 do M.Step(1 / 60) end
		C_Navigation.GetFrame = getFrame
		check(ns.Dots.errors == 1 and #errs == 1 and errs[1]:find("Nav/Dots", 1, true) and errs[1]:find("boom", 1, true), "an error in the dots: counted once, sent as WW_ERROR, drawing paused")
		M.now = M.now + 6
		ns.Dots.record = {}
		for _ = 1, 3 do M.Step(1 / 60) end
		local back = #ns.Dots.record
		ns.Dots.record = nil
		check(back > 0, string.format("  and they are back after the pause (%d dots)", back))
	end
	-- a waypoint another add-on places is not taken for the player's pin
	do
		M.addonsLoaded.TomTom = true
		local goal = ns.Nav.Goal()
		C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(M.zone.id, 0.3, 0.3))
		for _ = 1, 5 do M.Step(0.1) end
		local wp = M.waypoint
		check(wp and math.abs(wp.position.x - 0.3) < 1e-6 and not (ns.Nav.service and ns.Nav.service.pin) and ns.Nav.Goal() == goal and not ns.Marker.IsActive(),
			"another add-on's waypoint (TomTom loaded, the map closed) is left alone: not the goal, not moved")
		WorldMapFrame = { IsShown = function() return true end }
		C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(M.zone.id, 0.31, 0.31))
		for _ = 1, 5 do M.Step(0.1) end
		check(ns.Nav.service and ns.Nav.service.pin, "a pin placed with the world map open is the player's: the goal")
		WorldMapFrame = nil
		M.addonsLoaded.TomTom = nil
		ns.Nav.StopPin()
		C_Map.ClearUserWaypoint()
	end
	ns.Nav.SetGoal(nil)
	for _ = 1, 3 do M.Step(0.1) end
	ns.db.gameMarker = true

	-- cost: an update a tenth of a second while running, on the real data, and no garbage
	T.Set(0, -2776.6, -5649.6, 364.1)
	local x, y, a = -2776.6, -5649.6, 0
	for i = 1, 200 do T.Update(x, y + math.abs(i % 40 - 20) * 0.7, 0) end -- (the cells around are decoded)
	collectgarbage("collect")
	collectgarbage("stop")
	local kb, t0, n = collectgarbage("count"), os.clock(), 4000
	for i = 1, n do
		M.now = M.now + 0.1
		T.Update(x, y + math.abs(i % 40 - 20) * 0.7, 0)
	end
	local ms, grew = (os.clock() - t0) * 1000 / n, collectgarbage("count") - kb
	collectgarbage("restart")
	check(ms < 0.3 and grew < 16, string.format("Track.Update costs %.3f ms a call (under 0.3) and leaves %.1f KB of garbage in %d calls", ms, grew, n))
	check(G.Has(2991) and G.HasGround(2991), "Zephras Isle's data loads when asked for")
end

-- slash commands do not error
for _, cmd in ipairs({ "status", "dots", "dots", "fov 95", "fov 0", "help", "reroute", "beacon", "beacon", "floor list" }) do SlashCmdList.GUIDELIMEPATHFINDER(cmd) end
check(true, "slash commands run")
do -- the developer's commands are in /gpath help only with /gpath debug on
	local function helpHas(word)
		M.prints = {}
		SlashCmdList.GUIDELIMEPATHFINDER("help")
		for _, l in ipairs(M.prints) do if l:find("/gpath " .. word .. " ", 1, true) then return true end end
		return false
	end
	local plainHelp = not helpHas("probe") and not helpHas("fov") and not helpHas("debug") and helpHas("reroute") and helpHas("floor") and not helpHas("replan")
	SlashCmdList.GUIDELIMEPATHFINDER("debug")
	local devHelp = helpHas("probe") and helpHas("fov") and helpHas("debug")
	SlashCmdList.GUIDELIMEPATHFINDER("debug")
	check(plainHelp and devHelp and not helpHas("probe"), "/gpath help: reroute and floor; probe, fov and the like only while debug is on")
	-- /gpath probe plates [seconds] [note]: the nameplate probe (Map/Nameplates.lua, not loaded with navigation alone;
	-- tests/test_tracker.lua has what it records)
	SlashCmdList.GUIDELIMEPATHFINDER("debug")
	M.prints = {}
	local okNone = pcall(SlashCmdList.GUIDELIMEPATHFINDER, "probe plates by the inn")
	local saidNone = M.prints[#M.prints] or ""
	local got
	ns.Nameplates = { Probe = function(arg) got = arg end }
	SlashCmdList.GUIDELIMEPATHFINDER("probe plates 20 by the inn")
	ns.Nameplates = nil
	SlashCmdList.GUIDELIMEPATHFINDER("debug")
	check(okNone and saidNone:find("not loaded", 1, true) and got == "20 by the inn", "/gpath probe plates [seconds] [note] goes to the nameplate probe (and says so where that part is not loaded)")
end
SlashCmdList.GUIDELIMEPATHFINDER("style roads")
local styled = ns.db.routeStyle == "roads" and ns.Graph.RouteStyle() == "roads"
SlashCmdList.GUIDELIMEPATHFINDER("style nonsense")
check(styled and ns.db.routeStyle == "balanced" and ns.Graph.RouteStyle() == "balanced",
	"/gpath style sets the route style and saves it; an unknown one is Balanced (the default)")
SlashCmdList.GUIDELIMEPATHFINDER("nav")
check(ns.db.enabled == false, "/gpath nav turns navigation off")
SlashCmdList.GUIDELIMEPATHFINDER("nav")
-- slices: a coroutine runs a little each frame until done
local steps = 0
ns.Later(function(n) for _ = 1, n do steps = steps + 1 coroutine.yield(true) end end, 3)
M.Step(0.01)
local first = steps
for _ = 1, 5 do M.Step(0.01) end
check(first == 1 and steps == 3, string.format("ns.Later: one slice per frame when it yields true (%d after a frame, %d after six)", first, steps))

print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
