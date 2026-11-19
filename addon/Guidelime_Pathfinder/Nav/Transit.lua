local ADDON, ns = ...

-- Transit: when the boats and zeppelins leave, for the trip planner (Graph.PlanTrip's rideWait) and the arrow.
--
-- Ported from Shortest Path Forever by Cillian Berragan (https://github.com/cjber/shortest-path-forever,
-- GPL-3.0-or-later): Transport/Model.lua (the timetable arithmetic), Transport/Timetable.lua (the sightings) and
-- Transport/Observer.lua (timing a loop from the player's own ride).
-- Portions Copyright (C) 2026 Cillian Berragan (Shortest Path Forever, GPL-3.0-or-later); adapted for Waywise,
-- 2026-11-14: our ride data and coordinates, one sighting per route kept six hours and tagged by realm (a 16-bit
-- checksum: never the realm's name), no sharing with other players.
--
-- Every boat runs a fixed loop (Nav/TransitData.lua: each stop's arrival and departure in ms into a loop of `period`
-- ms), but where in its loop it is depends on the server's uptime, which no API tells. So the loop is timed by
-- watching: riding it, the player's positions once a second are matched against the loop's track, and the phase most
-- samples agree on dates the loop (a sighting: epoch = server ms at phase 0). Untimed, a ride costs its average wait.
-- Lifts and the tram keep their average wait: a lift moves only up and down, and the game gives no height.

local Transit = {}
ns.Transit = Transit

local floor, ceil, max, min, sqrt, abs, huge = math.floor, math.ceil, math.max, math.min, math.sqrt, math.abs, math.huge
local format = string.format

local MAX_AGE = 6 * 3600   -- s: a sighting older than this is dropped (a server restart resets the loops)
local AGREE = 8000         -- ms: phase offsets this close are one boat
local NEAR = 40            -- yd: a position this close to a moving leg is on it
local MIN_SAMPLES, MIN_SPAN = 10, 30000 -- a fit needs this many agreeing samples over this many ms
local CLEAR_LEAD = 1.25    -- the winning route's support over the runner-up's
local RIDE_GAP = 30000     -- ms: no matching sample for this long ends a ride
local MIN_SPEED = 12       -- yd/s: boats cruise at 30, a running player makes 7
local FIT_EVERY = 10       -- samples between fits during a ride
local MAX_SAMPLES = 300    -- per route and ride
local QUIET = 600          -- s: a repeat of a sighting this recent is not said
local SAMPLE_EVERY = 1     -- s
local DOCK_NEAR = 120      -- yd: a ride's end this close to a route's stop is that stop
local BOARD = 10           -- s: from reaching the dock to being aboard (Graph's TAKE_RIDE is this and 5 to get off)

-- The routes, decoded once: { id, kind, period, stops = { { instance, x, y, arrive, depart } }, frames = { { arrive,
-- depart, instance, x, y, jump } } }
local routes = {}
local function decode()
	routes = {}
	for id, r in pairs(ns.TransitData and ns.TransitData.routes or {}) do
		local route = { id = id, kind = r.kind, period = r.period, stops = {}, frames = {} }
		for i = 1, #r.stops, 5 do
			local s = r.stops
			route.stops[#route.stops + 1] = { instance = s[i], x = s[i + 1], y = s[i + 2], arrive = s[i + 3], depart = s[i + 4] }
		end
		for i = 1, #r.frames, 6 do
			local f = r.frames
			route.frames[#route.frames + 1] = { f[i], f[i + 1], f[i + 2], f[i + 3], f[i + 4], f[i + 5] ~= 0 }
		end
		routes[id] = route
	end
end
decode()
Transit.Reload = decode -- (tests that swap ns.TransitData)
function Transit.Route(id) return routes[id] end

-- The model: pure arithmetic over a route (Shortest Path Forever's Model.lua) -----------------------------------
-- Times are server ms; phase = (now - epoch) % period.

-- "1:05" for ms
function Transit.Countdown(ms)
	local s = max(0, ceil(ms / 1000))
	return format("%d:%02d", floor(s / 60), s % 60)
end

-- The next visit of stop at phase: docked now (true, nil, departIn), or false, arriveIn, departIn of that visit.
function Transit.Visit(route, stop, phase)
	local period = route.period
	local stay = (stop.depart - stop.arrive) % period
	local since = (phase - stop.arrive) % period
	if since < stay then return true, nil, stay - since end
	local arriveIn = (stop.arrive - phase) % period
	return false, arriveIn, arriveIn + stay
end

-- ms from leaving stop `from` to arriving at stop `to` (the stops between included, across the loop's start)
function Transit.RideTime(route, from, to)
	return (to.arrive - from.depart) % route.period
end

-- Every phase at which the route passes within NEAR yards of (instance, x, y) while moving (a boat at its dock is
-- still for a minute: a stop's own point gives no phase).
function Transit.Phases(route, instance, x, y)
	local frames, phases = route.frames, {}
	for i = 1, #frames - 1 do
		local a, b = frames[i], frames[i + 1]
		if a[3] == instance and not a[6] then
			local dx, dy = b[4] - a[4], b[5] - a[5]
			local l2 = dx * dx + dy * dy
			local t = l2 > 0 and min(1, max(0, ((x - a[4]) * dx + (y - a[5]) * dy) / l2)) or 0
			local px, py = a[4] + t * dx - x, a[5] + t * dy - y
			if px * px + py * py <= NEAR * NEAR and t > 0 and t < 1 then
				phases[#phases + 1] = a[2] + t * (b[1] - a[2])
			end
		end
	end
	return phases
end

-- The epoch most samples of one ride agree on and how many agree (nil, support when too few do). samples: { { now =
-- ms, phases = { ... } } }. The agreeing samples must span MIN_SPAN: someone standing by the water drifts a second
-- per second against the loop and agrees only briefly, a rider for the whole crossing.
function Transit.FitEpoch(route, samples)
	local period, offsets = route.period, {}
	for _, s in ipairs(samples) do
		for _, ph in ipairs(s.phases) do offsets[#offsets + 1] = { (s.now - ph) % period, s.now } end
	end
	local best, support = nil, 0
	for _, c in ipairs(offsets) do
		local n, sum, first, last = 0, 0, huge, -huge
		for _, o in ipairs(offsets) do
			local d = (o[1] - c[1] + period / 2) % period - period / 2
			if abs(d) <= AGREE / 2 then
				n, sum = n + 1, sum + d
				first, last = min(first, o[2]), max(last, o[2])
			end
		end
		if n > support and last - first >= MIN_SPAN then best, support = (c[1] + sum / n) % period, n end
	end
	if support < MIN_SAMPLES then return nil, support end
	return best, support
end

-- The route a ride was on: the best supported fit, well ahead of every other (two boats can share a lane).
function Transit.RideRoute(fits)
	local best, runnerUp
	for id, f in pairs(fits) do
		if not best or f.support > fits[best].support then
			runnerUp = best and fits[best].support or runnerUp
			best = id
		elseif not runnerUp or f.support > runnerUp then
			runnerUp = f.support
		end
	end
	if best and (not runnerUp or fits[best].support >= CLEAR_LEAD * runnerUp) then return best end
end

-- The clock: server time in ms with the fraction GetTime gives (Shortest Path Forever's NowMs) ---------------------
local offset
function Transit.Now()
	local t = _G.GetTime and _G.GetTime() or 0
	if not _G.GetServerTime then return t * 1000 end
	local lead = _G.GetServerTime() - t
	if not offset or lead > offset or offset - lead > 2 then offset = lead end
	return (t + offset) * 1000
end

-- Sightings: { [route id] = { epoch = server ms at phase 0, seen = server s, realm = tag } } in GuidelimePathfinderDB.transit ----
local session = {}
local function store()
	local db = ns.db
	if not db then return session end
	db.transit = type(db.transit) == "table" and db.transit or {}
	return db.transit
end

-- A 16-bit checksum of the realm's name: sightings of another realm are not used, and no name is kept.
local tag
local function realmTag()
	if tag then return tag end
	local ok, name = pcall(function() return _G.GetRealmName and _G.GetRealmName() end)
	if not ok or type(name) ~= "string" or not ns.Plain(name) then return 0 end
	local h = 0
	for i = 1, #name do h = (h * 31 + name:byte(i)) % 65536 end
	tag = h
	return h
end
function Transit.ResetRealm() tag = nil end -- (tests)

local version = 0
-- goes up whenever a sighting changes a timing (Nav plans again)
function Transit.Version() return version end

-- The route's sighting, when there is one of this realm under MAX_AGE old.
function Transit.Anchor(id)
	local a = store()[id]
	if type(a) ~= "table" or not a.epoch or not a.seen or a.realm ~= realmTag() then return nil end
	local now = Transit.Now() / 1000
	if now - a.seen > MAX_AGE or a.seen > now + 60 then return nil end
	return a
end

-- Records a sighting (a newer one replaces the one held). Returns true when it changed the timetable.
function Transit.Sighted(id, epoch, seen)
	local s = store()
	local held = s[id]
	if type(held) == "table" and held.realm == realmTag() and held.seen and held.seen >= seen then return false end
	s[id] = { epoch = floor(epoch + 0.5), seen = floor(seen), realm = realmTag() }
	version = version + 1
	return true
end

-- Rides: our ride data (Graph's links: { kind, to name, x, y, z, to instance, x, y, z, ride s, wait s, ... }) against
-- the routes' stops -----------------------------------------------------------------------------------------------
local matched = setmetatable({}, { __mode = "k" })

local function near(stop, instance, x, y)
	return stop.instance == instance and (stop.x - x) ^ 2 + (stop.y - y) ^ 2 <= DOCK_NEAR * DOCK_NEAR
end

-- The routes a ride from instance takes: { { route, from = stop, to = stop }, ... } (two boats can serve one pair
-- of docks); {} for lifts, the tram and portals.
function Transit.ForRide(r, instance)
	local m = matched[r]
	if m then return m end
	m = {}
	if r[1] == "boat" or r[1] == "zeppelin" then
		for _, route in pairs(routes) do
			if route.kind == r[1] then
				local best
				for _, a in ipairs(route.stops) do
					if near(a, instance, r[3], r[4]) then
						for _, b in ipairs(route.stops) do
							if b ~= a and near(b, r[6], r[7], r[8]) then
								local t = Transit.RideTime(route, a, b)
								if not best or t < best.t then best = { route = route, from = a, to = b, t = t } end
							end
						end
					end
				end
				if best then m[#m + 1] = best end
			end
		end
	end
	matched[r] = m
	return m
end

-- When the ride leaves with the player aboard if he reaches its dock at server time at (ms): seconds from at to the
-- departure, seconds of the ride, and the route; nil when any route serving it is untimed (its average stands).
function Transit.Departure(r, instance, at)
	local list = Transit.ForRide(r, instance)
	if #list == 0 then return nil end
	local bestW, bestRide, bestM
	for _, m in ipairs(list) do
		local a = Transit.Anchor(m.route.id)
		if not a then return nil end
		local _, _, departIn = Transit.Visit(m.route, m.from, (at - a.epoch) % m.route.period)
		if not bestW or departIn < bestW then bestW, bestRide, bestM = departIn, Transit.RideTime(m.route, m.from, m.to), m end
	end
	return bestW / 1000, bestRide / 1000, bestM
end

-- For Graph.PlanTrip's opts.rideWait: reaching the ride t seconds from now, the wait for its departure after getting
-- aboard (BOARD seconds) and the ride's seconds; nil while untimed.
function Transit.RideWait(r, instance, t)
	return Transit.Departure(r, instance, Transit.Now() + ((t or 0) + BOARD) * 1000)
end

local KIND = { boat = "boat", zeppelin = "zeppelin", lift = "lift", tram = "tram" }
local function upper(s) return (s:gsub("^%l", string.upper)) end

-- What the arrow says of a ride's next departure: "Next boat in 1:20", "Boat docked, leaves in 0:40", or untimed
-- "average wait 2:55". nil for a portal.
function Transit.Caption(r, instance)
	local kind = KIND[r[1]]
	if not kind then return nil end
	local now = Transit.Now()
	local list = Transit.ForRide(r, instance)
	local soonest
	for _, m in ipairs(list) do
		local a = Transit.Anchor(m.route.id)
		if not a then soonest = nil break end
		local docked, arriveIn, departIn = Transit.Visit(m.route, m.from, (now - a.epoch) % m.route.period)
		if not soonest or departIn < soonest[3] then soonest = { docked, arriveIn, departIn } end
	end
	if not soonest then return format("average wait %s", Transit.Countdown((r[11] or 0) * 1000)) end
	if soonest[1] then return format("%s docked, leaves in %s", upper(kind), Transit.Countdown(soonest[3])) end
	return format("Next %s in %s", kind, Transit.Countdown(soonest[2]))
end

-- The observer: the player's own ride times its loop (Shortest Path Forever's Observer.lua) -----------------------
local ride   -- { samples = { [id] = { { now, phases } } }, count, last = ms of the latest matching sample, told }
local prev = {}
local lastSample = -huge

local function fits()
	local out = {}
	for id, samples in pairs(ride.samples) do
		local epoch, support = Transit.FitEpoch(routes[id], samples)
		if epoch then out[id] = { epoch = epoch, support = support } end
	end
	return out
end

local function record()
	local f = fits()
	local id = Transit.RideRoute(f)
	if not id then return end
	local now = Transit.Now() / 1000
	local held = Transit.Anchor(id)
	local routine = held and now - held.seen < QUIET
	ride.told = id
	if Transit.Sighted(id, f[id].epoch, now) and not routine then
		ns.Print(format("timed the %s's loop from your ride: departures are known for the next six hours", KIND[routes[id].kind] or "boat"))
	end
end

-- Called with the player's position (HereBeDragons world x, y and instance) on every navigation tick; samples once
-- a second. onTaxi: on a flight (no sample).
function Transit.Sample(instance, x, y, onTaxi)
	local t = _G.GetTime and _G.GetTime() or 0
	if t - lastSample < SAMPLE_EVERY then return end
	lastSample = t
	local now = Transit.Now()
	local speed = 0
	if x and not onTaxi and prev.instance == instance and now > prev.now then
		speed = sqrt((x - prev.x) ^ 2 + (y - prev.y) ^ 2) * 1000 / (now - prev.now)
	end
	prev.now, prev.x, prev.y, prev.instance = now, x, y, instance
	if speed >= MIN_SPEED then
		for id, route in pairs(routes) do
			local phases = Transit.Phases(route, instance, x, y)
			if #phases > 0 then
				ride = ride or { samples = {}, count = 0 }
				local list = ride.samples[id] or {}
				ride.samples[id] = list
				list[#list + 1] = { now = now, phases = phases }
				if #list > MAX_SAMPLES then table.remove(list, 1) end
				ride.last = now
			end
		end
		if ride and ride.last == now then
			ride.count = ride.count + 1
			if not ride.told and ride.count % FIT_EVERY == 0 then record() end
		end
	end
	if ride and now - ride.last > RIDE_GAP then
		record()
		ride = nil
	end
end

-- (tests) forget the ride under way and the last position
function Transit.ResetObserver() ride, prev, lastSample = nil, {}, -huge end

-- a /reload or logout aboard would drop the ride so far (it lives only in memory); a crossing's loading screen
-- keeps it (the far side is the same ride)
if ns.On then ns.On("PLAYER_LEAVING_WORLD", function() if ride then record() end end) end
