local ADDON, ns = ...

-- Goals -> route -> follow. Something sets a goal (Nav.SetGoal: the guide's current step), or the player heads for
-- a town service, a dungeon or a map pin (/gpath go, Nav.GoPin), or, while a ghost, the corpse. Nav picks the goal's
-- best spot, plans the trip there (walking, flight paths, boats, zeppelins, lifts, the tram, portals: Graph.PlanTrip),
-- the walkable route to where the next ride starts or to the goal (Graph.FindPath), and follows the player along
-- it. Marker, Trail and Dots draw what Nav.path holds.

local Nav = {}
ns.Nav = Nav

local HBD = ns.HBD
local floor, sqrt, min, max, abs, huge = math.floor, math.sqrt, math.min, math.max, math.abs, math.huge

local DEFAULTS = {
	enabled = true,
	marker = true,   -- move the game's in-world waypoint marker along the path
	dots = true,     -- experimental ground dots (camera solved from the marker's screen position)
	minimap = true,
	worldmap = true,
	dotSpacing = 4,  -- yards between ground dots
	dotRange = 60,   -- yards of path ahead drawn as ground dots
	dotSize = 0.8,   -- dot diameter in yards
	focusHeight = 1.9, -- camera pivot height above the feet, yards
	fov = 0,         -- horizontal field of view in degrees; 0 = from the cameraFov CVar
	debug = false,
	routeStyle = "balanced", -- "fastest" | "balanced" | "roads" (Graph.SetRouteStyle)
}

local OFF_PATH = 25   -- yards away from the path before replanning
local OFF_LAYER = 30  -- yards above or below the path's line before replanning (the route is on another layer)
local ADVANCE = 7     -- yards from a corner before the marker moves to the next one
-- trips (flight paths, boats, zeppelins, lifts, the tram, portals): yards from where a ride starts that count as
-- being there, and from where it ends that count as arrived (a ship stops off its dock); seconds past a ride's
-- wait and ride before it counts as missed
local AT_START = { boat = 30, zeppelin = 30, lift = 8, tram = 15, portal = 15 }
local ARRIVED = { boat = 50, zeppelin = 40, lift = 60, tram = 40, portal = 40 } -- a lift's end is told by height
local RIDE_SPARE = 90
-- a cast (hearthstone, teleport): yards from its landing that count as arrived, and walked from where it was asked
-- for that count as walking instead
local CAST_ARRIVED, CAST_WALKED = 80, 40
local INTERACT = 5     -- yards: a goal's radius when it gives none
local KEEP_PICK = 30   -- yards: of a goal's spots, stay on the chosen one until another is this much closer
local PICK_EVERY = 1   -- seconds between looks for a closer spot
local SERVICE_ARRIVED = 10 -- yards from a town service, dungeon entrance or map pin that count as there
local SAME_FLOOR = 10  -- yards of height within which the player is on the goal's floor
local LAYER_GAP = 8    -- yards of height between the player and the route under them before it is another floor's
local FLOOR_HINT, FLOOR_NEAR = 5, 60 -- yards the goal is over or under the player, within this far of it, to say so

-- State, read by Marker, Trail and Dots (and tests): the route being walked, the player's position at the last
-- tick, the spot headed for, the trip, where this walk ends, the ride or flight under way, a route search running,
-- the town service / dungeon / map pin headed for, and which kind of goal the target is.
Nav.path = nil
Nav.at = {}      -- x, y, instance
Nav.target = {}  -- x, y, instance, z
Nav.trip, Nav.dest, Nav.riding, Nav.flying, Nav.planning, Nav.service, Nav.source = nil

local goalKey
local pathId = 0
local offSince

local function segDist(px, py, ax, ay, bx, by)
	local dx, dy = bx - ax, by - ay
	local l2 = dx * dx + dy * dy
	local t = 0
	if l2 > 0 then t = max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / l2)) end
	local qx, qy = ax + dx * t - px, ay + dy * t - py
	return sqrt(qx * qx + qy * qy), t
end

local function dist(ax, ay, bx, by)
	local dx, dy = bx - ax, by - ay
	return sqrt(dx * dx + dy * dy)
end

-- a spot as { instance, x, y, z }: from that or from a positional { instance, x, y, z } (the database's Spot)
local function spotOf(s)
	return { instance = s.instance or s[1], x = s.x or s[2], y = s.y or s[3], z = s.z or s[4] }
end

-- The player's position (HereBeDragons world coordinates x, y, instance); nil where the game gives none; nil, nil,
-- nil, true while the restricted client hides it (in combat): everything holds still until it is back.
local plain = ns.Plain
function Nav.Position()
	local a = UnitPosition("player")
	if a ~= nil and not plain(a) then return nil, nil, nil, true end
	return HBD:GetPlayerWorldPosition()
end

-- a yes/no the game may hide in combat: false then
local function yes(v) return plain(v) and v end

local function hint(text)
	ns.Print(text)
	if UIErrorsFrame then UIErrorsFrame:AddMessage(text, 0.62, 1, 0.25) end
end

-- Goals -------------------------------------------------------------------------------------------------------
local userGoal, userSpots  -- the goal headed for (the held one, else the guide's) and its spots (normalised)
local guideGoal, guideSpots -- Nav.SetGoal's (the guide's)
local heldGoal, heldSpots   -- Nav.HoldGoal's (the player's own: /gpath way, a quest clicked in the tracker or browser)
local corpseGoal = { kind = "corpse", label = "your corpse", radius = SERVICE_ARRIVED, spots = {} }
local pick = { at = -huge } -- of userSpots, the one headed for (sticky)
local lastGoal, targetGoal

-- The goal being headed for: the corpse while a ghost, else the town service, dungeon or map pin from /gpath go or
-- the map, else the one held with Nav.HoldGoal, else the one set with Nav.SetGoal. nil when none.
function Nav.Goal()
	if yes(UnitIsGhost("player")) then return corpseGoal end
	if Nav.service then return Nav.service.goal end
	return userGoal
end

local function goalChanged()
	local g = Nav.Goal()
	if g ~= lastGoal then
		lastGoal = g
		ns.Fire("WW_GOAL_CHANGED", g)
	end
end

-- goal = { spots = { { instance, x, y, z? } or { instance =, x =, y =, z = }, ... }, radius = yards, label = text,
-- kind = "npc" | "object" | "area" | "pin", id = n }, or nil for none. Of several spots, Nav heads for the nearest on
-- the player's continent (the quickest to reach when none is) and switches when another gets much closer.
local function spotsOf(goal)
	if not goal then return nil end
	local spots = {}
	for i, s in ipairs(goal.spots or {}) do spots[i] = spotOf(s) end
	return spots
end

local function useGoal()
	local g, s = guideGoal, guideSpots
	if heldGoal then g, s = heldGoal, heldSpots end
	if g ~= userGoal then
		userGoal, userSpots = g, s
		pick.spots = nil -- (the spot headed for stays picked by its place: pickSpot)
	end
	goalChanged()
end

-- The guide's goal; one the player holds (Nav.HoldGoal) comes first.
function Nav.SetGoal(goal)
	if goal == guideGoal then return end
	guideGoal, guideSpots = goal, spotsOf(goal)
	useGoal()
end

local tripOpts

-- Of the goal's spots the one to head for: the nearest on the player's continent, kept until another is KEEP_PICK
-- yards closer (looked at once a second); with none on this continent, the one Graph.PlanTrip reaches quickest.
local function pickSpot(spots, px, py, instance)
	local now = GetTime()
	if pick.spots == spots and pick.instance == instance and now - pick.at < PICK_EVERY then return pick.spot end
	local kept = pick.spots == spots and pick.spot
	if not kept and pick.spot then -- a new goal with the spot headed for among its own (redrawn map icons): still it
		local o = pick.spot
		for _, s in ipairs(spots) do
			if s.instance == o.instance and abs(s.x - o.x) < 1 and abs(s.y - o.y) < 1 then kept = s break end
		end
	end
	pick.spots, pick.at, pick.instance = spots, now, instance
	local best, bestD, keptD
	for _, s in ipairs(spots) do
		if s.instance == instance then
			local d = dist(px, py, s.x, s.y)
			if not bestD or d < bestD then best, bestD = s, d end
			if s == kept then keptD = d end
		end
	end
	if best then
		if keptD and keptD <= bestD + KEEP_PICK then best = kept end
	elseif kept then
		best = kept
	elseif spots[1] then
		local trip = ns.Graph.PlanTrip({ instance = instance, x = px, y = py, z = ns.Track.Z() }, spots, tripOpts())
		best = trip and spots[trip.goal] or spots[1]
	end
	pick.spot = best
	return best
end

-- The spot headed for, in HereBeDragons world coordinates (x, y, instance, z): the corpse while a ghost, the town
-- service, dungeon or map pin from /gpath go or the map, else the set goal's best spot. Nav.source says which:
-- "corpse", "service" or "goal".
function Nav.GetTarget(px, py, instance)
	Nav.source = nil
	if yes(UnitIsGhost("player")) then
		local zone = HBD:GetPlayerZone()
		local corpse = zone and C_DeathInfo.GetCorpseMapPosition(zone)
		if corpse then
			local x, y, inst = HBD:GetWorldCoordinatesFromZone(corpse.x, corpse.y, zone)
			if x then
				local s = corpseGoal.spots[1]
				if not s or s.x ~= x or s.y ~= y or s.instance ~= inst then corpseGoal.spots[1] = { instance = inst, x = x, y = y } end
				Nav.source = "corpse"
				return x, y, inst
			end
		end
		return
	end
	local sv = Nav.service
	if sv then
		Nav.source = "service"
		return sv.x, sv.y, sv.instance, sv.z
	end
	if not userSpots or not px then return end
	local s = pickSpot(userSpots, px, py, instance)
	if not s then return end
	Nav.source = "goal"
	return s.x, s.y, s.instance, s.z
end

-- At the goal: within its radius of the spot headed for, and on its floor: the spot's height, or for a spot
-- without one the height the route ends at (the floor where a player can stand to reach it); not while the floor
-- under the player could still be another one.
function Nav.Arrived()
	local g, t, at = Nav.Goal(), Nav.target, Nav.at
	if not g or g ~= targetGoal or not t.x or not at.x or at.instance ~= t.instance then return false end
	if dist(at.x, at.y, t.x, t.y) > (g.radius or INTERACT) then return false end
	local p = Nav.path
	local z = t.z or (p and p.graph and p.z[p.n])
	return not z or ns.Track.Z() == nil or ns.Track.Within(z, SAME_FLOOR)
end

-- Plain-words reason for /gpath status when there is no path.
function Nav.WhyNoTarget()
	if not ns.db.enabled then return "turned off (/gpath nav turns it on)" end
	local px, _, instance, hidden = Nav.Position()
	if hidden then return "the game hides your position in combat; the route is back after it" end
	if not px then return "the game gives no position here (instance or unmapped area)" end
	if yes(UnitIsGhost("player")) then return "the game gives no corpse position here" end
	local g = Nav.Goal()
	if not g then return "no goal (the guide sets one; /gpath go <place> heads for a town service or dungeon)" end
	if not Nav.service and (not userSpots or #userSpots == 0) then
		return format("the goal (%s) has no place on the map", g.label or "no name")
	end
	local t = Nav.target
	if t.instance and t.instance ~= instance then
		return format("the goal is on another continent (%s, you are on %s) and no boat or zeppelin you can take goes there", tostring(t.instance), tostring(instance))
	end
	return "waiting for the next update"
end

-- Routes ------------------------------------------------------------------------------------------------------
local function measure(p)
	p.len = p.len or {}
	p.len[1] = 0
	for i = 2, p.n do p.len[i] = p.len[i - 1] + dist(p.x[i - 1], p.y[i - 1], p.x[i], p.y[i]) end
end

function Nav.PointOnSeg(p, i, t)
	local j = min(i + 1, p.n)
	local z0 = p.z and p.z[i] or 0
	local z1 = p.z and p.z[j] or 0
	return p.x[i] + (p.x[j] - p.x[i]) * t, p.y[i] + (p.y[j] - p.y[i]) * t, z0 + (z1 - z0) * t
end

local JOIN_LEAD = 12 -- yards: the furthest ahead of the player's spot on the route the way onto it joins it

-- Where a way from (x0, y0) onto the route joins it: the route's point ahead of the player's spot on it by as far as
-- the player is off it (a way in at about 45 degrees; on the route, the spot itself), at most JOIN_LEAD yards.
-- Returns x, y, the route's height there and the leg it is on (the route's corners after it follow, as they are).
function Nav.JoinPoint(p, x0, y0)
	local i = p.seg
	local x, y, z = Nav.PointOnSeg(p, i, p.segT or 0)
	local d = min(dist(x0, y0, x, y), JOIN_LEAD)
	while i < p.n do
		local nx, ny, nz = p.x[i + 1], p.y[i + 1], p.z and p.z[i + 1] or 0
		local L = dist(x, y, nx, ny)
		if L >= d or i + 1 == p.n then
			local u = L > 0 and min(1, d / L) or 0
			return x + (nx - x) * u, y + (ny - y) * u, z + (nz - z) * u, i
		end
		d = d - L
		x, y, z, i = nx, ny, nz, i + 1
	end
	return x, y, z, i
end

-- Calls fn(x, y, z, distanceAlong) every `spacing` yards along the path ahead of the player: from the player's
-- spot on the path, or from (x0, y0, z0) straight onto it (Nav.JoinPoint), then corner to corner.
function Nav.SamplePath(p, spacing, maxDist, fn, x0, y0, z0)
	if not p or not p.seg then return end
	local xs, ys, zs, i = {}, {}, {}, p.seg
	if x0 then
		local jx, jy, jz, js = Nav.JoinPoint(p, x0, y0)
		xs[1], ys[1], zs[1], i = jx, jy, jz, js
	else
		x0, y0, z0 = Nav.PointOnSeg(p, i, p.segT or 0)
	end
	for k = i + 1, p.n do xs[#xs + 1], ys[#ys + 1], zs[#zs + 1] = p.x[k], p.y[k], p.z and p.z[k] or 0 end
	local travelled, nextS = 0, spacing
	for k = 1, #xs do
		if travelled >= maxDist then return end
		local x1, y1, z1 = xs[k], ys[k], zs[k]
		local L = dist(x0, y0, x1, y1)
		while nextS <= travelled + L and nextS <= maxDist do
			local u = (nextS - travelled) / L
			if fn(x0 + (x1 - x0) * u, y0 + (y1 - y0) * u, z0 + (z1 - z0) * u, nextS) == false then return end
			nextS = nextS + spacing
		end
		travelled = travelled + L
		x0, y0, z0 = x1, y1, z1
	end
end

-- Tracks progress: which segment the player is on and which corner comes next.
function Nav.Follow(p, px, py)
	if not px then return end
	local bestI, bestD, bestT = max(1, p.k - 1), huge, 0
	for i = max(1, p.k - 2), min(p.n - 1, p.k + 4) do
		local d, t = segDist(px, py, p.x[i], p.y[i], p.x[i + 1], p.y[i + 1])
		if d <= bestD + 0.25 then bestI, bestD, bestT = i, d, t end
	end
	local k = bestI + 1
	if k < p.n and dist(px, py, p.x[k], p.y[k]) < ADVANCE then k = k + 1 end
	p.k, p.seg, p.segT, p.off = k, bestI, bestT, bestD
	p.remaining = dist(px, py, p.x[k], p.y[k]) + p.len[p.n] - p.len[k]
end

-- What the arrow says under the goal's name besides the camps (Nav.Notice): "Enemy town: <name>" for NOTICE_FOR
-- seconds as a walk through the other side's towns starts (once per goal and town), else what the trip's next leg
-- asks: a cast ("Hearth to Lakeshire: saves 6 min") or, within NOTICE_DOCK yards of a boat's dock, its next
-- departure (Nav/Transit.lua: "Next boat in 1:20", "Boat docked, leaves in 0:40", "average wait 2:55").
local NOTICE_FOR, NOTICE_DOCK = 15, 200
local notice, toldTown = nil, {}
local function townNotice(p)
	local side = ({ Alliance = 1, Horde = 2 })[UnitFactionGroup("player")]
	if not ns.Towns or not side or yes(UnitIsGhost("player")) then return end
	local names = {}
	for _, t in ipairs(ns.Towns.Along(Nav.at.instance, side, p)) do
		local k = tostring(goalKey) .. ":" .. t.name
		if not toldTown[k] then
			toldTown[k] = true
			names[#names + 1] = t.name
		end
	end
	if #names > 0 then notice = { text = "Enemy town: " .. table.concat(names, ", "), till = GetTime() + NOTICE_FOR } end
end

function Nav.SetPath(p, fromGraph)
	pathId = pathId + 1
	p.id, p.k, p.graph, p.epoch = pathId, 2, fromGraph, ns.Track.Epoch()
	measure(p)
	if fromGraph then townNotice(p) end
	Nav.path = p
	Nav.Follow(p, Nav.at.x, Nav.at.y)
	ns.Trail.Refresh()
	ns.Fire("WW_ROUTE_CHANGED")
end

-- The route being walked: { x = {}, y = {}, z = {} (graph routes), n corners, k the next corner, remaining yards of
-- this walk, graph = walkable route (else a straight line), fallback = true for a straight line because no walkable
-- way was found (from any floor at the player's spot: why says what was tried; nothing is drawn in the world or on
-- the maps for it, the arrow says "no path known"), from = { z, how } when the route starts from another floor than
-- the tracked one, floor = "up" or "down" when the goal is near but on
-- a floor over or under the player (floorDz yards; nil on the same floor or while the player's is not sure) }, its trip (Nav.trip: legs with flights and rides, cost =
-- total seconds) as route.trip; nil when there is nothing to walk (no goal, flying, on a boat, no way there).
function Nav.Route()
	local p = Nav.path
	if p then p.trip = Nav.trip end
	return p
end

-- A camp the route ahead has to cross: PACK_MIN or more hostile mobs (not grey to the player) that see him, or
-- stand right behind those that do, at one spot of its next PACK_REACH yards: { n, lo, hi (their levels), dist
-- (yards of walking to it) }, nil for none. The route search has already gone round the mobs it could (Graph: mobs
-- as traffic), so these have no short way around: the arrow says so, or a route through a canyon's camp reads as a
-- route that did not look. The last PACK_GOAL yards are left out: mobs around the goal are what the player came
-- for. (Measured on 81 routes between places of four zones at the zones' levels: said at about one spot in ten.)
local PACK_REACH, PACK_MIN, PACK_GOAL, PACK_EVERY = 120, 3, 30, 1
local packAt, packFor, pack = -10, nil, nil
function Nav.MobsAhead()
	local p, at = Nav.path, Nav.at
	if not p or not p.graph or not at.x or not ns.Graph.PathPack then return nil end
	local now = GetTime()
	if packFor ~= p or now - packAt >= PACK_EVERY then
		packAt, packFor = now, p
		local reach = min(PACK_REACH, (p.remaining or PACK_REACH + PACK_GOAL) - PACK_GOAL)
		local n, lo, hi, d
		if reach > 0 then n, lo, hi, d = ns.Graph.PathPack(at.instance, p, at.x, at.y, reach, PACK_MIN) end
		pack = n and { n = n, lo = lo, hi = hi, dist = d } or nil
	end
	return pack
end

-- No walkable way to the goal from any floor at the player's spot: the straight line held is a fallback (nothing
-- drawn for it but the arrow), and why goes out once per goal (debug line, WW_ERROR "Nav/Route").
local toldNoPath, toldNoWay = {}, {}
local function noPath(why)
	local p = Nav.path
	if not p or p.graph then return end
	local at, t, G = Nav.at, Nav.target, ns.Graph
	if not p.fallback then
		p.fallback = true
		ns.Trail.Refresh()
		ns.Fire("WW_ROUTE_CHANGED")
	end
	local floors = {}
	for _, f in ipairs(ns.Track.Floors()) do
		floors[#floors + 1] = format("%.1f (piece %s)", f[1], tostring(G.Piece(at.instance, at.x, at.y, f[1])))
	end
	p.why = format("%s; from %.1f, %.1f piece %s, goal %.1f, %.1f piece %s; floors tried: %s", why, at.x or 0, at.y or 0,
		tostring(G.Piece(at.instance, at.x, at.y, ns.Track.Z())), t.x or 0, t.y or 0, tostring(t.x and G.Piece(t.instance, t.x, t.y, t.z)),
		#floors > 0 and table.concat(floors, ", ") or "none")
	if goalKey and not toldNoPath[goalKey] then
		toldNoPath[goalKey] = true
		ns.Debug("no path known: " .. p.why)
		pcall(ns.Fire, "WW_ERROR", "Nav/Route", "no path known: " .. p.why)
	end
end

-- A route or trip that goes only from another floor than the tracked one (Graph's otherStarts): the tracked floor is
-- less likely (Track.NoWay), once per goal and floor.
local function fromOtherFloor(pz, from)
	if not (pz and from and abs(from.z - pz) > LAYER_GAP) then return end
	local k = tostring(goalKey) .. ":" .. floor(pz)
	if toldNoWay[k] then return end
	toldNoWay[k] = true
	ns.Debug(format("no way from the floor at %.1f; one from %.1f (%s): the tracked floor counts less", pz, from.z, from.how))
	ns.Track.NoWay(pz)
end

-- Off the route, the corner of it to head back to: of those ahead, the one with the least straight-line yards to it
-- (counted twice: a straight line is not a way) plus the route's yards on from it (a later one on a tie); none when
-- the player is farther than REJOIN_MAX from all.
local REJOIN_MAX = 150
-- the fresh route wins over the way back onto the old one only when it costs this much less: yards, and a share
local SWITCH_MIN, SWITCH_SHARE = 30, 0.1
local function rejoinCorner(p, px, py)
	if not p.len or not p.k then return end
	local best, bestJ, near = huge, nil, huge
	for j = max(2, p.k), p.n do
		local d = dist(px, py, p.x[j], p.y[j])
		near = min(near, d)
		local est = 2 * d + p.len[p.n] - p.len[j]
		if est <= best then best, bestJ = est, j end
	end
	if near <= REJOIN_MAX then return bestJ end
end

-- The way q back onto route p at its corner j, then p's corners on from there.
local function splice(q, p, j)
	local r = { x = {}, y = {}, z = {}, fl = {}, sf = {}, n = 0 }
	local function add(src, i)
		local n = r.n + 1
		r.x[n], r.y[n], r.z[n] = src.x[i], src.y[i], src.z and src.z[i] or 0
		r.fl[n], r.sf[n] = src.fl and src.fl[i] or false, src.sf and src.sf[i] or nil
		r.n = n
	end
	for i = 1, q.n do add(q, i) end
	for i = j + 1, p.n do add(p, i) end
	return r
end

-- Plans the trip to the goal (unless keepCurrent: the same trip, planned again) and the walk to where its next ride
-- or flight starts, or to the goal. rejoin (the player has left the route): the way back onto it is planned too.
function Nav.Plan(px, py, keepCurrent, rejoin)
	if not keepCurrent then Nav.PlanTrip(px, py) end
	local d = Nav.dest
	if not d or d.instance ~= Nav.at.instance then return Nav.Pause() end
	local has = ns.Graph.Has(d.instance)
	-- (on the path graph's ground a straight line is only a fallback; off it, with no path data around, the way)
	local onGraph = has and ns.Graph.Piece(d.instance, px, py) ~= nil
	if not keepCurrent or not Nav.path then
		Nav.SetPath({ x = { px, d.x }, y = { py, d.y }, n = 2, fallback = onGraph and d.straight or nil }, false)
	end
	if not has then return end
	if d.straight then return onGraph and noPath("no walk, flight or ride reaches it (trip planner)") end
	local key = goalKey
	Nav.planning = true
	local level, side = UnitLevel("player"), UnitFactionGroup("player")
	if plain(level) and plain(side) then
		-- (the player's measured strength and the easier or harder route he asked for, in levels, as the planner rounds them)
		local str = ns.Strength and ns.Strength.ForPlan and ns.Strength.ForPlan()
		local care = str and floor((tonumber(str.lv) or 0) + (tonumber(str.margin) or 0) + 0.5) or 0
		ns.Graph.SetThreat(level, ({ Alliance = 1, Horde = 2 })[side] or 0, max(-2, min(4, care)), yes(UnitIsGhost("player")))
	end
	local pz = ns.Track.Z()
	local indoors = yes(IsIndoors())
	local function take(p)
		fromOtherFloor(pz, p.from)
		-- no route from the player's layer nearby: do not keep replanning for being on another layer
		p.otherLayer = pz and abs(p.z[1] - pz) > OFF_LAYER
		Nav.SetPath(p, true)
	end
	-- off the route (rejoin): the way back onto it is planned too, and the fresh route is taken only when it is
	-- clearly cheaper, so a player cutting a corner or wandering off the line is not sent another way each time
	-- (not for another route style or floor: there the old route is what is to go)
	local old = keepCurrent and rejoin and Nav.path and Nav.path.graph and Nav.path or nil
	local j = old and rejoinCorner(old, px, py)
	ns.Graph.FindPath(d.instance, px, py, d.x, d.y, indoors, function(p, replaced)
		if key ~= goalKey then Nav.planning = false return end
		if not p then
			Nav.planning = false
			if not replaced and onGraph then noPath("no connected path (route search)") end
			return
		end
		if not j or Nav.path ~= old then Nav.planning = false return take(p) end
		ns.Graph.FindPath(d.instance, px, py, old.x[j], old.y[j], indoors, function(q)
			Nav.planning = false
			if key ~= goalKey then return end
			local back = q and not q.from and splice(q, old, j)
			local fresh = ns.Graph.PathCost(d.instance, p, pz)
			local kept = back and ns.Graph.PathCost(d.instance, back, pz)
			if kept and fresh and fresh > kept - max(SWITCH_MIN, SWITCH_SHARE * kept) then return take(back) end
			take(p)
		end, pz, old.z and old.z[j])
	end, pz, d.z)
end

-- The route style ("fastest", "balanced" or "roads": Graph.SetRouteStyle), saved; the walk on is planned again with it.
function Nav.SetRouteStyle(style)
	ns.db.routeStyle = ns.Graph.SetRouteStyle(style)
	if Nav.target.x and Nav.at.x and Nav.dest and not Nav.planning then Nav.Plan(Nav.at.x, Nav.at.y, true) end
	return ns.db.routeStyle
end

function Nav.Stop()
	if goalKey or Nav.path then
		local had = Nav.path
		goalKey, Nav.path, Nav.planning = nil, nil, false
		Nav.trip, Nav.dest, Nav.riding = nil, nil, nil
		ns.Marker.Release()
		ns.Trail.Refresh()
		if had then ns.Fire("WW_ROUTE_CHANGED") end
	end
end

-- Nothing to walk for now (flying, on a boat, no way there): no marker or trail, but the plan stays.
function Nav.Pause()
	if Nav.path then
		Nav.path = nil
		ns.Marker.Release()
		ns.Trail.Refresh()
		ns.Fire("WW_ROUTE_CHANGED")
	end
end

-- Trips -------------------------------------------------------------------------------------------------------
-- Graph.PlanTrip picks walking, flight paths and rides; the route walks to where the next flight or ride
-- starts (Nav.trip.next), and the plan is made again from wherever the player is once it is over. The game
-- says which flight masters the player has found; the taxi map highlights where to fly.
local CONTINENT_MAP = { [0] = 1415, [1] = 1414 }
local FACTION = { Alliance = "A", Horde = "H" }
local KNOWN_FOR = 10 -- seconds the list of found flight masters is reused
local known, knownAt, knownCount = {}, -huge, 0

-- The flight masters the player has found, kept per character (GuidelimePathfinderDB.flights[GUID]: [node id] = name) from the
-- game's flight map, which only knows while it is open (C_TaxiMap.GetAllTaxiNodes: a node's state is Current or
-- Reachable once found). C_TaxiMap.GetTaxiNodesForMap cannot tell: on WoW: Forever every node says
-- isUndiscovered = false, the other faction's too.
local STATE = Enum and Enum.FlightPathState or { Current = 0, Unreachable = 2 }
local FACTION_ID = { Horde = 1, Alliance = 2 } -- Enum.FlightPathFaction; 0 is neutral
local taxiOpen -- a flight map is open (what it says about its nodes is only right then)
local function myFlights(create)
	local guid = UnitGUID("player")
	if not plain(guid) then guid = nil end
	local all = ns.db and ns.db.flights
	if create and guid and ns.db then
		ns.db.flights = all or {}
		ns.db.flights[guid] = ns.db.flights[guid] or {}
		return ns.db.flights[guid]
	end
	return guid and all and all[guid]
end

-- What the open flight map says: { [node id] = name, or false where not found }, or nil if nothing sure. The game's
-- flight map (C_TaxiMap.GetAllTaxiNodes, for GetTaxiMapID or else the continent's map: GetTaxiMapID can give none)
-- or the older taxi frame (TaxiNodeGetType by slot, names matched to node ids); either way only with the flight
-- master the player stands at in it as the current one.
local function taxiMapNodes()
	local _, _, instance = Nav.Position()
	local maps = { GetTaxiMapID and GetTaxiMapID() or false, instance and CONTINENT_MAP[instance] or false }
	for i = 1, 2 do
		local ok, nodes = false, nil
		if maps[i] and C_TaxiMap.GetAllTaxiNodes then ok, nodes = pcall(C_TaxiMap.GetAllTaxiNodes, maps[i]) end
		if ok and type(nodes) == "table" then
			local out, current = {}, false
			for _, n in ipairs(nodes) do
				if n.nodeID and not n.isMapLayerTransition then
					out[n.nodeID] = n.state ~= STATE.Unreachable and n.name or false
					current = current or n.state == STATE.Current
				end
			end
			if current then return out end
		end
	end
	local slots = NumTaxiNodes and TaxiNodeGetType and NumTaxiNodes() or 0
	if slots == 0 or not maps[2] then return end
	local ids, mine = {}, FACTION_ID[UnitFactionGroup("player")]
	local ok, all = pcall(C_TaxiMap.GetTaxiNodesForMap, maps[2])
	for _, n in ipairs(ok and type(all) == "table" and all or {}) do
		if n.name and n.nodeID and (n.faction == 0 or n.faction == mine) then ids[n.name] = n.nodeID end
	end
	local out, current = {}, false
	for i = 1, slots do
		local name, kind = TaxiNodeName(i), TaxiNodeGetType(i)
		if name and ids[name] then out[ids[name]] = kind ~= "NONE" and name or false end
		current = current or kind == "CURRENT"
	end
	if current then return out end
end

local function readTaxiMap()
	if not taxiOpen then return end
	local nodes = taxiMapNodes()
	local mine = nodes and myFlights(true)
	if not mine then return end
	for id, name in pairs(nodes) do mine[id] = name or nil end
	knownAt = -huge
end

-- [node id] = name of every flight master the player has found and may use
local toldToOpen
function Nav.KnownTaxi()
	if GetTime() - knownAt < KNOWN_FOR then return known, knownCount end
	knownAt = GetTime()
	local found, mine = {}, myFlights()
	for id, name in pairs(mine or {}) do found[id] = name end
	if not mine and not toldToOpen and ns.db then
		toldToOpen = true
		ns.Print("open any flight master's map once, so routes can take the flight paths you have found")
	end
	local n, changed = 0, false
	for id, name in pairs(found) do
		n = n + 1
		if known[id] ~= name then changed = true end
	end
	if changed or n ~= knownCount then
		known, knownCount = found, n
		if not Nav.riding then goalKey = nil end -- plan again with them
	end
	return known, knownCount
end

-- The taxi node ids of the flight masters the player has found: { [node id] = name }.
function Nav.KnownFlights()
	return (Nav.KnownTaxi())
end

function Nav.Speed()
	local _, run = GetUnitSpeed("player")
	return max(7, plain(run) and run or 7)
end

-- the zone at a world position, for a ship whose far stop has no name in the data
local function placeName(pl)
	local mapID = CONTINENT_MAP[pl.instance]
	local x, y
	if mapID then x, y = HBD:GetZoneCoordinatesFromWorld(pl.x, pl.y, mapID, true) end
	local info = x and y and C_Map.GetMapInfoAtPosition and C_Map.GetMapInfoAtPosition(mapID, x, y)
	return info and info.name
end

function Nav.LegText(l)
	if l.kind == "flight" then return "fly to " .. (l.to.name or "the next flight master") end
	if l.kind == "hearth" or l.kind == "teleport" then return ns.Trip.LegText(l) end
	if l.kind == "lift" then return "take the lift " .. l.name end
	local to = l.name ~= "" and l.name or placeName(l.to) or "the far shore"
	if l.kind == "tram" then return "ride the Deeprun Tram to " .. to end
	return "take the " .. l.kind .. " to " .. to
end

function Nav.TripText(trip)
	local parts = {}
	for _, l in ipairs(trip.legs) do
		if l.kind ~= "walk" then parts[#parts + 1] = Nav.LegText(l) end
	end
	return table.concat(parts, ", then ")
end

tripOpts = function()
	return { speed = Nav.Speed(), faction = FACTION[UnitFactionGroup("player")], known = (Nav.KnownTaxi()),
		rideWait = ns.Transit and ns.Transit.RideWait }
end

-- Graph.PlanTrip from the player's spot, with the hearthstone and class teleports where they pay (Nav/Trip.lua);
-- none for a ghost, or once the player walked off from a cast this goal asked for (castDeclined)
local castDeclined
local function playerTrip(s, t, opts, ghost)
	local list = not (castDeclined and castDeclined == Nav.Goal()) and ns.Trip and ns.Trip.Options(ghost) or nil
	if not ns.Trip then return ns.Graph.PlanTrip(s, t, opts) end
	return ns.Trip.Plan(ns.Graph.PlanTrip, s, t, opts, list)
end

function Nav.Notice()
	if notice and GetTime() < notice.till then return notice.text end
	local trip = Nav.trip
	local l = trip and trip.next
	if not l then return nil end
	if l.kind == "hearth" or l.kind == "teleport" then return Nav.LegText(l) end
	local at = Nav.at
	if l.r and ns.Transit and at.x and at.instance == l.from.instance and dist(at.x, at.y, l.from.x, l.from.y) < NOTICE_DOCK then
		return ns.Transit.Caption(l.r, l.from.instance)
	end
end

-- Seconds to get from `from` to `to` ({ instance, x, y, z? } or positional; `to` may be a list of them: the quickest),
-- walking, flying and riding as Graph.PlanTrip plans it, without a full path search. opts: speed, faction, known
-- (default: the player's). Returns seconds, the trip ({ cost, legs, goal = index in the list }); off the walkable
-- graph the straight line at walking speed on the same continent; nil, unreachable (true when on the graph but out of
-- reach) otherwise.
function Nav.Estimate(from, to, opts)
	if not opts then
		opts = tripOpts()
		opts.rideWait = nil -- (the planner asks of trips any time ahead: the average wait, not the next departure from now)
	end
	local s, t = spotOf(from), nil
	if to[1] and type(to[1]) == "table" then
		t = {}
		for i, v in ipairs(to) do t[i] = spotOf(v) end
	else
		t = spotOf(to)
	end
	local trip, unreachable = ns.Graph.PlanTrip(s, t, opts)
	if trip then return trip.cost, trip end
	if unreachable then return nil, true end
	local best
	for _, g in ipairs(t[1] and t or { t }) do
		if g.instance == s.instance then
			local secs = dist(s.x, s.y, g.x, g.y) / (opts.speed or 7)
			if not best or secs < best then best = secs end
		end
	end
	return best
end

local said
function Nav.PlanTrip(px, py)
	local pl, g = Nav.at, Nav.target
	local opts, ghost = tripOpts(), yes(UnitIsGhost("player"))
	if ghost then opts.known = {} end -- (no flight master speaks to a ghost: he walks, or rides what needs no one's say)
	local trip, unreachable = playerTrip({ instance = pl.instance, x = px, y = py, z = ns.Track.Z() }, { instance = g.instance, x = g.x, y = g.y, z = g.z }, opts, ghost)
	Nav.trip, Nav.riding = trip, nil
	if trip then fromOtherFloor(ns.Track.Z(), trip.from) end
	local nextLeg
	for _, l in ipairs(trip and trip.legs or {}) do
		if l.kind ~= "walk" then nextLeg = l break end
	end
	if nextLeg then
		trip.next = nextLeg
		-- the far side's data loads now, standing at the planning, not while boarding (after the fight, in combat)
		for _, l in ipairs(trip.legs) do
			if l.to and l.to.instance then ns.Graph.Preload(l.to.instance) end
		end
		local f = nextLeg.from
		-- (a cast is where the player stands: nothing to walk until it is done; Nav.FollowRide asks for it)
		Nav.dest = nextLeg.cast == nil and { instance = f.instance, x = f.x, y = f.y, z = f.z } or nil
		local text = Nav.TripText(trip)
		if text ~= said then
			said = text
			ns.Print(format("route: %s (about %d min)", text, floor(trip.cost / 60 + 0.5)))
		end
	else
		said = nil
		-- no walkable way there (no lift, boat or portal either): a straight line, without a hopeless search
		Nav.dest = g.instance == pl.instance and { instance = g.instance, x = g.x, y = g.y, z = g.z, straight = unreachable } or nil
	end
end

-- While the next leg is a ride: says what to do at its start, notices the ride under way and its end (then
-- the plan is made again). Returns true while riding (nothing to walk).
function Nav.FollowRide(px, py, instance)
	local trip = Nav.trip
	local l = trip and trip.next
	if not l then return false end
	local f, t, pz = l.from, l.to, ns.Track.Z()
	if l.cast then -- the hearthstone or a teleport: asked for once; done when the player is at its landing
		if instance == t.instance and dist(px, py, t.x, t.y) < CAST_ARRIVED then
			Nav.riding, goalKey = nil, nil -- plan the rest from here
			return false
		end
		if instance ~= f.instance or dist(px, py, f.x, f.y) > CAST_WALKED then
			castDeclined, Nav.riding, goalKey = Nav.Goal(), nil, nil -- he walks instead: no cast for this goal again
			return false
		end
		if not trip.boarded then
			trip.boarded = GetTime()
			hint(Nav.LegText(l) .. (l.kind == "hearth" and " (use your hearthstone)" or ""))
			ns.Fire("WW_ROUTE_CHANGED") -- (the guide window shows the hearthstone's button)
		end
		Nav.riding = l
		return true
	end
	if l.kind == "flight" then -- the flight itself is UnitOnTaxi's
		if not trip.boarded and instance == f.instance and dist(px, py, f.x, f.y) < 12 then
			trip.boarded = GetTime()
			hint(Nav.LegText(l) .. ": talk to the flight master")
		end
		return false
	end
	local near = AT_START[l.kind] or 15
	local dFrom = instance == f.instance and dist(px, py, f.x, f.y) or huge
	local atStart = dFrom < near and (l.kind ~= "lift" or not pz or abs(pz - f.z) < 10)
	if atStart then
		if not trip.boarded then hint(Nav.LegText(l)) end
		trip.boarded = GetTime()
	end
	local arrived = instance == t.instance and dist(px, py, t.x, t.y) < (ARRIVED[l.kind] or 40)
		and (l.kind ~= "lift" or (pz and abs(pz - t.z) < 10))
	if arrived then
		Nav.riding, goalKey = nil, nil -- plan the rest from here
		return false
	end
	if trip.boarded and dFrom > near + 10 then
		if GetTime() - trip.boarded > l.wait * 2 + l.ride + RIDE_SPARE then
			Nav.riding, goalKey = nil, nil -- missed it, or got off: plan again
			return false
		end
		Nav.riding = l
		return true
	end
	Nav.riding = nil
	return false
end

-- the taxi map: highlight the flight master to fly to
local lit
local function lightTaxi()
	local l = Nav.trip and Nav.trip.next
	if not l or l.kind ~= "flight" or not NumTaxiNodes then return end
	for i = 1, NumTaxiNodes() do
		if TaxiNodeName(i) == l.to.name then
			lit = _G["TaxiButton" .. i]
			if lit and lit.LockHighlight then lit:LockHighlight() end
			ns.Print("fly to " .. l.to.name)
			return
		end
	end
end

-- Town services, dungeons, map pins ----------------------------------------------------------------------------
-- /gpath go bank: the database (ns.DB.Services) knows where every banker, auctioneer, innkeeper, mailbox, trainer and
-- vendor stands. Head for the one quickest to reach (walking, flights and rides) instead of the goal, until there.
-- Dungeons and battlegrounds too (/gpath go deadmines: the entrance, ns.DB.Dungeons), and a map pin the player places
-- (Nav.GoPin).
-- { kind for ns.DB.Services, what it is called }
local SERVICES = {
	{ "bank", "banker" }, { "auction", "auctioneer" }, { "inn", "innkeeper" }, { "mail", "mailbox" },
	{ "repair", "repair vendor" }, { "vendor-food", "food vendor" }, { "flight", "flight master" },
	{ "stable", "stable master" },
}
for _, c in ipairs({ "warrior", "paladin", "hunter", "rogue", "priest", "shaman", "mage", "warlock", "druid" }) do
	SERVICES[#SERVICES + 1] = { "trainer-" .. c, c .. " trainer" }
end
for _, p in ipairs({ "alchemy", "blacksmithing", "enchanting", "engineering", "herbalism", "leatherworking", "mining",
	"skinning", "tailoring", "cooking", "fishing", "first aid" }) do
	SERVICES[#SERVICES + 1] = { "trainer-" .. p:gsub(" ", "-"), p .. " trainer" }
end
-- short words for services; any start of a name or kind works too ("bank", "inn")
local SERVICE_WORDS = { ah = "auction", auctionhouse = "auction", fm = "flight", food = "vendor-food" }

local function squash(s) return (s:lower():gsub("[%s_'%-]", "")) end

local function setService(sv)
	Nav.service = sv
	if sv then
		sv.goal = { spots = { sv }, radius = SERVICE_ARRIVED, label = sv.label or format("the nearest %s: %s", sv.what, sv.name or "?"),
			kind = sv.pin and "pin" or sv.dungeon and "area" or (sv.object and "object" or sv.id and "npc" or "area"), id = sv.id }
		heldGoal, heldSpots = nil, nil -- (the player's newest choice wins)
	end
	useGoal()
end

local function awayText(trip)
	return not trip and "" or trip.cost < 60 and ", under a minute away" or format(", about %d min away", floor(trip.cost / 60 + 0.5))
end

-- every place one of the service's NPCs (or objects) stands that the player's side may use, with its name; also
-- places the data knows without an NPC (kind "spot": the flight points of DB's serviceSpots, by their own name)
local function serviceSpots(kind)
	local spots = {}
	for _, e in ipairs(ns.DB.Services(kind, FACTION[UnitFactionGroup("player")]) or {}) do
		local rec = e.kind == "spot" and e or e.kind == "object" and ns.DB.Object and ns.DB.Object(e.id)
			or e.kind == "npc" and e.id and ns.DB.Npc and ns.DB.Npc(e.id) or nil
		for _, s in ipairs(e.spots or {}) do
			local sp = spotOf(s)
			sp.name, sp.id, sp.object = rec and rec.name or e.name, e.id, e.kind == "object"
			spots[#spots + 1] = sp
		end
	end
	return spots
end

-- word: what the player typed after /gpath go; nil or "" stops. services, dungeons: which to look among.
local function go(word, services, dungeons)
	if not word or word == "" then
		local sv, held = Nav.service, heldGoal
		if sv then ns.Print("stopped heading for " .. (sv.label or ("the " .. sv.what)) .. "; back to your goal")
		elseif held then ns.Print("stopped heading for " .. (held.label or "your goal") .. "; back to the guide") end
		setService(nil)
		Nav.HoldGoal(nil)
		return
	end
	if not ns.DB then return ns.Print("the database is not loaded yet") end
	word = word:lower()
	local w = squash(SERVICE_WORDS[squash(word)] or word)
	-- (and the services a database adds by name, ns.DB.MoreServices: { { kind, what it is called }, ... }, but for
	-- those called as one of the list's)
	local known = SERVICES
	if ns.DB.MoreServices then
		local named = {}
		known = {}
		for i, sv in ipairs(SERVICES) do known[i], named[squash(sv[2])] = sv, true end
		for _, sv in ipairs(ns.DB.MoreServices() or {}) do
			if not named[squash(sv[2])] then named[squash(sv[2])] = true; known[#known + 1] = sv end
		end
	end
	local found, matches, seen = nil, {}, {}
	local function try(n, entry)
		local s, bare = squash(n), squash((n:gsub("^[Tt]he ", ""))) -- "deadmines": The Deadmines
		if s == w or bare == w then found = entry end
		if (s:sub(1, #w) == w or bare:sub(1, #w) == w) and not seen[entry] then
			seen[entry] = true
			matches[#matches + 1] = entry
		end
	end
	if services then
		for _, sv in ipairs(known) do
			try(sv[1], sv)
			try(sv[2], sv)
		end
		if w == "trainer" then -- the player's own class's
			local _, class = UnitClass("player")
			for _, sv in ipairs(known) do if sv[1] == "trainer-" .. (class or ""):lower() then found = sv end end
		end
	end
	local list = dungeons and ns.DB.Dungeons and ns.DB.Dungeons() or {}
	for name, d in pairs(list) do try(name, { name, dungeon = d }) end
	if not found and #matches == 1 then found = matches[1] end
	local function nameOf(e) return e.dungeon and e[1] or e[2] end
	if not found then
		local unknown = #matches == 0
		if unknown and services then for _, sv in ipairs(known) do matches[#matches + 1] = sv end end
		for i, e in ipairs(matches) do matches[i] = nameOf(e):lower() end
		table.sort(matches)
		if unknown and not services then return ns.Print("no dungeon or battleground called " .. word) end
		local among = dungeons and "the town services or dungeons" or "the town services"
		return ns.Print(format("%s: %s%s", unknown and ("no " .. word .. " in " .. among .. "; there are") or (word .. " could be"),
			table.concat(matches, ", "), unknown and dungeons and ", or any dungeon or battleground by name" or ""))
	end
	local px, py, instance = Nav.Position()
	if not px then return ns.Print("the game gives no position here") end
	local name, spots = nameOf(found), {}
	if found.dungeon then
		for i, s in ipairs(found.dungeon.entrances or {}) do spots[i] = spotOf(s) end
	else
		spots = serviceSpots(found[1])
	end
	local trip = playerTrip({ instance = instance, x = px, y = py, z = ns.Track.Z() }, spots, tripOpts(), yes(UnitIsGhost("player")))
	local pick = trip and spots[trip.goal]
	if not pick then -- off the walkable graph: the nearest on this continent in a straight line
		local best
		for _, s in ipairs(spots) do
			local d = s.instance == instance and dist(px, py, s.x, s.y)
			if d and (not best or d < best) then pick, best = s, d end
		end
	end
	if not pick then return ns.Print(format("no %s you can get to from here", name:lower())) end
	local zone = placeName(pick)
	if found.dungeon then
		pick.what, pick.dungeon, pick.label = name, true, (name:find("^[Tt]he ") and "" or "the ") .. name .. " entrance"
		setService(pick)
		return ns.Print(format("%s: the %sentrance%s%s", name, #spots > 1 and "nearest " or "", zone and (" in " .. zone) or "", awayText(trip)))
	end
	pick.what = name
	setService(pick)
	ns.Print(format("nearest %s: %s%s%s", pick.what, pick.name or "?", zone and (" in " .. zone) or "", awayText(trip)))
end

-- word: a town service ("bank", "ah", "mining"); nil or "" stops heading for one.
function Nav.GoService(word) return go(word, true, false) end
-- word: a dungeon or battleground by name ("deadmines").
function Nav.GoDungeon(word) return go(word, false, true) end

-- A map pin the player placed (wp: the game's UiMapPoint, by default the current one; Marker.lua sees it): the route
-- goes there like a town service, until there or /gpath go, and the marker walks it corner by corner (the game has one
-- map pin, so the marker takes it over). False where the pin has no world position.
function Nav.GoPin(wp)
	wp = wp or C_Map.GetUserWaypoint()
	if not wp then return false end
	local x, y, instance = HBD:GetWorldCoordinatesFromZone(wp.position.x, wp.position.y, wp.uiMapID)
	if not x then return false end
	setService({ instance = instance, x = x, y = y, what = "map pin", label = "your map pin", pin = true })
	local px, py, pinst = Nav.Position()
	local trip = px and playerTrip({ instance = pinst, x = px, y = py, z = ns.Track.Z() }, { instance = instance, x = x, y = y }, tripOpts(), yes(UnitIsGhost("player")))
	ns.Print("heading for your map pin" .. awayText(trip) .. "; the marker leads the way (/gpath go stops)")
	return true
end

-- A goal the player chose (same shape as Nav.SetGoal's): the route goes there, and the guide's goal changing (a
-- step done, the next one shown) does not take it over, until there, a /gpath go, a map pin or Nav.HoldGoal(nil).
function Nav.HoldGoal(goal)
	if goal and Nav.service then
		Nav.service = nil -- (setService would drop this goal again)
		goalChanged()
	end
	heldGoal, heldSpots = goal, spotsOf(goal)
	useGoal()
end
function Nav.Held() return heldGoal end

-- The player removed the marker. True when it was leading to their map pin, which is then dropped.
function Nav.StopPin()
	if not (Nav.service and Nav.service.pin) then return false end
	setService(nil)
	ns.Print("map pin removed; back to your goal")
	return true
end

-- The tick ------------------------------------------------------------------------------------------------------
local planInstance, transitSeen
local function tick()
	local db = ns.db
	if not db.enabled then return Nav.Stop() end
	local px, py, instance, hidden = Nav.Position()
	local taxi, ghost = UnitOnTaxi("player"), UnitIsGhost("player")
	-- in combat the restricted client may hide where the player is: everything holds until it is back
	if hidden or (taxi ~= nil and not plain(taxi)) or (ghost ~= nil and not plain(ghost)) then return end
	if taxi then
		Nav.flying = true
		return Nav.Pause()
	end
	if Nav.flying then Nav.flying, goalKey = nil, nil end -- landed: plan the rest from here
	if px then ns.Track.Update(px, py, instance) end
	local sv = Nav.service
	if sv and px and instance == sv.instance and dist(px, py, sv.x, sv.y) < SERVICE_ARRIVED then
		setService(nil)
		hint(sv.label and ("here: " .. sv.label) or format("here: %s (%s)", sv.name or "?", sv.what))
	end
	local held = heldGoal
	if held and not Nav.service and Nav.Goal() == held and Nav.Arrived() then
		Nav.HoldGoal(nil)
		hint("here: " .. (held.label or "your goal") .. "; back to the guide")
	end
	goalChanged() -- (a ghost's corpse comes and goes)
	local tx, ty, tinstance, tz = Nav.GetTarget(px, py, instance)
	if not px or not tx then return Nav.Stop() end
	Nav.at.x, Nav.at.y, Nav.at.instance = px, py, instance
	Nav.KnownTaxi()
	-- a boat's loop timed from this ride (Transit), the hearthstone or a teleport ready again (Trip): plan again
	if ns.Transit then
		ns.Transit.Sample(instance, px, py, false)
		if ns.Transit.Version() ~= transitSeen then
			transitSeen = ns.Transit.Version()
			if not Nav.riding then goalKey = nil end
		end
	end
	if ns.Trip and ns.Trip.Changed(yes(ghost)) and not Nav.riding then goalKey = nil end
	local riding = Nav.FollowRide(px, py, instance)
	if instance ~= planInstance and not riding then goalKey = nil end

	local key = tinstance .. ":" .. floor(tx) .. ":" .. floor(ty) .. ":" .. (tz and floor(tz) or "")
	if key ~= goalKey then
		goalKey, planInstance = key, instance
		local t = Nav.target
		t.x, t.y, t.instance, t.z = tx, ty, tinstance, tz
		targetGoal = Nav.Goal()
		ns.Marker.ResetOverride()
		Nav.Plan(px, py)
	end
	if riding then return Nav.Pause() end
	if not Nav.dest or Nav.dest.instance ~= instance then return Nav.Pause() end

	local p = Nav.path
	if p then
		if not p.graph then
			p.x[1], p.y[1] = px, py
			measure(p)
		end
		Nav.Follow(p, px, py)
		-- the floor under the player: only one that is sure moves the route
		local pz = ns.Track.Sure() and ns.Track.Z()
		local lineZ = p.graph and select(3, Nav.PointOnSeg(p, p.seg, p.segT or 0))
		local offLayer = lineZ and pz and not p.otherLayer and abs(pz - lineZ) > OFF_LAYER
		-- the floor was picked anew since the route was planned (it is sure only now, a teleport, a fall): from
		-- another floor than the route's, plan again
		if lineZ and pz and p.epoch ~= ns.Track.Epoch() and not Nav.planning then
			p.epoch = ns.Track.Epoch()
			if abs(pz - lineZ) > LAYER_GAP and p.off < ADVANCE then
				p.otherLayer = nil
				Nav.Plan(px, py, true)
			end
		end
		-- the goal on another floor, close by
		local t = Nav.target
		local gz = t.z or (p.graph and p.z[p.n])
		p.floor, p.floorDz = nil, nil
		if gz and pz and not (Nav.trip and Nav.trip.next) and abs(gz - pz) > FLOOR_HINT and dist(px, py, t.x, t.y) < FLOOR_NEAR then
			p.floor, p.floorDz = gz > pz and "up" or "down", gz - pz
		end
		if p.graph and (p.off > OFF_PATH or offLayer) then
			offSince = offSince or GetTime()
			if GetTime() - offSince > 1.5 and not Nav.planning then
				offSince = nil
				Nav.Plan(px, py, true, not offLayer)
			end
		else
			offSince = nil
		end
	end
	-- (a straight line for want of a known way is no route: the arrow alone points, saying so)
	ns.Marker.Update(p and not p.fallback and p or nil)
	ns.Trail.Update(p)
end

local ticker = CreateFrame("Frame")
local elapsedSince = 0
local shownErrors = {}
ticker:SetScript("OnUpdate", function(_, elapsed)
	elapsedSince = elapsedSince + elapsed
	if elapsedSince < 0.1 then return end
	elapsedSince = 0
	local ok, err = pcall(tick)
	if not ok and not shownErrors[err] then
		shownErrors[err] = true
		ns.Print("|cffff4040error:|r " .. tostring(err))
	end
end)
ticker:Hide()

ns.On("ADDON_LOADED", function(_, name)
	if name == ADDON then
		for k, v in pairs(DEFAULTS) do
			if ns.db[k] == nil then ns.db[k] = v end
		end
		ns.db.routeStyle = ns.Graph.SetRouteStyle(ns.db.routeStyle)
	end
	ns.Marker.HookBlizzard()
end)
ns.On("WW_READY", function()
	ns.Marker.HookBlizzard()
	ticker:Show()
end)
ns.On("USER_WAYPOINT_UPDATED", function() ns.Marker.OnWaypointUpdated() end)

-- the taxi map: which flight masters are found, and a flight master just found counts at once
local function onTaxi(event)
	knownAt = -huge
	if event == "TAXIMAP_OPENED" then taxiOpen = true elseif event == "TAXIMAP_CLOSED" then taxiOpen = false end
	readTaxiMap()
	if event == "TAXIMAP_OPENED" then
		C_Timer.After(0, function() readTaxiMap() lightTaxi() end) -- after the taxi frame has made its buttons
	elseif event == "TAXIMAP_CLOSED" and lit then
		lit:UnlockHighlight()
		lit = nil
	end
end
ns.On("TAXIMAP_OPENED", onTaxi)
ns.On("TAXIMAP_CLOSED", onTaxi)
ns.On("TAXI_NODE_STATUS_CHANGED", onTaxi)

-- Slash commands ------------------------------------------------------------------------------------------------
local function onOff(v) return v and "|cff40ff40on|r" or "|cffff4040off|r" end

local function status()
	local db = ns.db
	ns.Print("enabled " .. onOff(db.enabled) .. ", marker " .. onOff(db.marker) .. ", dots " .. onOff(db.dots)
		.. ", minimap " .. onOff(db.minimap) .. ", world map " .. onOff(db.worldmap))
	for _, instance in ipairs({ 0, 1 }) do
		local n, e, built = ns.Graph.Stats(instance)
		ns.Print(format("  %s: %s", instance == 0 and "Eastern Kingdoms" or "Kalimdor",
			n and n > 0 and format("%d path nodes, %d links (built %s)", n, e, built or "?") or "no path data yet (straight line)"))
	end
	local p = Nav.path
	if Nav.source == "service" then
		local sv = Nav.service
		ns.Print("  heading for " .. (sv.label or format("the nearest %s: %s", sv.what, sv.name or "?")) .. " (/gpath go stops)")
	elseif Nav.source == "goal" then
		ns.Print(format("  goal: %s%s%s", userGoal.label or userGoal.kind or "?",
			#userSpots > 1 and format(" (the nearest of %d places)", #userSpots) or "", heldGoal and " (yours; /gpath go stops)" or ""))
	elseif Nav.source == "corpse" then
		ns.Print("  heading for your corpse")
	end
	local z = ns.Track.Z()
	if z then
		local line = p and p.graph and p.seg and select(3, Nav.PointOnSeg(p, p.seg, p.segT or 0))
		local others = {}
		for i, f in ipairs(ns.Track.Floors()) do
			if i > 1 then others[#others + 1] = format("%.1f yd (%d%%)", f[1], f[2] * 100 + 0.5) end
		end
		ns.Print(format("  ground height under you %.1f yd (%s, %d%%)%s%s", z, ns.Track.Sure() and "sure" or "not sure: no dots", ns.Track.Confidence() * 100 + 0.5,
			#others > 0 and "; it could be " .. table.concat(others, ", ") or "", line and format("; route here %.1f yd", line) or ""))
		if p and p.floor then ns.Print(format("  the goal is %.0f yd %s from here: another floor", abs(p.floorDz), p.floor)) end
	end
	local _, found = Nav.KnownTaxi()
	ns.Print(format("  flight paths: %d found%s", found, not myFlights() and " (none known yet: open any flight master's map once)" or ""))
	local trip = Nav.trip
	if trip and trip.next then
		ns.Print(format("  trip: %s (about %d min)%s", Nav.TripText(trip), floor(trip.cost / 60 + 0.5),
			Nav.flying and ", flying now" or Nav.riding and ", under way" or ""))
	end
	if p then
		ns.Print(format("  path: %d corners, %s, next corner %d, %.0f yd to go", p.n, p.graph and "walkable route" or "straight line", p.k, p.remaining or 0))
	elseif Nav.flying or Nav.riding then
		ns.Print("  no path while " .. (Nav.flying and "flying" or "riding") .. ": the route goes on from where it ends")
	else
		ns.Print("  no path: " .. Nav.WhyNoTarget())
	end
	ns.Print("  marker " .. (ns.Marker.IsActive() and "placed" or "not placed") .. (ns.Marker.probing and " (probing)" or "")
		.. (ns.Marker.GameVisualHidden() and ", the game's picture of it hidden" or "") .. ", beacon " .. onOff(db.beacon ~= false))
	for _, line in ipairs(ns.Dots.Lines()) do ns.Print("  " .. line) end
	ns.Print(format("  dots: spacing %d yd, range %d yd, size %.1f yd, camera height %.1f yd, fov %s",
		db.dotSpacing, db.dotRange, db.dotSize, db.focusHeight, db.fov > 0 and db.fov or ns.Dots.FovText()))
end

ns.Slash("nav", function()
	local db = ns.db
	db.enabled = not db.enabled
	ns.Print("navigation " .. (db.enabled and "on" or "off"))
	if not db.enabled then Nav.Stop() end
end, "turn navigation on or off")
ns.Slash("go", function(arg) go(arg, true, true) end,
	"bank | ah | inn | mail | repair | flight | trainer | food | mining ... - head for the nearest one; deadmines | ruins of lordaeron ... - a dungeon's or battleground's entrance; go alone stops (a map pin you place is a goal too)")
-- Developer commands: in /gpath help only while /gpath debug is on (they are registered again with or without their help
-- text when it changes).
local dev = {}
local function devSlash(word, fn, help)
	dev[#dev + 1] = { word, fn, help }
	ns.Slash(word, fn, ns.db and ns.db.debug and help or nil, true)
end
local function devHelp()
	for _, d in ipairs(dev) do ns.Slash(d[1], d[2], ns.db and ns.db.debug and d[3] or nil, true) end
end
pcall(ns.On, "WW_READY", devHelp)
for _, t in ipairs({ { "marker", "in-world marker" }, { "dots", "ground dots" }, { "minimap", "minimap trail" },
	{ "worldmap", "world map trail" }, { "debug", "debug messages (and the developer commands in /gpath help)" } }) do
	local field, what = t[1], t[2]
	local slash = field == "debug" and devSlash or ns.Slash
	slash(field, function()
		local db = ns.db
		db[field] = not db[field]
		ns.Print(what .. " " .. onOff(db[field]))
		ns.Trail.Refresh()
		if field == "marker" and not db.marker then ns.Marker.Release() end
		if field == "debug" then devHelp() end
	end, "toggle the " .. what)
end
ns.Slash("status", status, "what navigation is doing")
ns.Slash("reroute", function()
	if Nav.target.x and Nav.at.x then Nav.Plan(Nav.at.x, Nav.at.y) end
end, "plan the route again")
ns.Slash("style", function(arg)
	local s = arg and arg:match("%a+")
	if s then s = Nav.SetRouteStyle(s:lower()) end
	ns.Print("route style: " .. (s or ns.db.routeStyle) .. " (fastest, balanced or roads: /gpath style roads)")
end, "the route style: fastest, balanced (on roads where it costs little) or roads")
devSlash("probe", function(arg)
	local word, rest = strsplit(" ", arg or "", 2)
	if word == "floor" then return ns.Track.Probe(rest or "") end
	if word == "plates" then
		if ns.Nameplates and ns.Nameplates.Probe then return ns.Nameplates.Probe(rest or "") end
		return ns.Print("the nameplate part is not loaded")
	end
	if word == "walk" then
		local secs, note = strsplit(" ", rest or "", 2)
		if secs and not tonumber(secs) then secs, note = nil, rest end
		return ns.Track.Record(secs, note or "")
	end
	ns.Dots.Probe()
end, "measure the camera for the ground dots; probe floor [note] - what the floor tracking sees here; probe walk [seconds] [note] - record a walk; probe plates [seconds] [note] - what the game tells of the units with nameplates (docs/NAV_INGAME_CHECKS.md)")
-- /gpath floor: which floor the player is on, where the add-on cannot tell (a cave of several levels)
local function floorText()
	local list = ns.Track.Candidates()
	if #list == 0 then return ns.Print("floor: no ground data here, or nothing tracked yet") end
	local z = ns.Track.Z()
	ns.Print(format("floor: %s (%d to pick from). /gpath floor goes to the next one down, /gpath floor <number> picks one.",
		ns.Track.Sure() and "sure" or "NOT sure: nothing is drawn in the world", #list))
	for i, c in ipairs(list) do
		ns.Print(format("  %d  %s%s%s, %s%s", i, c.name, c.indoor and " (inside)" or "", c.water and " (water)" or "",
			c.current and "the one tracked" or format("%.0f yd %s it", abs(c.z - z), c.z > z and "above" or "below"),
			c.current and "" or format(", %d%%", c.share * 100 + 0.5)))
	end
end
function Nav.CycleFloor(arg)
	local n = tonumber(arg)
	local c
	if n then c = ns.Track.Choose(n) elseif arg ~= "list" then c = ns.Track.Cycle() end
	if c then ns.Print("floor: now on the " .. c.name .. " one") end
	floorText()
end
ns.Slash("floor", Nav.CycleFloor, "[number | list] - say which floor you are on where it cannot be told (a cave of several levels): the next one down, or the one numbered")
_G.BINDING_NAME_WAYWISE_FLOOR = "Next floor (where it cannot be told which you are on)"
ns.Slash("beacon", function()
	local db = ns.db
	db.beacon = db.beacon == false
	ns.Print("beacon on the next corner " .. onOff(db.beacon))
end, "toggle the beacon on the route's next corner")
for _, t in ipairs({ { "spacing", "dotSpacing", "<yd>" }, { "range", "dotRange", "<yd>" }, { "size", "dotSize", "<yd>" },
	{ "height", "focusHeight", "<yd>" }, { "fov", "fov", "<deg, 0 = auto>" } }) do
	local word, field, unit = t[1], t[2], t[3]
	devSlash(word, function(arg)
		local v = tonumber(arg)
		if not v then return ns.Print("/gpath " .. word .. " " .. unit .. " - ground dot tuning") end
		ns.db[field] = v
		ns.Print(word .. " = " .. v)
	end, unit .. " - ground dot tuning")
end
