-- Route churn: a player walks five routes at running speed the way players do, not on the line: cutting corners
-- (heading for the corner after next wherever the straight line there is a walk) and drifting up to 18 yards off
-- the line and back. Counts the routes planned anew and how many of them go another way (a corner more than 15
-- yards off the old route's remaining line, past the first 50 yards from the player). A player off the route is led
-- back onto it unless a fresh route is clearly cheaper (Nav.Plan).
-- Usage: lua51 tests/test_churn.lua <addon dir>
local print = function(...) io.write(table.concat({ ... }, " "), "\n") end
package.path = arg[0]:gsub("[^/]+$", "") .. "?.lua;" .. package.path
local M = require("mock_wow")
local dir = arg[1]
local name = dir:gsub("/+$", ""):match("([^/]+)$")
local guidelime = io.open(dir .. "/Guidelime.lua") -- (Guidelime Pathfinder: the goal is Guidelime's step)
local pathfinder = guidelime ~= nil
if guidelime then guidelime:close() end
if pathfinder then
	GuidelimeArrow = M.NewFrame() -- (Guidelime's arrow: where its current step is)
	GuidelimeArrow.element = { wx = 0, wy = 0, instance = 5 }
	GuidelimeData = {}
else
	M.only = { Nav = true } -- navigation alone: Init.lua and Nav/
end
local ns = M.LoadAddon(dir, name)
local fails = 0
local function check(cond, msg)
	if cond then print("ok   " .. msg) else fails = fails + 1; print("FAIL " .. msg) end
end
M.ground = function(x, y) local z, g = ns.Graph.GroundZ(M.instance, x, y, M.pz, 1) return z or g end
M.cameraGround = function(x, y, reach) return (ns.Graph.GroundZ(M.instance, x, y, M.pz, reach)) end
M.Fire("ADDON_LOADED", name)
M.Fire("PLAYER_LOGIN")
local Nav = ns.Nav
if not (ns.Graph.Has(0) and ns.Graph.Has(1)) then
	print("SKIP no path data")
	os.exit(0)
end

local function segDist(px, py, ax, ay, bx, by)
	local dx, dy = bx - ax, by - ay
	local l = dx * dx + dy * dy
	local t = l > 0 and math.max(0, math.min(1, ((px - ax) * dx + (py - ay) * dy) / l)) or 0
	return math.sqrt((px - ax - t * dx) ^ 2 + (py - ay - t * dy) ^ 2)
end
-- how far the new route's corners (past its first 50 yards) stray from the old one's line from its corner k on
local function stray(old, new, fromK)
	local worst = 0
	for i = 1, new.n do
		if math.sqrt((new.x[i] - new.x[1]) ^ 2 + (new.y[i] - new.y[1]) ^ 2) >= 50 then
			local best = math.huge
			for j = math.max(1, (fromK or 2) - 1), old.n - 1 do
				best = math.min(best, segDist(new.x[i], new.y[i], old.x[j], old.y[j], old.x[j + 1], old.y[j + 1]))
			end
			worst = math.max(worst, best)
		end
	end
	return worst
end

local rnd = 12345
local function rand() rnd = (rnd * 1103515245 + 12345) % 2147483648; return rnd / 2147483648 end
-- HereBeDragons world coordinates: x = world Y, y = world X
local CASES = {
	{ "Northshire -> Goldshire", 0, -133, -8914, 62, -9465 },
	{ "Goldshire -> Stormwind Trade District", 0, 62, -9465, 631, -8836 },
	{ "Goldshire -> Sentinel Hill", 0, 62, -9465, 1037, -10508 },
	{ "Razor Hill -> Orgrimmar's gate", 1, -4700, 315, -4390, 1380 },
	{ "the Crossroads -> Camp Taurajo", 1, -2620, -450, -1970, -2380 },
}
local function path() return Nav and Nav.path or ns.path end

local function walk(mode)
	local all = { routes = 0, other = 0, yards = 0, arrived = 0 }
	for ci, c in ipairs(CASES) do
		rnd = 12345 + ci * 7919 -- (each walk the same, whatever came before)
		M.instance, M.px, M.py = c[2], c[3], c[4]
		M.pz = select(1, ns.Graph.GroundZ(c[2], M.px, M.py, ns.Graph.LikelyZ(c[2], M.px, M.py), 6)) or 0
		if pathfinder then GuidelimeArrow.element = { wx = c[5], wy = c[6], instance = c[2] }
		else Nav.SetGoal({ spots = { { c[2], c[5], c[6] } }, label = c[1] }) end
		local before = path()
		for _ = 1, 600 do
			M.Step(0.05)
			local p = path()
			if p and p.graph and p ~= before then break end
		end
		for _ = 1, 10 do M.Step(0.05) end
		local p, seen = path(), path()
		local routes, other, walked, t, side = 0, 0, 0, 0, 0
		while p and t < 1200 do
			local k = p.k or 2
			local tx, ty = p.x[math.min(k, p.n)], p.y[math.min(k, p.n)]
			if mode == "cut" and k < p.n then
				local _, fell, lost, steep = ns.Graph.Walk(M.instance, M.px, M.py, M.pz, p.x[k + 1], p.y[k + 1])
				if not (fell or lost or steep) then tx, ty = p.x[k + 1], p.y[k + 1] end
			end
			local dx, dy = tx - M.px, ty - M.py
			local d = math.sqrt(dx * dx + dy * dy)
			if d < 3 and k >= p.n then all.arrived = all.arrived + 1 break end
			local wob = (rand() - 0.5) * 0.6
			if mode == "drift" and d > 0 then
				-- a wandering offset of up to 18 yards from the route's line, steered toward at up to half a yard a step
				side = math.max(-18, math.min(18, side + (rand() - 0.5) * 3))
				local i = p.seg or math.max(1, k - 1)
				local ax, ay, bx, by = p.x[i], p.y[i], p.x[math.min(i + 1, p.n)], p.y[math.min(i + 1, p.n)]
				local L = math.sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
				local off = L > 0 and ((bx - ax) * (M.py - ay) - (by - ay) * (M.px - ax)) / L or 0 -- (left of the line: +)
				-- (the lateral step below is to the left of the heading for a positive wob)
				wob = math.max(-0.5, math.min(0.5, (side - off) * 0.15))
			end
			local step = math.min(d, 0.7) -- 7 yards a second
			if d > 0 then M.px, M.py = M.px + dx / d * step - dy / d * wob, M.py + dy / d * step + dx / d * wob end
			walked = walked + step
			M.Step(0.1)
			t = t + 0.1
			p = path()
			if p and p ~= seen then
				routes = routes + 1
				if stray(seen, p, seen.k) > 15 then other = other + 1 end
				seen = p
			end
		end
		print(string.format("     %s, %s: %.0f yd, %d routes planned anew, %d of them another way", mode, c[1], walked, routes, other))
		all.routes, all.other, all.yards = all.routes + routes, all.other + other, all.yards + walked
	end
	return all
end

local cut = walk("cut")
check(cut.arrived == #CASES, string.format("cutting corners: every walk arrives (%d of %d)", cut.arrived, #CASES))
check(cut.other <= 1, string.format("cutting corners: the route goes another way at most once in %.0f yd (%d times; %d routes planned anew)", cut.yards, cut.other, cut.routes))
local drift = walk("drift")
check(drift.arrived == #CASES, string.format("drifting off the line: every walk arrives (%d of %d)", drift.arrived, #CASES))
check(drift.other <= 3, string.format("drifting off the line: the route goes another way at most 3 times in %.0f yd (%d times; %d routes planned anew)", drift.yards, drift.other, drift.routes))

print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
