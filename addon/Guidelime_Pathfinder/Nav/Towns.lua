local ADDON, ns = ...

-- Enemy towns: walking through the other side's towns brings their guards down on the player. Each town is a set of
-- disks round its guards and town NPCs (Nav/TownsData.lua, written by tools/towns.py from the CMaNGOS database).
-- The route search (Graph.SetTowns) prices every yard walked inside an enemy town FACTOR times, so routes go round
-- one where there is a way round at all; never closed, so a way that only goes through one still goes through. A
-- route that starts or ends inside a town is priced as neutral there: it then takes the streets and the gate, not a
-- long way round the walls (Polestar found this with a Tauren at the Deeprun Tram routed 3,700 yd instead of 750).

local Towns = {}
ns.Towns = Towns

local floor, sqrt, min, max = math.floor, math.sqrt, math.min, math.max

Towns.FACTOR = 20
local CELL = 128 -- yards: the disks are looked up by the cells they touch

-- [instance][side] = { [cell key] = { disk, ... } } with disk = { x, y, r, town }: built when first asked for
local index = {}

local function key(cx, cy) return cx * 4096 + cy end

local function build(instance, side)
	local byCell = {}
	for _, t in ipairs(ns.TownsData and ns.TownsData[instance] or {}) do
		if t.hostile == side then
			local d = t.disks
			for i = 1, #d, 3 do
				local x, y, r = d[i], d[i + 1], d[i + 2]
				local disk = { x, y, r, t }
				for cx = floor((x - r) / CELL), floor((x + r) / CELL) do
					for cy = floor((y - r) / CELL), floor((y + r) / CELL) do
						local k = key(cx, cy)
						local list = byCell[k]
						if not list then list = {}; byCell[k] = list end
						list[#list + 1] = disk
					end
				end
			end
		end
	end
	return byCell
end

local function cells(instance, side)
	local per = index[instance]
	if not per then per = {}; index[instance] = per end
	local c = per[side]
	if not c then c = build(instance, side); per[side] = c end
	return c
end

-- The enemy town of side (1 Alliance, 2 Horde: the side its guards attack) at (x, y) on instance, or nil.
function Towns.At(instance, x, y, side)
	if not side or side == 0 then return nil end
	for _, d in ipairs(cells(instance, side)[key(floor(x / CELL), floor(y / CELL))] or {}) do
		if (x - d[1]) ^ 2 + (y - d[2]) ^ 2 <= d[3] * d[3] then return d[4] end
	end
end

-- The stretches of the walk a -> b inside the disks of byCell, each { from, to, town } in yards from a (the disks of
-- one town may overlap: their stretches are joined later); nil when no disk is near (most walks: no table made).
local EMPTY = {}
local function spans(byCell, ax, ay, bx, by)
	local dx, dy = bx - ax, by - ay
	local l2 = dx * dx + dy * dy
	local len = sqrt(l2)
	local out, seen
	for cx = floor(min(ax, bx) / CELL), floor(max(ax, bx) / CELL) do
		for cy = floor(min(ay, by) / CELL), floor(max(ay, by) / CELL) do
			local list = byCell[key(cx, cy)] or EMPTY
			if list[1] and not out then out, seen = {}, {} end
			for _, d in ipairs(list) do
				if not seen[d] then
					seen[d] = true
					local mx, my, r = d[1], d[2], d[3]
					if l2 < 1e-6 then
						if (ax - mx) ^ 2 + (ay - my) ^ 2 <= r * r then out[#out + 1] = { 0, 0, d[4] } end
					else
						local t = ((mx - ax) * dx + (my - ay) * dy) / l2
						local px, py = ax + t * dx - mx, ay + t * dy - my
						local h2 = r * r - (px * px + py * py)
						if h2 > 0 then
							local half = sqrt(h2) / len
							local t0, t1 = max(0, t - half), min(1, t + half)
							if t1 > t0 then out[#out + 1] = { t0 * len, t1 * len, d[4] } end
						end
					end
				end
			end
		end
	end
	return out
end

-- Yards of the walk a -> b inside towns that are not in skip (a set of towns).
local function inside(byCell, ax, ay, bx, by, skip)
	local sp = spans(byCell, ax, ay, bx, by)
	if not sp or #sp == 0 then return 0 end
	table.sort(sp, function(p, q) return p[1] < q[1] end)
	local sum, lo, hi = 0, nil, nil
	for _, s in ipairs(sp) do
		if not (skip and skip[s[3]]) then
			if hi and s[1] <= hi then
				if s[2] > hi then hi = s[2] end
			else
				if hi then sum = sum + hi - lo end
				lo, hi = s[1], s[2]
			end
		end
	end
	if hi then sum = sum + hi - lo end
	return sum
end

-- For Graph.SetTowns: the cost function of one route search from (sx, sy) to (tx, ty) for side, or nil when the
-- continent has no town hostile to it. The towns the route starts and ends in cost nothing extra.
function Towns.Cost(instance, side, sx, sy, tx, ty)
	local byCell = cells(instance, side)
	if not next(byCell) then return nil end
	local skip = {}
	local a, b = Towns.At(instance, sx, sy, side), Towns.At(instance, tx, ty, side)
	if a then skip[a] = true end
	if b then skip[b] = true end
	local extra = Towns.FACTOR - 1
	return function(ax, ay, bx, by)
		local y = inside(byCell, ax, ay, bx, by, skip)
		return y > 0 and y * extra or 0
	end
end

-- Yards of a path { x, y, n } inside towns hostile to side, all of them (start's and goal's too).
function Towns.PathYards(instance, side, p)
	local byCell = cells(instance, side)
	local sum = 0
	for i = 2, p.n do sum = sum + inside(byCell, p.x[i - 1], p.y[i - 1], p.x[i], p.y[i]) end
	return sum
end

-- The enemy towns a path { x, y, n } walks through, in the order it enters them: { town, ... } (each has name).
function Towns.Along(instance, side, p)
	if not side or side == 0 or not p or not p.x then return {} end
	local byCell = cells(instance, side)
	local out, seen = {}, {}
	for i = 2, p.n do
		local sp = spans(byCell, p.x[i - 1], p.y[i - 1], p.x[i], p.y[i]) or EMPTY
		table.sort(sp, function(a, b) return a[1] < b[1] end)
		for _, s in ipairs(sp) do
			if not seen[s[3]] then
				seen[s[3]] = true
				out[#out + 1] = s[3]
			end
		end
	end
	return out
end

if ns.Graph and ns.Graph.SetTowns then ns.Graph.SetTowns(Towns.Cost) end
