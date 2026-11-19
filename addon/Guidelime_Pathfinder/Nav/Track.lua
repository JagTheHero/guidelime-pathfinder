local ADDON, ns = ...

-- Where the player's feet are. The game gives add-ons the player's x and y but no height, so the floor the player
-- stands on is inferred: Track keeps a belief over the floors they can be on (a few candidate heights, each with a
-- share of the belief) and weighs it by everything that tells floors apart:
--   the walk         each candidate is walked on its own layer of the walk grid as the player moves (Graph.Walk); one
--                    whose layer has no ground where the player goes loses its share by the yard
--   falls            the game says while the player is in the air (IsFalling): a candidate that drops off a ledge
--                    needs a fall of about that length; a long fall needs a candidate that dropped
--   indoors, water   the walk grid's layers are tagged (Graph.LayerTag) with what IsIndoors() and IsSwimming() say on
--                    them
--   known heights    where the player logged out (saved ground), where the hearthstone was set, a flight master's
--                    floor where a flight lands (Graph.Floors), an NPC being talked to (its spawn height from the
--                    database), either end of a lift
-- Track.Z() is the likeliest floor's height; Track.Sure() says whether it is known well enough to draw on (the dots
-- and the marker's placing hold back until it is). Where the floors cannot be told apart (a cave of several levels
-- over each other), the player says which: Track.Candidates() lists them, Track.Choose(i) picks one (/gpath floor).
-- The message WW_FLOOR_CHANGED(sure, candidates) goes out whenever the floor becomes sure or stops being so. ns.Nav's tick calls Track.Update; the ground along the route
-- ahead is walked from there for the ground dots (Track.SampleGround).
-- Which signals are confirmed on WoW: Forever and which are assumed is listed in docs/NAV_INGAME_CHECKS.md; the
-- assumed ones test themselves against the walk while the floor is sure and switch off when they disagree.

local Track = {}
ns.Track = Track

local sqrt, abs, max, min, exp, floor = math.sqrt, math.abs, math.max, math.min, math.exp, math.floor

local SURE = 0.9          -- the likeliest floor's share from which the floor counts as known
local GUESS, RIVAL = 0.8, 0.03 -- the most the likeliest floor gets from where the path nodes are alone while there
                               -- is another floor here at all, however unlikely, and the least each other floor
                               -- keeps: a guess is never sure, until the walk, the game's flags or a known height
                               -- tell the floors apart (a rarely walked floor is still walked)
local EVIDENCE = 0.3      -- see Track.Sure
local MAX_FLOORS = 6      -- candidates kept
local FORGET = 1e-4       -- share under which a candidate is dropped
local MERGE = 1.5         -- yards: candidates this close are one
local TELEPORT = 40       -- yards moved between two updates that are no walk
local LOST_RATE = 0.7     -- per yard walked where the candidate's layer has no ground (nor any under it)
local FLOAT_RATE = 0.35   -- per yard a candidate keeps its height over nothing (a jump across, something not in the grid)
local STEEP_RATE = 0.7    -- per yard climbed on ground too steep to walk
local OFF_GROUND = 3      -- yards without ground after which the floor is not sure, and looked for again
local LOOK_EVERY = 2      -- yards between such looks
local NEAR = 6            -- yards: looking again, floors count less by e for every NEAR yards off the lost height
local FALL_MIN = 2        -- yards: a candidate dropping more than this is a fall the game must have seen
local STAY = 0.25         -- share of a dropping candidate that stays up instead (a jump across the gap, a plank)
local FALL_WAIT, FALL_BEFORE = 0.6, 1 -- seconds after a drop by which the game must have said falling; before it
local GRAVITY, JUMP, TERMINAL_T = 19.29, 7.96, 3.1 -- yards/s2, a jump's speed up, seconds to the terminal 60 yd/s
local FALL_JUMP, FALL_MISS = 0.3, 0.05 -- a fall that fits a candidate only as a jump; not at all
local LONG_FALL = 1.0     -- seconds in the air that no jump on level ground lasts
local TICK = 0.1          -- seconds between updates (ns.Nav's tick): a fall is seen about that much shorter
local SENSE_EVERY = 3     -- yards between looks at the indoor and swimming flags
local SWIM_MISS, IN_MISS, OUT_MISS = 0.2, 0.15, 0.5 -- a floor whose tag is not what the game says
local DOUBT = 3           -- such looks in a row against the only floor before all floors are looked at again
local LIFT_R, LIFT_Z, LIFT_SHARE = 8, 5, 0.5 -- yards around a lift (its two landings and the way between them, where
                                              -- its car is); a floor that near a landing's height is that end
local GAP = 10            -- yards moved between two updates (the position was hidden for a while) that are no walk
                          -- to follow step by step: the floors there again, the nearer the last height the likelier
local SAVED, NPC = 3000, 3000 -- how much a saved height or a talked-to NPC's counts for the floors near it
local SAVED_NEAR, BIND_NEAR, NPC_NEAR, NPC_TOL = 3, 6, 12, 5
local SELF_MIN, SELF_MISS = 40, 0.25 -- looks before a signal is judged; share of them wrong that switches it off
-- Floors no player gets to on foot (Graph.Floors' cut: no path node of a reachable piece near on them): a roof, a
-- ledge, a piece cut off from the world; "sealed" ones lie under a floor that is not (the ground 35 yd under
-- Stormwind's streets). Such floors keep their own small prior (no RIVAL share), together they get at most CUT_MAX
-- of the belief while a floor that is not cut still has ground under the player (only the walk, the other floors'
-- ground ending, can make one the likeliest), a height saved or bound on a sealed one is not restored, and a sealed
-- one with at most SEALED_IGNORE of the belief does not keep another floor from being sure. (0.8.0's first run in
-- Stormwind: the street, tagged indoor, lost to the ground under it by the game's outdoors flag look after look, and
-- the tracking was sure of the sealed ground.)
local CUT_MAX, SEALED_IGNORE = 0.25, 0.05
local NO_WAY = 0.3 -- a floor from which no route goes where one goes from another floor here (Track.NoWay)

-- Which of the assumed signals are used: IsIndoors() against indoor layers, IsSwimming() against water layers,
-- IsFalling() against drops (indoor: the game says indoors on a layer that is not; outdoor: the other way round).
-- (Benchmarks switch them; the self-test switches one off for good when it is wrong.)
Track.use = { indoor = true, outdoor = true, swim = true, fall = true, city = true }

-- Where the game says outdoors inside (probe data: IsIndoors() is false in Ironforge's halls, which the map data has
-- as indoor; and on Stormwind's streets, whose city model's groups are flagged interior: the self-test of 0.8.0 in the
-- Trade District, IsIndoors() false on a street the data tags indoor): { instance, x0, x1, y0, y1 }. More are learned
-- (GuidelimePathfinderDB.navSense.lies, by 64-yard cell).
local OUTDOOR_INSIDE = { { 0, -1504, -714, -5097, -4569 }, { 0, 250, 1180, -9130, -8300 } }
-- A city inside a mountain has a map of its own, which the game gives as the player's (C_Map.GetBestMapForUnit) only
-- inside it: there the player is on a layer of the city (the map data's indoor layers), not on the mountainside over
-- it; and with another map within the city's bounds, the other way round. { map, instance, x0, x1, y0, y1 }.
-- Ironforge: a probe in the Military Ward says map 1455 (confirmed); that the mountainside says another is assumed.
local CITIES = { { 1455, 0, -1504, -714, -5097, -4569 } }
local CITY_MISS, CITY_OUT = 0.1, 0.3 -- a layer outside the city with the city's map; a layer of the city without

-- the candidates: z, w (share), x, y (where it was last walked to), float (yards its height has been kept over no
-- ground, false on ground), lost (yards walked without ground), drop (yards it has dropped that the game has not
-- confirmed as a fall yet, else false), dropT (when), cut (false, "cut" or "sealed": Graph.Floors' where it was
-- seeded)
local floors, nF = {}, 0
local at = {}         -- instance, x, y of the last update
local best, conf      -- the likeliest candidate and its share
local source          -- what the belief comes from: "prior", "saved", "hearth", "walked", "flags", "fall", "npc",
                      -- "known", "route", "chosen", "set" (Track.Source)
local mark            -- (below)
local epoch, lastZ = 0, nil -- counts the times the floor was picked anew (not walked to); its height at the last update
local EPOCH_JUMP = 6  -- yards between two updates' heights that are no walk
local savedLive = true -- the saved ground still counts (the player has not walked off it yet)
local nearLift = false
local air = { on = false, t0 = 0, t1 = -100, T = 0, done = false } -- the game's falling flag over time
local odo, lookAt, doubt, walked = 0, 0, 0, 0

local function dist(ax, ay, bx, by)
	local dx, dy = bx - ax, by - ay
	return sqrt(dx * dx + dy * dy)
end

local function clear()
	nF, best, conf = 0, nil, 0
end

local function add(z, w, x, y, float, cut)
	local k
	if nF < MAX_FLOORS then
		nF = nF + 1
		k = nF
	else -- in place of the least likely one, if this is likelier
		k = 1
		for i = 2, nF do
			if floors[i].w < floors[k].w then k = i end
		end
		if floors[k].w >= w then return end
	end
	local f = floors[k]
	if not f then
		f = {}
		floors[k] = f
	end
	f.z, f.w, f.p, f.x, f.y, f.float, f.lost, f.drop, f.dropT, f.cut = z, w, w, x, y, float or false, 0, false, 0, cut or false
	return f
end

local function remove(i)
	floors[i], floors[nF] = floors[nF], floors[i]
	nF = nF - 1
end

-- shares add up to 1; candidates at the same height become one, those with next to no share go; the likeliest
local function settle()
	local i = 1
	while i <= nF do
		local a, merged = floors[i], false
		for j = i + 1, nF do
			local b = floors[j]
			if abs(a.z - b.z) <= MERGE and not a.float == not b.float then
				-- one candidate: the likelier one's state, both shares
				if b.w > a.w then
					b.w, b.p = a.w + b.w, a.p + b.p
					remove(i)
				else
					a.w, a.p = a.w + b.w, a.p + b.p
					remove(j)
				end
				merged = true
				break
			end
		end
		if not merged then i = i + 1 end
	end
	local sum = 0
	for k = 1, nF do sum = sum + floors[k].w end
	best = nil
	local cutSum, open = 0, false
	for k = 1, nF do
		local f = floors[k]
		f.w = sum > 0 and f.w / sum or 1 / nF
		if f.cut then cutSum = cutSum + f.w elseif not f.float and f.lost <= OFF_GROUND then open = true end
	end
	if open and cutSum > CUT_MAX then -- floors no one walks to: at most CUT_MAX while another still has ground
		local a, b = CUT_MAX / cutSum, (1 - CUT_MAX) / max(1 - cutSum, 1e-12)
		for k = 1, nF do
			local f = floors[k]
			f.w = f.w * (f.cut and a or b)
		end
	end
	for k = nF, 1, -1 do
		if floors[k].w < FORGET and nF > 1 then
			remove(k)
		end
	end
	for k = 1, nF do
		if not best or floors[k].w > best.w then best = floors[k] end
	end
	conf = best and best.w or 0
end

-- How well a time T in the air fits a drop of D yards: 1 when it is the fall from walking off (D = g T2 / 2), less
-- when only a jump off explains it (a jump goes up first: anything down to g T2 / 2 - JUMP x T), little otherwise.
local function fallFit(D, T)
	local dw = T <= TERMINAL_T and 0.5 * GRAVITY * T * T or 0.5 * GRAVITY * TERMINAL_T * TERMINAL_T + GRAVITY * TERMINAL_T * (T - TERMINAL_T)
	local tol = 1.5 + 3 * T
	if abs(D - dw) <= tol then return 1 end
	if D <= dw and D >= max(0, dw - JUMP * T) - tol then return FALL_JUMP end
	return FALL_MISS
end

-- the game's indoor flag cannot be trusted here: it says outdoors inside
local function liesAt(instance, x, y)
	for _, b in ipairs(OUTDOOR_INSIDE) do
		if b[1] == instance and x >= b[2] and x <= b[3] and y >= b[4] and y <= b[5] then return true end
	end
	local sense = ns.db and ns.db.navSense
	local lies = sense and sense.lies
	return lies and lies[instance * 1048576 + floor((x + 17100) / 64) + floor((y + 17100) / 64) * 1024] or false
end

-- A signal's self-test: while the floor is sure, count the looks where the signal agrees with the floor's tag and
-- where it does not; a signal wrong too often is switched off (kept in GuidelimePathfinderDB.navSense, /gpath probe shows it).
local function selfTest(kind, agrees)
	local db = ns.db
	if not db then return end
	local sense = db.navSense
	if not sense or sense.version ~= ns.VERSION then
		sense = { version = ns.VERSION, ok = {}, miss = {}, off = {}, lies = sense and sense.lies }
		db.navSense = sense
	end
	local t = agrees and sense.ok or sense.miss
	t[kind] = (t[kind] or 0) + 1
	local ok, miss = sense.ok[kind] or 0, sense.miss[kind] or 0
	if ok + miss >= SELF_MIN and miss > SELF_MISS * (ok + miss) and not sense.off[kind] then
		sense.off[kind] = true
		ns.Print(format("floor tracking: the game's %s signal does not match the map data here (%d of %d looks); it is off now.", kind, miss, ok + miss))
	end
end

local function using(kind)
	if not Track.use[kind] then return false end
	local sense = ns.db and ns.db.navSense
	return not (sense and sense.version == ns.VERSION and sense.off[kind])
end

-- Weighs the candidates by the game's indoor and swimming flags against their layers' tags. With one candidate
-- only, flags that keep saying otherwise make every floor here a candidate again.
local function sense(instance, px, py)
	if not (IsIndoors and IsSwimming) then return end
	local G = ns.Graph
	local indoors, swimming = IsIndoors(), IsSwimming()
	if (indoors ~= nil and not ns.Plain(indoors)) or (swimming ~= nil and not ns.Plain(swimming)) then return end -- hidden in combat
	indoors, swimming = indoors and true or false, swimming and true or false
	local useIn, useSwim = using("indoor"), using("swim")
	local useOut = useIn and using("outdoor") and not liesAt(instance, px, py)
	local inCity -- true or false within a city's bounds, by the map the game gives
	if using("city") and C_Map and C_Map.GetBestMapForUnit then
		for _, c in ipairs(CITIES) do
			if c[2] == instance and px >= c[3] and px <= c[4] and py >= c[5] and py <= c[6] then
				local map = C_Map.GetBestMapForUnit("player")
				if ns.Plain(map) then inCity = map == c[1] end
			end
		end
	end
	-- the floor is sure from the walk: the signals are tested against it (not against a floor no one walks to: a
	-- signal that put the player there would only confirm itself)
	local testing = conf >= 0.98 and walked > 30 and best and not best.cut
	local against = false
	for i = 1, nF do
		local f = floors[i]
		if not f.float then
			local tin, twater = G.LayerTag(instance, px, py, f.z)
			if tin ~= nil then
				local factor = 1
				if useSwim and swimming ~= twater then factor = factor * SWIM_MISS end
				if not swimming and not twater then
					if indoors and not tin then
						if useIn then factor = factor * IN_MISS end
					elseif tin and not indoors then
						if useOut then factor = factor * OUT_MISS end
					end
				end
				if inCity ~= nil and not twater and inCity ~= tin then factor = factor * (inCity and CITY_MISS or CITY_OUT) end
				if f == best then
					if testing and inCity ~= nil and not twater then selfTest("city", inCity == tin) end
					against = factor < 1
					if testing then
						selfTest("swim", swimming == twater)
						if not swimming and not twater then
							if indoors then selfTest("indoor", tin) elseif not liesAt(instance, px, py) then selfTest("outdoor", not tin) end
							if tin and not indoors then -- the game says outdoors inside here: remembered
								local s = ns.db and ns.db.navSense
								if s then
									s.lies = s.lies or {}
									s.lies[instance * 1048576 + floor((px + 17100) / 64) + floor((py + 17100) / 64) * 1024] = true
								end
							end
						end
					end
				end
				f.w = f.w * factor
			end
		end
	end
	doubt = against and doubt + 1 or 0
end

local zs, ps, cuts = {}, {}, {}
-- Candidates anew: every floor the walk grid has at (px, py), by how likely each is with nothing else known
-- (Graph.Floors) and what the game's flags say. With nearZ (the height the ground was lost at) nearer floors count
-- more; with fromZ and T (a fall of T seconds from height fromZ), floors that far down. False where the walk grid has
-- no ground.
local function seed(instance, px, py, nearZ, fromZ, T)
	local n, known = ns.Graph.Floors(instance, px, py, zs, ps, cuts)
	if n == 0 then return false end
	if n == 1 and nF == 1 and abs(zs[1] - floors[1].z) <= OFF_GROUND and not floors[1].float then -- nothing else it can be
		local f = floors[1]
		doubt, f.lost, f.z, f.x, f.y = 0, 0, zs[1], px, py
		return true
	end
	clear()
	for i = 1, n do add(zs[i], ps[i], px, py, nil, cuts[i]) end
	settle()
	if nF > 1 and not known then -- a guess, until the game's flags, the walk or a known height tell
		local c = min(conf, GUESS)
		for i = 1, nF do
			local f = floors[i]
			-- (a floor no one walks to keeps its own small share: the RIVAL share is for floors walked rarely)
			f.w = f == best and c or f.cut and f.w or max(RIVAL, f.w * (1 - c) / max(1 - conf, 1e-9))
		end
	end
	for i = 1, nF do floors[i].p = floors[i].w end -- (from here on, what changes a share is evidence)
	if nearZ or fromZ then -- what tells already: how near the height before, how the fall fits
		for i = 1, nF do
			local f = floors[i]
			if nearZ then f.w = f.w * exp(-abs(f.z - nearZ) / NEAR) end
			if fromZ then f.w = f.w * fallFit(fromZ - f.z, T) end
		end
	end
	settle()
	doubt, walked = 0, 0
	sense(instance, px, py)
	doubt = 0
	settle()
	return true
end

-- The player is known to be within tol yards of height z (a saved height, an NPC being talked to): floors off it
-- count `strength` times less; with none near it, the walk grid's ground there (or the height itself) joins them.
local function observe(z, tol, strength)
	if not at.x then return end
	local near = false
	for i = 1, nF do
		local f = floors[i]
		if abs(f.z - z) <= tol then
			near, f.cut = true, false -- (a floor the player is known to be on is walked to, whatever the path data says)
		else
			f.w = f.w / strength
		end
	end
	if not near then
		local g = ns.Graph.GroundZ(at.instance, at.x, at.y, z, 0)
		add(g and abs(g - z) <= tol and g or z, 1, at.x, at.y, (not g or abs(g - z) > tol) and 0 or nil)
	end
	settle()
end
-- (another part knows the height: an NPC's, a lift's end)
function Track.Observe(z, tol, strength)
	local b0, s0 = best, Track.Sure()
	observe(z, tol, strength)
	mark("known", b0, s0)
end

-- From scratch at (px, py): the floors there, the one the player logged out on, the one the hearthstone was set on.
local function start(instance, px, py)
	clear()
	at.instance, at.x, at.y = instance, px, py
	if not seed(instance, px, py) then
		-- no walk grid ground here (a boat, a roof): the height of the path nodes around, kept until ground shows
		local z = ns.Graph.LikelyZ(instance, px, py)
		if z then
			add(z, 1, px, py, 0)
			settle()
		end
	end
	source = "prior"
	-- a height known from before, unless it is on a sealed floor (no player walks there: the tracking was wrong then)
	local function sealed(z)
		for i = 1, nF do
			if floors[i].cut == "sealed" and abs(floors[i].z - z) <= 3 then return true end
		end
		return false
	end
	local db = ns.db
	local saved = db and db.ground
	-- (an update may track heights better: its saved ground starts afresh)
	if saved and savedLive and saved[5] == ns.VERSION and saved[1] == instance and dist(px, py, saved[2], saved[3]) < SAVED_NEAR and not sealed(saved[4]) then
		observe(saved[4], 3, SAVED)
		source = "saved"
	end
	local bind = ns.chardb and ns.chardb.bind
	if bind and bind[1] == instance and dist(px, py, bind[2], bind[3]) < BIND_NEAR and not sealed(bind[4]) then
		observe(bind[4], 3, SAVED)
		source = "hearth"
	end
	lookAt = 0
end

-- Graph.Floors' cut for the floor at height z at (px, py) (false where there is none such)
local czs, cps, ccuts = {}, {}, {}
local function cutAt(instance, px, py, z)
	local n = ns.Graph.Floors(instance, px, py, czs, cps, ccuts)
	local k
	for i = 1, n do
		if abs(czs[i] - z) <= OFF_GROUND and (not k or abs(czs[i] - z) < abs(czs[k] - z)) then k = i end
	end
	return k and ccuts[k] or false
end

-- one candidate's walk to (px, py), d yards on
local function walk(f, instance, px, py, d, now)
	local G = ns.Graph
	local z0 = f.z
	if f.float then
		local g = G.GroundZ(instance, px, py, z0, 0)
		if g then
			f.z, f.float = g, false
		else
			f.float = f.float + d
			if not nearLift then f.w = f.w * exp(-FLOAT_RATE * d) end
		end
	else
		local z, fell, lost, steep = G.Walk(instance, f.x, f.y, z0, px, py)
		if lost then
			f.lost = f.lost + d
			f.w = f.w * exp(-LOST_RATE * d)
		else
			f.lost = 0
			if fell and z0 - z > FALL_MIN then
				-- off a ledge: or (less likely) across the gap, or on something the grid does not have
				add(z0, f.w * STAY, px, py, 0, f.cut)
				f.w = f.w * (1 - STAY)
				f.drop, f.dropT = (f.drop or 0) + z0 - z, f.drop and f.dropT or now
				f.cut = cutAt(instance, px, py, z) -- (down onto another floor: a sealed one too, the ground under a city)
			end
			if steep and z > z0 then f.w = f.w * exp(-STEEP_RATE * (z - z0)) end
			f.z = z
		end
	end
	f.x, f.y = px, py
end

-- yards from (px, py) to the line from (ax, ay) to (bx, by)
local function segDist(px, py, ax, ay, bx, by)
	local dx, dy = bx - ax, by - ay
	local l2 = dx * dx + dy * dy
	local t = l2 > 0 and max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / l2)) or 0
	return dist(px, py, ax + dx * t, ay + dy * t)
end

-- A lift: a player who comes onto one may be carried to its other end without moving, so both ends' heights are
-- candidates from then on (the walk off it tells which). The data has a lift's two landings; its car is between.
local liftsOf = {}
local function lifts(instance, px, py)
	local list = liftsOf[instance]
	if not list then
		list = ns.Graph.Lifts(instance)
		liftsOf[instance] = list
	end
	local was = nearLift
	nearLift = false
	for i = 1, #list do
		local l = list[i]
		if abs(l[1] - px) < 80 and abs(l[2] - py) < 80 and segDist(px, py, l[1], l[2], l[4], l[5]) < LIFT_R then
			nearLift = true
			if not was then
				for e = 3, 6, 3 do
					local has = false
					for k = 1, nF do has = has or abs(floors[k].z - l[e]) <= LIFT_Z end
					if not has then add(l[e], LIFT_SHARE, px, py, 0) end
				end
			end
		end
	end
end

-- The game's falling flag over time, and what it says about the candidates: when a fall ends, each is weighed by how
-- its drop fits the time in the air; a candidate that dropped without the game ever saying falling is unlikely; a
-- long fall no candidate dropped for means the floor is not what it was taken for.
local function falls(now, instance, px, py)
	local falling = IsFalling and IsFalling()
	if falling ~= nil and not ns.Plain(falling) then -- hidden in combat: no telling a fall's length now
		air.on, air.done = false, false
		for i = 1, nF do floors[i].drop, floors[i].dropT = false, 0 end
		return
	end
	if falling then
		if not air.on then air.on, air.t0 = true, now end
		air.t1 = now
	elseif air.on then
		air.on, air.done, air.T = false, true, air.t1 - air.t0 + TICK
	end
	if not using("fall") then
		air.done = false
		return
	end
	if air.done then
		air.done = false
		if nF == 0 then return end
		local T, fits = air.T, false
		local from = best.z + (best.drop or 0)
		local b0, s0 = best, Track.Sure()
		for i = 1, nF do
			local f = floors[i]
			local fit = fallFit(f.drop or 0, T)
			fits = fits or fit > FALL_MISS
			f.w = f.w * fit
			f.drop, f.dropT = false, 0
		end
		settle()
		if T > LONG_FALL and not fits then seed(instance, px, py, nil, from, T) end
		mark("fall", b0, s0)
	elseif not air.on then
		local changed = false
		for i = 1, nF do
			local f = floors[i]
			if f.drop and now - f.dropT > FALL_WAIT then
				if air.t1 < f.dropT - FALL_BEFORE then
					f.w = f.w * FALL_MISS
					changed = true
				end
				f.drop, f.dropT = false, 0
			end
		end
		if changed then settle() end
	end
end

-- The tracked ground height under the player: the likeliest floor's; nil when unknown (no walk grid here, nothing
-- tracked yet).
function Track.Z()
	return best and best.z
end

-- Whether the floor is known well enough to draw on: one candidate has nearly all of the belief, is on ground the
-- walk grid has, the player is not on a lift, and something seen (the walk, the game's flags, a fall, a known height,
-- the player's own word) speaks against every other floor there is here.
function Track.Sure()
	if not (best ~= nil and conf >= SURE and not best.float and best.lost <= OFF_GROUND and not nearLift) then return false end
	-- and every other floor still a candidate has lost against it by what was seen, not by being unlikely to begin
	-- with: its share has gone down to EVIDENCE of what it was, measured against the likeliest one's
	-- (a sealed floor with next to no share is ruled out by being sealed: no one walks there)
	for i = 1, nF do
		local f = floors[i]
		if f ~= best and not (f.cut == "sealed" and not best.cut and f.w <= SEALED_IGNORE) and f.w * best.p > EVIDENCE * f.p * best.w then return false end
	end
	return true
end

-- What the belief comes from: "prior" (where the path nodes are), "saved" (the height at logout), "hearth" (where
-- the hearthstone was set), "walked" (the walk: other floors' ground ended), "flags" (the game's indoor, swimming,
-- map flags), "fall", "npc" (an NPC talked to), "known" (Track.Observe), "route" (no route went from the floor
-- that was likeliest), "chosen" (the player's word), "set"; nil with nothing tracked. (The last of these that
-- changed the likeliest floor or made it sure.)
function Track.Source()
	return best and source
end

-- what changed the likeliest floor, or made it sure, is the belief's source now
mark = function(kind, before, wasSure)
	if best and (best ~= before or (not wasSure and Track.Sure())) then source = kind end
end

-- The likeliest floor's share of the belief, 0..1 (0 with nothing tracked).
function Track.Confidence()
	return conf or 0
end

-- Whether the player is within tol yards of height z whichever floor they are on: every candidate with a share
-- worth counting is.
function Track.Within(z, tol)
	for i = 1, nF do
		if floors[i].w >= 0.1 and abs(floors[i].z - z) > tol then return false end
	end
	return nF > 0
end

-- Counts the times the floor was picked anew rather than walked to (a start, a teleport, another candidate winning):
-- a route planned before is from another floor.
function Track.Epoch()
	return epoch
end

-- The candidates, likeliest first, as { z, share, floating, cut } each (for /gpath status and probes; cut: false,
-- "cut" or "sealed", see CUT_MAX).
function Track.Floors()
	local out = {}
	for i = 1, nF do out[i] = { floors[i].z, floors[i].w, floors[i].float ~= false, floors[i].cut } end
	table.sort(out, function(a, b) return a[2] > b[2] end)
	return out
end

-- The floors the player can be on here, highest first: { z = height, share = of the belief, name = "upper" |
-- "middle" | "lower" (by height among them; "this floor" when it is the only one), current = true for the one tracked
-- (Track.Z), indoor, water = the layer's tags, floating = true for a height with no ground known under it }.
function Track.Candidates()
	local out = {}
	for i = 1, nF do
		local f = floors[i]
		local tin, twater
		if at.x and not f.float then tin, twater = ns.Graph.LayerTag(at.instance, at.x, at.y, f.z) end
		out[i] = { z = f.z, share = f.w, current = f == best, indoor = tin or false, water = twater or false, floating = f.float ~= false, cut = f.cut }
	end
	table.sort(out, function(a, b) return a.z > b.z end)
	local mid = 0
	for i, c in ipairs(out) do
		if #out == 1 then
			c.name = "this floor"
		elseif i == 1 then
			c.name = "upper"
		elseif i == #out then
			c.name = "lower"
		else
			mid = mid + 1
			c.name = #out == 3 and "middle" or "middle " .. mid
		end
	end
	return out
end

-- says so when the floor has become sure, or is no longer
local wasSure
local function announce()
	local sure = Track.Sure()
	if sure ~= wasSure then
		wasSure = sure
		ns.Fire("WW_FLOOR_CHANGED", sure, Track.Candidates())
	end
end

-- The player says which floor they are on: the i-th of Track.Candidates() (highest first). It is kept until the walk
-- or the game's flags say otherwise (its ground ends, a fall). Returns the candidate, or nil for no such one.
local CHOSEN_REST = 0.002
function Track.Choose(i)
	local c = Track.Candidates()[i]
	if not c then return end
	for k = 1, nF do -- (the others stay candidates, with next to nothing: the walk and the flags go on weighing them)
		local f = floors[k]
		-- (by its own prior: a floor unlikely to begin with, a cut one, is still ruled out by the player's word)
		f.w = f.z == c.z and 1 or CHOSEN_REST * max(f.p, 0.1)
		if f.z == c.z then f.cut = false end -- (the player's word: it is walked to after all)
	end
	doubt = 0
	settle()
	source = "chosen"
	local z = best and best.z
	if z and lastZ and abs(z - lastZ) > EPOCH_JUMP then epoch = epoch + 1 end
	lastZ = z
	wasSure = nil -- (said again even when it was sure before: it is another floor now)
	announce()
	return c
end

-- The next floor down from the tracked one (from the lowest, the highest again): what /gpath floor and the key do.
function Track.Cycle()
	local list = Track.Candidates()
	if #list < 2 then return end
	for i, c in ipairs(list) do
		if c.current then return Track.Choose(i % #list + 1) end
	end
	return Track.Choose(1)
end

-- The feet are known to be at height z at (x, y) on instance (a test, or a place a ride ends at).
function Track.Set(instance, x, y, z)
	clear()
	at.instance, at.x, at.y = instance, x, y
	add(z, 1, x, y)
	nearLift, doubt, walked, lookAt = false, 0, 0, 0
	settle()
	source = "set"
end

-- No route goes from the floor at height z here while one goes from another floor (Nav, planning from the player's
-- spot): the player is less likely on it (NO_WAY times; the guide and the town services lead where players go).
function Track.NoWay(z)
	if nF < 2 or not z then return end
	local hit, b0, s0 = false, best, Track.Sure()
	for i = 1, nF do
		local f = floors[i]
		if abs(f.z - z) <= MERGE then
			f.w = f.w * NO_WAY
			hit = true
		end
	end
	if not hit then return end
	settle()
	mark("route", b0, s0)
	local nz = best and best.z
	if nz and lastZ and abs(nz - lastZ) > EPOCH_JUMP then epoch = epoch + 1 end
	lastZ = nz
	announce()
end

-- Forget the tracked height: the next update starts from scratch (the floors there, the saved ground).
function Track.Reset()
	clear()
	at.x, at.y, at.instance = nil, nil, nil
	nearLift, lastZ, savedLive = false, nil, true
	air.on, air.done = false, false
end

-- Follows the player to (px, py): walks every candidate floor there on its own layer, weighs them by what the walk
-- and the game's flags say, and starts from scratch after a teleport (or with nothing tracked). Returns the likeliest
-- floor's height (nil without ground data here).
function Track.Update(px, py, instance)
	if not ns.Graph.HasGround(instance) then
		Track.Reset()
		return nil
	end
	local now = GetTime()
	local moved = at.x and at.instance == instance and dist(px, py, at.x, at.y)
	if nF == 0 and moved and moved < LOOK_EVERY then return nil end -- nothing here a moment ago: not every update
	if nF == 0 or not moved or moved > TELEPORT then
		start(instance, px, py)
	elseif moved > GAP then
		lifts(instance, px, py)
		if seed(instance, px, py, best.z) then source = "prior" else start(instance, px, py) end
	elseif moved > 0 then
		local b0, s0 = best, Track.Sure()
		for i = 1, nF do walk(floors[i], instance, px, py, moved, now) end -- (candidates added on the way are at (px, py))
		lifts(instance, px, py)
		odo, walked = odo + moved, walked + moved
		if odo >= SENSE_EVERY then
			odo = 0
			settle()
			mark("walked", b0, s0)
			b0, s0 = best, Track.Sure()
			sense(instance, px, py)
			settle()
			mark("flags", b0, s0)
		else
			settle()
			mark("walked", b0, s0)
		end
		-- no ground where the likeliest floor went, or the flags keep saying it is another: every floor here again
		if (best.lost > OFF_GROUND or (best.float and best.float > OFF_GROUND and not nearLift) or doubt >= DOUBT) and walked >= lookAt then
			local why = doubt < DOUBT and "walked" or "flags"
			b0, s0 = best, Track.Sure()
			lookAt = seed(instance, px, py, why == "walked" and best.z or nil) and 0 or walked + LOOK_EVERY
			mark(why, b0, s0)
		end
		if savedLive and walked > SAVED_NEAR then
			savedLive = false
			if ns.db then ns.db.ground = nil end
		end
	end
	at.instance, at.x, at.y = instance, px, py
	falls(now, instance, px, py)
	local z = best and best.z
	if z and (not lastZ or abs(z - lastZ) > EPOCH_JUMP) then epoch = epoch + 1 end
	lastZ = z
	announce()
	return z
end

-- An NPC the player is talking to stands within reach: its spawn's height (the database's, where it has one) is the
-- player's floor.
local function npcHeight()
	local guid = UnitGUID and UnitGUID("npc")
	local DB = ns.DB
	if not ns.Plain(guid) or not at.x or nF == 0 or not (DB and DB.Spots) then return end
	local kind, _, _, _, _, id = strsplit("-", guid)
	id = tonumber(id)
	if not id or kind ~= "Creature" then return end
	local ok, spots = pcall(DB.Spots, "npc", id)
	if not ok or type(spots) ~= "table" then return end
	local z
	for _, s in ipairs(spots) do
		local si, sx, sy, sz = s[1] or s.instance, s[2] or s.x, s[3] or s.y, s[4] or s.z
		if si == at.instance and sx and sz and dist(at.x, at.y, sx, sy) < NPC_NEAR then
			if z and abs(z - sz) > NPC_TOL then return end -- it stands on two floors here: no telling which
			z = z or sz
		end
	end
	if z then
		local b0, s0 = best, Track.Sure()
		observe(z, NPC_TOL, NPC)
		mark("npc", b0, s0)
		announce()
	end
end
-- (an event this client does not have must not stop the file loading)
for _, event in ipairs({ "GOSSIP_SHOW", "MERCHANT_SHOW", "QUEST_DETAIL", "QUEST_GREETING", "QUEST_PROGRESS", "QUEST_COMPLETE",
	"TRAINER_SHOW", "BANKFRAME_OPENED", "TAXIMAP_OPENED", "PET_STABLE_SHOW", "AUCTION_HOUSE_SHOW" }) do
	pcall(ns.On, event, npcHeight)
end

-- a teleport that ends near where it began (an instance's door, a summon) is still no walk
pcall(ns.On, "PLAYER_ENTERING_WORLD", function() Track.Reset() end)

-- the hearthstone takes the player back to where they stood when they set it
pcall(ns.On, "HEARTHSTONE_BOUND", function()
	if ns.chardb and at.x and Track.Sure() then ns.chardb.bind = { at.instance, at.x, at.y, best.z } end
end)

-- also on /reload: the height to start from after it, if it is known
ns.On("PLAYER_LOGOUT", function()
	ns.db.ground = at.x and Track.Sure() and { at.instance, at.x, at.y, best.z, ns.VERSION } or nil
end)

-- Probes: what the floor tracking sees, for checking its assumptions in the game (docs/NAV_INGAME_CHECKS.md) --------
-- Saved in GuidelimePathfinderDB.floorProbes (written to disk on /reload or logout); no names, no chat.
local PROBE_FLAGS = { "IsIndoors", "IsOutdoors", "IsSwimming", "IsSubmerged", "IsFalling", "IsFlying", "IsMounted", "InCombatLockdown" }
local PROBE_TEXTS = { "GetZoneText", "GetSubZoneText", "GetMinimapZoneText", "GetRealZoneText" }
local PROBES_KEPT, WALK_ROWS = 40, 3000

-- a value as it can be saved: itself, or "secret" where the game hides it, "error" where asking fails, nil if the
-- function is not there
local function ask(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, v = pcall(fn, ...)
	if not ok then return "error" end
	if v ~= nil and not ns.Plain(v) then return "secret" end
	return v
end

-- Everything the tracker goes by at this moment.
function Track.Snapshot()
	local s = { t = GetTime(), version = ns.VERSION, instance = at.instance, x = at.x, y = at.y, sure = Track.Sure(), confidence = conf,
		nearLift = nearLift, walked = walked, floors = {}, flags = {}, texts = {} }
	for i, f in ipairs(Track.Floors()) do
		local tin, twater = false, false
		if at.x and not f[3] then tin, twater = ns.Graph.LayerTag(at.instance, at.x, at.y, f[1]) end
		s.floors[i] = { z = f[1], share = f[2], floating = f[3], indoor = tin, water = twater, cut = f[4] }
	end
	s.source = Track.Source()
	for _, name in ipairs(PROBE_FLAGS) do s.flags[name] = ask(_G[name]) end
	for _, name in ipairs(PROBE_TEXTS) do s.texts[name] = ask(_G[name]) end
	s.map = ask(C_Map and C_Map.GetBestMapForUnit, "player")
	s.taxi = ask(UnitOnTaxi, "player")
	s.unitPosition = { ask(UnitPosition, "player"), ask(function() return (select(2, UnitPosition("player"))) end), ask(function() return (select(3, UnitPosition("player"))) end) }
	s.speed = ask(GetUnitSpeed, "player")
	s.facing = ask(GetPlayerFacing)
	s.zoom = ask(GetCameraZoom)
	s.navDistance = ask(C_Navigation and C_Navigation.GetDistance)
	local m = ns.Marker and ns.Marker.at
	if m and ns.Marker.IsActive() then s.marker = { m[1], m[2], m[3], ns.Marker.partial } end
	local sense = ns.db and ns.db.navSense
	if sense then s.selfTest = { ok = sense.ok, miss = sense.miss, off = sense.off } end
	return s
end

local function keep(rec)
	local list = ns.db.floorProbes or {}
	ns.db.floorProbes = list
	list[#list + 1] = rec
	while #list > PROBES_KEPT do table.remove(list, 1) end
	return #list
end

-- /gpath probe floor [note]: saves a snapshot and says what the tracker thinks.
function Track.Probe(note)
	local s = Track.Snapshot()
	s.kind, s.note = "floor", note ~= "" and note or nil
	local n = keep(s)
	local parts = {}
	for _, f in ipairs(s.floors) do
		parts[#parts + 1] = format("%.1f yd %d%%%s%s%s", f.z, f.share * 100 + 0.5, f.indoor and " indoor" or "", f.water and " water" or "", f.floating and " (no ground)" or "")
	end
	ns.Print(format("floor probe %d: %s; floors: %s", n, s.sure and "sure" or "NOT sure", #parts > 0 and table.concat(parts, ", ") or "none"))
	ns.Print(format("  the game says: indoors %s, swimming %s, falling %s, map %s, subzone %s", tostring(s.flags.IsIndoors), tostring(s.flags.IsSwimming),
		tostring(s.flags.IsFalling), tostring(s.map), tostring(s.texts.GetSubZoneText)))
	ns.Print("  /reload writes it to disk.")
end

-- /gpath probe walk [seconds] [note]: records the position, the game's flags and the tracked floor ten times a second
-- (a jump, a walk off a ledge, a lift ride, a fight: what the flags really do).
local recorder = CreateFrame("Frame")
recorder:Hide()
local recording
recorder:SetScript("OnUpdate", function(_, elapsed)
	local r = recording
	if not r then recorder:Hide() return end
	r.since = r.since + elapsed
	if r.since < TICK then return end
	r.since = 0
	local now = GetTime()
	local rows = r.rec.rows
	if #rows < WALK_ROWS then
		local z = Track.Z()
		rows[#rows + 1] = { now - r.t0, ask(function() return (select(2, UnitPosition("player"))) end), ask(UnitPosition, "player"),
			ask(IsFalling), ask(IsSwimming), ask(IsIndoors), z and floor(z * 10 + 0.5) / 10 or false, floor(conf * 100 + 0.5), Track.Sure(),
			ask(C_Navigation and C_Navigation.GetDistance), ask(InCombatLockdown) }
	end
	if now - r.t0 >= r.seconds then
		recording = nil
		recorder:Hide()
		r.rec.finish = Track.Snapshot()
		ns.Print(format("walk probe %d saved (%d rows). /reload writes it to disk.", keep(r.rec), #rows))
	end
end)

function Track.Record(seconds, note)
	if recording then return ns.Print("a walk probe is already recording") end
	seconds = max(5, min(300, tonumber(seconds) or 30))
	recording = { t0 = GetTime(), since = 0, seconds = seconds,
		rec = { kind = "walk", note = note ~= "" and note or nil, columns = "t x y falling swimming indoors z confidence sure navDistance combat", start = Track.Snapshot(), rows = {} } }
	recorder:Show()
	ns.Print(format("recording for %d seconds: do the thing now (jump, walk off the ledge, ride the lift, fight)...", seconds))
end

local CORNER_SNAP = 3 -- yards from a corner's layer the walked height may be before it goes back on it
local UNSURE_HOLE = 2 -- yards over no known ground after which a dot's height is a guess
local UNSURE_STEEP = 3 -- yards over ground too steep to walk after which it is not the way (nor quite the ground)
local LOCAL_EVERY, LOCAL_MOVE = 0.5, 2 -- seconds, yards: how often a way around onto the route is looked for again

-- The player's own way onto the route (at Nav.JoinPoint): straight when that walks (the usual: on or near the route
-- line), else around what is in the way (Graph.LocalPath: a drop, a wall, the other side of a house). The route's
-- corners stay as they are (they were picked for their directions): the way only leads onto them. Returns its
-- corners (the last the join point), the route's ground height at the join point and the leg it is on.
local localLeg = {}
function Track.LocalLeg(p, instance, x0, y0, z0)
	local jx, jy, jz, js = ns.Nav.JoinPoint(p, x0, y0)
	local straight = { { jx, jy } }
	if not p.graph or not p.z or not z0 or not ns.Graph.HasGround(instance) then return straight, jz, js end
	local rz = ns.Graph.GroundZ(instance, jx, jy, jz, 0) or jz
	local c = localLeg
	if c.pathId == p.id and c.seg == js and dist(c.x0, c.y0, x0, y0) < LOCAL_MOVE and GetTime() - c.t < LOCAL_EVERY then
		if not c.corners then return straight, rz, js end -- no way around nearby
		local way = { unpack(c.corners) }
		way[#way] = straight[1] -- the join point has moved on with the player
		return way, rz, js
	end
	local z, fell, lost, steep = ns.Graph.Walk(instance, x0, y0, z0, jx, jy, nil, true)
	-- a straight walk onto the route's level (between corners the route's height is only near its ground, and
	-- another surface can be nearer it): the ground walked on is the route's ground there
	if not (fell or lost or steep or abs(z - jz) > CORNER_SNAP) then
		c.pathId = nil
		return straight, z, js
	end
	local way = ns.Graph.LocalPath(instance, x0, y0, z0, jx, jy, rz)
	c.pathId, c.seg, c.x0, c.y0, c.t, c.corners = p.id, js, x0, y0, GetTime(), way
	return way or straight, rz, js
end

-- Nav.SamplePath from the player at (x0, y0) onto the route (around what is in the way: Track.LocalLeg) and along
-- it, with the ground height under each point walked on the walk grid from the player's height z0 (Graph.Walk: up
-- stairs, along a bridge and not the river under it), back on each corner's own layer at the corner (a graph route's
-- corners are on its layers). Without ground data (or z0) the heights are the path's own. fn(x, y, z, along, lineZ,
-- unsure) as SamplePath's, lineZ the height on the straight line between corners, unsure where the walk has gone
-- more than UNSURE_HOLE yards over no known ground (the way off the graph to a target: the height kept from before
-- it, not the ground's) or UNSURE_STEEP yards over ground too steep to walk (a hillside a way off the route crosses).
function Track.SampleGround(p, instance, x0, y0, z0, spacing, maxDist, fn)
	local Nav = ns.Nav
	if not z0 or not ns.Graph.HasGround(instance) then
		local _, _, lineZ0 = Nav.PointOnSeg(p, p.seg, p.segT or 0)
		return Nav.SamplePath(p, spacing, maxDist, function(x, y, z, along) return fn(x, y, z, along, z) end, x0, y0, z0 or lineZ0)
	end
	if not p or not p.seg then return end
	local anchored = p.graph and p.z
	-- the dots' line: the player's own way onto the route, then the route's corners
	local xs, ys, zs = {}, {}, {}
	local way, rz, js = Track.LocalLeg(p, instance, x0, y0, z0)
	for k, c in ipairs(way) do
		xs[k], ys[k], zs[k] = c[1], c[2], k == #way and anchored and rz or false
	end
	for i = js + 1, p.n do
		xs[#xs + 1], ys[#ys + 1], zs[#xs + 1] = p.x[i], p.y[i], anchored and p.z[i] or false
	end
	local along, nextS, z, lineA = 0, spacing, z0, z0
	local ax, ay = x0, y0
	local done, hole, steep = false, 0, 0
	for i = 1, #xs do
		local bx, by = xs[i], ys[i]
		local L = dist(ax, ay, bx, by)
		local lineB = zs[i] or lineA
		local prevD, prevZ = 0, z
		z = ns.Graph.Walk(instance, ax, ay, z, bx, by, function(_, _, wz, d, overHole, onSteep)
			hole = overHole and hole + d - prevD or 0
			steep = onSteep and steep + d - prevD or 0
			while nextS <= along + d + 1e-6 do
				if nextS > maxDist then done = true return false end
				local u = (nextS - along - prevD) / max(d - prevD, 1e-6)
				local t = (nextS - along) / max(L, 1e-6)
				if fn(ax + (bx - ax) * t, ay + (by - ay) * t, prevZ + (wz - prevZ) * u, nextS, lineA + (lineB - lineA) * t,
						hole > UNSURE_HOLE or steep > UNSURE_STEEP) == false then
					done = true
					return false
				end
				nextS = nextS + spacing
			end
			prevD, prevZ = d, wz
		end, true)
		along = along + L
		if done or along >= maxDist then return end
		if zs[i] then -- after a way over no known ground, the corner's layer wherever it is
			local cz = ns.Graph.GroundZ(instance, bx, by, zs[i], 0)
			if cz and (abs(cz - z) <= CORNER_SNAP or hole > 0) then z = cz elseif hole > 0 then z = zs[i] end
			hole = 0
		end
		ax, ay, lineA = bx, by, lineB
	end
end
