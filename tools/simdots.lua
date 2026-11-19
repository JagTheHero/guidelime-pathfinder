-- Walks routes through the add-on's own code (tests/mock_wow.lua) with a player that walks on the game's collision
-- surfaces like a real one (`navbuild geoserve`: no walking through walls or up slopes too steep, no jumping off big
-- drops), and writes where the add-on puts the player's height, how sure it says it is, every ground dot and the
-- marker, for `navbuild simtruth` and tools/simreport.py to check against the collision surfaces.
-- usage: lua51 tools/simdots.lua <addon dir> <routes.txt> <out.tsv> <geo dir> [side yards] [told|cold] [sensors|nosense]
--   (from the repository root)
--   geo dir: data/geo/<map> of the routes' map (one map per routes file)
--   side: walk that far beside the route line (left on odd routes, right on even ones) where a player can, else on it
--   told: the add-on is told the player's height at the start (it has followed them there); cold: it is not (a
--     login without saved ground, a teleport): it has to find the floor itself
--   sensors: the game's IsIndoors() and IsSwimming() answer from the collision geometry under the player (navbuild
--     geoserve's "t"); nosense: the tracker uses none of the game's flags (the walk alone). IsFalling() is true
--     for as long as a drop of the player's height takes (free fall from standing, 19.29 yd/s2).
--   routes.txt: instance sx sy tx ty sz name (tools/simroutes.py; sz the start's true height)
-- The player walks the route planned from their TRUE height (they know where they are going), whatever the add-on
-- shows. Output lines (HereBeDragons coordinates):
--   W walk instance name                           a walk (one line of routes.txt)
--   T walk step walked pz th conf sure remaining told x y   the tracker: yards walked, the height the add-on tracks (nan:
--                                                  none), the true height, its confidence 0..1 and whether it says it
--                                                  is sure (1/0), yards of route left, 1 once the walk has told the
--                                                  add-on a height (told mode, or cold mode after a B)
--   M walk step mx my err                          the marker: where it is, and how far the game draws its foot (at
--                                                  the player's true height) over (+) or under (-) the ground there
--   R route instance name corners: x y z ...       a route the add-on planned (again after every replan)
--   P route step x y along pz k ax ay tz j n cx cy ...  the player on the add-on's route: distance along it (at the
--                                                  route line's point ax, ay beside them), height the add-on tracks,
--                                                  the corner the marker is on, the true height, and the n corners of
--                                                  the dots' own way onto the route, the last where it joins the
--                                                  route on its leg from corner j
--   D route step along x y z                       a ground dot: yards along the dots' line from the player
--   U route step along x y z                       a dot Dots.lua leaves out (over no known ground, or unsure)
--   B walk step x y z why                          where a real player cannot walk on along the route line (why: a
--                                                  hole, drop, slope too steep, wall): the player is put on it there,
--                                                  and the add-on told their height (it is no walk to follow)
package.path = "tests/?.lua;" .. package.path
local M = require("mock_wow")
M.only = { Nav = true } -- navigation alone: Init.lua and Nav/
local ns = M.LoadAddon(arg[1], "Guidelime_Pathfinder")
M.Fire("ADDON_LOADED", "Guidelime_Pathfinder")
M.Fire("PLAYER_LOGIN")
ns.db.dots = true
local Nav, Track, Graph = ns.Nav, ns.Track, ns.Graph

local out = assert(io.open(arg[3], "w"))
local SPEED, DT, MAX_STEPS = 7, 0.1, 2500
local SIDE = tonumber(arg[5] or "0")
local COLD = arg[6] == "cold"
local SENSORS = arg[7] == "sensors"
if arg[7] == "nosense" and Track.use then for k in pairs(Track.use) do Track.use[k] = false end end
local STALL_STEPS = 60 -- a walk that gets no further along the route for this many steps stops there
local LINE_DROP, SIDE_DROP = 6, 3 -- yards: the biggest drop a player following the route line / walking beside it takes
local OTHER_LEVEL = 5 -- yards off the route line's height beside it: on another level (a walkway over a ramp)
local GRAVITY = 19.29 -- yards per second squared
local routeId, walkId, failed, walked, offGraph, stalled, blocked = 0, 0, 0, 0, 0, 0, 0
local WHY = { [1] = "hole", [2] = "drop", [3] = "steep", [4] = "wall-low", [5] = "wall-high" } -- navbuild's WALK_*
local NAN = 0 / 0

-- the collision surfaces, from navbuild geoserve through a named pipe
local fifo = arg[3] .. ".fifo"
os.remove(fifo)
assert(os.execute("mkfifo '" .. fifo .. "'") == 0)
local geoIn = assert(io.popen("build/navbuild geoserve '" .. arg[4] .. "' - - > '" .. fifo .. "'", "w"))
local geoOut = assert(io.open(fifo, "r"))
local function geo(fmt, ...)
	geoIn:write(string.format(fmt, ...), "\n")
	geoIn:flush()
	local t = {}
	for v in geoOut:read("*l"):gmatch("%S+") do t[#t + 1] = tonumber(v) end
	return unpack(t)
end

-- the route line's point d yards ahead of (i, t): x, y, facing, the line's height there
local function pointAhead(p, i, t, d)
	local x, y, z = Nav.PointOnSeg(p, i, t)
	while i < p.n do
		local nx, ny, nz = p.x[i + 1], p.y[i + 1], p.z[i + 1]
		local L = math.sqrt((nx - x) ^ 2 + (ny - y) ^ 2)
		if L >= d then
			local u = L > 0 and d / L or 0
			return x + (nx - x) * u, y + (ny - y) * u, math.atan2(nx - x, ny - y), z + (nz - z) * u
		end
		d = d - L
		x, y, z = nx, ny, nz
		i = i + 1
	end
	return x, y
end

local function startRoute(p, name)
	routeId = routeId + 1
	local parts = { "R", routeId, M.instance, (name:gsub("%s", "_")) }
	for i = 1, p.n do parts[#parts + 1] = string.format("%.2f %.2f %.2f", p.x[i], p.y[i], p.z and p.z[i] or 0) end
	out:write(table.concat(parts, " "), "\n")
end

-- the route a player who knows the way walks: planned from their true height
local function truePath(inst, sx, sy, tx, ty, sz)
	local result, done
	Graph.FindPath(inst, sx, sy, tx, ty, false, function(p) result, done = p, true end, sz)
	for _ = 1, 20000 do
		if done then break end
		M.Step(0.05)
	end
	if not result then return end
	result.k, result.len = 2, { 0 }
	for i = 2, result.n do
		result.len[i] = result.len[i - 1] + math.sqrt((result.x[i] - result.x[i - 1]) ^ 2 + (result.y[i] - result.y[i - 1]) ^ 2)
	end
	return result
end

-- what the game's flags say for a player at true height th who has just come down `drop` yards
local fallUntil = 0
local function sense(th, drop)
	if drop > 1 then fallUntil = M.now + math.sqrt(2 * drop / GRAVITY) end
	M.falling = M.now < fallUntil
	if SENSORS then
		local indoor, water = geo("t %.3f %.3f %.3f", M.px, M.py, th)
		M.indoors, M.swimming = indoor == 1, water == 1
		-- Ironforge: its own map inside (and the game says outdoors there), the zone's on the mountainside over it
		local city = M.instance == 0 and M.px > -1504 and M.px < -714 and M.py > -5097 and M.py < -4569
		M.zone.id = city and M.indoors and 1455 or 1411
		if city then M.indoors = false end
	end
end

-- every dot the add-on would draw (D) or leaves out (U) for the player at height pz on its route p
local function dots(p, inst, pz, step)
	local function line(kind, a, x, y, z) out:write(string.format("%s %d %d %.2f %.2f %.2f %.2f\n", kind, routeId, step, a, x, y, z)) end
	if ns.Dots.Ground then
		ns.Dots.Ground(p, inst, M.px, M.py, function(x, y, z, a, hidden) line(hidden and "U" or "D", a, x, y, z) end)
	else -- before Dots.Ground: what Dots.lua's draw did
		Track.SampleGround(p, inst, M.px, M.py, pz, ns.db.dotSpacing, ns.db.dotRange, function(x, y, z, a, _, unsure)
			if a >= 2 then line(unsure and "U" or "D", a, x, y, z) end
		end)
	end
end

for line in io.lines(arg[2]) do
	local inst, sx, sy, tx, ty, sz, name = line:match("^(%d+) (%S+) (%S+) (%S+) (%S+) (%S+) (.*)$")
	inst, sx, sy, tx, ty, sz = tonumber(inst), tonumber(sx), tonumber(sy), tonumber(tx), tonumber(ty), tonumber(sz)
	Nav.SetGoal(nil)
	for _ = 1, 2 do M.Step(DT) end
	M.instance, M.px, M.py, M.falling, M.indoors, M.swimming = inst, sx, sy, false, false, false
	M.zone = { id = 1411, left = sx + 4000, top = sy + 4000, w = 8000, h = 8000 }
	local tp = sz == sz and truePath(inst, sx, sy, tx, ty, sz)
	local th = tp and geo("n %.3f %.3f %.3f 6", sx, sy, sz)
	if not tp then
		failed = failed + 1
	elseif tp.n > 1 and math.sqrt((tp.x[2] - tp.x[1]) ^ 2 + (tp.y[2] - tp.y[1]) ^ 2) > 25 or th ~= th then
		offGraph = offGraph + 1 -- a start on a scrap of ground the packer left out: a straight line to the graph
	else
		walked, walkId = walked + 1, walkId + 1
		out:write(string.format("W %d %d %s\n", walkId, inst, (name:gsub("%s", "_"))))
		local told = not COLD
		ns.db.ground = nil
		if COLD then Track.Reset() else Track.Set(inst, sx, sy, th) end
		fallUntil = 0
		sense(th, 0)
		Nav.SetGoal({ spots = { { inst, tx, ty } }, label = name })
		local step, best, bestStep, dist, seenId = 0, -1, 0, 0, nil
		while step < MAX_STEPS do
			Nav.Follow(tp, M.px, M.py)
			local x, y, facing, lineZ = pointAhead(tp, tp.seg, tp.segT or 0, SPEED * DT)
			if not facing then break end
			-- beside the line where a player can walk there, else back to it; where the line itself cannot be walked,
			-- on it anyway (B)
			local side = SIDE * (walkId % 2 == 1 and -1 or 1)
			if math.abs(th - lineZ) > OTHER_LEVEL then side = 0 end -- beside the route but on another level: back to it
			local ox, oy = x - side * math.cos(facing), y + side * math.sin(facing)
			local want = math.sqrt((ox - M.px) ^ 2 + (oy - M.py) ^ 2)
			local nx, ny, nh, share, why = geo("w %.3f %.3f %.3f %.3f %.3f %.1f", M.px, M.py, th, ox, oy, side ~= 0 and SIDE_DROP or LINE_DROP)
			if share * want < 0.5 * math.min(want, SPEED * DT) and side ~= 0 then
				want = math.sqrt((x - M.px) ^ 2 + (y - M.py) ^ 2)
				nx, ny, nh, share, why = geo("w %.3f %.3f %.3f %.3f %.3f %.1f", M.px, M.py, th, x, y, LINE_DROP)
			end
			local jumped = false
			if share * want < 0.5 * math.min(want, SPEED * DT) then
				blocked = blocked + 1
				out:write(string.format("B %d %d %.2f %.2f %.2f %s\n", walkId, step + 1, M.px, M.py, th, WHY[why] or why))
				nx, ny, nh = x, y, geo("n %.3f %.3f %.3f 6", x, y, lineZ)
				if nh ~= nh then nh = lineZ end
				jumped = true
			end
			dist = dist + math.sqrt((nx - M.px) ^ 2 + (ny - M.py) ^ 2)
			local drop = jumped and 0 or th - nh
			M.px, M.py, M.facing, th = nx, ny, facing, nh
			-- no player gets there like that: the add-on is told where they are, as if it had followed them
			if jumped then Track.Set(inst, nx, ny, nh) told = true end
			sense(th, drop)
			M.Step(DT)
			step = step + 1
			Nav.Follow(tp, M.px, M.py)
			local along = tp.len[tp.seg] + (tp.len[tp.seg + 1] - tp.len[tp.seg]) * (tp.segT or 0)
			if along > best + 1 then best, bestStep = along, step end
			if step - bestStep > STALL_STEPS then stalled = stalled + 1 break end
			local ground = Track.Z()
			local pz = ground and (Graph.GroundZ(inst, M.px, M.py, ground, 1) or ground)
			local conf = Track.Confidence and Track.Confidence() or (ground and 1 or 0)
			local sure = (Track.Sure == nil and ground ~= nil) or (Track.Sure ~= nil and Track.Sure())
			out:write(string.format("T %d %d %.1f %.2f %.2f %.3f %d %.1f %d %.1f %.1f\n", walkId, step, dist, pz or NAN, th, conf, sure and 1 or 0,
				tp.len[tp.n] - along, told and 1 or 0, M.px, M.py))
			local p = Nav.path
			if p and p.graph and p.seg then
				if p.id ~= seenId then
					startRoute(p, name .. (seenId and "_replan" or ""))
					seenId = p.id
				end
				if step % 5 == 0 and ns.Dots.Beacon then
					-- the add-on's own beacon: its foot against the surface at the route corner it stands for (N: none drawn)
					local bx, by, bz = ns.Dots.Beacon(p, inst, M.px, M.py)
					local surface = bx and geo("n %.3f %.3f %.3f 6", bx, by, p.z[p.k])
					if bx and surface == surface then
						out:write(string.format("M %d %d %.2f %.2f %.2f\n", walkId, step, bx, by, bz - surface))
					else
						out:write(string.format("N %d %d\n", walkId, step))
					end
				elseif step % 5 == 0 and ns.Marker.IsActive() then -- before it: the game's marker, drawn at the player's height
					local mx, my = M.WaypointWorld()
					local at = ns.Marker.at
					local surface = geo("n %.3f %.3f %.3f 6", mx, my, at and at[3] or p.z[p.k])
					if surface == surface then out:write(string.format("M %d %d %.2f %.2f %.2f\n", walkId, step, mx, my, th - surface)) end
				end
				local ax, ay = Nav.PointOnSeg(p, p.seg, p.segT or 0)
				local alongP = p.len[p.seg] + (p.len[p.seg + 1] - p.len[p.seg]) * (p.segT or 0)
				-- (the height everything is drawn from, where the add-on says: the dots are relative to it)
				if ns.Dots.PlayerZ then pz = ns.Dots.PlayerZ(inst, M.px, M.py) or pz end
				local lc, way, _, js = {}, Track.LocalLeg(p, inst, M.px, M.py, pz)
				for _, c in ipairs(way) do lc[#lc + 1] = string.format("%.2f %.2f", c[1], c[2]) end
				out:write(string.format("P %d %d %.2f %.2f %.2f %.2f %d %.2f %.2f %.2f %d %d %s\n", routeId, step, M.px, M.py, alongP, pz or NAN, p.k,
					ax, ay, th, js, #lc, table.concat(lc, " ")))
				dots(p, inst, pz, step)
			end
			if tp.n - tp.seg <= 1 and (tp.segT or 0) > 0.95 then break end
		end
	end
end
out:close()
geoIn:close()
geoOut:close()
os.remove(fifo)
io.stderr:write(string.format("%d routes walked, %d without a graph route, %d starting off the graph, %d stalled, "
	.. "%d steps where the route line could not be walked, %d route records\n", walked, failed, offGraph, stalled, blocked, routeId))
