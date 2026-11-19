local ADDON, ns = ...

-- Walkable-path graphs, one per continent (instance ID), generated offline from the game's terrain,
-- buildings and doodads (tools/navbuild.cpp builds a navmesh and the graph, tools/pack.py packs it). Each
-- continent's data is a load-on-demand addon of its own (DATA_ADDON), loaded the first time that continent is
-- asked for: only the one you are on takes memory. Its data comes in files of at most 20 MB (pack.py's
-- write_parts), the last of which calls Graph.Register with the whole table; the walk grid's, the steep grid's and
-- the tags' data may be lists of pieces cut between cells (cellData).
-- Every edge is a straight line that was checked to be walkable (small props like trees aside), so a path
-- is just a list of corners. Data is packed into base-64 strings and read in place.
--
--   nodes: n records of 14 chars: x(3) y(3) z(3) flags(1: 1 indoor, 2 swim, 4 where an NPC or object stands) firstEdge(4)
--   edges: e records of 4 chars:  neighbour(3: its low 18 bits) flags(1: 1 swims, 2 crosses a narrow walkway;
--          above those 2 bits, the neighbour's bits above 18)
--   cells: c records of 10 chars: cellKey(4) firstNode(4) count(2)   (nodes are sorted by cell)
--   ground (optional): e records of 2 chars, the ground each edge is on (route styles, below)
-- Coordinates are HereBeDragons world coordinates (x west-positive, y north-positive), stored as
-- (v + 17100) * 4; z as (z + 4000) * 4.

local Graph = {}
ns.Graph = Graph

-- WoW: Forever runs the restricted client: in combat some API returns are "secret" values that may be passed on but
-- never compared or computed with (doing so is an error). ns.Plain(v): v is there and can be used.
-- (Compat.lua's when it is loaded.)
ns.Plain = ns.Plain or function(v)
	local secret = issecretvalue
	return v ~= nil and not (secret and secret(v))
end

local byte, floor, sqrt, abs, min, max, huge = string.byte, math.floor, math.sqrt, math.abs, math.min, math.max, math.huge
local yield, create, resume, status = coroutine.yield, coroutine.create, coroutine.resume, coroutine.status

local ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local DEC = {}
for i = 1, 64 do DEC[byte(ALPHA, i)] = i - 1 end

local OFFSET_XY, OFFSET_Z, Q = 17100, 4000, 4
local NODE_W, EDGE_W, CELL_W = 14, 4, 10
local NODE_INDOOR, NODE_SWIM, NODE_POI = 1, 2, 4
-- edge cost multipliers by edge flag (low 3 bits), as navbuild's: 0 walk, 1 swim, 2 narrow walkway, 3 both
-- (a ghost walks on the water: Graph.SetThreat)
local SWIM = 2.5
local MULT = { [0] = 1, [1] = SWIM, [2] = 2.5, [3] = 2.5 }
-- yards from the target within which a quest giver's, quest object's or service's nodes are its goals: navbuild
-- puts them where a player can stand to talk to it, up to 5 yards off (behind a counter: in front of it)
local POI_REACH = 6
local SWIM_GOAL = 15 -- yards a goal in the water counts as farther than one on land
local HEURISTIC_WEIGHT = 1.15
-- yards every leg costs on top of its length (navbuild's LEG_COST): of two routes about as long, the one with
-- fewer, longer straight legs, which is less to steer
local LEG_COST = 10
local BACK_COST = 4 -- per yard a route walks back over its first or last leg (behind the start, past the goal)
local LAYER_GAP = 8 -- yards of height between a node and the player before the node counts as another layer
local FRAME_BUDGET_MS = 4

local DATA_ADDON = { [0] = "Guidelime_Pathfinder_Azeroth", [1] = "Guidelime_Pathfinder_Kalimdor", [2991] = "Guidelime_Pathfinder_Zephras" }
-- The data add-ons load on demand, and loading one takes a moment (tens of megabytes: about a quarter of a second
-- to parse, more to read from disk), so: the continent the player is on loads behind the loading screen
-- (PLAYER_ENTERING_WORLD), a trip's other continent when the trip is planned (Graph.Preload: before boarding), never
-- in combat (it waits for the fight's end), and a continent first asked for at any other time loads then (once, out
-- of combat). Every load's time, memory and failure is kept (Graph.LoadInfo, GuidelimePathfinderDB.loads); a data add-on that
-- cannot load is said once, and tried again every RETRY seconds (the player may have enabled it meanwhile).
local RETRY = 20
local NAMES = { [0] = "the Eastern Kingdoms", [1] = "Kalimdor", [2991] = "Zephras" }
local WHY = { DISABLED = "it is disabled: enable it in the add-on list", MISSING = "it is not installed",
	INTERFACE_VERSION = "it is out of date: enable \"load out of date add-ons\" or update it", CORRUPT = "its files are damaged: install it again",
	-- (one of its files is missing: an install half done, or the game still reads the file list from before an update)
	NO_DATA = "a file of it is missing: restart the game, or install it again" }
local loads = {} -- [instance] = { addon, loaded, failed, reason, ms, kb, tries, queued, at, retryAt, said }
local graphs
local function loadData(instance)
	local name = DATA_ADDON[instance]
	local info = loads[instance]
	if not info then
		info = { addon = name, tries = 0 }
		loads[instance] = info
	end
	if info.loaded then return end
	local now = GetTime and GetTime() or 0
	if info.failed and now < (info.retryAt or 0) then return end
	local combat = InCombatLockdown and InCombatLockdown()
	if combat then -- (a hidden value counts as a fight)
		info.queued = true
		return
	end
	info.queued = nil
	local load = C_AddOns and C_AddOns.LoadAddOn or LoadAddOn
	local t0 = debugprofilestop and debugprofilestop()
	local m0 = collectgarbage("count")
	local ok, loaded, reason
	if load then ok, loaded, reason = pcall(load, name) else ok, loaded, reason = true, false, "MISSING" end
	info.tries = info.tries + 1
	info.ms = t0 and debugprofilestop() - t0 or nil
	info.kb = collectgarbage("count") - m0
	info.at = time and time() or nil
	if ok and rawget(graphs, instance) then
		info.loaded, info.failed, info.reason = true, nil, nil
	else
		info.failed, info.retryAt = true, now + RETRY
		info.reason = not ok and tostring(loaded) or (type(reason) == "string" and reason) or (loaded and "NO_DATA") or "FAILED"
		if not info.said and ns.Print then
			info.said = true
			ns.Print(format("the path data for %s (add-on %s) did not load: %s. Until it does, routes there are straight lines.",
				NAMES[instance] or name, name, WHY[info.reason] or info.reason))
		end
	end
	local db = ns.db
	if db then
		db.loads = db.loads or {}
		db.loads[name] = { ms = info.ms, kb = info.kb, reason = info.reason, at = info.at, tries = info.tries }
	end
end
graphs = setmetatable({}, { __index = function(t, instance)
	if not DATA_ADDON[instance] then return end
	local info = loads[instance]
	if info and info.loaded then return end
	loadData(instance)
	return rawget(t, instance)
end })

-- Loads a continent's data now if it is not loaded (after the fight, in combat). True when it is there.
function Graph.Preload(instance)
	return graphs[instance] ~= nil
end

-- Every data add-on asked for so far: [instance] = { addon, loaded, failed, reason (the game's: "DISABLED",
-- "MISSING"...), ms (the load's time), kb (memory it took), tries, queued (waiting for the fight's end), at }.
function Graph.LoadInfo()
	return loads
end

local function preloadHere()
	local HBD = ns.HBD
	if not (HBD and HBD.GetPlayerWorldPosition) then return end
	local a = UnitPosition and UnitPosition("player")
	if a ~= nil and not ns.Plain(a) then return end
	local ok, _, _, instance = pcall(HBD.GetPlayerWorldPosition, HBD)
	if ok and instance and DATA_ADDON[instance] then Graph.Preload(instance) end
end
if ns.On then
	pcall(ns.On, "PLAYER_ENTERING_WORLD", preloadHere)
	pcall(ns.On, "PLAYER_REGEN_ENABLED", function()
		for instance, info in pairs(loads) do
			if info.queued then Graph.Preload(instance) end
		end
	end)
end
local layersAt -- every walkable layer's height at a spot, from the walk grid (below)
local walkLine -- Graph.Walk's straight walk on the walk grid (below)
local otherStarts -- where else a route from a spot may start when none goes from its floor (below)
local openWalk -- whether a straight line is one walk over open ground (below, with the walk grid's tags)
-- (off: routes as the search finds them, from node to node: for tests and tools that compare)
local straightening = true
function Graph.SetStraightening(on) straightening = on and true or false end

local function v3(s, p)
	local a, b, c = byte(s, p, p + 2)
	return (DEC[a] * 64 + DEC[b]) * 64 + DEC[c]
end

local function v2(s, p)
	local a, b = byte(s, p, p + 1)
	return DEC[a] * 64 + DEC[b]
end

local function v4(s, p)
	local a, b, c, d = byte(s, p, p + 3)
	return ((DEC[a] * 64 + DEC[b]) * 64 + DEC[c]) * 64 + DEC[d]
end

-- Route styles (Graph.SetRouteStyle; Polestar's idea and numbers, its Routing/Costs.lua, fitted to ours): a yard
-- costs more or less by the ground it is on: road (the client paints it with a road texture: tools/roads.py), a
-- gentle grade along the way (30 to 40 degrees) or a steep one (40 and more), checked in that order steep, road,
-- gentle. A yard here is already a yard up and down hill (a 45-degree climb costs 1.41 times its flat length), as
-- Polestar's Fastest prices steep ground 1.2: so Fastest is that alone (the routes are what they were), and the
-- other styles are Polestar's over its Fastest (Balanced: steep 2.5 / 1.2; Roads: 4 / 1.2). A swim costs its own
-- (SWIM) times what gentle ground does in the style (`swim`): no style sends a player into the water to spare him a
-- hill (Balanced as Polestar's swims are dearer than its steep ground; without, 6 % of a route round Lake Everstill
-- was a swim). Narrow walkways and indoors keep their own costs. The graph's edges have their ground in the data (`ground`, per directed edge 2
-- chars: the shares of its yards on road, gentle and steep ground in fifteenths, 4 bits each from the top; pack.py's
-- edge_ground), a straight line over open ground gets it from the walk grid's tags and heights (openWalk); the search's
-- heuristic is scaled by the cheapest multiplier. Data without `ground` routes as Fastest.
local STYLES = {
	fastest = { road = 1, gentle = 1, steep = 1, swim = 1 },
	balanced = { road = 0.8, gentle = 1.3, steep = 2.1, swim = 1.3 },
	roads = { road = 0.5, gentle = 1.6, steep = 3.3, swim = 1.6 },
}
local styleName, style = "balanced", STYLES.balanced
local GROUND = {} -- [an edge's ground code] = what a yard of it costs in the style
function Graph.SetRouteStyle(name)
	if not STYLES[name] then name = "balanced" end
	styleName, style = name, STYLES[name]
	if MULT[1] ~= 1 then MULT[1] = SWIM * style.swim end -- (1: a ghost walks on the water)
	for c = 0, 4095 do
		GROUND[c] = 1 + (floor(c / 256) * (style.road - 1) + floor(c / 16) % 16 * (style.gentle - 1) + c % 16 * (style.steep - 1)) / 15
	end
	return name
end
Graph.SetRouteStyle(styleName)
function Graph.RouteStyle() return styleName end
local function styleMin() return min(1, style.road, style.gentle, style.steep) end
local function edgeGround(g, j)
	local s = g.ground
	return s and GROUND[v2(s, j * 2 + 1)] or 1
end

-- called by the data addons (through the global Waywise, Init.lua)
function Graph.Register(instance, g)
	graphs[instance] = g
	for _, other in pairs(graphs) do other.reach = nil end -- (the pieces its rides land on are worked out again)
end

function Graph.Has(instance)
	local g = graphs[instance]
	return g ~= nil and (g.n or 0) > 0
end

-- Node ids are 1-based in Lua; the packed data is 0-based.
local function decodeNodes(g)
	if g.x then return end
	local s, n = g.nodes, g.n
	local gx, gy, gz, gf = {}, {}, {}, {}
	for i = 1, n do
		local p = (i - 1) * NODE_W + 1
		gx[i] = v3(s, p) / Q - OFFSET_XY
		gy[i] = v3(s, p + 3) / Q - OFFSET_XY
		gz[i] = v3(s, p + 6) / Q - OFFSET_Z
		gf[i] = DEC[byte(s, p + 9)]
		if i % 4000 == 0 and coroutine.running() then yield() end
	end
	g.x, g.y, g.z, g.f = gx, gy, gz, gf
end

local function edgeRange(g, id)
	local p = (id - 1) * NODE_W + 11
	local first = v4(g.nodes, p)
	local last = id < g.n and v4(g.nodes, p + NODE_W) or g.e
	return first, last -- 0-based, [first, last)
end

local function edgeAt(g, j)
	local p = j * EDGE_W + 1
	local c = DEC[byte(g.edges, p + 3)] -- 2 flag bits, then the neighbour's bits above its 18 in 3 chars
	local fl = c % 4
	return v3(g.edges, p) + 1 + (c - fl) * 65536, fl
end

local function edgeFlag(g, a, b)
	local first, last = edgeRange(g, a)
	for j = first, last - 1 do
		local v, fl = edgeAt(g, j)
		if v == b then return fl, j end
	end
end

local function cellNodes(g, cx, cy)
	local key = cx + cy * 1024
	local s, lo, hi = g.cells, 0, g.c - 1
	while lo <= hi do
		local mid = floor((lo + hi) / 2)
		local p = mid * CELL_W + 1
		local k = v4(s, p)
		if k == key then return v4(s, p + 4) + 1, v2(s, p + 8) end
		if k < key then lo = mid + 1 else hi = mid - 1 end
	end
end

-- Up to `count` nodes nearest to (x, y), as {id, distance} sorted by distance.
-- indoors (from IsIndoors()) breaks ties between stacked floors and caves under open ground.
-- The `count` nodes nearest to (x, y), as { id, distance, score }. With z (the player's ground height) nodes on
-- another layer score far worse: Ironforge's halls lie under walkable mountainside. Without z, the game's
-- indoor flag is a weak hint only (it says outdoors in Ironforge, whose halls are indoor in the map data).
local function nearest(g, x, y, count, indoors, z)
	local cs = g.cs
	local cx, cy = floor((x + OFFSET_XY) / cs), floor((y + OFFSET_XY) / cs)
	local found = {}
	for _, r in ipairs({ 1, 2, 4 }) do
		local fit = 0
		for dy = -r, r do
			for dx = -r, r do
				local first, cnt = cellNodes(g, cx + dx, cy + dy)
				if first then
					for id = first, first + cnt - 1 do
						local ddx, ddy = g.x[id] - x, g.y[id] - y
						local d = sqrt(ddx * ddx + ddy * ddy)
						local score = d
						if z then
							local dz = abs(g.z[id] - z)
							if dz > LAYER_GAP then score = score + 3 * dz else fit = fit + 1 end
						else
							if indoors ~= nil and ((g.f[id] % 2 == NODE_INDOOR) ~= indoors) then score = score + 3 end
							fit = fit + 1
						end
						found[#found + 1] = { id, d, score }
					end
				end
			end
		end
		if fit >= count or r == 4 then break end
		wipe(found)
	end
	table.sort(found, function(a, b) return a[3] < b[3] end)
	for i = count + 1, #found do found[i] = nil end
	return found
end

-- Binary heap of node ids keyed by f-score (parallel arrays).
local function heapPush(hk, hv, n, key, val)
	n = n + 1
	local i = n
	while i > 1 do
		local parent = floor(i / 2)
		if hk[parent] <= key then break end
		hk[i], hv[i] = hk[parent], hv[parent]
		i = parent
	end
	hk[i], hv[i] = key, val
	return n
end

local function heapPop(hk, hv, n)
	local topK, topV = hk[1], hv[1]
	local lastK, lastV = hk[n], hv[n]
	hk[n], hv[n] = nil, nil
	n = n - 1
	local i = 1
	while true do
		local c = i * 2
		if c > n then break end
		if c < n and hk[c + 1] < hk[c] then c = c + 1 end
		if lastK <= hk[c] then break end
		hk[i], hv[i] = hk[c], hv[c]
		i = c
	end
	if n > 0 then hk[i], hv[i] = lastK, lastV end
	return topK, topV, n
end

local function flag(f, bit) return floor(f / bit) % 2 == 1 end

local reachablePieces -- (below)
-- Where a route may end near (tx, ty). A quest giver, quest object or town service has a node on every walkable
-- layer where it stands (a pier's deck, the ground under it, an inn's upper floor): all of them are goals, on tz's
-- layer if any is, and the search ends at the one it reaches cheapest. Anywhere else the nearest nodes, land
-- before water: the nearest node to a spot on a pier can be in the sea beside it. Without tz, nodes on a level the
-- ground at the spot itself has come first: a dungeon's door down a pit, not the hall floor at the pit's edge.
local OFF_SPOT = 30 -- yards a goal node on no level of the spot counts as farther
local GOAL_WALK = 10 -- yards off the target from which a goal's straight line to it is checked as a walk (search)
local GOAL_REACH = 40 -- yards within which a node of a reachable piece is a goal beside nearer ones of a sealed piece
local GOAL_FAR = 80 -- yards within which one is, with none nearer, when its straight line to the spot is a walk
local function goalNodes(g, tx, ty, tz)
	local found = nearest(g, tx, ty, 24, nil, tz)
	local poi, onLayer = {}, {}
	for _, c in ipairs(found) do
		if c[2] <= POI_REACH and flag(g.f[c[1]], NODE_POI) then
			poi[#poi + 1] = c
			if c[3] == c[2] then onLayer[#onLayer + 1] = c end
		end
	end
	-- (its nodes all on a piece no player gets to: the NPC's node was put on the ground sealed under its street; then
	-- the nodes of a reachable piece near the spot are goals beside them, below)
	local reach0 = g.comps and reachablePieces(g)
	local function someReachable(list)
		if not reach0 then return true end
		for _, c in ipairs(list) do
			if reach0[v2(g.comps, (c[1] - 1) * 2 + 1)] then return true end
		end
		return false
	end
	if #onLayer > 0 and someReachable(onLayer) then return onLayer end
	if #poi > 0 and someReachable(poi) then return poi end -- on the level of the NPC's height where known (tools/pois.py), so over a guessed tz
	local here = not tz and layersAt(g, tx, ty)
	for _, c in ipairs(found) do
		if flag(g.f[c[1]], NODE_SWIM) then c[3] = c[3] + SWIM_GOAL end
		if here and #here > 0 then
			local onOne = false
			for _, z in ipairs(here) do onOne = onOne or abs(g.z[c[1]] - z) <= LAYER_GAP end
			if not onOne then c[3], c.off = c[3] + OFF_SPOT, true end
		end
	end
	table.sort(found, function(a, b) return a[3] < b[3] end)
	-- the three nearest, and the three nearest on pieces a player gets to when those are others (the street over the
	-- ground sealed under it: search's narrow() keeps the right ones for where the route starts)
	local reach = g.comps and reachablePieces(g)
	local out, extra = {}, 0
	for i, c in ipairs(found) do
		if i <= 3 then out[#out + 1] = c
		elseif reach and extra < 3 and c[2] <= GOAL_REACH and reach[v2(g.comps, (c[1] - 1) * 2 + 1)] then
			extra = extra + 1
			out[#out + 1] = c
		end
	end
	if reach and extra == 0 and not tz then
		-- none among the nearest (the sealed ground's nodes can be many and near): the nearest on each level of the spot
		for _, z in ipairs(here or layersAt(g, tx, ty)) do
			for _, c in ipairs(nearest(g, tx, ty, 4, nil, z)) do
				if extra < 3 and c[3] == c[2] and c[2] <= GOAL_REACH and reach[v2(g.comps, (c[1] - 1) * 2 + 1)] then
					local dup = false
					for _, o in ipairs(out) do dup = dup or o[1] == c[1] end
					if not dup then extra = extra + 1; out[#out + 1] = c end
				end
			end
		end
	end
	if reach then
		local n = 0
		for i = 1, min(3, #found) do
			if reach[v2(g.comps, (found[i][1] - 1) * 2 + 1)] then n = n + 1 end
		end
		if n == min(3, #found) then for i = #out, 4, -1 do out[i] = nil end end -- (nothing to add: the nearest are fine)
		-- still none a player gets to (Shadowfang Keep's door at the end of a bridge with no node on it, the nearest
		-- ones past the door, inside the dungeon): the nearest of a reachable piece within GOAL_FAR whose straight
		-- line to the spot is a walk on the walk grid, arriving on the spot's floor
		local any = false
		for _, c in ipairs(out) do any = any or reach[v2(g.comps, (c[1] - 1) * 2 + 1)] end
		if not any and g.wc then
			local added = 0
			for _, c in ipairs(nearest(g, tx, ty, 48, nil, tz)) do
				if added < 3 and c[2] <= GOAL_FAR and reach[v2(g.comps, (c[1] - 1) * 2 + 1)] then
					local z, fell, lost, steep = walkLine(g, g.x[c[1]], g.y[c[1]], g.z[c[1]], tx, ty)
					if not (fell or lost or steep) and (not tz or abs(z - tz) <= LAYER_GAP) then
						added = added + 1
						out[#out + 1] = c
					end
				end
			end
		end
	end
	-- A goal on a level of the spot that a player gets to: then none on another level (the search ends at the goal
	-- it reaches cheapest, which from the hall floor is the one at the pit's edge, not the door down the pit;
	-- being ranked behind is not enough when fewer than three nodes of the spot's own level are near).
	local onSpot = false
	for _, c in ipairs(out) do onSpot = onSpot or (not c.off and (not reach or reach[v2(g.comps, (c[1] - 1) * 2 + 1)])) end
	if onSpot then
		local kept = {}
		for _, c in ipairs(out) do
			if not c.off then kept[#kept + 1] = c end
		end
		out = kept
	end
	return out
end

-- Hostile mobs as traffic (tools/mobs.py; packed by cell like the nodes):
--   mobs:   m records of 14 chars: x(3) y(3) z(3) minLevel(1) maxLevel(1) detection(1) wander(1) flags(1)
--   mcells: records of 10 chars: cellKey(4) firstMob(3) count(3)
-- flags: 1 hostile to the Alliance, 2 to the Horde, 4 elite, 8 a point on a patrol path. A mob that is not gray
-- to the player aggroes within its detection range less the levels the player is above it (more, up to 25 levels,
-- when it is above the player), at least 5 yards (CMaNGOS's Unit::GetAttackDistance), widened by its wander. Like
-- a traffic jam, each yard of route inside such a zone costs 1 + JAM x weight yards, at most JAM_MAX yards in
-- all, so routes go around camps near the player's level when the way around is not much longer (at most
-- JAM_MAX times the jammed stretch), and still through them when it is. The weight is by the mob's colour to the
-- player (CON: green, yellow, orange, red), times ELITE for an elite and PATROL for a point on a patrol path.
local JAM, JAM_MAX, ELITE, PATROL = 1.5, 4, 2.5, 0.5
local CON = { green = 0.3, yellow = 1, orange = 2, red = 4 }
local MOB_W, MOB_LAYER, ZONE_MAX = 14, 12, 64 -- record width; yards of height to another level; widest zone
local threat = { level = 0, side = 0, care = 0 }

local function grayLevel(L)
	if L <= 5 then return 0 elseif L <= 39 then return L - 5 - floor(L / 10) elseif L <= 59 then return L - 1 - floor(L / 5) end
	return L - 9
end

local function conWeight(L, lvl)
	local d = lvl - L
	return d >= 5 and CON.red or d >= 3 and CON.orange or d >= -2 and CON.yellow or CON.green
end

-- Who routes are for: level (UnitLevel), side (1 Alliance, 2 Horde; 0 ignores mobs) and care: the levels this
-- player is to be held below his own (measured strength and the easier or harder route he asked for, as the planner
-- counts them; 0 when not given). Care moves the mobs' weights (a mob of his level weighs like one `care` above),
-- not where they see him. ghost: he is dead and on the way to his corpse: no mob sees him and he walks on the
-- water, so the route goes round neither.
function Graph.SetThreat(level, side, care, ghost)
	care = care or 0
	if ghost then side = 0 end
	MULT[1] = ghost and 1 or SWIM * style.swim
	if threat.level ~= level or threat.side ~= side or threat.care ~= care then
		threat.level, threat.side, threat.care = level, side, care
		for _, g in pairs(graphs) do g.zones, g.mobZones, g.jam = nil, nil, nil end
	end
end

-- The aggro zones of the mobs packed in one 64-yard cell for the current threat: { x, y, z, radius, weight }.
local function mobZones(g, key)
	local zs = {}
	local s, lo, hi = g.mcells, 0, floor(#g.mcells / CELL_W) - 1
	while lo <= hi do
		local mid = floor((lo + hi) / 2)
		local p = mid * CELL_W + 1
		local k = v4(s, p)
		if k == key then
			local first, cnt = v3(s, p + 4), v3(s, p + 7)
			local L, gray, side, m = threat.level, grayLevel(threat.level), threat.side, g.mobs
			for i = first, first + cnt - 1 do
				local q = i * MOB_W + 1
				local fl = DEC[byte(m, q + 13)]
				local lvl = DEC[byte(m, q + 10)]
				if flag(fl, side) and lvl > gray then
					local r = max(5, DEC[byte(m, q + 11)] - max(-25, L - lvl)) + DEC[byte(m, q + 12)]
					-- (6: the stamp of the last segment that counted it; 7: its level; 8: a point on a patrol's path)
					zs[#zs + 1] = { v3(m, q) / Q - OFFSET_XY, v3(m, q + 3) / Q - OFFSET_XY, v3(m, q + 6) / Q - OFFSET_Z, min(r, ZONE_MAX),
						conWeight(L - threat.care, lvl) * (flag(fl, 4) and ELITE or 1) * (flag(fl, 8) and PATROL or 1), 0, lvl, flag(fl, 8) }
				end
			end
			return zs
		end
		if k < key then lo = mid + 1 else hi = mid - 1 end
	end
	return zs
end

-- The aggro zones that reach into one 64-yard cell (zones are at most ZONE_MAX = one cell wide).
local function cellZones(g, cx, cy)
	local key = cx + cy * 1024
	local zs = g.zones[key]
	if zs then return zs end
	zs = {}
	local cs = g.cs
	local x0, y0 = cx * cs - OFFSET_XY, cy * cs - OFFSET_XY
	for dy = -1, 1 do
		for dx = -1, 1 do
			local k = key + dx + dy * 1024
			local own = g.mobZones[k]
			if not own then
				own = mobZones(g, k)
				g.mobZones[k] = own
			end
			for _, z in ipairs(own) do
				local nx, ny = min(max(z[1], x0), x0 + cs), min(max(z[2], y0), y0 + cs)
				if (nx - z[1]) ^ 2 + (ny - z[2]) ^ 2 < z[4] * z[4] then zs[#zs + 1] = z end
			end
		end
	end
	g.zones[key] = zs
	return zs
end

-- Extra cost of walking the segment a -> b (HBD x, y, z) through aggro zones: JAM x the weighted yards inside them.
local stamp = 0
local function segmentJam(g, ax, ay, az, bx, by, bz)
	local dx, dy = bx - ax, by - ay
	local l2 = dx * dx + dy * dy
	if l2 < 1e-4 then return 0 end
	local len = sqrt(l2)
	local cs = g.cs
	local x0, x1 = floor((min(ax, bx) + OFFSET_XY) / cs), floor((max(ax, bx) + OFFSET_XY) / cs)
	local y0, y1 = floor((min(ay, by) + OFFSET_XY) / cs), floor((max(ay, by) + OFFSET_XY) / cs)
	stamp = stamp + 1
	local inside = 0
	for cy = y0, y1 do
		for cx = x0, x1 do
			for _, z in ipairs(cellZones(g, cx, cy)) do
				if z[6] ~= stamp then
					z[6] = stamp
					local mx, my, r = z[1], z[2], z[4]
					local t = ((mx - ax) * dx + (my - ay) * dy) / l2
					local px, py = ax + t * dx - mx, ay + t * dy - my
					local h2 = r * r - (px * px + py * py)
					if h2 > 0 then
						local half = sqrt(h2) / len
						local t0, t1 = max(0, t - half), min(1, t + half)
						local tc = min(1, max(0, t))
						if t1 > t0 and abs(az + tc * (bz - az) - z[3]) < MOB_LAYER then inside = inside + (t1 - t0) * len * z[5] end
					end
				end
			end
		end
	end
	return min(JAM * inside, (JAM_MAX - 1) * len)
end

-- Enemy towns (Nav/Towns.lua): townsFor(instance, side, sx, sy, tx, ty) gives the route search a function
-- cost(ax, ay, bx, by) -> the yards a walk a -> b costs on top inside the other side's towns (those the route starts
-- or ends in are exempt), or nil. Set at the start of each search for the current threat's side; none for a ghost.
local townsFor, townCost
function Graph.SetTowns(fn) townsFor = fn end
local function townsAround(instance, sx, sy, tx, ty)
	townCost = townsFor and threat.side ~= 0 and townsFor(instance, threat.side, sx, sy, tx, ty) or nil
end
local function town(ax, ay, bx, by) return townCost and townCost(ax, ay, bx, by) or 0 end

local function edgeJam(g, j, a, b)
	if threat.side == 0 or not g.mobs then return 0 end
	g.zones, g.mobZones, g.jam = g.zones or {}, g.mobZones or {}, g.jam or {}
	local c = g.jam[j]
	if not c then
		c = segmentJam(g, g.x[a], g.y[a], g.z[a], g.x[b], g.y[b], g.z[b])
		g.jam[j] = c
	end
	return c
end

-- Weighted yards of aggro zones along a path { x, y, z, n } for the current threat (for /gpath status and tests).
function Graph.PathJam(instance, p)
	local g = graphs[instance]
	if not g or not g.mobs or threat.side == 0 then return 0 end
	g.zones, g.mobZones = g.zones or {}, g.mobZones or {}
	local sum = 0
	for i = 2, p.n do sum = sum + segmentJam(g, p.x[i - 1], p.y[i - 1], p.z[i - 1], p.x[i], p.y[i], p.z[i]) / JAM end
	return sum
end

-- Where a route goes through a camp: the spot within `reach` yards of walking from (x0, y0) on along the path's
-- corners (from corner p.k) where the most mobs see the player at once or stand within `near` yards (PACK_NEAR)
-- behind their aggro range (close together: one pulled brings the next), for the current threat (mobs that are
-- not grey; a patrol's points are left out: the patroller is at one of them). Returns that number, the lowest and
-- the highest of their levels and the yards of walking to the first spot with as many as `atLeast`; nil below
-- `atLeast`. The search has gone round what it could (above), so what this finds had no short way around.
local PACK_STEP, PACK_NEAR = 4, 6
function Graph.PathPack(instance, p, x0, y0, reach, atLeast, near)
	local g = graphs[instance]
	if not g or not g.mobs or threat.side == 0 or not p or not p.x then return nil end
	g.zones, g.mobZones = g.zones or {}, g.mobZones or {}
	local cs = g.cs
	local most, lo, hi, first = 0, nil, nil, nil
	near = near or PACK_NEAR
	local ax, ay = x0, y0
	local az = p.z and p.z[p.k or 1]
	local walked = 0
	for i = p.k or 1, p.n do
		local bx, by, bz = p.x[i], p.y[i], p.z and p.z[i]
		local len = sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
		local steps = max(1, floor(len / PACK_STEP + 0.5))
		for k = 1, steps do
			local t = k / steps
			if walked + len * t > reach then break end
			local x, y = ax + (bx - ax) * t, ay + (by - ay) * t
			local z = az and bz and az + (bz - az) * t
			local n, l0, l1 = 0, nil, nil
			for _, zn in ipairs(cellZones(g, floor((x + OFFSET_XY) / cs), floor((y + OFFSET_XY) / cs))) do
				if not zn[8] and (zn[1] - x) ^ 2 + (zn[2] - y) ^ 2 < (zn[4] + near) ^ 2 and (not z or abs(z - zn[3]) < MOB_LAYER) then
					n = n + 1
					local lv = zn[7]
					if not l0 or lv < l0 then l0 = lv end
					if not l1 or lv > l1 then l1 = lv end
				end
			end
			if n >= (atLeast or 1) and not first then first = walked + len * t end
			if n > most then most, lo, hi = n, l0, l1 end
		end
		walked = walked + len
		if walked >= reach then break end
		ax, ay, az = bx, by, bz
	end
	if most < (atLeast or 1) then return nil end
	return most, lo, hi, first
end

-- Yards of a -> b that b -> c walks back over, times BACK_COST: a U-turn at the first or the last corner.
local function back(ax, ay, bx, by, cx, cy)
	local ux, uy, vx, vy = bx - ax, by - ay, cx - bx, cy - by
	local lv = sqrt(vx * vx + vy * vy)
	if lv < 0.5 then return 0 end
	local d = -(ux * vx + uy * vy) / lv
	return d > 0 and min(d, lv) * BACK_COST or 0
end

-- The nodes a route may start at (or end at) besides the nearest ones: those within ATTACH_REACH yards of the spot
-- (x, y, z) that one open walk joins with it (openWalk), of the ATTACH_TRY that add least to the way to the other
-- end (ox, oy). The nearest node may lie behind the player, and the one nearest the goal past it: a route that had
-- to begin and end at those walked 13 to 25 yards more than it needed whatever its length, 16 % of a trip under a
-- hundred yards. Each { id, yards }; none where the data has no open-ground tags or the spot's height is not known.
local ATTACH_REACH, ATTACH_TRY = 80, 12
local function openNodes(g, x, y, z, ox, oy, have, pieces)
	local out = {}
	if not straightening or (g.tb or 3) < 4 or not z then return out end
	local cs = g.cs
	local r = floor(ATTACH_REACH / cs) + 1
	local cx, cy = floor((x + OFFSET_XY) / cs), floor((y + OFFSET_XY) / cs)
	local cand = {}
	for dy = -r, r do
		for dx = -r, r do
			local first, cnt = cellNodes(g, cx + dx, cy + dy)
			if first then
				for id = first, first + cnt - 1 do
					local d = sqrt((g.x[id] - x) ^ 2 + (g.y[id] - y) ^ 2)
					if d <= ATTACH_REACH and not have[id] and not flag(g.f[id], NODE_SWIM)
						and (not pieces or pieces[v2(g.comps, (id - 1) * 2 + 1)]) then
						cand[#cand + 1] = { id, d, d + sqrt((g.x[id] - ox) ^ 2 + (g.y[id] - oy) ^ 2) }
					end
				end
			end
		end
	end
	table.sort(cand, function(a, b) return a[3] < b[3] end)
	for i = 1, min(#cand, ATTACH_TRY) do
		local c = cand[i]
		local open, f = openWalk(g, x, y, z, g.x[c[1]], g.y[c[1]], g.z[c[1]])
		if open then
			c[2] = c[2] * f -- (the walk's yards as the route style prices them)
			out[#out + 1] = c
		end
		yield()
	end
	return out
end

-- Where a route may start and end, narrowed by what is known of the floors:
--   the start's floor, when it is known (sz) and has nodes within reach: only those. The nearest nodes of another
--     floor are no start then (the ground sealed under Stormwind's streets lies right under the harbour's ramp: a
--     route that started on it went under the city, and its line into the ramp's wall);
--   pieces no player gets to (Graph.Reachable): no start and no goal while a node of a reachable piece is there, unless
--     the route starts on such a piece itself (a player who did get there is led on from where he is).
local function narrow(g, starts, goals, sz)
	if sz then
		local on = {}
		for _, st in ipairs(starts) do
			if abs(g.z[st[1]] - sz) <= LAYER_GAP then on[#on + 1] = st end
		end
		if #on > 0 then starts = on end
	end
	local reach = g.comps and reachablePieces(g)
	if not reach then return starts, goals end
	local function ok(c) return reach[v2(g.comps, (c[1] - 1) * 2 + 1)] end
	local function kept(list)
		local out = {}
		for _, c in ipairs(list) do
			if ok(c) then out[#out + 1] = c end
		end
		return #out > 0 and out or nil
	end
	if not sz then starts = kept(starts) or starts end
	local fromReach = false
	for _, st in ipairs(starts) do fromReach = fromReach or ok(st) end
	if fromReach then
		starts = kept(starts) or starts
		goals = kept(goals) or goals
	end
	return starts, goals
end

local function search(g, sx, sy, tx, ty, indoors, sz, tz, tzo)
	decodeNodes(g)
	local gx, gy, gz = g.x, g.y, g.z
	local starts = nearest(g, sx, sy, 4, indoors, sz)
	local goals = goalNodes(g, tx, ty, tz)
	if #starts == 0 or #goals == 0 then return end
	starts, goals = narrow(g, starts, goals, sz)
	-- a walk never leaves its piece: with no goal in a piece a start is in there is no route, known at once (not
	-- after the whole piece, a continent, was searched: a goal with no node near, the nearest ones on some island)
	if g.comps then
		local from, same = {}, {}
		for _, st in ipairs(starts) do from[v2(g.comps, (st[1] - 1) * 2 + 1)] = true end
		for _, gl in ipairs(goals) do
			if from[v2(g.comps, (gl[1] - 1) * 2 + 1)] then same[#same + 1] = gl end
		end
		if #same == 0 then return end
		goals = same
	end

	-- and, over open ground, at the nodes on its way (of the pieces it may start in and end in)
	local have, pieces = {}, g.comps and {}
	for _, st in ipairs(starts) do
		have[st[1]] = true
		if pieces then pieces[v2(g.comps, (st[1] - 1) * 2 + 1)] = true end
	end
	local openEnd = {} -- (the nodes joined by an open walk: the route's first and last height are then the spots' own)
	for _, c in ipairs(openNodes(g, sx, sy, sz, tx, ty, have, pieces)) do starts[#starts + 1], openEnd[c[1]] = c, true end
	have = {}
	for _, gl in ipairs(goals) do have[gl[1]] = true end
	for _, c in ipairs(openNodes(g, tx, ty, tzo, sx, sy, have, pieces)) do goals[#goals + 1], openEnd[c[1]] = c, true end

	-- a goal more than GOAL_WALK yards off the target is reached by its straight line to it only where that is a walk
	-- on the walk grid: one that falls off something, runs out of ground or up ground too steep, or arrives on another
	-- floor than the target's counts OFF_SPOT farther (a node on the floor over Stormwind's tram hall, 61 yards from the
	-- tram over a gap, was the goal a search reached cheapest; its line went through the hall's ceiling)
	if g.wc then
		for _, gl in ipairs(goals) do
			local id = gl[1]
			if gl[2] > GOAL_WALK and not openEnd[id] then
				local z, fell, lost, steep = walkLine(g, gx[id], gy[id], gz[id], tx, ty)
				if fell or lost or steep or (tzo and abs(z - tzo) > LAYER_GAP) then gl[2] = gl[2] + OFF_SPOT end
			end
		end
	end
	local goalCost = {}
	for _, gl in ipairs(goals) do goalCost[gl[1]] = gl[2] end

	local gs, came, closed = {}, {}, {}
	local hk, hv, hn = {}, {}, 0
	local hw = HEURISTIC_WEIGHT * (g.ground and styleMin() or 1)
	local function h(id)
		local dx, dy = gx[id] - tx, gy[id] - ty
		return sqrt(dx * dx + dy * dy) * hw
	end
	for _, st in ipairs(starts) do
		gs[st[1]] = st[2]
		hn = heapPush(hk, hv, hn, st[2] + h(st[1]), st[1])
	end

	local best, bestId = huge, nil
	local expanded = 0
	while hn > 0 do
		local f, u
		f, u, hn = heapPop(hk, hv, hn)
		if f >= best then break end
		if not closed[u] then
			closed[u] = true
			local gu = gs[u]
			local ux, uy, uz = gx[u], gy[u], gz[u]
			local from = came[u]
			local fx, fy = from and gx[from] or sx, from and gy[from] or sy
			if goalCost[u] then
				local c = gu + goalCost[u] + back(fx, fy, ux, uy, tx, ty)
				if c < best then best, bestId = c, u end
			end
			local first, last = edgeRange(g, u)
			for j = first, last - 1 do
				local v, fl = edgeAt(g, j)
				if not closed[v] then
					local dx, dy, dz = gx[v] - ux, gy[v] - uy, gz[v] - uz
					local c = gu + sqrt(dx * dx + dy * dy + dz * dz) * (MULT[fl % 8] or 1) * edgeGround(g, j) + LEG_COST + edgeJam(g, j, u, v) + town(ux, uy, gx[v], gy[v])
					if not from then c = c + back(sx, sy, ux, uy, gx[v], gy[v]) end
					local old = gs[v]
					if not old or c < old then
						gs[v], came[v] = c, u
						hn = heapPush(hk, hv, hn, c + h(v), v)
					end
				end
			end
			expanded = expanded + 1
			if expanded % 300 == 0 then yield() end
		end
	end
	if not bestId then return end

	local ids = {}
	local id = bestId
	while id do
		table.insert(ids, 1, id)
		id = came[id]
	end
	return ids, best, expanded, openEnd[ids[1]], openEnd[bestId]
end

-- Of the found path's corners, the cheapest chain by the search's own costs over direct graph edges (each an
-- already-checked straight walk) between corners up to SKIP apart: fewer, longer legs where the graph has them.
local SKIP = 10
local function smooth(g, ids)
	local n = #ids
	local best, from = { [1] = 0 }, {}
	for j = 2, n do
		local v = ids[j]
		for i = max(1, j - SKIP), j - 1 do
			local fl, e = edgeFlag(g, ids[i], v)
			if fl then
				local u = ids[i]
				local dx, dy, dz = g.x[v] - g.x[u], g.y[v] - g.y[u], g.z[v] - g.z[u]
				local c = best[i] + sqrt(dx * dx + dy * dy + dz * dz) * (MULT[fl % 8] or 1) * edgeGround(g, e) + LEG_COST + edgeJam(g, e, u, v) + town(g.x[u], g.y[u], g.x[v], g.y[v])
				if not best[j] or c < best[j] then best[j], from[j] = c, i end
			end
		end
	end
	local out, j = {}, n
	while j do
		table.insert(out, 1, ids[j])
		j = from[j]
	end
	return out
end

-- (fl[i]: the edge flags of the leg that ends at corner i, MULT's; false for the legs from the start and to the target,
-- which are no graph edges; sf[i]: what a yard of that leg costs in the route style, nil for 1)
local function buildPath(g, ids, sx, sy, tx, ty)
	local p = { x = { sx }, y = { sy }, z = { g.z[ids[1]] }, fl = { false, false }, sf = {}, n = 1 }
	for k, id in ipairs(ids) do
		p.n = p.n + 1
		p.x[p.n], p.y[p.n], p.z[p.n] = g.x[id], g.y[id], g.z[id]
		if k > 1 then
			local fl, j = edgeFlag(g, ids[k - 1], id)
			p.fl[p.n], p.sf[p.n] = fl or 0, j and edgeGround(g, j)
		end
	end
	p.n = p.n + 1
	p.x[p.n], p.y[p.n], p.z[p.n], p.fl[p.n] = tx, ty, g.z[ids[#ids]], false
	return p
end

local bendPath, straighten, directPath, pathCost -- (below, with the walk grid they search)

-- One search at a time; a new request replaces the running one.
local job
local driver = CreateFrame("Frame")
driver:Hide()
driver:SetScript("OnUpdate", function(self)
	if not job then self:Hide() return end
	local t0 = debugprofilestop()
	repeat
		local ok, err = resume(job.co)
		if not ok then
			local j = job
			job = nil
			self:Hide()
			geterrorhandler()(err)
			j.cb(nil)
			return
		end
		if status(job.co) == "dead" then
			local j = job
			job = nil
			self:Hide()
			j.cb(j.result)
			return
		end
	until debugprofilestop() - t0 > FRAME_BUDGET_MS
end)

-- Calls cb(path) later with a path table {x, y, z, n} from (sx, sy) to (tx, ty), or cb(nil). sz, the player's
-- ground height if known, starts the path on the player's layer; tz, the target's, ends it on the target's. When
-- no path goes from sz's layer, one from another floor here or the nearest node of a reachable piece (otherStarts),
-- with path.from = { z, how = "floor" | "main" }.
function Graph.FindPath(instance, sx, sy, tx, ty, indoors, cb, sz, tz)
	local g = graphs[instance]
	if not g or (g.n or 0) == 0 then cb(nil) return end
	local j = { cb = cb }
	j.co = create(function()
		local t0 = debugprofilestop()
		townsAround(instance, sx, sy, tx, ty)
		-- the goal's ground, for the ways over open ground: its known height, or the one layer the walk grid has there
		local tzo = tz
		if not tzo and g.wc then
			local here = layersAt(g, tx, ty)
			tzo = #here == 1 and Graph.GroundZ(instance, tx, ty, here[1], 0) or nil
		end
		-- straight there over open ground, where that is as good as a straight line: no search
		local direct, directCost, sure = directPath(g, sx, sy, sz, tx, ty, tzo)
		if sure then
			j.result = direct
			local bends, bendMs = bendPath(instance, g, direct, sz)
			ns.Debug(format("path: straight there over open ground, %d corners, %.0f yd, %.0f ms%s", direct.n, directCost, debugprofilestop() - t0,
				bends > 0 and format(", %d stretches bent round mobs in %.0f ms", bends, bendMs) or ""))
			return
		end
		local ids, cost, expanded, openStart, openGoal = search(g, sx, sy, tx, ty, indoors, sz, tz, tzo)
		local from
		if not ids then -- from another floor here, or the nearest node of a reachable piece (Graph.PlanTrip's way)
			for _, o in ipairs(otherStarts(g, sx, sy, sz)) do
				ids, cost, expanded, openStart, openGoal = search(g, o[1], o[2], tx, ty, indoors, o[3], tz, tzo)
				if ids then
					from = { z = o[3], how = o[4] }
					openStart = nil
					break
				end
			end
		end
		if ids then
			j.result = buildPath(g, smooth(g, ids), sx, sy, tx, ty)
			-- (a node an open walk away may be tens of yards up or down the hill from the spot)
			if openStart then j.result.z[1] = sz end
			if openGoal then j.result.z[j.result.n] = tzo end
			local cut, cutMs = straighten(g, j.result, not from and sz or nil, tzo)
			-- (the way over open ground instead, where the path network's is the dearer one)
			if direct and not from and directCost < pathCost(g, j.result, sz) then
				j.result, cut = direct, 0
				ns.Debug(format("path: over open ground (%.0f yd by the search's measure) rather than along the path network", directCost))
			end
			local bends, bendMs = bendPath(instance, g, j.result, not from and sz or nil)
			j.result.from = from
			ns.Debug(format("path: %d corners, %.0f yd, %d nodes searched, %.0f ms%s%s%s", j.result.n, cost, expanded, debugprofilestop() - t0,
				cut > 0 and format(", %d corners cut over open ground in %.0f ms", cut, cutMs) or "",
				bends > 0 and format(", %d stretches bent round mobs in %.0f ms", bends, bendMs) or "",
				from and format(" (from the %s at %.1f)", from.how == "floor" and "floor" or "nearest reachable node", from.z) or ""))
		elseif direct then
			j.result = direct
			bendPath(instance, g, direct, sz)
			ns.Debug("path: over open ground, where the path network has no way")
		else
			ns.Debug("no connected path found")
		end
	end)
	if job then job.cb(nil, true) end -- (replaced: no answer, not a failure)
	job = j
	driver:Show()
end

-- What a path costs by the route search's own measure (yards, a leg's cost, mobs along it, the route style's ground),
-- from height z; nil without path data.
function Graph.PathCost(instance, p, z)
	local g = graphs[instance]
	if not g or (g.n or 0) == 0 or not p or p.n < 2 then return end
	p.fl = p.fl or {}
	return pathCost(g, p, z or p.z[1])
end

-- Height of the path point nearest to (x, y), or nil if none within 30 yards (used by /gpath probe).
function Graph.NearestZ(instance, x, y, indoors)
	local g = graphs[instance]
	if not g or (g.n or 0) == 0 then return end
	decodeNodes(g)
	local found = nearest(g, x, y, 1, indoors)
	if found[1] and found[1][2] < 30 then return g.z[found[1][1]] end
end

-- The walk grid (navbuild walkgrid, tools/walkpack.py): ground points every 2 yards, every walkable layer (bridges,
-- caves, floors, the surface of deep water), at the height of the surface the feet are on, by 64-yard cell. A smooth
-- 8-yard block keeps only its corner point: its other points are the blend of its four corners. Heights are in
-- quarter yards above -4000.
--   wcells: wc records of 9 chars: cellKey(4) offset(5) into walk, sorted by key
--   walk, per cell:
--     the 64 block corners (points 0, 4, ..., 28 of rows 0, 4, ..., 28) in serpentine order, as a chain
--     which blocks are kept in full: 11 chars of 6 bits, block j * 8 + i the (j * 8 + i)-th bit from the top
--     each full block in order: its 15 other points, serpentine over its 4 x 4 after the corner, as a chain
--       going on from the corner's height
--     extra layers: count(3), then per extra layer the point's index as a step from the last one's (1 char below
--       63, else 63 and the index(2)), and its height above the point's first + 2048 (2; 4095 then an absolute
--       height(3) when over 511 yards away)
--     edges: count(3), then per layer that ends before one of its 4 neighbours: the point's index as a step from
--       the last one's (1 char: the step - 1 below 62, else 62 and the index(2)), the edge bits (2: 3 bits each for
--       +x, -x, +y, -y from the low bits, how far it reaches in 2/7 yards, 7 all the way), and at a point with more
--       than one layer, the layer's rank from the lowest (1). A point with an edge is in a full block.
--   scells, steep: the steep grid, the same way without edges: ground within 12 yards of the walk grid's that is
--   too steep to walk (an embankment, a hillside) but under a player who slides on it
--   tcells, tags: the walk grid's layer tags (1 indoors: the game's IsIndoors() there; 2 the surface of water too
--   deep to stand in: IsSwimming(); 4 drawable: in the grid square from the layer's point towards +x, +y the blend
--   of the four corners' heights is the real surface to within a third of a yard, with nothing over it: checked
--   against the collision surface every half yard when the grid was built; 8 open ground: that square lies on the
--   navmesh in full, see "Straight over open ground"), for the cells that have any: tcells as wcells; tags, per
--   cell: the number of runs (2; from 4095 on "//" and the number in the next 3), then per run of layers with the
--   same tag (in the grid's order: by point, lowest
--   layer first) 2 chars: the tag (tb bits: 4; 3 in data without tb, which has no open-ground tag), the run's
--   length - 1 (the other 12 - tb bits). Layers after the last run have none.
--   A chain codes each point as a step from the one before: 0-48 two points' steps a, b in -3..3 as
--   (a + 3) * 7 + b + 3; 49-55 one step of c - 52; 56-59 one step of -5, -4, 4 or 5; 60 no ground; 61 four points
--   without ground; 62 a step of the next char - 32; 63 an absolute height in the next 3 chars.
local WP, WB, WN, WS, WQ = 32, 4, 8, 2, 4
local MIDS = { [56] = -5, [57] = -4, [58] = 4, [59] = 5 }
local CORNERS, BLOCK_PTS = {}, {}
for bj = 0, WN - 1 do
	for k = 0, WN - 1 do CORNERS[#CORNERS + 1] = bj * WB * WP + (bj % 2 == 0 and k or WN - 1 - k) * WB end
end
for b = 0, WN * WN - 1 do
	local bj, bi, list = floor(b / WN), b % WN, {}
	for oj = 0, WB - 1 do
		for k = 0, WB - 1 do
			local oi = oj % 2 == 0 and k or WB - 1 - k
			if oj > 0 or oi > 0 then list[#list + 1] = (bj * WB + oj) * WP + bi * WB + oi end
		end
	end
	BLOCK_PTS[b] = list
end
local CACHE_CELLS = 256
-- a grid point fits a reference height within CLIMB + SLOPE x its distance + REACH x how far back the reference
-- was measured (SLOPE: a little over the steepest ground the game lets a player walk up, 50 degrees; STEEP_SLOPE on
-- the steep grid, 70 degrees)
local CLIMB, SLOPE, REACH, STEEP_SLOPE = 1.3, 1.3, 0.4, 2.75
local NO_EDGE = 4095
-- the two grids' fields in the data and their caches
local WALK = { c = "wc", cells = "wcells", data = "walk", cache = "wcache", n = "wcached", edges = true }
local STEEP = { c = "sc", cells = "scells", data = "steep", cache = "scache", n = "scached", slope = true }
local WALK_STEP = 1 -- yards between the points Graph.Walk tries

local function v5(s, p)
	return v4(s, p) * 64 + DEC[byte(s, p + 4)]
end

-- decodes a chain of points into z (quarter-yard heights by point index) going on from height prev
local function chain(s, p, pts, z, prev)
	local k, n = 1, #pts
	while k <= n do
		local c = DEC[byte(s, p)]
		p = p + 1
		if c < 49 then
			prev = prev + floor(c / 7) - 3
			z[pts[k]] = prev
			prev = prev + c % 7 - 3
			z[pts[k + 1]] = prev
			k = k + 2
		elseif c < 60 then
			prev = prev + (c < 56 and c - 52 or MIDS[c])
			z[pts[k]] = prev
			k = k + 1
		elseif c == 60 then
			k = k + 1
		elseif c == 61 then
			k = k + 4
		elseif c == 62 then
			prev = prev + DEC[byte(s, p)] - 32
			z[pts[k]] = prev
			p, k = p + 1, k + 1
		else
			prev = v3(s, p)
			z[pts[k]] = prev
			p, k = p + 3, k + 1
		end
	end
	return p
end

-- Where a cell's data starts: the string and the position (1-based) of offset off (0-based) in a cell field (walk,
-- steep, tags), which is one string or, in data of several files (pack.py's write_parts), a list of pieces cut
-- between cells, at[k] the offset piece k starts at.
local function cellData(s, off)
	if type(s) == "string" then return s, off + 1 end
	local at, k = s.at, #s
	while at[k] > off do k = k - 1 end
	return s[k], off - at[k] + 1
end

local function walkCell(g, key, grid)
	local cache = g[grid.cache]
	if not cache then cache = {}; g[grid.cache], g[grid.n] = cache, 0 end
	local cell = cache[key]
	if cell ~= nil then return cell end
	local s, lo, hi, off = g[grid.cells], 1, g[grid.c] or 0, nil
	while lo <= hi do
		local mid = floor((lo + hi) / 2)
		local k = v4(s, (mid - 1) * 9 + 1)
		if k == key then off = v5(s, (mid - 1) * 9 + 5) break end
		if k < key then lo = mid + 1 else hi = mid - 1 end
	end
	cell = false
	if off then
		local p
		s, p = cellData(g[grid.data], off)
		local z, full, more = {}, {}, {}
		p = chain(s, p, CORNERS, z, nil)
		for c = 0, 10 do
			local v = DEC[byte(s, p + c)]
			for b = 0, 5 do
				if floor(v / 2 ^ (5 - b)) % 2 == 1 then full[c * 6 + b] = true end
			end
		end
		p = p + 11
		for b = 0, WN * WN - 1 do
			if full[b] then p = chain(s, p, BLOCK_PTS[b], z, z[floor(b / WN) * WB * WP + b % WN * WB]) end
		end
		local idx, extras = -1, v3(s, p)
		p = p + 3
		for _ = 1, extras do
			local gap = DEC[byte(s, p)]
			if gap < 63 then
				idx, p = idx + gap, p + 1
			else
				idx, p = v2(s, p + 1), p + 3
			end
			local list = more[idx] or {}
			more[idx] = list
			local dq = v2(s, p)
			if dq == 4095 then
				list[#list + 1] = v3(s, p + 2)
				p = p + 5
			else
				list[#list + 1] = z[idx] + dq - 2048
				p = p + 2
			end
		end
		cell = { z = z, full = full, more = more }
		if grid.edges then
			local n, edge = v3(s, p), nil
			p, idx = p + 3, -1
			for _ = 1, n do
				local gap = DEC[byte(s, p)]
				if gap < 62 then
					idx, p = idx + gap + 1, p + 1
				else
					idx, p = v2(s, p + 1), p + 3
				end
				local bits, rank = v2(s, p), 0
				p = p + 2
				if more[idx] then rank, p = DEC[byte(s, p)], p + 1 end
				edge = edge or {}
				edge[idx * 8 + rank] = bits
			end
			cell.edge = edge
		end
	end
	if g[grid.n] >= CACHE_CELLS then wipe(cache); g[grid.n] = 0 end
	cache[key], g[grid.n] = cell, g[grid.n] + 1
	return cell
end

-- The layers at walk grid point (sx, sy) (global 2-yard indices) in quarter yards: the first, and a list of the
-- others or nil. A point in a smooth block is the blend of its corners.
local function walkPoint(g, sx, sy, grid)
	grid = grid or WALK
	local cx, cy = floor(sx / WP), floor(sy / WP)
	local cell = walkCell(g, cx + cy * 1024, grid)
	if not cell then return end
	local i, j = sx - cx * WP, sy - cy * WP
	local oi, oj = i % WB, j % WB
	local z = cell.z
	if (oi == 0 and oj == 0) or cell.full[floor(j / WB) * WN + floor(i / WB)] then return z[j * WP + i], cell.more[j * WP + i] end
	local c00 = z[(j - oj) * WP + i - oi]
	if not c00 then return end
	local c10 = walkPoint(g, sx - oi + WB, sy - oj, grid) or c00
	local c01 = walkPoint(g, sx - oi, sy - oj + WB, grid) or c00
	local c11 = walkPoint(g, sx - oi + WB, sy - oj + WB, grid) or c00
	local fx, fy = oi / WB, oj / WB
	return c00 * (1 - fx) * (1 - fy) + c10 * fx * (1 - fy) + c01 * (1 - fx) * fy + c11 * fx * fy
end

-- of a point's layers, the one nearest ref (yards; the first without ref), or with below the highest at most ref
local function layer(first, more, ref, below)
	local h = first / WQ - OFFSET_Z
	if below and h > ref then h = nil end
	if more and ref then
		for _, q in ipairs(more) do
			local z = q / WQ - OFFSET_Z
			if below then
				if z <= ref and (not h or z > h) then h = z end
			elseif abs(z - ref) < abs(h - ref) then
				h = z
			end
		end
	end
	return h
end

layersAt = function(g, x, y)
	if not g.wc then return {} end
	local first, more = walkPoint(g, floor((x + OFFSET_XY) / WS + 0.5), floor((y + OFFSET_XY) / WS + 0.5))
	local out = {}
	if first then out[1] = first / WQ - OFFSET_Z end
	for _, q in ipairs(more or {}) do out[#out + 1] = q / WQ - OFFSET_Z end
	table.sort(out)
	return out
end

-- Every layer's height at the walk grid point nearest (x, y), lowest first.
function Graph.Layers(instance, x, y)
	local g = graphs[instance]
	return g and layersAt(g, x, y) or {}
end

function Graph.HasGround(instance)
	local g = graphs[instance]
	return g ~= nil and (g.wc or 0) > 0
end

-- Whether the walk grid's layer at height h at point (sx, sy) reaches (rx, ry) grid steps from it (each within
-- -1..1): as far as its edges say towards each side.
local function withinEdges(g, sx, sy, h, rx, ry)
	local cx, cy = floor(sx / WP), floor(sy / WP)
	local cell = walkCell(g, cx + cy * 1024, WALK)
	local edge = cell and cell.edge
	if not edge then return true end
	local idx = (sy - cy * WP) * WP + sx - cx * WP
	local more, rank = cell.more[idx], 0
	if more then
		local q = floor((h + OFFSET_Z) * WQ + 0.5)
		if cell.z[idx] < q then rank = 1 end
		for _, m in ipairs(more) do if m < q then rank = rank + 1 end end
	end
	local bits = edge[idx * 8 + rank]
	if not bits then return true end
	local cx3 = rx >= 0 and bits % 8 or floor(bits / 8) % 8
	local cy3 = ry >= 0 and floor(bits / 64) % 8 or floor(bits / 512) % 8
	return (cx3 == 7 or abs(rx) <= (cx3 + 0.5) / 7) and (cy3 == 7 or abs(ry) <= (cy3 + 0.5) / 7)
end

-- One grid's ground at (x, y) (see Graph.GroundZ); with edge (the walk grid), only within the edges of a point
-- that fits.
local function gridZ(g, grid, x, y, ref, reach, below, edge)
	if not g[grid.c] then return end
	local gx, gy = (x + OFFSET_XY) / WS, (y + OFFSET_XY) / WS
	local ix, iy = floor(gx), floor(gy)
	local fx, fy = gx - ix, gy - iy
	local slope = grid.slope and STEEP_SLOPE or SLOPE
	local sum, wsum, any, anyW, inside = 0, 0, 0, 0, not edge
	for c = 0, 3 do
		local dx, dy = c % 2, floor(c / 2)
		local w = (dx == 1 and fx or 1 - fx) * (dy == 1 and fy or 1 - fy)
		if w > 0 then
			local first, more = walkPoint(g, ix + dx, iy + dy, grid)
			local h = first and layer(first, more, ref, below)
			if h then
				any, anyW = any + w * h, anyW + w
				local d = WS * sqrt((dx - fx) ^ 2 + (dy - fy) ^ 2)
				if below or not ref or abs(h - ref) <= CLIMB + slope * d + REACH * (reach or 0) then
					sum, wsum = sum + w * h, wsum + w
					inside = inside or withinEdges(g, ix + dx, iy + dy, h, fx - dx, fy - dy)
				end
			end
		end
	end
	if wsum > 1e-3 and inside then return sum / wsum end
	if anyW > 1e-3 then return nil, any / anyW end
end

-- Ground height at (x, y), on the layer that continues from height `ref` measured `reach` yards away: the blend of
-- the four grid points around, each on its layer nearest ref, of those that fit ref (not the water under a bridge);
-- where the walk grid has none, the steep grid's (a player sliding down a bank). Returns nil, guess when none fits
-- ref (guess: the blend of the layers nearest ref), and nil without ground here. With below, the highest layer at
-- most ref at each point instead (where a fall lands).
function Graph.GroundZ(instance, x, y, ref, reach, below)
	local g = graphs[instance]
	if not g or not g.wc then return end
	local z, guess = gridZ(g, WALK, x, y, ref, reach, below)
	if below then
		local sz = gridZ(g, STEEP, x, y, ref, reach, true)
		return sz and (not z or sz > z) and sz or z
	end
	if z then return z end
	local sz, sguess = gridZ(g, STEEP, x, y, ref, reach)
	if sz then return sz end
	return nil, guess or sguess
end

-- The layer continuing from height z at the nearest of the walk grid points a step further out than the four around
-- (x, y): a deck, ramp or walkway the four around miss, at about the same height (not the ledge beside it). nil if
-- none of the 16 has one.
local BRIDGE_SLOPE = 0.4
local function layerNearby(g, x, y, z)
	local gx, gy = (x + OFFSET_XY) / WS, (y + OFFSET_XY) / WS
	local ix, iy = floor(gx), floor(gy)
	local best, bestD
	for sy = iy - 1, iy + 2 do
		for sx = ix - 1, ix + 2 do
			local d = WS * sqrt((sx - gx) ^ 2 + (sy - gy) ^ 2)
			if not bestD or d < bestD then
				local first, more = walkPoint(g, sx, sy)
				local h = first and layer(first, more, z)
				if h and abs(h - z) <= CLIMB + BRIDGE_SLOPE * d then best, bestD = h, d end
			end
		end
	end
	return best
end

-- Walks from (x0, y0) at height z0 to (x1, y1) a yard at a time like a player: up and down the ground the feet are
-- on (stairs, a bridge, not the river under it), falling where it drops away (no ground on its layer within a grid
-- step and a half), keeping the height over a hole. fn(x, y, z, yards, overHole, onSteep) at each step, if given,
-- can stop the walk by returning false. Returns the last height, whether the walk fell somewhere, and whether it crossed a hole or ran
-- into ground too high to climb (a wall, a cliff), and whether it went over ground too steep to walk (the steep
-- grid: a player slides down it). With edge (the dots and the ways they show), the walk grid's ground ends where its
-- edges say, not up to a grid step past them.
function Graph.Walk(instance, x0, y0, z0, x1, y1, fn, edge)
	local g = graphs[instance]
	if not g or not g.wc then return z0, false, true, false end
	return walkLine(g, x0, y0, z0, x1, y1, fn, edge)
end
walkLine = function(g, x0, y0, z0, x1, y1, fn, edge)
	local dx, dy = x1 - x0, y1 - y0
	local len = sqrt(dx * dx + dy * dy)
	local n = max(1, floor(len / WALK_STEP + 0.999))
	local z, fell, lost, steep = z0, false, false, false
	for k = 1, n do
		local t = k / n
		local x, y = x0 + dx * t, y0 + dy * t
		local nz = gridZ(g, WALK, x, y, z, 0, nil, edge) or (not edge and layerNearby(g, x, y, z))
		local onSteep = false
		if not nz then
			nz = gridZ(g, STEEP, x, y, z, 0)
			if nz then steep, onSteep = true, true end
		end
		local hole = false
		if not nz then
			-- the highest ground under the feet on either grid; at an edge, under the layer that ends there
			local ref = edge and z - CLIMB or z + CLIMB
			local wz, sz = gridZ(g, WALK, x, y, ref, 0, true), gridZ(g, STEEP, x, y, ref, 0, true)
			nz = wz and sz and max(wz, sz) or wz or sz
			if nz then fell = true else nz, lost, hole = z, true, true end
		end
		z = nz
		if fn and fn(x, y, z, len * t, hole, onSteep) == false then break end
	end
	return z, fell, lost, steep
end

-- A walkable way on the walk grid from (x0, y0) at height z0 to (x1, y1) at height z1 when the straight line is not
-- (it falls off something or runs into a wall): grid points joined to their 8 neighbours where the ground steps at
-- most CLIMB + SLOPE x the step (stairs, the steepest slopes a player walks) and the layer does not end between them
-- (its edges: a bank too steep to walk), searched within LOCAL_MARGIN yards around the
-- two ends, then straightened to a corner wherever the straight walk on would fall or run out of ground.
-- Returns the corners after the start, the last one (x1, y1), or nil when there is no such way nearby.
local LOCAL_MARGIN, LOCAL_MAX = 16, 3000 -- yards around the ends; most points searched
local DIRS = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }

-- The search of Graph.LocalPath and of the ways round mobs (bendPath): from (x0, y0) at height z0 to (x1, y1) at
-- z1 over the grid points inside(sx, sy) allows, at most `most` of them. weight(x, y, h), when given, is what a
-- yard walked onto a point costs on top of the yard (mobs as traffic); pause(), when given, is called now and then
-- (the caller's yield). Returns the points { x, y, h, cost so far } from the start's grid point to (x1, y1, z1), or nil.
local function gridWay(g, x0, y0, z0, x1, y1, z1, inside, most, weight, pause)
	local sx0, sy0 = floor((x0 + OFFSET_XY) / WS + 0.5), floor((y0 + OFFSET_XY) / WS + 0.5)
	local sx1, sy1 = floor((x1 + OFFSET_XY) / WS + 0.5), floor((y1 + OFFSET_XY) / WS + 0.5)
	-- a node is a grid point on one layer: its key keeps layers 4 yards apart apart
	local function key(sx, sy, h) return (sx * 20000 + sy) * 2048 + floor(h / 4) % 2048 end
	local function hdist(sx, sy) return WS * sqrt((sx - sx1) ^ 2 + (sy - sy1) ^ 2) end
	local first, more = walkPoint(g, sx0, sy0)
	local h0 = first and layer(first, more, z0) or z0
	if abs(h0 - z0) > CLIMB + SLOPE * WS then h0 = z0 end
	local k0 = key(sx0, sy0, h0)
	local gs, came, hs, px, py = { [k0] = 0 }, {}, { [k0] = h0 }, { [k0] = sx0 }, { [k0] = sy0 }
	local ws = weight and {}
	local hk, hv, hn = {}, {}, 0
	hn = heapPush(hk, hv, hn, hdist(sx0, sy0), k0)
	local closed, found, searched = {}, nil, 0
	while hn > 0 and searched < most do
		local _, u
		_, u, hn = heapPop(hk, hv, hn)
		if not closed[u] then
			closed[u] = true
			searched = searched + 1
			if pause and searched % 60 == 0 then pause() end
			local ux, uy, uh = px[u], py[u], hs[u]
			if ux == sx1 and uy == sy1 and abs(uh - z1) <= CLIMB + SLOPE * WS then found = u break end
			for _, d in ipairs(DIRS) do
				local nx, ny = ux + d[1], uy + d[2]
				if inside(nx, ny) then
					local step = (d[1] ~= 0 and d[2] ~= 0) and WS * 1.4142 or WS
					local f, mo = walkPoint(g, nx, ny)
					local h = f and layer(f, mo, uh)
					-- (not where this point's layer ends before the neighbour, or the neighbour's before this point: a
					-- bank too steep to walk between two points whose heights alone would pass for a slope)
					if h and abs(h - uh) <= CLIMB + SLOPE * step and withinEdges(g, ux, uy, uh, d[1], d[2])
						and withinEdges(g, nx, ny, h, -d[1], -d[2]) then
						local v = key(nx, ny, h)
						if not closed[v] then
							local c = gs[u] + step
							if ws then
								local w = ws[v]
								if not w then w = weight(nx * WS - OFFSET_XY, ny * WS - OFFSET_XY, h); ws[v] = w end
								c = c + step * w
							end
							if not gs[v] or c < gs[v] then
								gs[v], came[v], hs[v], px[v], py[v] = c, u, h, nx, ny
								hn = heapPush(hk, hv, hn, c + hdist(nx, ny), v)
							end
						end
					end
				end
			end
		end
	end
	if not found then return end
	local pts = {}
	local v = found
	while v do
		table.insert(pts, 1, { px[v] * WS - OFFSET_XY, py[v] * WS - OFFSET_XY, hs[v], gs[v] })
		v = came[v]
	end
	pts[#pts] = { x1, y1, z1, gs[found] }
	return pts
end

function Graph.LocalPath(instance, x0, y0, z0, x1, y1, z1)
	local g = graphs[instance]
	if not g or not g.wc then return end
	local m = LOCAL_MARGIN / WS
	local sx0, sy0 = floor((x0 + OFFSET_XY) / WS + 0.5), floor((y0 + OFFSET_XY) / WS + 0.5)
	local sx1, sy1 = floor((x1 + OFFSET_XY) / WS + 0.5), floor((y1 + OFFSET_XY) / WS + 0.5)
	local lox, hix, loy, hiy = min(sx0, sx1) - m, max(sx0, sx1) + m, min(sy0, sy1) - m, max(sy0, sy1) + m
	local pts = gridWay(g, x0, y0, z0, x1, y1, z1, function(nx, ny) return nx >= lox and nx <= hix and ny >= loy and ny <= hiy end, LOCAL_MAX)
	if not pts then return end
	-- straighten: from each corner on to the farthest point the straight walk reaches without falling or getting lost
	local corners, ax, ay, az, i = {}, x0, y0, z0, 1
	while i <= #pts do
		local j = #pts
		while j > i do
			local z, fell, lost, steep = Graph.Walk(instance, ax, ay, az, pts[j][1], pts[j][2], nil, true)
			if not fell and not lost and not steep and abs(z - pts[j][3]) <= CLIMB then break end
			j = j - 1
		end
		corners[#corners + 1] = { pts[j][1], pts[j][2] }
		ax, ay, az = pts[j][1], pts[j][2], pts[j][3]
		i = j + 1
	end
	return corners
end

-- Ways round mobs inside a corridor ----------------------------------------------------------------------------------
-- The route search picks between the graph's edges. An edge is one straight line: where it passes two yards from a
-- mob with fifteen yards of room beside it, so does the route. bendPath takes each walking leg of a found path that
-- crosses aggro zones and, over each stretch that does (BEND_LEAD yards before and after it), looks on the walk grid
-- for a way within BEND_BAND yards of the leg that costs less by the search's own measure (a yard inside a zone
-- costs 1 + JAM x its weight, more near the mob: jamAt). The way is straightened to corners (straight walks within
-- BEND_FIT yards of it) and replaces the stretch when it saves BEND_GAIN yards of cost and BEND_CORNER more for
-- every corner it adds (a route with fewer corners is less to steer; the search's own LEG_COST): a line along the
-- far wall of a canyon, round the edge of a camp, not a kink for one green mob. Swims and narrow walkways stay as
-- they are; so does a leg the walk grid does not know as a straight walk. Returns how many stretches were bent and
-- the milliseconds it took (it runs in the route search's coroutine and yields).
local BEND_LEAD, BEND_BAND, BEND_GAIN, BEND_CORNER, BEND_MIN, BEND_MAX, BEND_POINTS, BEND_FIT = 14, 24, 6, 3, 6, 160, 2500, 2.5

-- What a yard walked at (x, y, z) costs on top of the yard. Not segmentJam's flat price inside a zone: twice it at
-- the mob, falling to nothing at the zone's edge (the same over a walk straight through the middle). A flat price
-- cannot tell two yards from a mob from twelve, and where the zones fill a corridor from wall to wall it moves
-- nothing; where a mob sees the player is not known to the yard either (it wanders, its range is the database's).
local function jamAt(g, x, y, z)
	local w = 0
	for _, zn in ipairs(cellZones(g, floor((x + OFFSET_XY) / g.cs), floor((y + OFFSET_XY) / g.cs))) do
		local dx, dy, r = zn[1] - x, zn[2] - y, zn[4]
		local d2 = dx * dx + dy * dy
		if d2 < r * r and abs(z - zn[3]) < MOB_LAYER then w = w + zn[5] * 2 * (1 - sqrt(d2) / r) end
	end
	w = w * JAM
	return w < JAM_MAX - 1 and w or JAM_MAX - 1
end

-- the cost of the straight walk a -> b by that measure: its yards and what they cost on top
local function lineCost(g, ax, ay, az, bx, by, bz)
	local dx, dy = bx - ax, by - ay
	local len = sqrt(dx * dx + dy * dy)
	local n = max(1, floor(len / WS + 0.5))
	local sum = 0
	for k = 1, n do
		local t = (k - 0.5) / n
		sum = sum + jamAt(g, ax + dx * t, ay + dy * t, az + (bz - az) * t)
	end
	return len * (1 + sum / n)
end

-- the stretches of the leg a -> b (len yards) inside aggro zones, each with BEND_LEAD yards before and after,
-- joined where they meet: { from, to } in yards from a, in order
local function jamSpans(g, ax, ay, az, bx, by, bz, len)
	local dx, dy = bx - ax, by - ay
	local l2 = len * len
	local cs = g.cs
	local x0, x1 = floor((min(ax, bx) + OFFSET_XY) / cs), floor((max(ax, bx) + OFFSET_XY) / cs)
	local y0, y1 = floor((min(ay, by) + OFFSET_XY) / cs), floor((max(ay, by) + OFFSET_XY) / cs)
	stamp = stamp + 1
	local spans = {}
	for cy = y0, y1 do
		for cx = x0, x1 do
			for _, z in ipairs(cellZones(g, cx, cy)) do
				if z[6] ~= stamp then
					z[6] = stamp
					local mx, my, r = z[1], z[2], z[4]
					local t = ((mx - ax) * dx + (my - ay) * dy) / l2
					local px, py = ax + t * dx - mx, ay + t * dy - my
					local h2 = r * r - (px * px + py * py)
					if h2 > 0 then
						local half = sqrt(h2) / len
						local t0, t1 = max(0, t - half), min(1, t + half)
						local tc = min(1, max(0, t))
						if t1 > t0 and abs(az + tc * (bz - az) - z[3]) < MOB_LAYER then
							spans[#spans + 1] = { max(0, t0 * len - BEND_LEAD), min(len, t1 * len + BEND_LEAD) }
						end
					end
				end
			end
		end
	end
	table.sort(spans, function(a, b) return a[1] < b[1] end)
	local out = {}
	for _, sp in ipairs(spans) do
		local last = out[#out]
		if last and sp[1] <= last[2] then
			if sp[2] > last[2] then last[2] = sp[2] end
		else
			out[#out + 1] = sp
		end
	end
	return out
end

-- the way round the mobs of one stretch a -> b (heights az, bz: the ground walked on), as corners { x, y, z } after
-- a, the last one b; nil when no way saves enough
local function bendStretch(instance, g, ax, ay, az, bx, by, bz, weight)
	local dx, dy = bx - ax, by - ay
	local len = sqrt(dx * dx + dy * dy)
	if len < 3 * WS then return end
	local old = lineCost(g, ax, ay, az, bx, by, bz)
	local ux, uy = dx / len, dy / len
	local pts = gridWay(g, ax, ay, az, bx, by, bz, function(sx, sy)
		local x, y = sx * WS - OFFSET_XY - ax, sy * WS - OFFSET_XY - ay
		local t = x * ux + y * uy
		return t >= -2 * WS and t <= len + 2 * WS and abs(x * uy - y * ux) <= BEND_BAND
	end, BEND_POINTS, weight, yield)
	if not pts then return end
	-- The grid's way is a staircase of two-yard steps: its corners are the points a straight line between two others
	-- misses by more than BEND_FIT yards, or cannot be walked along (Douglas-Peucker with the walk as a second test).
	pts[1] = { ax, ay, az, 0 }
	local keep = { [1] = true, [#pts] = true }
	local stack = { { 1, #pts } }
	while #stack > 0 do
		local seg = table.remove(stack)
		local i, j = seg[1], seg[2]
		if j > i + 1 then
			local a, b = pts[i], pts[j]
			local sx, sy = b[1] - a[1], b[2] - a[2]
			local sl = sqrt(sx * sx + sy * sy)
			local far, at = -1, nil
			for k = i + 1, j - 1 do
				local q = pts[k]
				local d = sl > 0 and abs((q[1] - a[1]) * sy - (q[2] - a[2]) * sx) / sl or sqrt((q[1] - a[1]) ^ 2 + (q[2] - a[2]) ^ 2)
				if d > far then far, at = d, k end
			end
			local ok = far <= BEND_FIT
			if ok then
				local z, fell, lost, steep = Graph.Walk(instance, a[1], a[2], a[3], b[1], b[2], nil, true)
				ok = not fell and not lost and not steep and abs(z - b[3]) <= CLIMB
				yield()
			end
			if not ok then
				keep[at] = true
				stack[#stack + 1] = { i, at }
				stack[#stack + 1] = { at, j }
			end
		end
	end
	local corners, new, last = {}, 0, pts[1]
	for k = 2, #pts do
		if keep[k] then
			local q = pts[k]
			new = new + lineCost(g, last[1], last[2], last[3], q[1], q[2], q[3])
			corners[#corners + 1] = { q[1], q[2], q[3] }
			last = q
		end
	end
	if new > old - BEND_GAIN - BEND_CORNER * (#corners - 1) then return end
	return corners
end

-- (off: routes as the search finds them, for tests and tools that compare)
local bending = true
function Graph.SetBending(on) bending = on and true or false end

bendPath = function(instance, g, p, sz)
	if not bending or threat.side == 0 or not g.mobs or not g.wc then return 0, 0 end
	local t0 = debugprofilestop()
	g.zones, g.mobZones = g.zones or {}, g.mobZones or {}
	local function weight(x, y, h) return jamAt(g, x, y, h) end
	local bends = 0
	local nx, ny, nz, nfl = { p.x[1] }, { p.y[1] }, { p.z[1] }, { false }
	local function add(x, y, z, fl)
		local k = #nx + 1
		nx[k], ny[k], nz[k], nfl[k] = x, y, z, fl
	end
	for i = 2, p.n do
		local ax, ay, az, bx, by, bz, fl = p.x[i - 1], p.y[i - 1], i == 2 and sz or p.z[i - 1], p.x[i], p.y[i], p.z[i], p.fl[i]
		local len = sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
		local at = 0 -- yards of the leg dealt with
		if not fl or fl == 0 then
			if len >= 3 * WS and segmentJam(g, ax, ay, az, bx, by, bz) >= BEND_MIN then
				local cx, cy, cz = ax, ay, az
				for _, sp in ipairs(jamSpans(g, ax, ay, az, bx, by, bz, len)) do
					if sp[2] - sp[1] <= BEND_MAX then
						local sx, sy = ax + (bx - ax) * sp[1] / len, ay + (by - ay) * sp[1] / len
						local ex, ey = ax + (bx - ax) * sp[2] / len, ay + (by - ay) * sp[2] / len
						-- the heights at its ends, by walking the leg: which also says the grid knows the leg as a walk
						local zs, fell, lost, steep = cz, false, false, false
						if sp[1] > at then zs, fell, lost, steep = Graph.Walk(instance, cx, cy, cz, sx, sy, nil, true) end
						if fell or lost or steep then break end
						local ze
						ze, fell, lost, steep = Graph.Walk(instance, sx, sy, zs, ex, ey, nil, true)
						if fell or lost or steep then break end
						local toEnd = sp[2] >= len - 1e-6
						if toEnd then
							if abs(ze - bz) > CLIMB then break end
							ze = bz
						end
						local way = bendStretch(instance, g, sx, sy, zs, ex, ey, ze, weight)
						if way then
							if sp[1] > at + 1e-6 then add(sx, sy, zs, 0) end
							for k, c in ipairs(way) do add(c[1], c[2], c[3], k == #way and toEnd and fl or 0) end
							bends = bends + 1
							cx, cy, cz, at = ex, ey, ze, sp[2]
						end
					end
				end
			end
		end
		if at < len - 1e-6 or len == 0 then add(bx, by, bz, fl) end
	end
	if bends > 0 then p.x, p.y, p.z, p.fl, p.sf, p.n = nx, ny, nz, nfl, nil, #nx end
	return bends, debugprofilestop() - t0
end

-- The layers' tags ------------------------------------------------------------------------------------------------
-- how many layers the point idx of a decoded cell has (a point of a smooth block has one where its block has ground)
local function slots(cell, idx)
	local i, j = idx % WP, floor(idx / WP)
	if (i % WB == 0 and j % WB == 0) or cell.full[floor(j / WB) * WN + floor(i / WB)] then
		local m = cell.more[idx]
		return (cell.z[idx] and 1 or 0) + (m and #m or 0)
	end
	return cell.z[(j - j % WB) * WP + i - i % WB] and 1 or 0
end

-- a decoded cell's tags: [point index * 8 + the layer's rank from the lowest] = tag, only where there is one;
-- false for a cell without tags
local function cellTags(g, key, cell)
	local t = cell.tags
	if t ~= nil then return t end
	t = false
	local s, lo, hi, off = g.tcells, 1, g.tc or 0, nil
	while lo <= hi do
		local mid = floor((lo + hi) / 2)
		local k = v4(s, (mid - 1) * 9 + 1)
		if k == key then off = v5(s, (mid - 1) * 9 + 5) break end
		if k < key then lo = mid + 1 else hi = mid - 1 end
	end
	if off then
		t = {}
		local p
		s, p = cellData(g.tags, off)
		local runs, idx, rank, n = v2(s, p), 0, 0, slots(cell, 0)
		p = p + 2
		if runs == 4095 then runs, p = v3(s, p), p + 3 end -- (a cell of more runs: their number in the next 3 chars)
		local wide = 2 ^ (6 - (g.tb or 3)) -- (what a run's first char holds over the tag: tb bits of 6)
		for _ = 1, runs do
			local a, b = byte(s, p, p + 1)
			a, b = DEC[a], DEC[b]
			local tag = floor(a / wide)
			for _ = 1, a % wide * 64 + b + 1 do
				while rank >= n and idx < WP * WP do
					idx, rank = idx + 1, 0
					n = slots(cell, idx)
				end
				if tag > 0 then t[idx * 8 + rank] = tag end
				rank = rank + 1
			end
			p = p + 2
		end
	end
	cell.tags = t
	return t
end

-- the tag of the layer nearest height q (quarter yards; within reach yards) at grid point (sx, sy), and the layer's
-- height (quarter yards); nil without such a layer
local TAG_REACH = 3
local function pointTag(g, sx, sy, q, reach)
	local first, more = walkPoint(g, sx, sy)
	if not first then return end
	local best = first
	if more then
		for i = 1, #more do
			if abs(more[i] - q) < abs(best - q) then best = more[i] end
		end
	end
	if abs(best - q) > (reach or TAG_REACH) * WQ then return end
	local rank = first < best and 1 or 0
	if more then
		for i = 1, #more do
			if more[i] < best then rank = rank + 1 end
		end
	end
	local cx, cy = floor(sx / WP), floor(sy / WP)
	local key = cx + cy * 1024
	local tags = cellTags(g, key, walkCell(g, key, WALK))
	return tags and tags[((sy - cy * WP) * WP + sx - cx * WP) * 8 + rank] or 0, best
end

-- the height (quarter yards) of the layer nearest q at grid point (sx, sy); nil without ground there
local function nearestLayer(g, sx, sy, q)
	local first, more = walkPoint(g, sx, sy)
	if not first then return end
	local best = first
	if more then
		for i = 1, #more do
			if abs(more[i] - q) < abs(best - q) then best = more[i] end
		end
	end
	return best
end

-- The ground height at (x, y) on the layer at height z, where it is known to be the real surface: in a grid square
-- tagged drawable, the blend of its four corners' layers, exactly as the square was checked when the grid was built
-- (against the collision surface every half yard, nothing over it). nil anywhere else: at an edge, a step, a fence,
-- on ground rougher than the grid, where the grid's layer is not the surface, or more than DRAW_OFF yards from z. Ground dots and the beacon are
-- drawn only on such ground.
local DRAW_REACH, DRAW_FIT, DRAW_OFF = 3.5, 1.3 + 1.3 * 2, 1
function Graph.DrawZ(instance, x, y, z)
	local g = graphs[instance]
	if not g or not g.tc then return end
	local gx, gy = (x + OFFSET_XY) / WS, (y + OFFSET_XY) / WS
	local ix, iy = floor(gx), floor(gy)
	local tag, c0 = pointTag(g, ix, iy, (z + OFFSET_Z) * WQ, DRAW_REACH)
	if not tag or tag % 8 < 4 then return end
	local c1, c2, c3 = nearestLayer(g, ix + 1, iy, c0), nearestLayer(g, ix, iy + 1, c0), nearestLayer(g, ix + 1, iy + 1, c0)
	if not (c1 and c2 and c3) or abs(c1 - c0) > DRAW_FIT * WQ or abs(c2 - c0) > DRAW_FIT * WQ or abs(c3 - c0) > DRAW_FIT * WQ then return end
	local fx, fy = gx - ix, gy - iy
	local h = (c0 * (1 - fx) * (1 - fy) + c1 * fx * (1 - fy) + c2 * (1 - fx) * fy + c3 * fx * fy) / WQ - OFFSET_Z
	if abs(h - z) <= DRAW_OFF then return h end -- (else it is another layer's square: not the ground asked for)
end

-- What the game says of a player standing on the layer at height z at (x, y): indoors (IsIndoors()), swimming
-- (IsSwimming(): the layer is the surface of water too deep to stand in), and third whether it is road (the client
-- paints it with a road texture). nil where the walk grid has no such layer (or the data has no tags).
function Graph.LayerTag(instance, x, y, z)
	local g = graphs[instance]
	if not g or not g.tc then return end
	local gx, gy = (x + OFFSET_XY) / WS, (y + OFFSET_XY) / WS
	local q = (z + OFFSET_Z) * WQ
	local tag = pointTag(g, floor(gx + 0.5), floor(gy + 0.5), q)
	if not tag then
		local ix, iy = floor(gx), floor(gy)
		for c = 0, 3 do
			tag = tag or pointTag(g, ix + c % 2, iy + floor(c / 2), q)
		end
	end
	if tag then return tag % 2 == 1, floor(tag / 2) % 2 == 1, floor(tag / 16) % 2 == 1 end
end

-- Straight over open ground ---------------------------------------------------------------------------------------
-- The route search picks between the graph's edges, and the graph is sparse: its nodes lie tens of yards apart,
-- each joined to the few around it, and a route began at one of the four nodes nearest the player and ended at one
-- by the goal. A trip a player could walk in one line came out as a walk from node to node, with corners where
-- nothing is in the way, and often began by leading away from the goal: 13 to 25 yards more than needed whatever
-- the trip's length (measured against the navmesh's own paths on 311 trips: 13 % on those under a hundred yards).
-- Where the walk grid says the ground is open (openWalk) a route now goes straight:
--   directPath   straight to a goal within DIRECT_MAX yards, or round what stands on the line (openWay): taken
--                without a search where it is as good as the straight line, else if it is the cheaper of the two;
--   openNodes    (with the search) a route starts and ends at the nodes on its way that one open walk reaches;
--   straighten   a found route's corners are cut where one open walk passes them.
-- Always by the search's own measure (pathCost: the yards, LEG_COST a leg, the mobs along it): a route the search
-- led round a camp is not pulled back through it. Swims, narrow walkways and everything indoors stay as they were.
-- All of it runs in the route search's coroutine and yields; none of it without the open-ground tags (g.tb 4 and up).
local STRAIGHT_AHEAD = 24 -- corners ahead of one that straighten tries to reach in one walk
local OPEN_FIT = 1.3 + 1.3 * 2 -- (CLIMB + SLOPE x a grid step: a neighbour's layer going on from this one)

-- a few yards a -> b as the walk grid knows them (on one layer, within its edges): the height arrived at, or nil
local function hop(g, ax, ay, az, bx, by)
	local n = max(1, floor(sqrt((bx - ax) ^ 2 + (by - ay) ^ 2) / WALK_STEP + 0.999))
	local z = az
	for k = 1, n do
		z = gridZ(g, WALK, ax + (bx - ax) * k / n, ay + (by - ay) * k / n, z, 0, nil, true)
		if not z then return end
	end
	return z
end

-- the grid square from point (sx, sy) towards +x, +y on the layer at q (quarter yards): its tag where it is open
-- ground outdoors and dry, and the layer's height there
local function openSquare(g, sx, sy, q)
	local tag, h = pointTag(g, sx, sy, q, OPEN_FIT)
	if tag and floor(tag / 8) % 2 == 1 and tag % 4 == 0 then return tag, h end
	return nil, h, tag
end

-- Whether the straight line a -> b lies on open ground all the way: every grid square it passes through is tagged
-- open on the layer walked (navbuild clear: all of the square is on the navmesh, which keeps a body's width off
-- walls, fences, trunks and ledges and has no ground too steep to walk), outdoors and dry, from a's height to b's.
-- The walk grid's heights alone do not say so: it has ground on both sides of a fence, and of the straight lines
-- they call a walk 24 % were stopped when walked over the collision surfaces (of these, 1.4 %; of the graph's own
-- edges, 2.8 %). The squares a and b are in need not be open themselves (a path node by a wall, a quest giver at a
-- counter) where the grid knows the yards of the line inside them as a plain walk. Second, what a yard of it costs
-- in the route style (1 without the data's ground): by each square's stretch of the line, steep or gentle by the
-- grade from the square before (its layer's height) and road by its tag, as pack.py's edge_ground prices the edges.
local GENTLE_GRADE, STEEP_GRADE = math.tan(math.rad(30)), math.tan(math.rad(40))
openWalk = function(g, ax, ay, az, bx, by, bz)
	local priced, cost, step = g.ground ~= nil, 0, WS
	local gx0, gy0 = (ax + OFFSET_XY) / WS, (ay + OFFSET_XY) / WS
	local gx1, gy1 = (bx + OFFSET_XY) / WS, (by + OFFSET_XY) / WS
	local ix, iy, ex, ey = floor(gx0), floor(gy0), floor(gx1), floor(gy1)
	local dx, dy = gx1 - gx0, gy1 - gy0
	local sx, sy = dx > 0 and 1 or -1, dy > 0 and 1 or -1
	local tdx, tdy = dx ~= 0 and abs(1 / dx) or huge, dy ~= 0 and abs(1 / dy) or huge
	local tx = dx ~= 0 and (dx > 0 and ix + 1 - gx0 or gx0 - ix) * tdx or huge
	local ty = dy ~= 0 and (dy > 0 and iy + 1 - gy0 or gy0 - iy) * tdy or huge
	-- a line along a grid line runs between two rows of squares: either row's will do
	local alongX, alongY = dy == 0 and gy0 == iy, dx == 0 and gx0 == ix
	local q, t0 = (az + OFFSET_Z) * WQ, 0
	while true do
		local t1 = min(tx, ty, 1)
		local open, h, tag = openSquare(g, ix, iy, q)
		if not open and alongX then open, h = openSquare(g, ix, iy - 1, q) end
		if not open and alongY then open, h = openSquare(g, ix - 1, iy, q) end
		local last, q0 = ix == ex and iy == ey, q
		if open then
			q, tag = h, open
		elseif (t0 == 0 or last) and tag and tag % 4 == 0 then
			-- an end's own square: the yards of the line in it, walked on the grid
			local x0, y0 = ax + (bx - ax) * t0, ay + (by - ay) * t0
			local z = t0 == 0 and az or gridZ(g, WALK, x0, y0, q / WQ - OFFSET_Z, WS, nil, true)
			z = z and hop(g, x0, y0, z, ax + (bx - ax) * t1, ay + (by - ay) * t1)
			if not z then return false end
			q = (z + OFFSET_Z) * WQ
		else
			return false
		end
		if priced then
			local grade = abs(q - q0) / WQ / step
			cost = cost + (t1 - t0) * (grade >= STEEP_GRADE and style.steep or floor(tag / 16) % 2 == 1 and style.road
				or grade >= GENTLE_GRADE and style.gentle or 1)
		end
		if last and not open then return abs(q / WQ - OFFSET_Z - bz) <= CLIMB, priced and t1 > 0 and cost / t1 or 1 end
		if last or t1 >= 1 then break end -- (b on a grid line: the square past it is only touched)
		t0 = t1
		if abs(tx - ty) < 1e-9 then -- through a grid corner: on into the square across it
			ix, iy, tx, ty, step = ix + sx, iy + sy, tx + tdx, ty + tdy, WS * 1.4142
		elseif tx < ty then
			ix, tx, step = ix + sx, tx + tdx, WS
		else
			iy, ty, step = iy + sy, ty + tdy, WS
		end
		if (ix - ex) * sx > 0 or (iy - ey) * sy > 0 then return false end -- (rounding walked the line past its end square)
	end
	return abs(q / WQ - OFFSET_Z - bz) <= OPEN_FIT, priced and cost / max(1e-9, min(tx, ty, 1)) or 1
end

-- A way a -> b over open ground where the straight line is not one (a tree on it, a rock, the corner of a house):
-- over the walk grid's points, each joined to its 8 neighbours along the side of an open square or across one,
-- within OPEN_BAND yards of the line and at most OPEN_POINTS of them, mobs priced as in the ways round them
-- (weight: jamAt). Its ends are the corners of the squares a and b are in, where the grid knows the step to them as
-- a plain walk (the squares themselves need not be open: a player beside a tree, a quest giver at a wall). The way
-- is pulled tight: a corner only where the straight walk on would leave open ground. Returns the corners after a
-- ({ x, y, z } each, the last one b), or nil. Runs in the route search's coroutine and yields.
local OPEN_BAND, OPEN_POINTS = 30, 1500
local function openWay(g, ax, ay, az, bx, by, bz, weight)
	local len = sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
	if len < WS then return end
	local lx, ly = (bx - ax) / len, (by - ay) / len
	local function key(sx, sy, h) return (sx * 20000 + sy) * 2048 + floor(h / 4) % 2048 end
	local function ends(x, y, z, to)
		local ix, iy = floor((x + OFFSET_XY) / WS), floor((y + OFFSET_XY) / WS)
		local out = {}
		for c = 0, 3 do
			local sx, sy = ix + c % 2, iy + floor(c / 2)
			local px, py = sx * WS - OFFSET_XY, sy * WS - OFFSET_XY
			local first, more = walkPoint(g, sx, sy)
			local h = first and layer(first, more, z)
			if h and abs(h - z) <= CLIMB + SLOPE * WS * 1.5 then
				local arrived = to and hop(g, px, py, h, x, y) or not to and hop(g, x, y, z, px, py)
				if arrived and abs(arrived - (to and z or h)) <= CLIMB then
					out[#out + 1] = { sx, sy, h, sqrt((px - x) ^ 2 + (py - y) ^ 2) }
				end
			end
		end
		return out
	end
	local goal = {}
	for _, c in ipairs(ends(bx, by, bz, true)) do goal[key(c[1], c[2], c[3])] = c[4] end
	if not next(goal) then return end
	local gs, came, hs, px, py = {}, {}, {}, {}, {}
	local hk, hv, hn = {}, {}, 0
	local function hdist(sx, sy) return sqrt((sx * WS - OFFSET_XY - bx) ^ 2 + (sy * WS - OFFSET_XY - by) ^ 2) end
	for _, c in ipairs(ends(ax, ay, az, false)) do
		local k = key(c[1], c[2], c[3])
		gs[k], hs[k], px[k], py[k] = c[4], c[3], c[1], c[2]
		hn = heapPush(hk, hv, hn, c[4] + hdist(c[1], c[2]), k)
	end
	local ws = weight and {}
	local closed, found, searched = {}, nil, 0
	while hn > 0 and searched < OPEN_POINTS do
		local _, u
		_, u, hn = heapPop(hk, hv, hn)
		if not closed[u] then
			closed[u] = true
			searched = searched + 1
			if searched % 60 == 0 then yield() end
			if goal[u] then found = u break end
			local ux, uy, uh = px[u], py[u], hs[u]
			local q = (uh + OFFSET_Z) * WQ
			for _, d in ipairs(DIRS) do
				local nx, ny = ux + d[1], uy + d[2]
				local rx, ry = nx * WS - OFFSET_XY - ax, ny * WS - OFFSET_XY - ay
				local t = rx * lx + ry * ly
				if t >= -2 * WS and t <= len + 2 * WS and abs(rx * ly - ry * lx) <= OPEN_BAND then
					local diag = d[1] ~= 0 and d[2] ~= 0
					local step = diag and WS * 1.4142 or WS
					local f, mo = walkPoint(g, nx, ny)
					local h = f and layer(f, mo, uh)
					if h and abs(h - uh) <= CLIMB + SLOPE * step then
						local mx, my = min(ux, nx), min(uy, ny)
						local ok
						if diag then
							ok = openSquare(g, mx, my, q)
						elseif d[1] ~= 0 then
							ok = openSquare(g, mx, uy, q) or openSquare(g, mx, uy - 1, q)
						else
							ok = openSquare(g, ux, my, q) or openSquare(g, ux - 1, my, q)
						end
						local v = ok and key(nx, ny, h)
						if v and not closed[v] then
							local c = gs[u] + step
							if ws then
								local w = ws[v]
								if not w then w = weight(nx * WS - OFFSET_XY, ny * WS - OFFSET_XY, h); ws[v] = w end
								c = c + step * w
							end
							if not gs[v] or c < gs[v] then
								gs[v], came[v], hs[v], px[v], py[v] = c, u, h, nx, ny
								hn = heapPush(hk, hv, hn, c + hdist(nx, ny), v)
							end
						end
					end
				end
			end
		end
	end
	if not found then return end
	local pts = { { bx, by, bz } }
	local v = found
	while v do
		table.insert(pts, 1, { px[v] * WS - OFFSET_XY, py[v] * WS - OFFSET_XY, hs[v] })
		v = came[v]
	end
	table.insert(pts, 1, { ax, ay, az })
	-- pulled tight: from each corner on to the farthest point one open walk reaches (looked for from the far end
	-- back in strides, then forward a point at a time)
	local out, i, n = {}, 1, #pts
	local function walks(a, k)
		local b = pts[k]
		return openWalk(g, a[1], a[2], a[3], b[1], b[2], b[3])
	end
	while i < n do
		local a, j = pts[i], n
		if j > i + 1 and not walks(a, j) then
			local stride = max(1, floor((j - i) / 8))
			local good, k = i + 1, j - stride
			while k > i + 1 do
				if walks(a, k) then good = k break end
				k = k - stride
			end
			local top = min(good + stride - 1, j - 1)
			while good < top and walks(a, good + 1) do good = good + 1 end
			j = good
		end
		local _, f = walks(a, j) -- (what a yard of the leg costs in the route style: 1 for a step the grid knows)
		out[#out + 1] = { pts[j][1], pts[j][2], pts[j][3], f or 1 }
		i = j
		yield()
	end
	return out
end

-- what a path costs by the route search's measure: its yards (a swim's and a narrow walkway's more, and as the route
-- style prices their ground: p.sf), LEG_COST a leg, the mobs along it; z1: the height it starts at
pathCost = function(g, p, z1)
	local mobs = threat.side ~= 0 and g.mobs
	local sum = 0
	for i = 2, p.n do
		local az = i == 2 and z1 or p.z[i - 1]
		local len = sqrt((p.x[i] - p.x[i - 1]) ^ 2 + (p.y[i] - p.y[i - 1]) ^ 2)
		sum = sum + len * (MULT[(p.fl[i] or 0) % 8] or 1) * (p.sf and p.sf[i] or 1) + LEG_COST + (mobs and segmentJam(g, p.x[i - 1], p.y[i - 1], az, p.x[i], p.y[i], p.z[i]) or 0)
			+ town(p.x[i - 1], p.y[i - 1], p.x[i], p.y[i])
	end
	return sum
end

-- The way straight there: one open walk, or one round what stands on the line (openWay), for a goal within
-- DIRECT_MAX yards of a player whose height and the goal's are known. A path { x, y, z, fl, n } with its cost, or nil.
local DIRECT_MAX, DIRECT_SURE = 250, 1.05
directPath = function(g, sx, sy, sz, tx, ty, tz)
	if not straightening or (g.tb or 3) < 4 or not g.wc or not sz or not tz then return end
	local d = sqrt((tx - sx) ^ 2 + (ty - sy) ^ 2)
	if d > DIRECT_MAX then return end
	g.zones, g.mobZones = g.zones or {}, g.mobZones or {}
	local mobs = threat.side ~= 0 and g.mobs
	local open, f = openWalk(g, sx, sy, sz, tx, ty, tz)
	local way = open and { { tx, ty, tz, f } }
		or openWay(g, sx, sy, sz, tx, ty, tz, mobs and function(x, y, h) return jamAt(g, x, y, h) end or nil)
	if not way then return end
	local p = { x = { sx }, y = { sy }, z = { sz }, fl = { false }, sf = {}, n = #way + 1 }
	for k, c in ipairs(way) do
		p.x[k + 1], p.y[k + 1], p.z[k + 1], p.fl[k + 1], p.sf[k + 1] = c[1], c[2], c[3], k > 1 and k < #way and 0 or false, c[4]
	end
	local cost = pathCost(g, p, sz)
	-- (sure: as good as the straight line, whatever the path network would offer: in the route style, a straight line
	-- all on the cheapest ground)
	return p, cost, cost <= d * DIRECT_SURE * (g.ground and styleMin() or 1) + 2 * LEG_COST
end

-- Cuts a found path's corners: from each corner on, the farthest of the next STRAIGHT_AHEAD that one open walk
-- reaches takes the place of those between, where that costs no more. Returns how many it cut and the milliseconds.
straighten = function(g, p, sz, tz)
	local n = p.n
	if not straightening or n < 3 or not g.wc or (g.tb or 3) < 4 then return 0, 0 end
	local t0 = debugprofilestop()
	local mobs = threat.side ~= 0 and g.mobs
	if mobs then g.zones, g.mobZones = g.zones or {}, g.mobZones or {} end
	-- the heights walked from and to: the corners' own, the player's ground and the target's on the layers they are on
	local zs = {}
	for i = 2, n - 1 do zs[i] = p.z[i] end
	zs[1] = sz or gridZ(g, WALK, p.x[1], p.y[1], p.z[2], sqrt((p.x[2] - p.x[1]) ^ 2 + (p.y[2] - p.y[1]) ^ 2))
	zs[n] = tz or gridZ(g, WALK, p.x[n], p.y[n], p.z[n - 1], sqrt((p.x[n] - p.x[n - 1]) ^ 2 + (p.y[n] - p.y[n - 1]) ^ 2))
	-- what the legs cost the search: cum[i] = from corner 1 to corner i
	local cum = { 0 }
	for i = 2, n do
		local len = sqrt((p.x[i] - p.x[i - 1]) ^ 2 + (p.y[i] - p.y[i - 1]) ^ 2)
		local jam = mobs and zs[i - 1] and zs[i] and segmentJam(g, p.x[i - 1], p.y[i - 1], zs[i - 1], p.x[i], p.y[i], zs[i]) or 0
		cum[i] = cum[i - 1] + len * (MULT[(p.fl[i] or 0) % 8] or 1) * (p.sf and p.sf[i] or 1) + LEG_COST + jam + town(p.x[i - 1], p.y[i - 1], p.x[i], p.y[i])
	end
	local least = g.ground and styleMin() or 1
	local keep, sf, i = { 1 }, {}, 1
	while i < n do
		local j = i + 1
		if zs[i] then
			local last = i
			while last < n and last - i < STRAIGHT_AHEAD and (p.fl[last + 1] or 0) == 0 do last = last + 1 end
			for c = last, i + 2, -1 do
				if zs[c] then
					local len = sqrt((p.x[c] - p.x[i]) ^ 2 + (p.y[c] - p.y[i]) ^ 2)
					-- (in the route style: a cut over grass is no cheaper than the road it leaves)
					local ok, f = false, 1
					if len * least + LEG_COST <= cum[c] - cum[i] + 1e-6 then
						ok, f = openWalk(g, p.x[i], p.y[i], zs[i], p.x[c], p.y[c], zs[c])
						ok = ok and len * f + LEG_COST <= cum[c] - cum[i] + 1e-6
					end
					if ok and (mobs or townCost) then
						ok = len * f + LEG_COST + (mobs and segmentJam(g, p.x[i], p.y[i], zs[i], p.x[c], p.y[c], zs[c]) or 0)
							+ town(p.x[i], p.y[i], p.x[c], p.y[c]) <= cum[c] - cum[i] + 1e-6
					end
					yield()
					if ok then j, sf[c] = c, f break end
				end
			end
		end
		keep[#keep + 1] = j
		i = j
	end
	local cut = n - #keep
	if cut > 0 then
		local nx, ny, nz, nfl, nsf = {}, {}, {}, {}, {}
		for m, k in ipairs(keep) do
			nx[m], ny[m], nz[m] = p.x[k], p.y[k], p.z[k]
			nsf[m] = m > 1 and (keep[m - 1] == k - 1 and p.sf and p.sf[k] or sf[k]) or nil
			-- (a straight walk is no graph edge; one from the start or to the target is marked as those legs are)
			if m > 1 then
				if keep[m - 1] == k - 1 then nfl[m] = p.fl[k] else nfl[m] = (keep[m - 1] > 1 and k < n) and 0 or false end
			else
				nfl[m] = false
			end
		end
		p.x, p.y, p.z, p.fl, p.sf, p.n = nx, ny, nz, nfl, nsf, #keep
	end
	return cut, debugprofilestop() - t0
end

-- The floors a player at (x, y) can be standing on, when nothing else is known (a login, a teleport): every layer
-- the walk grid has at the four grid points around, as heights zs[1..n] at (x, y) and how likely each is ps[1..n]
-- (they add up to 1); second, whether one of them is known rather than likely (a flight master's). A layer counts by the path nodes within LIKELY_REACH yards on it, nearer nodes more and the
-- nodes where a player stands to talk to an NPC LIKELY_POI times (NPCs stand where players go; one whose height is
-- known has them on its own floor only): Ironforge's halls win over the mountainside over them, which has more
-- nodes close by but no NPCs. A layer with no nodes near still counts a little (FLOOR_ANY). At a flight master
-- (where a flight lands) the flight master's floor is near certain: Orgrimmar's is on a tower. Returns n (0 where
-- the walk grid has no ground). Nodes on a walkable piece cut off from the world (the top of a cave's shell under
-- the hill, a sealed space under a floor, a roof) count FLOOR_CUT_OFF times: the pieces a player gets to are the
-- continent's biggest and those a flight, boat or lift goes to (Thunder Bluff's mesas, Teldrassil).
local AT_TAXI, LIKELY_REACH, LIKELY_POI = 8, 40, 5
local FLOOR_MERGE, FLOOR_ANY, FLOOR_TAXI, FLOOR_CUT_OFF = 2.5, 0.005, 100, 0.05
reachablePieces = function(g)
	local r = g.reach
	if r then return r end
	r = { [0] = true }
	local L = g.links
	for _, pos in pairs(L and L.taxi or {}) do
		if pos[4] then r[pos[4]] = true end
	end
	for _, ride in ipairs(L and L.rides or {}) do
		if ride[13] then r[ride[13]] = true end
		if ride[14] then r[ride[14]] = true end
	end
	for _, other in pairs(graphs) do -- where another continent's rides land here
		for _, ride in ipairs(other ~= g and other.links and other.links.rides or {}) do
			if rawget(graphs, ride[6]) == g and ride[14] then r[ride[14]] = true end
		end
	end
	g.reach = r
	return r
end

-- When no route goes from a spot (x, y) at height z (nil: whichever layer its nearest node is on), where else it
-- may start: { x, y, z, how } each, first the other floors at the spot whose walkable piece is another one, a
-- reachable piece first ("floor"), then the nearest node of a reachable piece within RETRY_MAIN yards ("main"). The
-- floor believed may be a sealed space under the street (the tracking is a belief), or the spot's nearest node on a
-- piece of its own.
local RETRY_MAIN = 25
local function pieceOf(g, x, y, z)
	local f = nearest(g, x, y, 1, nil, z)[1]
	if f and f[2] < 60 and (not z or abs(g.z[f[1]] - z) <= LAYER_GAP) then return v2(g.comps, (f[1] - 1) * 2 + 1) end
end
otherStarts = function(g, x, y, z)
	local out = {}
	if not g.comps or (g.n or 0) == 0 then return out end
	decodeNodes(g)
	local reach = reachablePieces(g)
	local own = pieceOf(g, x, y, z)
	local tried = { [own or -1] = true }
	local later = {}
	for _, h in ipairs(layersAt(g, x, y)) do
		local piece = (not z or abs(h - z) > LAYER_GAP) and pieceOf(g, x, y, h)
		if piece and not tried[piece] then
			tried[piece] = true
			local list = reach[piece] and out or later
			list[#list + 1] = { x, y, h, "floor" }
		end
	end
	-- (from a floor players get to, no route starts on one they do not: it would lead through the walls around it)
	if not (own and reach[own]) then
		for _, s in ipairs(later) do out[#out + 1] = s end
	end
	for _, c in ipairs(nearest(g, x, y, 24)) do
		local id = c[1]
		local piece = v2(g.comps, (id - 1) * 2 + 1)
		if c[2] <= RETRY_MAIN and reach[piece] and not tried[piece] then
			out[#out + 1] = { g.x[id], g.y[id], g.z[id], "main" }
			break
		end
	end
	return out
end
-- Whether a walkable piece (Graph.Piece) is one a player gets to: the continent's biggest or one a flight, boat or
-- lift goes to.
function Graph.Reachable(instance, piece)
	local g = graphs[instance]
	if not g or not piece then return false end
	return reachablePieces(g)[piece] or false
end
-- cut (optional): cut[i] = false for a floor with path nodes of a reachable piece within LIKELY_REACH on it, else
-- "cut" (a roof, a ledge, a piece cut off from the world, or no nodes near at all), or "sealed" for one whose nodes
-- are all on cut-off pieces, that lies at most SEAL_GAP yards under a floor that is not cut and over none: a sealed
-- space under a floor (the ground under Stormwind's streets, 35 yd under them, also under its bank's floor), where
-- no player walks. (A cut piece over a floor that is not is often walked after all: Ironforge's walkway over the
-- Great Forge is a piece of its own in the path data.)
local SEAL_GAP = 50
function Graph.Floors(instance, x, y, zs, ps, cut)
	local g = graphs[instance]
	if not g or not g.wc then return 0 end
	local gx, gy = (x + OFFSET_XY) / WS, (y + OFFSET_XY) / WS
	local ix, iy = floor(gx), floor(gy)
	local n = 0
	local function add(h)
		for i = 1, n do
			if abs(zs[i] - h) <= FLOOR_MERGE then return end
		end
		n = n + 1
		zs[n] = h
	end
	local nx, ny = floor(gx + 0.5) - ix, floor(gy + 0.5) - iy -- the nearest grid point first: its heights are kept
	for c = 0, 3 do
		local first, more = walkPoint(g, ix + (c % 2 == 0 and nx or 1 - nx), iy + (c < 2 and ny or 1 - ny))
		if first then
			local h = gridZ(g, WALK, x, y, first / WQ - OFFSET_Z, 0)
			add(h or first / WQ - OFFSET_Z)
			for _, q in ipairs(more or {}) do
				h = gridZ(g, WALK, x, y, q / WQ - OFFSET_Z, 0)
				add(h or q / WQ - OFFSET_Z)
			end
		end
	end
	if n == 0 then return 0 end
	if n == 1 then
		ps[1] = 1
		if cut then cut[1] = false end
		return 1
	end
	local known = false
	local near = {}
	if (g.n or 0) > 0 then
		decodeNodes(g)
		near = nearest(g, x, y, 80)
	end
	local total, reach = 0, g.comps and reachablePieces(g)
	for i = 1, n do
		local score, linked, island = FLOOR_ANY, not reach, false
		for _, a in ipairs(near) do
			if a[2] < LIKELY_REACH and abs(g.z[a[1]] - zs[i]) < LAYER_GAP then
				local w = (flag(g.f[a[1]], NODE_POI) and LIKELY_POI or 1) / (a[2] + 10)
				if reach and not reach[v2(g.comps, (a[1] - 1) * 2 + 1)] then
					w, island = w * FLOOR_CUT_OFF, true
				else
					linked = true
				end
				score = score + w
			end
		end
		ps[i] = score
		if cut then cut[i] = not linked and (island and "island" or "cut") end
	end
	if cut then
		for i = 1, n do
			if cut[i] == "island" then
				local over, under = false, false
				for j = 1, n do
					if not cut[j] then
						over = over or (zs[j] > zs[i] + LAYER_GAP and zs[j] <= zs[i] + SEAL_GAP)
						under = under or zs[j] < zs[i]
					end
				end
				cut[i] = over and not under and "sealed" or "cut"
			end
		end
	end
	for _, pos in pairs(g.links and g.links.taxi or {}) do
		if (pos[1] - x) ^ 2 + (pos[2] - y) ^ 2 < AT_TAXI * AT_TAXI then
			local best
			for i = 1, n do
				if abs(zs[i] - pos[3]) < LAYER_GAP and (not best or abs(zs[i] - pos[3]) < abs(zs[best] - pos[3])) then best = i end
			end
			if best then
				ps[best] = ps[best] + FLOOR_TAXI
				known = true
			end
		end
	end
	for i = 1, n do total = total + ps[i] end
	for i = 1, n do ps[i] = ps[i] / total end
	return n, known
end

-- Most likely ground height at (x, y) when nothing else is known (login, teleport): of the walk grid's layers at
-- the spot, the one most path nodes within LIKELY_REACH yards are on, nearer nodes counting more and the nodes where
-- a player stands to talk to an NPC LIKELY_POI times (NPCs stand where players go; one whose height is known has
-- them on its own floor only). Ironforge's halls win over the mountainside over them, which has more nodes close by
-- but no NPCs. At a flight master (where a flight lands) it is the flight master's: Orgrimmar's is on a tower.
function Graph.LikelyZ(instance, x, y)
	local g = graphs[instance]
	if not g or (g.n or 0) == 0 then return end
	for _, pos in pairs(g.links and g.links.taxi or {}) do
		if (pos[1] - x) ^ 2 + (pos[2] - y) ^ 2 < AT_TAXI * AT_TAXI then return pos[3] end
	end
	decodeNodes(g)
	local near = nearest(g, x, y, 80)
	local layers = layersAt(g, x, y)
	if #layers == 0 then -- no walk grid ground here: the heights of the nodes around
		for _, a in ipairs(near) do if a[2] < LIKELY_REACH then layers[#layers + 1] = g.z[a[1]] end end
	end
	local best, bestScore
	for _, h in ipairs(layers) do
		local score = 0
		for _, a in ipairs(near) do
			if a[2] < LIKELY_REACH and abs(g.z[a[1]] - h) < LAYER_GAP then
				score = score + (flag(g.f[a[1]], NODE_POI) and LIKELY_POI or 1) / (a[2] + 10)
			end
		end
		if not bestScore or score > bestScore then best, bestScore = h, score end
	end
	return best
end

-- Trips: walking plus flight paths, boats, zeppelins, lifts, the tram and portals (tools/links.py, g.links):
--   taxi:    [node id] = { x, y, z, piece }  flight masters, by the ids C_TaxiMap reports
--   flights: flat triples from, to, seconds (direct flights)
--   rides:   { kind, to name, x, y, z, to instance, x, y, z, ride s, wait s, faction, piece, to piece }
-- A piece (g.comps: 2 chars per node, 0 the biggest) is a walkable part of a continent cut off from the rest:
-- Thunder Bluff's mesas, Teldrassil's treetop. Trips are planned on a small graph of places: the start, the
-- goal, the known flight masters, every dock, landing and portal. Walking counts only within one piece, at
-- the straight-line distance times WALK_DETOUR; flights chain through known flight masters like the game's.
local WALK_DETOUR = 1.3
local CLIMB_DETOUR = 3 -- yards of walking per yard of height on foot (a way up or down a cliff winds; a lift does not)
local TAKE_FLIGHT, LAND = 20, 5 -- seconds: talking to the flight master and taking off; landing
local TAKE_RIDE = 15            -- seconds: getting on and off a boat, a zeppelin, a lift, the tram

-- Whether the walk grid has a layer higher than lo and at most hi at the grid point nearest (x, y) (a floor over
-- the player's head: a ceiling for the camera).
function Graph.LayerBetween(instance, x, y, lo, hi)
	local g = graphs[instance]
	if not g or not g.wc then return false end
	local first, more = walkPoint(g, floor((x + OFFSET_XY) / WS + 0.5), floor((y + OFFSET_XY) / WS + 0.5))
	if not first then return false end
	local h = first / WQ - OFFSET_Z
	if h > lo and h <= hi then return true end
	if more then
		for i = 1, #more do
			h = more[i] / WQ - OFFSET_Z
			if h > lo and h <= hi then return true end
		end
	end
	return false
end

-- The lifts on a continent, each { x, y, z, x, y, z } of its two ends (for ns.Track: a player on one is at either
-- height).
function Graph.Lifts(instance)
	local g = graphs[instance]
	local out = {}
	for _, r in ipairs(g and g.links and g.links.rides or {}) do
		if r[1] == "lift" and r[6] == instance then out[#out + 1] = { r[3], r[4], r[5], r[7], r[8], r[9] } end
	end
	return out
end

-- The walkable piece under (x, y) on the layer at height z (any layer without z), nil off the graph.
function Graph.Piece(instance, x, y, z)
	local g = graphs[instance]
	if not g or not g.comps or (g.n or 0) == 0 then return end
	decodeNodes(g)
	local f = nearest(g, x, y, 1, nil, z)[1]
	if f and f[2] < 60 and (not z or abs(g.z[f[1]] - z) <= LAYER_GAP) then return v2(g.comps, (f[1] - 1) * 2 + 1) end
end

-- The pieces a route to (x, y) can end in: those of the nodes the search could end at (an NPC's spot without a
-- known height can have a layer in another piece, such as a mesa's top and the hollow under it), as { piece,
-- height of its nearest goal node }.
local function goalPieces(instance, x, y, z)
	local g = graphs[instance]
	if not g or not g.comps or (g.n or 0) == 0 then return {} end
	decodeNodes(g)
	local out, seen = {}, {}
	for _, c in ipairs(goalNodes(g, x, y, z)) do
		local piece = v2(g.comps, (c[1] - 1) * 2 + 1)
		if c[2] < 60 and (not z or abs(g.z[c[1]] - z) <= LAYER_GAP or flag(g.f[c[1]], NODE_POI)) and not seen[piece] then
			seen[piece] = true
			out[#out + 1] = { piece, g.z[c[1]] }
		end
	end
	return out
end

-- the far end's piece of a ride to another continent: that continent's ride back starts there
-- (nil while that continent's data is not loaded: PlanTrip loads it only for a goal on another continent)
local function farPiece(r)
	local g = rawget(graphs, r[6])
	if not g then return end
	for _, back in ipairs(g and g.links and g.links.rides or {}) do
		if abs(back[3] - r[7]) < 1 and abs(back[4] - r[8]) < 1 and abs(back[5] - r[9]) < 1 then return back[13] end
	end
	return Graph.Piece(r[6], r[7], r[8], r[9])
end

-- s, t: { instance, x, y, z } (t.z may be nil), or t a list of them: the trip goes to whichever is quickest to
-- reach. opts: speed (yards per second on foot), faction ("A" or "H"), known ([node id] = name, the flight
-- masters the player can fly from and to), teleports ({ { kind = "hearth" | "teleport", spot = { instance, x, y, z },
-- seconds, name, ... } }: cast from the start, Nav/Trip.lua), rideWait (fn(ride, instance, t) -> wait, ride seconds |
-- nil: the wait for the next departure when reaching the ride t seconds from now, Nav/Transit.lua; nil: the
-- average). Returns { cost = seconds, legs = { { kind, from = place, to = place, ... } }, goal = index in the list };
-- nil off the graph, nil, true when the goal is on the graph but out of reach.
-- A leg's kind is "walk", "flight" (to.node, to.name; hops), "hearth" or "teleport" (name, seconds, cast = the
-- teleport given) or the ride's kind (name, ride, wait, timed = the wait is the next departure's, r = the ride's data).
-- When nothing goes from s's floor, the trip may start from another floor at s or the nearest node of a reachable
-- piece (otherStarts): then trip.from = { z = the height it starts at, how = "floor" | "main" } (the floor
-- tracking's belief may be wrong: Nav tells it so).
local planTrip
function Graph.PlanTrip(s, t, opts)
	local trip, unreachable = planTrip(s, t, opts)
	if trip then return trip end
	local g = graphs[s.instance]
	if not g then return trip, unreachable end
	local best
	for _, o in ipairs(otherStarts(g, s.x, s.y, s.z)) do
		local alt = planTrip({ instance = s.instance, x = o[1], y = o[2], z = o[3] }, t, opts)
		if alt then
			local d = sqrt((o[1] - s.x) ^ 2 + (o[2] - s.y) ^ 2)
			alt.cost = alt.cost + d * WALK_DETOUR / (opts.speed or 7)
			alt.from = { z = o[3], how = o[4] }
			if not best or alt.cost < best.cost then best = alt end
		end
	end
	if best then return best end
	return trip, unreachable
end
planTrip = function(s, t, opts)
	local places, out = {}, {}
	local function add(inst, x, y, z, piece, pl)
		pl = pl or {}
		pl.instance, pl.x, pl.y, pl.z, pl.piece = inst, x, y, z, piece
		places[#places + 1], out[pl] = pl, {}
		return pl
	end
	local function link(a, b, cost, kind, ride)
		local e = out[a]
		e[#e + 1] = { b, cost, kind, ride }
	end
	local S = add(s.instance, s.x, s.y, s.z, Graph.Piece(s.instance, s.x, s.y, s.z), { kind = "start" })
	if not S.piece then return end
	local goals = {}
	for i, g in ipairs(t[1] and t or { t }) do
		for _, pc in ipairs(goalPieces(g.instance, g.x, g.y, g.z)) do
			goals[add(g.instance, g.x, g.y, g.z or pc[2], pc[1], { kind = "goal", goal = i })] = true
		end
	end
	if not next(goals) then return end
	-- A goal on another continent: the continents the rides go to are needed too (their data loads now, if it has
	-- not: Graph.Preload's rules). A goal on this one never loads another's.
	local cross = false
	for _, g in ipairs(t[1] and t or { t }) do cross = cross or g.instance ~= s.instance end
	if cross then
		local list, seen = {}, {}
		for inst in pairs(graphs) do list[#list + 1], seen[inst] = inst, true end
		local i = 1
		while i <= #list do
			local g = rawget(graphs, list[i])
			for _, r in ipairs(g and g.links and g.links.rides or {}) do
				if not seen[r[6]] then
					seen[r[6]] = true
					if graphs[r[6]] then list[#list + 1] = r[6] end
				end
			end
			i = i + 1
		end
	end
	-- the hearthstone and class teleports (Nav/Trip.lua): cast where the player stands, to a landing on a continent
	-- whose data is loaded (a goal's is, by now)
	for _, tp in ipairs(opts.teleports or {}) do
		local sp = tp.spot
		local pc = rawget(graphs, sp.instance) and Graph.Piece(sp.instance, sp.x, sp.y, sp.z)
		if pc then link(S, add(sp.instance, sp.x, sp.y, sp.z, pc, { kind = "landing", name = tp.name }), tp.seconds, "cast", tp) end
	end
	local known, air = opts.known or {}, {}
	for inst, g in pairs(graphs) do
		for id, pos in pairs(g.links and g.links.taxi or {}) do
			if known[id] and pos[4] then
				local fm = add(inst, pos[1], pos[2], pos[3], pos[4], { kind = "taxi", node = id, name = known[id] })
				air[id] = add(inst, pos[1], pos[2], pos[3], nil, { kind = "air", node = id, name = known[id] })
				link(fm, air[id], TAKE_FLIGHT, "board")
				link(air[id], fm, LAND, "land")
			end
		end
	end
	for inst, g in pairs(graphs) do
		local L = g.links
		if L then
			local f = L.flights
			for k = 1, #f, 3 do
				if air[f[k]] and air[f[k + 1]] then link(air[f[k]], air[f[k + 1]], f[k + 2], "fly") end
			end
			for _, r in ipairs(L.rides) do
				if (r[12] == "" or r[12] == opts.faction) and r[13] then
					local to = r[14]
					if to == false then to = farPiece(r) end
					if to then
						local a = add(inst, r[3], r[4], r[5], r[13], { kind = "dock" })
						local b = add(r[6], r[7], r[8], r[9], to, { kind = "dock" })
						link(a, b, r[10] + r[11] + TAKE_RIDE, r[1], r)
					end
				end
			end
		end
	end

	-- Dijkstra over the places; walking edges are worked out as needed
	local speed = opts.speed or 7
	local cost, prev, how, done = { [S] = 0 }, {}, {}, {}
	local T
	while true do
		local u, cu
		for _, pl in ipairs(places) do
			local c = cost[pl]
			if c and not done[pl] and (not cu or c < cu) then u, cu = pl, c end
		end
		if not u then break end
		if goals[u] then T = u break end
		done[u] = true
		local function relax(v, c, kind, ride, wait, rideS)
			if not cost[v] or cu + c < cost[v] then cost[v], prev[v], how[v] = cu + c, u, { kind, ride, wait, rideS } end
		end
		if u.piece then
			for _, v in ipairs(places) do
				if v.piece == u.piece and v.instance == u.instance and v ~= u and v ~= S and not done[v] then
					local dx, dy = v.x - u.x, v.y - u.y
					local climb = v.z and u.z and abs(v.z - u.z) or 0
					relax(v, (sqrt(dx * dx + dy * dy) + CLIMB_DETOUR * climb) * WALK_DETOUR / speed, "walk")
				end
			end
		end
		for _, e in ipairs(out[u]) do
			local c, r, w, ride = e[2], e[4], nil, nil
			-- a ride whose departures are timed (opts.rideWait, Nav/Transit.lua): the wait for the next one after
			-- reaching the dock cu seconds from now, instead of the average
			if r and e[3] ~= "cast" and opts.rideWait then
				w, ride = opts.rideWait(r, u.instance, cu)
				if w then c = w + (ride or r[10]) + TAKE_RIDE end
			end
			relax(e[1], c, e[3], r, w, ride)
		end
	end
	if not T then return nil, true end

	-- steps back from the goal, then legs: walks joined, a flight from boarding to landing
	local steps = {}
	local v = T
	while prev[v] do
		table.insert(steps, 1, { from = prev[v], to = v, kind = how[v][1], ride = how[v][2], wait = how[v][3], rideS = how[v][4] })
		v = prev[v]
	end
	local legs = {}
	for _, st in ipairs(steps) do
		local last = legs[#legs]
		if st.kind == "walk" and last and last.kind == "walk" then
			last.to = st.to
		elseif st.kind == "walk" then
			legs[#legs + 1] = { kind = "walk", from = st.from, to = st.to }
		elseif st.kind == "board" then
			legs[#legs + 1] = { kind = "flight", from = st.from, hops = 0 }
		elseif st.kind == "fly" then
			last.hops = last.hops + 1
		elseif st.kind == "land" then
			last.to = st.to
		elseif st.kind == "cast" then -- the hearthstone or a teleport: kind "hearth" | "teleport", with what Trip gave
			local tp = st.ride
			legs[#legs + 1] = { kind = tp.kind, from = st.from, to = st.to, name = tp.name, seconds = tp.seconds, cast = tp }
		else
			local r = st.ride
			legs[#legs + 1] = { kind = st.kind, from = st.from, to = st.to, name = r[2], ride = st.rideS or r[10], wait = st.wait or r[11],
				timed = st.wait ~= nil, r = r }
		end
	end
	return { cost = cost[T], legs = legs, goal = T.goal }
end

function Graph.Stats(instance)
	local g = graphs[instance]
	if not g then return end
	return g.n, g.e, g.built
end
