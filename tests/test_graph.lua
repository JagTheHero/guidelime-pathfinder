-- Runs real routes on the packed graphs. Usage: lua51 tests/test_graph.lua <addon dir>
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
M.Fire("ADDON_LOADED", "Guidelime_Pathfinder")
-- the continent the player is on loads behind the loading screen, and a route on it loads no other continent
do
	M.Fire("PLAYER_LOGIN")
	M.instance, M.px, M.py = 0, -2776.6, -5649.6
	local before = ns.Graph.LoadInfo()[0]
	M.Fire("PLAYER_ENTERING_WORLD")
	local info = ns.Graph.LoadInfo()[0]
	check(not before and info and info.loaded and info.ms and not ns.Graph.LoadInfo()[1],
		string.format("entering the world loads the player's continent, and only it (%.0f ms)", info and info.ms or -1))
	ns.Nav.SetGoal({ spots = { { 0, -2784, -5749.5 } }, label = "down the road" })
	for _ = 1, 80 do M.Step(0.05) end
	check(ns.Nav.path and ns.Nav.path.graph and not ns.Graph.LoadInfo()[1] and not ns.Graph.LoadInfo()[2991],
		"a route on this continent loads no other continent's data")
	ns.Nav.SetGoal(nil)
end
-- each continent's data addon loads the first time it is asked for
for _, inst in ipairs({ 0, 1 }) do
	local t0 = os.clock()
	collectgarbage("collect")
	local m0 = collectgarbage("count")
	local has = ns.Graph.Has(inst)
	collectgarbage("collect")
	check(has, string.format("continent %d's data loads when asked for: %.0f ms, %.0f MB of Lua memory", inst,
		(os.clock() - t0) * 1000, (collectgarbage("count") - m0) / 1024))
end

-- the data add-ons' files (tools/pack.py's write_parts): each far under GitHub's 50 MiB, the continents in several;
-- the files of an add-on loaded as its TOC lists them, with a stand-in for Graph.Register
local function dataFiles(name)
	local folder, files = dir .. "/../" .. name, {}
	for line in io.lines(folder .. "/" .. name .. ".toc") do
		if line ~= "" and not line:find("^#") then files[#files + 1] = folder .. "/" .. line end
	end
	return files
end
local function loadData(name, skip)
	local got, register = nil, ns.Graph.Register
	ns.Graph.Register = function(_, g) got = g end
	local own = {}
	for i, f in ipairs(dataFiles(name)) do
		if i ~= skip then assert(loadfile(f))(name, own) end
	end
	ns.Graph.Register = register
	return got
end
do
	local biggest, counts = 0, {}
	for _, name in ipairs({ "Guidelime_Pathfinder_Azeroth", "Guidelime_Pathfinder_Kalimdor", "Guidelime_Pathfinder_Zephras" }) do
		local files = dataFiles(name)
		counts[#counts + 1] = #files
		for _, f in ipairs(files) do
			local h = assert(io.open(f, "rb"))
			biggest = math.max(biggest, h:seek("end"))
			h:close()
		end
	end
	check(biggest < 25 * 2 ^ 20 and counts[1] > 1 and counts[2] > 1, string.format(
		"the path data comes in files of at most %.1f MB (Eastern Kingdoms %d files, Kalimdor %d, Zephras %d)", biggest / 1e6, counts[1], counts[2], counts[3]))
	collectgarbage("collect")
	check(loadData("Guidelime_Pathfinder_Azeroth", 2) == nil, "a data add-on with a file missing registers no graph")
	-- a cell field in pieces (walk, steep, tags) reads as the whole string does
	local whole, cut = loadData("Guidelime_Pathfinder_Zephras"), {}
	for k, v in pairs(whole) do cut[k] = v end
	for _, f in ipairs({ { "walk", "wcells" }, { "tags", "tcells" } }) do
		local s, index, at = whole[f[1]], whole[f[2]], {}
		local n = #index / 9
		for k = 1, 3 do
			local p = 4 + math.floor(n * k / 4) * 9 -- (the offset of a cell a quarter, half, three quarters in)
			local off = 0
			for c = 1, 5 do off = off * 64 + (("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"):find(index:sub(p + c, p + c), 1, true) - 1) end
			at[k + 1] = off
		end
		at[1] = 0
		local pieces = { at = at }
		for k = 1, 4 do pieces[k] = s:sub(at[k] + 1, at[k + 1] or #s) end
		cut[f[1]] = pieces
	end
	ns.Graph.Register(99990, whole)
	ns.Graph.Register(99991, cut)
	-- and the tags as data packed before the road tag have them (tb = 4: a run's tag in 4 bits, its length in 8)
	local A = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	local function dec(c) return A:find(c, 1, true) - 1 end
	local old, buf, p = {}, {}, 1
	for k, v in pairs(whole) do old[k] = v end
	local tags = whole.tags
	while p <= #tags do
		local runs = dec(tags:sub(p, p)) * 64 + dec(tags:sub(p + 1, p + 1))
		buf[#buf + 1] = tags:sub(p, p + 1)
		for r = 1, runs do
			local a, b = dec(tags:sub(p + 2 * r, p + 2 * r)), dec(tags:sub(p + 2 * r + 1, p + 2 * r + 1))
			local tag, n = math.floor(a / 2) % 16, (a % 2) * 64 + b + 1
			local c4 = tag * 4 + math.floor((n - 1) / 64) + 1
			buf[#buf + 1] = A:sub(c4, c4) .. A:sub((n - 1) % 64 + 1, (n - 1) % 64 + 1)
		end
		p = p + 2 + 2 * runs
	end
	old.tags, old.tb, old.ground = table.concat(buf), 4, nil
	ns.Graph.Register(99992, old)
	local same, points, old4, road = 0, 0, 0, 0
	for x = 1500, 2100, 7 do
		for y = 3700, 4300, 7 do
			local a = ns.Graph.GroundZ(99990, x, y)
			if a then
				local i5, w5, r5 = ns.Graph.LayerTag(99990, x, y, a)
				local i4, w4, r4 = ns.Graph.LayerTag(99992, x, y, a)
				if i4 == i5 and w4 == w5 and not r4 and ns.Graph.DrawZ(99992, x, y, a) == ns.Graph.DrawZ(99990, x, y, a) then old4 = old4 + 1 end
				if r5 then road = road + 1 end
			end
		end
	end
	check(whole.tb == 5 and road > 0 and old4 > 1000, string.format(
		"tags of 5 bits (with road: %d points) and of 4 (data from before) read alike but for the road: %d points", road, old4))
	for x = 1500, 2100, 7 do
		for y = 3700, 4300, 7 do
			local a, b = ns.Graph.GroundZ(99990, x, y), ns.Graph.GroundZ(99991, x, y)
			if a then
				points = points + 1
				local ia, wa = ns.Graph.LayerTag(99990, x, y, a)
				local ib, wb = ns.Graph.LayerTag(99991, x, y, a)
				if a == b and ia == ib and wa == wb and ns.Graph.DrawZ(99990, x, y, a) == ns.Graph.DrawZ(99991, x, y, a) then same = same + 1 end
			end
		end
	end
	check(points > 1000 and same == points, string.format("a cell field cut into pieces reads the same: %d of %d points", same, points))
end

local function route(instance, sx, sy, tx, ty, sz, tz)
	local result, done = nil, false
	local c0 = os.clock()
	ns.Graph.FindPath(instance, sx, sy, tx, ty, false, function(p) result, done = p, true end, sz, tz)
	local frames = 0
	while not done and frames < 20000 do M.Step(1 / 60); frames = frames + 1 end
	local ms = (os.clock() - c0) * 1000
	if not result then return nil, ms, frames end
	local len = 0
	for i = 2, result.n do
		len = len + math.sqrt((result.x[i] - result.x[i - 1]) ^ 2 + (result.y[i] - result.y[i - 1]) ^ 2)
	end
	return result, ms, frames, len
end

-- HereBeDragons world coordinates: x = world Y, y = world X
local CASES = {
	{ "Northshire Abbey -> Goldshire", 0, -133, -8914, 62, -9465, 1.6 },
	{ "Goldshire -> Stormwind Trade District", 0, 62, -9465, 631, -8836, 1.8 },
	{ "Goldshire -> Westfall (Sentinel Hill)", 0, 62, -9465, 1037, -10508, 1.6 },
	{ "Goldshire -> Lakeshire", 0, 62, -9465, -2240, -9250, 1.8 },
	{ "Anvilmar (Coldridge) -> Kharanos", 0, 331, -6240, -511, -5604, 1.8 },
	{ "Razor Hill -> Orgrimmar gate", 1, -4743, 315, -4392, 1350, 1.6 },
	{ "Crossroads -> Ratchet", 1, -2650, -450, -3720, -955, 1.6 },
	{ "Dolanaar -> Darnassus", 1, 948, 9821, 2460, 9950, 1.8 },
}

local dump = os.getenv("PATH_DUMP") and io.open(os.getenv("PATH_DUMP"), "w")
-- HEIGHT_DUMP=file: every 4 yards along each route, the ground height the dots use and the straight-line height
local hdump = os.getenv("HEIGHT_DUMP") and io.open(os.getenv("HEIGHT_DUMP"), "w")
collectgarbage("collect")
for _, c in ipairs(CASES) do
	local name, inst, sx, sy, tx, ty, maxRatio = unpack(c)
	local p, ms, frames, len = route(inst, sx, sy, tx, ty)
	local direct = math.sqrt((tx - sx) ^ 2 + (ty - sy) ^ 2)
	if p and dump then
		dump:write(name, "\t", inst)
		for i = 1, p.n do dump:write(string.format("\t%.1f,%.1f", p.x[i], p.y[i])) end
		dump:write("\n")
	end
	if p and hdump then
		p.seg, p.segT = 1, 0
		ns.Track.Reset()
		local z0 = ns.Track.Update(p.x[1], p.y[1], inst)
		ns.Track.SampleGround(p, inst, p.x[1], p.y[1], z0, 4, math.huge, function(x, y, z, along, lineZ)
			hdump:write(string.format("%s\t%d\t%.2f\t%.2f\t%.2f\t%.2f\n", name, inst, x, y, lineZ, z))
		end)
	end
	if p then
		local ratio = len / direct
		check(ratio <= maxRatio, string.format("%s: %d corners, %.0f yd walk vs %.0f direct (x%.2f), %.0f ms CPU over %d frames",
			name, p.n, len, direct, ratio, ms, frames))
	else
		check(false, string.format("%s: no path (%.0f ms)", name, ms))
	end
end
if dump then dump:close() end
if hdump then hdump:close() end

-- long straight runs: across the Barrens most of the way is in legs of 100 yards or more, the longest 300+
do
	local p, _, _, len = route(1, -2650, -450, -3720, -955)
	local longest, long = 0, 0
	for i = 2, p and p.n or 0 do
		local l = math.sqrt((p.x[i] - p.x[i - 1]) ^ 2 + (p.y[i] - p.y[i - 1]) ^ 2)
		longest = math.max(longest, l)
		if l >= 100 then long = long + l end
	end
	check(p and longest >= 300 and long >= len * 0.6, string.format(
		"Crossroads -> Ratchet runs straight: longest leg %.0f yd, %.0f%% of the way in legs of 100+ yd", longest, p and 100 * long / len or 0))
end

-- route styles (Graph.SetRouteStyle): Fastest is the shortest walk, Balanced takes the road where that is a little
-- longer, Roads where it is a good deal longer; a route straightened over open ground keeps to the road in its style.
-- (How much of the way Balanced finds on the road depends on the graph having edges along it: its long runs are a
-- sample; so Balanced is checked to lie between the other two, Roads to keep to the road far more than Fastest.)
do
	local G = ns.Graph
	local function onRoad(inst, p)
		local yards, road = 0, 0
		for i = 2, p.n do
			local len = math.sqrt((p.x[i] - p.x[i - 1]) ^ 2 + (p.y[i] - p.y[i - 1]) ^ 2)
			local n = math.max(1, math.floor(len + 0.5))
			for k = 1, n do
				local t = (k - 0.5) / n
				local x, y = p.x[i - 1] + (p.x[i] - p.x[i - 1]) * t, p.y[i - 1] + (p.y[i] - p.y[i - 1]) * t
				local z = G.GroundZ(inst, x, y, p.z[i - 1] + (p.z[i] - p.z[i - 1]) * t, 3)
				if z and select(3, G.LayerTag(inst, x, y, z)) then road = road + len / n end
			end
			yards = yards + len
		end
		return road / yards
	end
	check(G.SetRouteStyle("nonsense") == "balanced" and G.RouteStyle() == "balanced", "an unknown route style is Balanced")
	local got = {}
	for _, s in ipairs({ "fastest", "balanced", "roads" }) do
		G.SetRouteStyle(s)
		local a, _, _, aLen = route(0, 62, -9465, 631, -8836) -- Goldshire -> Stormwind
		local b, _, _, bLen = route(0, -133, -8914, 62, -9465) -- Northshire -> Goldshire
		got[s] = { a and onRoad(0, a) or 0, aLen or 0, b and onRoad(0, b) or 0, bLen or 0 }
	end
	local f, b, r = got.fastest, got.balanced, got.roads
	check(f[1] < 0.15 and r[1] > 0.5 and b[1] >= f[1] - 0.02 and b[1] <= r[1] and b[2] < f[2] * 1.05 and r[2] < f[2] * 1.1, string.format(
		"Goldshire -> Stormwind on the road: %.0f%% Fastest, %.0f%% Balanced, %.0f%% Roads (%.0f, %.0f, %.0f yd)", 100 * f[1], 100 * b[1], 100 * r[1], f[2], b[2], r[2]))
	check(r[3] > 0.6 and r[3] > f[3] + 0.3 and r[4] < f[4] * 1.2, string.format(
		"Northshire -> Goldshire on the road: %.0f%% Fastest, %.0f%% Roads (%.0f, %.0f yd)", 100 * f[3], 100 * r[3], f[4], r[4]))
	G.SetRouteStyle("roads")
	G.SetStraightening(false)
	local plain = route(0, -133, -8914, 62, -9465)
	G.SetStraightening(true)
	local share = plain and onRoad(0, plain) or 0
	check(share > 0.6 and r[3] >= share - 0.05, string.format(
		"in Roads a route straightened over open ground keeps to the road: %.0f%% on it, %.0f%% from node to node", 100 * r[3], 100 * share))
	-- the player changes the style on the way (Nav.SetRouteStyle): the walk is planned again in it, not kept by the
	-- way back onto the old route (that is for a player who has left the route)
	local Nav = ns.Nav
	local function settle(old)
		for _ = 1, 600 do
			M.Step(0.05)
			local p = Nav.path
			if p and p.graph and p ~= old and not Nav.planning then return p end
		end
	end
	M.instance, M.px, M.py = 0, 62, -9465
	M.pz = select(1, G.GroundZ(0, M.px, M.py, G.LikelyZ(0, M.px, M.py), 6)) or M.pz
	Nav.SetRouteStyle("fastest")
	Nav.SetGoal({ spots = { { 0, 631, -8836 } }, label = "Stormwind" })
	local fast = settle(nil)
	Nav.SetRouteStyle("roads")
	local roads = settle(fast)
	check(fast and roads and onRoad(0, roads) > onRoad(0, fast) + 0.3, string.format(
		"changing the route style on the way plans the walk again in it: %.0f%% on the road, from %.0f%%",
		100 * (roads and onRoad(0, roads) or 0), 100 * (fast and onRoad(0, fast) or 0)))
	Nav.SetGoal(nil)
	Nav.SetRouteStyle("balanced")
	G.SetRouteStyle("balanced")
end

-- a dungeon's door down a pit: the Hall of Thanes (Questie: Ironforge 27.63, 47.83) has no height to go on; at
-- that spot the ground is 100 yards under the hall floor, so the route winds down to it from the Great Forge
do
	local p = route(0, -1166.4, -4808.5, -932.0, -4821.6, 502.5) -- standing at the forge
	local lowest = math.huge
	for i = 1, p and p.n or 0 do lowest = math.min(lowest, p.z[i]) end
	check(p and math.abs(p.z[p.n] - 399.5) < 5 and lowest > 395, string.format(
		"Great Forge -> Hall of Thanes: ends at the door down the pit (%.1f, %d corners)", p and p.z[p.n] or -1, p and p.n or 0))
end

-- hostile mobs as traffic: west of Kharanos the troggs and wolves are level 5-9. A level 8 Alliance player goes
-- around them for a slightly longer walk; at level 60 they are gray and the route is the plain one.
do
	local G = ns.Graph
	G.SetThreat(60, 1)
	local plain, _, _, plainLen = route(0, -324.3, -5619.9, -1213.5, -5587.5)
	local plainZones = plain and G.PathJam(0, plain) or -1
	G.SetThreat(8, 1)
	local inZones = plain and G.PathJam(0, plain) or -1
	local around, ms, _, aroundLen = route(0, -324.3, -5619.9, -1213.5, -5587.5)
	local after = around and G.PathJam(0, around) or -1
	check(plainZones == 0 and inZones > 100 and after < inZones * 0.25 and aroundLen and aroundLen < plainLen * 1.15,
		string.format("level 8 goes around Dun Morogh's mobs: %.0f -> %.0f yards in aggro zones, %.0f -> %.0f yd long (%.0f ms); none at level 60",
			inZones, after, plainLen or -1, aroundLen or -1, ms))
	G.SetThreat(8, 2)
	check(G.PathJam(0, plain) > 100, "the Horde gets the same troggs (hostile to both sides)")
	G.SetThreat(0, 0)
end
-- a camp there is no way round: the gnoll camp in Redridge Canyons fills a canyon 35 yards wide, the only way from
-- Yowler's camp down to Lakeshire. The route keeps to the far wall and still crosses the aggro of several gnolls
-- at once (levels 19-20): Graph.PathPack finds that for a level 24, nothing for a level 40 (they are grey).
do
	local G = ns.Graph
	G.SetThreat(24, 1)
	local p = route(0, -2096.2, -8944.2, -2063.1, -9209.7, 133.5)
	if p then p.k = 2 end
	local n, lo, hi, first = G.PathPack(0, p, -2096.2, -8944.2, 120, 3)
	check(p and n and n >= 3 and lo >= 18 and hi <= 22 and first and first < 60, string.format(
		"the route out of Redridge Canyons crosses a camp: %s gnolls at once (level %s-%s), %s yd ahead", tostring(n), tostring(lo), tostring(hi), first and math.floor(first + 0.5) or "?"))
	check(p and G.PathPack(0, p, -2096.2, -8944.2, 120, 30) == nil, "nothing is reported where fewer mobs stand together than asked for")
	G.SetThreat(40, 1)
	check(p and G.PathPack(0, p, -2096.2, -8944.2, 120, 3) == nil, "grey mobs are no camp in the way")
	G.SetThreat(0, 0)
	check(p and G.PathPack(0, p, -2096.2, -8944.2, 120, 3) == nil, "nor is anything with mobs ignored")
end
-- ways round mobs inside a corridor: further down that canyon (to its turn east) the graph's edge passes a yard from a
-- gnoll with some fifteen yards of room beside it. To a level 24 the gnolls are green and a kink is not worth its
-- corners; on the easier route (care 3: they weigh like yellow mobs) the leg is bent along the far wall, every piece
-- of it a straight walk on the walk grid.
do
	local G = ns.Graph
	local mx, my = -2089.8, -9006.6 -- the gnoll by the line (HBD x, y)
	local function nearest(p)
		local best = math.huge
		for i = 2, p.n do
			local ax, ay, bx, by = p.x[i - 1], p.y[i - 1], p.x[i], p.y[i]
			local l2 = (bx - ax) ^ 2 + (by - ay) ^ 2
			local t = l2 > 0 and math.max(0, math.min(1, ((mx - ax) * (bx - ax) + (my - ay) * (by - ay)) / l2)) or 0
			best = math.min(best, math.sqrt((ax + (bx - ax) * t - mx) ^ 2 + (ay + (by - ay) * t - my) ^ 2))
		end
		return best
	end
	local function clean(p)
		local bad = 0
		for i = 3, p.n do
			local z, fell, lost, steep = G.Walk(0, p.x[i - 1], p.y[i - 1], p.z[i - 1], p.x[i], p.y[i], nil, true)
			if fell or lost or steep or math.abs(z - p.z[i]) > 1.5 then bad = bad + 1 end
		end
		return bad
	end
	G.SetThreat(24, 1, 3)
	G.SetBending(false)
	local straight, _, _, straightLen = route(0, -2096.2, -8944.2, -2074.8, -9046.5, 133.5)
	G.SetBending(true)
	local bent, ms, _, bentLen = route(0, -2096.2, -8944.2, -2074.8, -9046.5, 133.5)
	check(straight and bent and nearest(straight) < 3 and nearest(bent) > 8 and bent.n > straight.n and bentLen < straightLen + 25,
		string.format("on the easier route the canyon leg is bent away from the gnoll by the line: %.1f -> %.1f yd from it, %d -> %d corners, %.0f -> %.0f yd (%.0f ms)",
			straight and nearest(straight) or -1, bent and nearest(bent) or -1, straight and straight.n or 0, bent and bent.n or 0, straightLen or -1, bentLen or -1, ms))
	check(bent and clean(bent) <= clean(straight), string.format("every piece of the bent route is a straight walk on the walk grid where the plain route's are (%d against %d that are not)",
		bent and clean(bent) or -1, straight and clean(straight) or -1))
	check(G.PathJam(0, straight) > 0, "the mobs weigh on that route")
	local heavy = G.PathJam(0, straight)
	G.SetThreat(24, 1, 0)
	check(G.PathJam(0, straight) < heavy * 0.6, string.format("and weigh less without the care the easier route asks for (%.0f against %.0f weighted yards)", G.PathJam(0, straight), heavy))
	local plain24 = route(0, -2096.2, -8944.2, -2074.8, -9046.5, 133.5)
	check(plain24 and nearest(plain24) < 3, string.format("green mobs are not worth a kink: a level 24 walks the straight leg (%.1f yd from the gnoll)", plain24 and nearest(plain24) or -1))
	G.SetThreat(60, 1)
	local grey = route(0, -2096.2, -8944.2, -2074.8, -9046.5, 133.5)
	G.SetBending(false)
	local greyOff = route(0, -2096.2, -8944.2, -2074.8, -9046.5, 133.5)
	G.SetBending(true)
	check(grey and greyOff and grey.n == greyOff.n, "nothing is bent where no mob counts (level 60)")
	G.SetThreat(0, 0)
end
-- a ghost on the way to his corpse: no mob sees him and he walks on the water, so his route goes round neither.
-- From Raven Hill Cemetery to a corpse among the Flesh Eaters north of it (a level 26 of the Alliance; 316 yards in a
-- straight line, 317 on the navmesh), and from Lakeshire over Lake Everstill.
do
	local G = ns.Graph
	local function run() return route(0, 205, -10535.7, 235.5, -10221.4, 30.8) end
	G.SetThreat(26, 1, 0)
	local alive, _, _, aliveLen = run()
	check(alive and aliveLen > 400, string.format("alive, the way from Raven Hill Cemetery to the ghouls north of it goes round them: %.0f yd for 316", aliveLen or -1))
	G.SetThreat(26, 1, 0, true)
	local ghost, _, _, ghostLen = run()
	check(ghost and ghostLen < 330, string.format("a ghost walks straight to his corpse through them: %.0f yd", ghostLen or -1))
	check(ghost and G.PathJam(0, ghost) == 0 and G.PathPack(0, ghost, 205, -10535.7, 400, 2) == nil, "and is told of no mobs on the way")
	local function lake() return route(0, -2025, -9475, -2161, -9219) end
	local function wet(p)
		local yd = 0
		for i = 2, p.n do
			if p.fl[i] and p.fl[i] % 2 == 1 then yd = yd + math.sqrt((p.x[i] - p.x[i - 1]) ^ 2 + (p.y[i] - p.y[i - 1]) ^ 2) end
		end
		return yd
	end
	local over, _, _, overLen = lake()
	G.SetThreat(26, 1, 0)
	check(G.PathJam(0, ghost) > 0, "alive again, the mobs count again")
	G.SetThreat(26, 0, 0)
	local round, _, _, roundLen = lake()
	check(over and round and overLen < 350 and wet(over) > 200 and roundLen > 440 and wet(round) < 50,
		string.format("a ghost walks over Lake Everstill, the living go round by the bridge: %.0f yd (%.0f on the water) against %.0f (%.0f in it)",
			overLen or -1, over and wet(over) or -1, roundLen or -1, round and wet(round) or -1))
	G.SetThreat(0, 0)
end
-- lifts: from Freewind Post's mesa to the floor of Thousand Needles, the floor up to the Barrens by the Great Lift,
-- Undercity up to the ruins of Lordaeron
for _, c in ipairs({
	{ "Freewind Post -> Thousand Needles floor", { instance = 1, x = -2498, y = -5404.6, z = 89.3 }, { instance = 1, x = -2470, y = -5300, z = -50 } },
	{ "Thousand Needles floor -> top of the Great Lift", { instance = 1, x = -1900, y = -4700, z = -50 }, { instance = 1, x = -1800, y = -4600, z = 85 } },
	{ "Undercity -> the ruins above", { instance = 0, x = 240, y = 1580, z = -41 }, { instance = 0, x = 250, y = 1640, z = 62 } },
}) do
	local trip = ns.Graph.PlanTrip(c[2], c[3], {})
	local lift
	for _, leg in ipairs(trip and trip.legs or {}) do lift = lift or leg.kind == "lift" end
	check(lift, string.format("%s takes the lift (%s)", c[1], trip and string.format("%.0f s", trip.cost) or "no trip"))
end
do
	local G = ns.Graph
	G.SetThreat(60, 0, 0)
	local function wet(p) -- yards swum
		local yd = 0
		for i = 2, p.n do
			if p.fl and p.fl[i] and p.fl[i] % 2 == 1 then yd = yd + math.sqrt((p.x[i] - p.x[i - 1]) ^ 2 + (p.y[i] - p.y[i - 1]) ^ 2) end
		end
		return yd
	end
	local function reversals(p) -- a leg of 3 yards or more turned back on the one before it
		local n = 0
		for i = 3, p.n do
			local ax, ay, bx, by = p.x[i - 1] - p.x[i - 2], p.y[i - 1] - p.y[i - 2], p.x[i] - p.x[i - 1], p.y[i] - p.y[i - 1]
			local la, lb = math.sqrt(ax * ax + ay * ay), math.sqrt(bx * bx + by * by)
			if la > 3 and lb > 3 and (ax * bx + ay * by) / (la * lb) < -0.85 then n = n + 1 end
		end
		return n
	end
	local function by(p, x, y) -- how near the route's line comes to (x, y)
		local best = math.huge
		for i = 2, p.n do
			local ax, ay, dx, dy = p.x[i - 1], p.y[i - 1], p.x[i] - p.x[i - 1], p.y[i] - p.y[i - 1]
			local d2 = dx * dx + dy * dy
			local t = d2 > 0 and math.max(0, math.min(1, ((x - ax) * dx + (y - ay) * dy) / d2)) or 0
			best = math.min(best, math.sqrt((ax + t * dx - x) ^ 2 + (ay + t * dy - y) ^ 2))
		end
		return best
	end
	local function within(p, x, y) -- the farthest corner from (x, y)
		local far = 0
		for i = 1, p.n do far = math.max(far, math.sqrt((p.x[i] - x) ^ 2 + (p.y[i] - y) ^ 2)) end
		return far
	end
	local function top(p)
		local hi = -math.huge
		for i = 1, p.n do hi = math.max(hi, p.z[i] or -math.huge) end
		return hi
	end
	local function legOf(trip, kind)
		for i, leg in ipairs(trip and trip.legs or {}) do if leg.kind == kind then return leg, i end end
	end
	local function walkTo(trip, i) -- the walk leg before leg i, routed
		local w = trip.legs[i - 1]
		if not w or w.kind ~= "walk" then return end
		local p, _, _, len = route(w.from.instance, w.from.x, w.from.y, w.to.x, w.to.y, w.from.z, w.to.z)
		return p, len
	end

	-- C6: Stormwind's flight master to the Mage Quarter, on the street (their bug: walks started on the canal bed
	-- below the street and doubled back). Ours dips to 87.5 by the Mage Quarter: a dry indoor passage of the city's
	-- model that Leffe's maps also have, walked through by the collision walker.
	local p, _, _, len = route(0, 490.1, -8835.8, 850, -8980, 109.7)
	check(p and math.abs(p.z[1] - 109.7) < 3 and wet(p) == 0 and reversals(p) == 0 and len < 388 * 1.6,
		string.format("Stormwind, Dungar Longdrink to the Mage Quarter: from his floor (%.1f), no swimming, no turning back, %.0f yd for 388",
			p and p.z[1] or -1, len or -1))

	-- Z1: Andron Gant in the Rogues' Quarter, with his height and without (theirs ended on the street 100 yd above)
	for _, tz in ipairs({ -66.0, false }) do
		local q = route(0, 240, 1580, 347.3, 1389.3, -41, tz or nil)
		check(q and math.abs(q.z[q.n] + 66) < 3, string.format("Undercity to Andron Gant %s ends on his floor (%.1f)",
			tz and "with his height" or "without a height", q and q.z[q.n] or -1))
	end
	local trip = G.PlanTrip({ instance = 0, x = 238.0, y = 1880.9, z = 60 }, { instance = 0, x = 347.3, y = 1389.3, z = -66.0 }, { faction = "H" })
	local last = trip and trip.legs[#trip.legs]
	local q = last and last.kind == "walk" and route(0, last.from.x, last.from.y, last.to.x, last.to.y, last.from.z, last.to.z)
	check(legOf(trip, "lift") and q and math.abs(q.z[q.n] + 66) < 3,
		string.format("from the Ruins of Lordaeron to Andron Gant: down a lift, and the walk ends on his floor (%.1f)", q and q.z[q.n] or -1))

	-- Z4: the Cenarion Enclave's druids' building, from its door on the ground floor (1326) to Mathrengyl
	-- Bearwalker (1340) and Arch Druid Fandral Staghelm (1367). Their maps join Mathrengyl's floor only to a ledge
	-- outside, so every walk to him went round the hunters' building (152 yd from the door) and Fandral's floor
	-- was missing; ours climb inside.
	for _, c in ipairs({ { "Mathrengyl Bearwalker", 2564.0, 10179, 1340.1, 110 }, { "Fandral Staghelm", 2569.9, 10173, 1367.0, 220 } }) do
		local r, _, _, rlen = route(1, 2559.5, 10156.5, c[2], c[3], 1326, c[4])
		check(r and math.abs(r.z[r.n] - c[4]) < 3 and rlen < c[5] and within(r, 2559.5, 10156.5) < 50,
			string.format("Cenarion Enclave, from the door to %s: ends on his floor (%.1f), %.0f yd, never farther than %.0f yd from the door",
				c[1], r and r.z[r.n] or -1, rlen or -1, r and within(r, 2559.5, 10156.5) or -1))
	end
	local r, _, _, rlen = route(1, 2569.9, 10173, 2564.0, 10179, 1367.0, 1340.1)
	check(r and math.abs(r.z[r.n] - 1340.1) < 3 and rlen < 150,
		string.format("  and from Fandral down to Mathrengyl: %.0f yd, ends at %.1f", rlen or -1, r and r.z[r.n] or -1))

	-- Darkcloud Pinnacle's rope bridges (Leffe's maps lack them; Polestar lays its chains by hand): up from the
	-- canyon floor to the south-east mesas, and between the west and south mesas, past each of their chain's nodes
	local climbs = {
		{ "up from the canyon floor", -1806.1, -5043.8, -46, -2110.2, -4754.9, 83, 823,
			{ { -1889.7, -5010.3 }, { -1885.3, -4918.8 }, { -1843.5, -4889.5 }, { -1851.9, -4785.4 }, { -1960.6, -4872.8 }, { -2001.9, -4872.8 } } },
		{ "between the west and south mesas", -1923.6, -5109.5, 89, -2107.1, -5013.9, 84, 450,
			{ { -1935.5, -5018.9 }, { -1968.9, -4914.7 }, { -2001.9, -4872.8 }, { -2064.4, -4906.2 }, { -2068.8, -4952.0 } } },
	}
	for _, c in ipairs(climbs) do
		local d, _, _, dlen = route(1, c[2], c[3], c[5], c[6], c[4], c[7])
		local miss = 0
		for _, n in ipairs(c[9]) do miss = math.max(miss, d and by(d, n[1], n[2]) or math.huge) end
		check(d and math.abs(d.z[d.n] - c[7]) < 5 and dlen < c[8] * 1.15 and miss < 10,
			string.format("Darkcloud Pinnacle %s: %.0f yd (their chain %d), ends at %.1f, within %.0f yd of each of their bridge nodes",
				c[1], dlen or -1, c[8], d and d.z[d.n] or -1, miss))
	end

	-- the Undercity's south lift, from the mouth of the Ruins of Lordaeron down to its foot
	trip = G.PlanTrip({ instance = 0, x = 238.0, y = 1880.9, z = 60 }, { instance = 0, x = 240.6, y = 1544.8, z = -41.4 }, {})
	local lift, li = legOf(trip, "lift")
	local w, wlen
	if lift then w, wlen = walkTo(trip, li) end
	check(lift and w and wlen < 311 * 1.3, string.format("from the ruins' mouth down the Undercity's south lift (%.0f yd to it for 311)", wlen or -1))

	-- the Deeprun Tram from Stormwind's street south of its building (their arrow once led up into the Keep)
	trip = G.PlanTrip({ instance = 0, x = 560, y = -8420 }, { instance = 0, x = -950, y = -4900 }, { faction = "A" })
	local tram, ti = legOf(trip, "tram")
	w = tram and walkTo(trip, ti)
	check(tram and w and top(w) < 100 and by(w, 567.5, -8389.7) < 8,
		string.format("Stormwind to Ironforge by the tram: the walk in passes its door (%.0f yd off) and never climbs (highest %.1f)",
			w and by(w, 567.5, -8389.7) or -1, w and top(w) or -1))

	-- C7: Auberdine's boats, walked to on land
	for _, c in ipairs({ { "Menethil Harbor", { instance = 0, x = -760, y = -3790 } }, { "Rut'theran Village", { instance = 1, x = 841.1, y = 8640.6, z = 23.3 } } }) do
		trip = G.PlanTrip({ instance = 1, x = 561.7, y = 6343.2, z = 16.1 }, c[2], { faction = "A" })
		local boat, bi = legOf(trip, "boat")
		w = boat and walkTo(trip, bi)
		check(boat and boat.name == c[1] and w and wet(w) == 0,
			string.format("Auberdine to %s by its boat, walked to on land (%.0f yd swum)", c[1], w and wet(w) or -1))
	end
	-- and up Teldrassil by the portal, not on foot
	trip = G.PlanTrip({ instance = 1, x = 841.1, y = 8640.6, z = 23.3 }, { instance = 1, x = 2508.7, y = 9658.7, z = 1331.7 }, { faction = "A" })
	check(legOf(trip, "portal") ~= nil, "Rut'theran Village to Darnassus by the portal")

	-- C8: the zeppelin towers, walked up to the platform (their walks once ended on the ground below)
	for _, c in ipairs({
		{ "Orgrimmar's tower", { instance = 1, x = -4392, y = 1350 }, { instance = 0, x = 240, y = 1580, z = -41 } },
		{ "Tirisfal's tower", { instance = 0, x = 290, y = 2260 }, { instance = 1, x = -4392, y = 1350 } },
		{ "Grom'gol's tower", { instance = 0, x = 160, y = -12400 }, { instance = 1, x = -4392, y = 1350 } },
	}) do
		trip = G.PlanTrip(c[2], c[3], { faction = "H" })
		local zep, zi = legOf(trip, "zeppelin")
		w = zep and walkTo(trip, zi)
		check(zep and w and math.abs(w.z[w.n] - zep.from.z) < 6,
			string.format("%s: the walk ends on the platform (%.1f for %.1f)", c[1], w and w.z[w.n] or -1, zep and zep.from.z or -1))
	end

	-- H4: Sun Rock Retreat to Ashenvale goes by Talondeep Path, not over the ridge; and a Horde player who knows the
	-- flight points round it flies to Splintertree Post for Ashenvale 40,70 (Sun Rock's walk is 1.56 x straight)
	p, _, _, len = route(1, 853.0, 930.4, -741.6, 1945.4)
	check(p and by(p, -573.4, 1518.4) < 15 and len < 1890 * 1.45,
		string.format("Sun Rock Retreat to Ashenvale through Talondeep Path (%.0f yd from its Stonetalon mouth, %.0f yd for 1890)",
			p and by(p, -573.4, 1518.4) or -1, len or -1))
	local known = { [23] = "Orgrimmar", [25] = "Crossroads", [29] = "Sun Rock Retreat", [61] = "Splintertree Post", [58] = "Zoram'gar Outpost" }
	trip = G.PlanTrip({ instance = 1, x = -4315.7, y = 1677.6, z = 61.2 }, { instance = 1, x = -606.7, y = 1982.3 }, { faction = "H", known = known })
	local fl = legOf(trip, "flight")
	last = trip and trip.legs[#trip.legs]
	q, len = nil, nil
	if last and last.kind == "walk" then q, _, _, len = route(1, last.from.x, last.from.y, last.to.x, last.to.y, last.from.z) end
	local straight = last and math.sqrt((last.to.x - last.from.x) ^ 2 + (last.to.y - last.from.y) ^ 2) or 1
	check(fl and fl.to and fl.to.name ~= "Sun Rock Retreat" and q and len < straight * 1.35,
		string.format("Orgrimmar to Ashenvale 40,70: flies to %s, then walks %.0f yd for %.0f straight", fl and fl.to and fl.to.name or "nowhere", len or -1, straight))
	G.SetThreat(0, 0)
end
-- liquids inside buildings and caves (WMO MLIQ, tools/wowgeo.py): no ground on the bed of Blackrock Mountain's lava
-- lake or the Undercity's slime canals (routes walked there before, 2,445 and 1,080 yards of 482 sample routes), and
-- Stormwind's canals are swum at their surface, not walked on their bed. (HereBeDragons x = world Y, y = world X.)
do
	local G = ns.Graph
	local function layer(x, y, lo, hi)
		for _, z in ipairs(G.Layers(0, x, y)) do if z >= lo and z <= hi then return z end end
	end
	for _, c in ipairs({
		{ "Blackrock Mountain's lava lake (lava at 168.4)", -964.9, -7548.8, 140, 167 },
		{ "Blackrock Mountain's lava lake, further in", -1014.1, -7512.2, 140, 167 },
		{ "an Undercity slime canal (slime at -67.8)", 447.2, 1796.9, -73, -68.5 },
		{ "a Stormwind canal (water at 95.5)", 542.1, -8738.2, 80, 94.5 },
	}) do
		local z = layer(c[2], c[3], c[4], c[5])
		check(not z, string.format("no ground on the bed of %s%s", c[1], z and string.format(": a layer at %.1f", z) or ""))
	end
	local z = layer(542.1, -8738.2, 95, 96)
	check(z and select(2, G.LayerTag(0, 542.1, -8738.2, z)), string.format("the Stormwind canal's surface is swum (%s)", z and string.format("%.1f", z) or "no layer"))
	check(layer(447.2, 1796.9, -21, -19) and layer(447.2, 1796.9, 60, 63), "the floors over the Undercity's canal stay")
end
print(string.format("     Lua memory after searches %.0f MB", collectgarbage("count") / 1024))

-- Stormwind Harbor's ramp, with the ground sealed under the city right beneath it (a probe of 2026-11-11: the route
-- started on the sealed ground's node under the player and ran under the city, its line into the ramp's wall). The
-- floor is known (59.5); the goal is an NPC on the street whose own node lies on the sealed ground.
do
	local G = ns.Graph
	local function onReachable(p)
		for i = 1, p.n do
			if not G.Reachable(0, G.Piece(0, p.x[i], p.y[i], p.z[i])) then return false, i end
		end
		return true
	end
	local p = route(0, 995.4, -8531.4, 1048.1, -8718.1, 59.55)
	check(p ~= nil and not p.from, "harbor ramp: a route from the known floor, without falling back to another")
	local ok, at = onReachable(p or { n = 0 })
	check(p ~= nil and ok, "harbor ramp: every corner is on a piece players get to" .. (ok and "" or " (corner " .. tostring(at) .. " is not)"))
	check(p ~= nil and math.abs(p.z[1] - 59.5) < 3 and p.z[p.n] > 90, string.format("harbor ramp: it starts on the ramp and ends on the street (%.1f to %.1f)", p and p.z[1] or -1, p and p.z[p.n] or -1))
	local q = route(0, 995.4, -8531.4, 1048.1, -8718.1)
	local ok2 = q ~= nil and onReachable(q)
	check(ok2, "harbor ramp: with no floor known the route still keeps to pieces players get to")
end

-- Shadowfang Keep's door is at the end of a 40-yard bridge with no node on it; the nodes nearest the door are past
-- it, inside the dungeon, on a piece no player gets to (2026-11-15: "no route" from Stormwind). The route ends at
-- the door, from the bridge's foot.
do
	local p = route(0, 1623, 506, 1568.4, -231.7, nil, 76.9)
	check(p ~= nil and math.abs(p.x[p.n] - 1568.4) < 1 and math.abs(p.y[p.n] + 231.7) < 1 and math.abs(p.z[p.n] - 76.9) < 3,
		"the Sepulcher to Shadowfang Keep's door, across its bridge" .. (p and string.format(" (ends %.1f %.1f %.1f)", p.x[p.n], p.y[p.n], p.z[p.n]) or ": no route"))
end

-- Banks too steep to walk (the game's limit is 50 degrees): on the hillside by the Yorgen Farmstead in Duskwood,
-- where a route once went straight up, the walk grid's neighbouring points 2.6 to 3.9 yards apart in height (52
-- to 63 degrees between them) pass for a slope by their heights alone. The way from the lower to the upper
-- (Graph.LocalPath) is then not the one step up the bank: it goes round, or there is none.
do
	local G = ns.Graph
	local function one(x, y) local l = G.Layers(0, x, y) return #l == 1 and l[1] or nil end
	local banks, direct = 0, 0
	for y = -11018, -10898, 2 do
		for x = -494, -374, 2 do
			local a = one(x, y)
			for _, d in ipairs({ { 2, 0 }, { 0, 2 } }) do
				local b = a and one(x + d[1], y + d[2])
				if b and math.abs(a - b) >= 2.6 and math.abs(a - b) <= 3.9 then
					banks = banks + 1
					local ax, ay, az, bx, by, bz = x, y, a, x + d[1], y + d[2], b
					if az > bz then ax, ay, az, bx, by, bz = bx, by, bz, ax, ay, az end
					local way = G.LocalPath(0, ax, ay, az, bx, by, bz)
					local len, px, py = 0, ax, ay
					for _, c in ipairs(way or {}) do len, px, py = len + math.sqrt((c[1] - px) ^ 2 + (c[2] - py) ^ 2), c[1], c[2] end
					if way and len < 3 then direct = direct + 1 end
				end
			end
		end
	end
	check(banks >= 15 and direct == 0, string.format("steep banks: of %d pairs of points across one, %d are joined by the step straight up (none may be)", banks, direct))
	local way = G.LocalPath(0, -428, -11016, 32.0, -426, -11016, 33.0)
	check(way ~= nil and #way == 1, "  and a gentle slope beside them is one step")
end

-- Steep ground too small for the navmesh to leave out: one terrain triangle of 51 degrees on a hillside that is
-- otherwise walkable (north of the Eastern Kingdoms, about -2078, 2630). A route's leg between two corners 33 yards
-- apart once went straight over it, gaining 2.6 yards on it in one go. The data build now walks every edge over the
-- collision surfaces and bends it round such ground (navbuild graph with the geo folder): the same two corners are
-- joined round the triangle.
do
	local ax, ay, bx, by = -2089.2, 2647.3, -2070.4, 2620.3
	local p = route(0, ax, ay, bx, by, 206.1)
	local off, len = 0, math.sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
	for i = 1, p and p.n or 0 do
		off = math.max(off, math.abs((p.x[i] - ax) * (by - ay) - (p.y[i] - ay) * (bx - ax)) / len)
	end
	check(p ~= nil and off >= 2 and off <= 15, string.format("a 51-degree facet on a walkable hillside: the route goes round it (a corner %.1f yd off the straight line)", off))
end

-- Straight over open ground. The route search goes from path node to path node, and only ever began at one of the
-- four nearest nodes and ended at one by the goal: a trip a player could walk in one line came out with corners in
-- it, and a short one began by walking away from the goal ("weird corners instead of walking directly at the
-- place, when there are no hills or mobs present"). The walk grid now says which of its squares are open ground
-- (all of the square on the navmesh), and a route may go straight over those: straight there, round a tree on the
-- line, or from and to the nodes on its way. Not through what the grid's heights alone would walk through: 24 % of
-- such shortcuts ran into a wall or a fence when walked over the collision surfaces.
do
	local G = ns.Graph
	G.SetThreat(0, 0)
	local function ground(x, y) -- the ground at a spot with one floor
		local l = G.Layers(0, x, y)
		return #l == 1 and G.GroundZ(0, x, y, l[1], 0) or nil
	end
	local function both(...)
		G.SetStraightening(false)
		local off, _, _, offLen = route(...)
		G.SetStraightening(true)
		local on, _, _, onLen = route(...)
		return on, onLen, off, offLen
	end
	-- a field by Goldshire, 121 yards: three corners for nothing
	local on, onLen, off, offLen = both(0, 141.06, -9556.48, 21.80, -9579.20, 59.00, 60.70)
	check(on and off and on.n == 2 and off.n >= 4 and onLen <= offLen,
		string.format("a trip over an open field is one straight line: %d corners before, none now (%.0f yd)", off and off.n - 2 or -1, onLen or -1))
	check(on and on.z[1] == 59.00 and on.z[2] == 60.70, "its heights are the player's and the goal's own")
	-- Silverpine: the nearest node lay behind the player (in the graph of then: 100+ yards without straightening)
	on, onLen, off, offLen = both(0, 1583.50, 551.80, 1508.70, 523.00, 130.72, 136.80)
	check(on and off and onLen < 90 and onLen <= offLen,
		string.format("a route does not begin by walking away from its goal to the nearest path node: %.0f yd where it was %.0f", onLen or -1, offLen or -1))
	-- Stranglethorn: a straight walk of 74 yards but for a few squares that are not open ground
	on, onLen, off, offLen = both(0, 158.02, -12421.13, 161.40, -12347.40, 3.00, 3.20)
	check(on and off and onLen < 76 and on.n <= 4 and onLen <= offLen,
		string.format("round what stands on the line and on: %.1f yd with %d corners (the path network's way: %.0f yd with %d)", onLen or -1, on and on.n - 2 or -1,
			offLen or -1, off and off.n - 2 or -1))
	-- the goal's height not known: the walk grid's one layer there is taken
	local noZ = route(0, 141.06, -9556.48, 21.80, -9579.20, 59.00)
	check(noZ and noZ.n == 2, "a goal without a known height is on the ground the walk grid has there, where it has one layer")
	-- Tarren Mill: a house stands between the two spots (the collision walker stops at its wall a quarter of the
	-- way). The walk grid has ground on both sides of the wall and inside, a step apart in height: its heights alone
	-- walk through. The route goes round the house, and no longer by the nearest node behind the player (185 yards).
	local sx, sy, tx, ty = -961.37, 18.35, -904.60, -44.70
	local house, _, _, houseLen = route(0, sx, sy, tx, ty, 57.41, 57.30)
	local straightLen, aside = math.sqrt((tx - sx) ^ 2 + (ty - sy) ^ 2), 0
	for i = 2, house and house.n - 1 or 0 do
		aside = math.max(aside, math.abs((house.x[i] - sx) * (ty - sy) - (house.y[i] - sy) * (tx - sx)) / straightLen)
	end
	check(house and aside > 8 and houseLen > straightLen * 1.1 and houseLen < 120,
		string.format("no straight line through a house: the route goes round it, %.0f yd for %.0f in a line, a corner %.0f yd off the line", houseLen or -1, straightLen, aside))
	-- mobs: west of Kharanos (the case above) a level 8 is led round the troggs; the straight way is not taken back
	G.SetThreat(8, 1)
	local jamOn, jamOff
	do
		local a, _, b = both(0, -324.3, -5619.9, -1213.5, -5587.5, ground(-324.3, -5619.9), ground(-1213.5, -5587.5))
		jamOn, jamOff = a and G.PathJam(0, a), b and G.PathJam(0, b)
	end
	check(jamOn and jamOff and jamOn <= jamOff + 5, string.format("a route led round mobs is not pulled back through them (%.0f weighted yards in aggro zones, %.0f from node to node)", jamOn or -1, jamOff or -1))
	G.SetThreat(0, 0)
	-- thirty trips between spots of Westfall's farms, 40 to 300 yards: shorter in all, fewer corners, and each new
	-- leg a plain walk on the walk grid as well
	local seed, yardsOn, yardsOff, cornersOn, cornersOff, n, notWalk, legs = 7, 0, 0, 0, 0, 0, 0, 0
	local function rnd(k) seed = (seed * 1103515245 + 12345) % 2147483648 return seed % k end
	while n < 30 do
		local ax, ay = 900 + rnd(900), -10900 + rnd(900)
		local bx, by = ax + rnd(400) - 200, ay + rnd(400) - 200
		local az, bz = ground(ax, ay), ground(bx, by)
		local d = math.sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
		if az and bz and d > 40 and not select(2, G.LayerTag(0, ax, ay, az)) and not select(2, G.LayerTag(0, bx, by, bz)) then
			local a, aLen, b, bLen = both(0, ax, ay, bx, by, az, bz)
			if a and b then
				n, yardsOn, yardsOff, cornersOn, cornersOff = n + 1, yardsOn + aLen, yardsOff + bLen, cornersOn + a.n - 2, cornersOff + b.n - 2
				for i = 2, a.n do
					local z, fell, lost, steep = G.Walk(0, a.x[i - 1], a.y[i - 1], i == 2 and az or a.z[i - 1], a.x[i], a.y[i], nil, true)
					legs = legs + 1
					if fell or lost or steep then notWalk = notWalk + 1 end
				end
			end
		end
	end
	check(yardsOn < yardsOff * 0.97 and cornersOn < cornersOff, string.format("thirty trips over Westfall's fields: %.0f yd where they were %.0f, %.1f corners a trip where they were %.1f",
		yardsOn, yardsOff, cornersOn / n, cornersOff / n))
	check(notWalk <= legs * 0.03, string.format("their legs are plain walks on the walk grid too (%d of %d are not)", notWalk, legs))
	G.SetStraightening(true)
	-- through navigation itself: a player in that field by Goldshire with a goal across it gets the one line, and
	-- the dots' samples along it (a route of two corners: the player's spot and the goal)
	M.instance, M.px, M.py = 0, 141.06, -9556.48
	M.Fire("PLAYER_ENTERING_WORLD")
	for _ = 1, 20 do M.Step(0.05) end
	ns.Nav.SetGoal({ spots = { { 0, 21.80, -9579.20, 60.70 } }, label = "across the field" })
	for _ = 1, 80 do M.Step(0.05) end
	local np = ns.Nav.path
	local dots = 0
	if np and np.graph then
		ns.Track.SampleGround(np, 0, M.px, M.py, ns.Track.Z(), 4, 80, function() dots = dots + 1 end)
	end
	check(np and np.graph and np.n == 2 and not np.otherLayer and dots >= 15,
		string.format("navigation takes the straight route: %d corners, %d dots along it", np and np.n or -1, dots))
	ns.Nav.SetGoal(nil)
end

-- Enemy towns (Nav/Towns.lua, Nav/TownsData.lua): a walk inside the other side's town costs Towns.FACTOR times, so
-- the route goes round it; one that starts or ends inside is priced as neutral there and takes the streets.
do
	local G, T = ns.Graph, ns.Towns
	-- (yards in the towns hostile to `hostile`: Southshore's side 2, Tarren Mill's 1)
	local function walk(side, sx, sy, tx, ty, hostile)
		G.SetThreat(30, side, 0)
		local p, _, _, len = route(0, sx, sy, tx, ty)
		return p, len or -1, p and T.PathYards(0, hostile or (side == 1 and 1 or 2), p) or -1
	end
	local sh = T.At(0, -545, -840, 2)
	check(sh and sh.name == "Southshore" and not T.At(0, -545, -840, 1) and T.At(0, -917, -25, 1) and T.At(0, -917, -25, 1).name == "Tarren Mill",
		"Southshore is a town hostile to the Horde, Tarren Mill one hostile to the Alliance")
	-- past Southshore, from the hills north-west of it to the coast south-east
	local _, aLen, aIn = walk(1, -300, -700, -800, -850, 2)
	local hp, hLen, hIn = walk(2, -300, -700, -800, -850)
	check(aIn > 150 and hp and hIn < 1 and hLen > aLen and hLen < aLen * 1.6, string.format(
		"past Southshore an Alliance player walks through the town (%.0f yd, %.0f in it), a Horde player round it (%.0f yd, %.0f in it)", aLen, aIn, hLen, hIn))
	-- to Southshore's inn: the walk ends inside, so the town costs the Horde player nothing extra there
	local _, nLen = walk(1, -300, -700, -545, -845)
	local ip, iLen, iIn = walk(2, -300, -700, -545, -845)
	check(ip and iIn > 50 and iLen < nLen * 1.2, string.format(
		"a Horde player headed for Southshore's inn walks in by the streets: %.0f yd (%.0f in the town) against %.0f for the Alliance", iLen, iIn, nLen))
	-- past Tarren Mill, from the road north-west of it to the hills south-east
	local _, hLen2, hIn2 = walk(2, -700, 0, -1150, -50, 1)
	local ap, aLen2, aIn2 = walk(1, -700, 0, -1150, -50)
	check(hIn2 > 100 and ap and aIn2 < 1 and aLen2 > hLen2, string.format(
		"past Tarren Mill a Horde player walks through the town (%.0f yd, %.0f in it), an Alliance player round it (%.0f yd, %.0f in it)", hLen2, hIn2, aLen2, aIn2))
	local sp, sLen, sIn = walk(1, -917, 250, -930, -20)
	check(sp and sIn > 30 and sLen < 600, string.format("an Alliance player whose goal is inside Tarren Mill walks in: %.0f yd, %.0f in the town", sLen, sIn))
	-- the cost itself: twenty times the yards inside, nothing for the town a route starts or ends in, none for a ghost
	local cost = T.Cost(0, 2, -300, -700, -800, -850)
	local inTown = cost(-545, -900, -545, -780)
	check(math.abs(inTown - 120 * (T.FACTOR - 1)) < 1, string.format("120 yd through Southshore cost %.0f yd more", inTown))
	check(T.Cost(0, 2, -545, -840, -800, -850)(-545, -900, -545, -780) == 0, "nothing more when the route starts in the town")
	check(T.Cost(0, 2, -300, -700, -545, -840)(-545, -900, -545, -780) == 0, "nothing more when the route ends in it")
	check(cost(-300, -700, -310, -690) == 0, "nothing for a walk outside every town")
	G.SetThreat(30, 2, 0, true)
	local gp, _, _, gLen = route(0, -300, -700, -800, -850)
	check(gp and gLen < hLen and T.PathYards(0, 2, gp) > 0, string.format("a ghost's route goes through the town (%.0f yd)", gLen))
	-- what the arrow says as such a walk starts: the town's name, once
	G.SetThreat(0, 0)
	M.faction, M.instance, M.px, M.py = "Horde", 0, -300, -700
	M.Fire("PLAYER_ENTERING_WORLD")
	ns.Nav.SetGoal({ spots = { { 0, -545, -845 } }, label = "the inn" })
	for _ = 1, 200 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning then break end
	end
	local said = ns.Nav.Notice()
	M.Step(20)
	check(said == "Enemy town: Southshore" and ns.Nav.Notice() == nil, string.format("the arrow says %q as the walk starts, then no more", tostring(said)))
	ns.Nav.SetGoal(nil)
	M.faction = nil
end

-- The hearthstone and class teleports (Nav/Trip.lua): the rules on a planner that answers with set costs, then a
-- real trip home to Goldshire from Sentinel Hill.
do
	local Trip = ns.Trip
	local function fake(base, cast, kind)
		return function(_, _, opts)
			local tp = opts.teleports and opts.teleports[1]
			if tp and cast < base then
				return { cost = cast, legs = { { kind = kind, name = tp.name }, { kind = "walk" } } }
			end
			if base == math.huge then return nil, true end
			return { cost = base, legs = { { kind = "walk" } } }
		end
	end
	local hearth = { { kind = "hearth", name = "Goldshire", seconds = 15 } }
	local tele = { { kind = "teleport", name = "Teleport: Stormwind", seconds = 15 } }
	local function first(base, cast, list)
		local trip = Trip.Plan(fake(base, cast, list[1].kind), {}, {}, {}, list)
		return trip and trip.legs[1]
	end
	check(first(180, 60, hearth).kind == "hearth" and first(180, 60, hearth).saved == 120, "hearth: a 3-minute trip it shortens by 2 minutes takes it")
	check(first(179, 20, hearth).kind == "walk", "hearth: not on a trip under 3 minutes, whatever it saves")
	check(first(400, 281, hearth).kind == "walk", "hearth: not when it saves under 2 minutes (119 s)")
	check(first(math.huge, 30, hearth).kind == "hearth", "hearth: taken where there is no other way")
	check(first(200, 140, tele).kind == "teleport", "teleport: 60 s saved on a 200 s trip")
	check(first(200, 141, tele).kind == "walk", "teleport: not for 59 s")
	check(first(400, 320, tele).kind == "teleport" and first(400, 321, tele).kind == "walk", "teleport: at least a fifth of the trip (80 s of 400)")
	check(Trip.LegText({ kind = "hearth", name = "Goldshire", saved = 250 }) == "Hearth to Goldshire: saves 4 min"
		and Trip.LegText({ kind = "teleport", name = "Teleport: Stormwind", saved = 130 }) == "Cast Teleport: Stormwind, saves 2 min", "the captions")

	-- what is ready: bound at Goldshire's inn, the stone off cooldown
	local ready = 0
	ns.Player = {
		HearthSpot = function() return { instance = 0, x = 62, y = -9465, z = 57 } end,
		Hearth = function() return 12, "Goldshire" end,
		HearthReady = function() return ready end,
		Log = function() return {} end,
	}
	local list = Trip.Options(false)
	check(#list == 1 and list[1].kind == "hearth" and list[1].name == "Goldshire" and list[1].spot.x == 62, "the hearthstone is offered when ready")
	ready = 600
	check(#Trip.Options(false) == 0, "none while it is on cooldown")
	ready = 0
	check(#Trip.Options(true) == 0, "none for a ghost")
	rawset(_G, "GetQuestTimers", function() return 300 end)
	check(#Trip.Options(false) == 0, "none while a quest timer runs")
	rawset(_G, "GetQuestTimers", function() end)
	ns.Player.Log = function() return { [1234] = { complete = false } } end
	ns.DB = { Quest = function(id) return id == 1234 and { timeLimit = 900 } or nil end }
	check(#Trip.Options(false) == 0, "none with a quest in the log the database gives a time limit")
	ns.Player.Log = function() return { [1234] = { complete = true } } end
	check(#Trip.Options(false) == 1, "but once that quest is complete, the stone again")
	ns.DB = nil
	rawset(_G, "GetQuestTimers", nil)
	-- plan again when the stone comes off cooldown
	ready = 30
	Trip.Changed(false)
	M.now = M.now + 2
	ready = 0
	check(Trip.Changed(false), "the stone off cooldown: Trip.Changed says plan again")
	M.now = M.now + 2
	check(not Trip.Changed(false), "and only once")
	-- a mage's city teleport: known, a rune in the bags, off cooldown
	rawset(_G, "IsPlayerSpell", function(id) return id == 3561 end)
	rawset(_G, "GetItemCount", function(id) return id == 17031 and 3 or 0 end)
	rawset(_G, "GetSpellCooldown", function() return 0, 0 end)
	list = Trip.Options(false)
	check(#list == 2 and list[2].kind == "teleport" and list[2].spell == 3561 and list[2].spot.instance == 0, "Teleport: Stormwind is offered to a mage with a rune")
	rawset(_G, "GetItemCount", function() return 0 end)
	check(#Trip.Options(false) == 1, "not without a rune")
	rawset(_G, "IsPlayerSpell", nil)
	rawset(_G, "GetItemCount", nil)
	rawset(_G, "GetSpellCooldown", nil)

	-- the real trip planner: from Sentinel Hill to Goldshire (1,430 yd) the stone wins; to the farm by the hill it
	-- does not
	local G = ns.Graph
	local s = { instance = 0, x = 1037, y = -10508 }
	local home = Trip.Plan(G.PlanTrip, s, { instance = 0, x = 70, y = -9470 }, { speed = 7 }, Trip.Options(false))
	local l = home and home.legs[1]
	check(l and l.kind == "hearth" and l.saved >= 120 and math.abs(l.to.x - 62) < 1 and ns.Nav.LegText(l):find("^Hearth to Goldshire: saves %d+ min$"),
		string.format("Sentinel Hill to Goldshire: %s", l and ns.Nav.LegText(l) or "no trip"))
	local near = Trip.Plan(G.PlanTrip, s, { instance = 0, x = 1037, y = -10708 }, { speed = 7 }, Trip.Options(false))
	check(near and near.legs[1].kind == "walk", "a short walk takes no hearth")

	-- through navigation: the trip asks for the stone (chat, the arrow, the guide's item button), nothing to walk
	-- meanwhile; after the loading screen the rest is walked from the inn
	M.instance, M.px, M.py = 0, 1037, -10508
	M.Fire("PLAYER_ENTERING_WORLD")
	ns.Nav.SetGoal({ spots = { { 0, 70, -9470 } }, label = "Goldshire" })
	for _ = 1, 30 do M.Step(0.1) end
	local nl = ns.Nav.trip and ns.Nav.trip.next
	local hint = M.hints and M.hints[#M.hints] or ""
	check(nl and nl.kind == "hearth" and not ns.Nav.path and hint:find("^Hearth to Goldshire: saves %d+ min %(use your hearthstone%)$")
		and ns.Nav.Notice() == ns.Nav.LegText(nl) and ns.Trip.CastItem() == 6948,
		string.format("navigation asks for the hearthstone and walks nothing meanwhile (%s)", hint))
	M.px, M.py = 64, -9466 -- the loading screen: at the inn
	for _ = 1, 80 do
		M.Step(0.05)
		if ns.Nav.path and ns.Nav.path.graph and not ns.Nav.planning then break end
	end
	check(ns.Nav.trip and not ns.Nav.trip.next and ns.Nav.path and ns.Nav.path.graph, "at the inn the rest is walked")
	-- walking off instead: no stone asked for again on the way to this goal
	ready = 0
	M.px, M.py = 1037, -10508
	ns.Nav.SetGoal({ spots = { { 0, 75, -9475 } }, label = "Goldshire again" })
	for _ = 1, 30 do M.Step(0.1) end
	local asked = ns.Nav.trip and ns.Nav.trip.next and ns.Nav.trip.next.kind == "hearth"
	M.px = M.px - 60
	for _ = 1, 30 do M.Step(0.1) end
	check(asked and not (ns.Nav.trip and ns.Nav.trip.next and ns.Nav.trip.next.kind == "hearth"), "a player who walks off is not asked again for this goal")
	ns.Nav.SetGoal(nil)
	ns.Player = nil
end

-- Boats' departures (Nav/Transit.lua): the loop arithmetic, the captions, the planner's wait and a loop timed from
-- a ride.
do
	local X = ns.Transit
	local route = { id = 1, kind = "boat", period = 300000, stops = {
		{ instance = 1, x = 0, y = 0, arrive = 0, depart = 60000 }, { instance = 0, x = 0, y = 0, arrive = 150000, depart = 210000 } } }
	local a, b = route.stops[1], route.stops[2]
	local docked, arriveIn, departIn = X.Visit(route, a, 30000)
	check(docked and arriveIn == nil and departIn == 30000, "docked at phase 30 s: leaves in 30 s")
	docked, arriveIn, departIn = X.Visit(route, a, 100000)
	check(not docked and arriveIn == 200000 and departIn == 260000, "away at phase 100 s: back in 200 s, leaves 60 s later")
	docked, arriveIn, departIn = X.Visit(route, b, 299000)
	check(not docked and arriveIn == 151000 and departIn == 211000, "across the loop's start")
	check(X.RideTime(route, a, b) == 90000 and X.RideTime(route, b, a) == 90000, "the ride: from one's departure to the other's arrival")
	check(X.Countdown(80000) == "1:20" and X.Countdown(40001) == "0:41" and X.Countdown(-5) == "0:00", "countdowns")

	-- the real Ratchet - Booty Bay boat (route 241) against our ride from Ratchet
	local ride = { "boat", "Booty Bay", -3824.9, -1007, 6, 0, 561.2, -14284.6, 8, 120, 175, "" }
	local m = X.ForRide(ride, 1)
	check(#m == 1 and m[1].route.id == 241, "our Ratchet ride is the timetable's route 241")
	local now = 1e9
	local realNow = X.Now
	X.Now = function() return now end
	check(X.Caption(ride, 1) == "average wait 2:55" and X.RideWait(ride, 1, 0) == nil, "untimed: the average wait, and the planner keeps it")
	local r241 = X.Route(241)
	local from = m[1].from
	-- dated so that the boat is 40 s from leaving Ratchet now
	X.Sighted(241, now - (from.depart - 40000), now / 1000)
	check(X.Caption(ride, 1) == "Boat docked, leaves in 0:40", "timed and docked: " .. tostring(X.Caption(ride, 1)))
	X.Sighted(241, now - (from.arrive - 80000), now / 1000 + 1)
	check(X.Caption(ride, 1) == "Next boat in 1:20", "timed, away: " .. tostring(X.Caption(ride, 1)))
	local w, secs = X.RideWait(ride, 1, 0)
	check(w and math.abs(w - (80 + 60.026 - 10)) < 0.1 and math.abs(secs - X.RideTime(r241, from, m[1].to) / 1000) < 1e-6,
		string.format("the planner's wait: from getting aboard 10 s from now to the departure (%.1f s), the ride %.0f s", w or -1, secs or -1))
	w = X.RideWait(ride, 1, 200)
	check(w and w > 0 and w < r241.period / 1000, string.format("reaching it 200 s from now: the next departure after that (%.1f s)", w or -1))
	-- Graph.PlanTrip uses it: across to Booty Bay from Ratchet's dock
	local G = ns.Graph
	if G.Has(0) and G.Has(1) then
		local s, t = { instance = 1, x = -3824.9, y = -1007, z = 6 }, { instance = 0, x = 561.2, y = -14284.6 }
		local plain = G.PlanTrip(s, t, { faction = "A" })
		local timed = G.PlanTrip(s, t, { faction = "A", rideWait = X.RideWait })
		local function boat(trip) for _, l in ipairs(trip and trip.legs or {}) do if l.kind == "boat" then return l end end end
		local pb, tb = boat(plain), boat(timed)
		local first = tb and X.RideWait(tb.r, 1, 0)
		-- (the departure is at a set time: the seconds walked to the dock come off the wait)
		check(pb and tb and not pb.timed and tb.timed and math.abs(tb.wait - pb.wait) > 5 and first and tb.wait <= first and tb.wait > first - 30
			and math.abs(timed.cost - plain.cost - (tb.wait - pb.wait) - (tb.ride - pb.ride)) < 1,
			string.format("the trip counts the boat's next departure: wait %.0f s against the average %.0f", tb and tb.wait or -1, pb and pb.wait or -1))
	end
	-- an old sighting, or another realm's, is not used
	now = now + 6 * 3600 * 1000 + 5000
	check(X.Caption(ride, 1) == "average wait 2:55", "a sighting over six hours old is dropped")
	now = now - 6 * 3600 * 1000
	rawset(_G, "GetRealmName", function() return "Another" end)
	X.ResetRealm()
	check(X.Caption(ride, 1) == "average wait 2:55", "another realm's sighting is not used")
	rawset(_G, "GetRealmName", nil)
	X.ResetRealm()
	local saved = ns.db.transit and ns.db.transit[241]
	local keys = {}
	for k in pairs(saved or {}) do keys[#keys + 1] = k end
	table.sort(keys)
	check(saved and table.concat(keys, ",") == "epoch,realm,seen" and type(saved.realm) == "number", "saved: the epoch, when, and a realm checksum, no name")

	-- timed from a ride: the player sails from Ratchet along the loop's track, sampled once a second
	ns.db.transit = nil
	X.ResetObserver()
	local epoch = 123456789
	local frames = r241.frames
	local function at(phase) -- where the boat is at a phase of its loop
		for i = 1, #frames - 1 do
			local f, g = frames[i], frames[i + 1]
			if phase >= f[2] and phase <= g[1] and not f[6] then
				local t = (phase - f[2]) / math.max(1, g[1] - f[2])
				return f[3], f[4] + (g[4] - f[4]) * t, f[5] + (g[5] - f[5]) * t
			end
		end
	end
	local prints = #M.prints
	for k = 0, 70 do
		now = epoch + from.depart + 2000 + k * 1000
		M.now = M.now + 1
		local inst, x, y = at(from.depart + 2000 + k * 1000)
		if inst then X.Sample(inst, x, y, false) end
	end
	now = now + 40000
	M.now = M.now + 40
	X.Sample(1, 0, 0, false)
	local an = X.Anchor(241)
	local off = an and ((an.epoch - epoch + r241.period / 2) % r241.period - r241.period / 2)
	check(an and math.abs(off) < 2000, string.format("a ride on the boat times its loop (%.1f s off)", (off or 1e9) / 1000))
	check(M.prints[prints + 1] and M.prints[prints + 1]:find("timed the boat's loop", 1, true), "and says so once")
	X.Now = realNow
end

print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
