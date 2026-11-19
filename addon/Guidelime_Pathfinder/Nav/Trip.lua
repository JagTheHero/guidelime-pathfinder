-- Adapted from Polestar addon/Polestar/Nav/Travel.lua (GPL-3.0), 2026-11-14: its rules for when the hearthstone and a
-- class teleport pay, written anew for Graph.PlanTrip.
local ADDON, ns = ...

-- The hearthstone and class teleports as legs of any trip (Graph.PlanTrip's opts.teleports): cast where the player
-- stands, they put him at the inn he is bound to or at a teleport's landing.
--
-- When they pay (Polestar's rules, addon/Polestar/Nav/Travel.lua; our own code):
--   the hearthstone only on a trip that takes at least HEARTH_MIN_TRIP without it, and only when it saves at least
--     HEARTH_MARGIN, counting CAST seconds for the cast and the loading screen (its hour-long cooldown is spent once
--     it clearly pays);
--   a class teleport only when it saves at least TELEPORT_MARGIN and TELEPORT_SHARE of the trip without it;
--   neither while a timed quest runs (a timer in the quest log, or a quest the database gives a time limit), nor for
--     a ghost; the hearthstone not when the player turned it off for plans (prefs.hearth).
-- Each is offered only when ready: Nav plans again when the hearthstone or a teleport comes off cooldown (Trip.Changed).
-- Teleport landings are from Shortest Path Forever's Data/Teleports.lua (Cillian Berragan, GPL-3.0-or-later: its
-- tools/gen_transit.py reads CMaNGOS classic-db's spell_target_position), in HereBeDragons world coordinates.

local Trip = {}
ns.Trip = Trip

local floor, huge = math.floor, math.huge
local format = string.format

Trip.HEARTH_MIN_TRIP, Trip.HEARTH_MARGIN = 180, 120
Trip.TELEPORT_MARGIN, Trip.TELEPORT_SHARE = 60, 0.2
Trip.CAST = 15 -- seconds: a 10-second cast and the loading screen
local HEARTHSTONE, RUNE = 6948, 17031 -- the Hearthstone; the Rune of Teleportation a mage's city teleport spends
local CHECK_EVERY = 1 -- seconds between looks at what is ready (Trip.Changed)

-- { spell, English name, landing { instance, x, y, z } or bind = true (where the hearthstone goes), reagent }
Trip.TELEPORTS = {
	{ spell = 3561, name = "Teleport: Stormwind", to = { 0, 870.0, -9003.5, 29.6 }, reagent = RUNE },
	{ spell = 3562, name = "Teleport: Ironforge", to = { 0, -915.4, -4613.6, 501.1 }, reagent = RUNE },
	{ spell = 3563, name = "Teleport: Undercity", to = { 0, 61.1, 1773.5, -46.3 }, reagent = RUNE },
	{ spell = 3565, name = "Teleport: Darnassus", to = { 1, 2526.4, 9664.1, 1334.3 }, reagent = RUNE },
	{ spell = 3566, name = "Teleport: Thunder Bluff", to = { 1, 283.4, -965.0, 111.2 }, reagent = RUNE },
	{ spell = 3567, name = "Teleport: Orgrimmar", to = { 1, -4221.5, 1469.9, 59.0 }, reagent = RUNE },
	{ spell = 18960, name = "Teleport: Moonglade", to = { 1, -2679.8, 7991.9, 512.1 } },
	{ spell = 556, name = "Astral Recall", bind = true },
}

local function call(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, a, b, c = pcall(fn, ...)
	if ok then return a, b, c end
end
local function plain(v) return ns.Plain(v) and v or nil end

local function itemCount(id)
	local C = _G.C_Item
	return tonumber(plain(call(C and C.GetItemCount or _G.GetItemCount, id))) or 0
end

local function spellKnown(id)
	local SB = _G.C_SpellBook
	local v = call(_G.IsPlayerSpell, id) or call(_G.IsSpellKnown, id) or call(SB and SB.IsSpellKnown, id)
	return plain(v) and true or false
end

-- seconds of cooldown left; nil when the game hides it
local function spellCooldown(id)
	local start, duration
	local C = _G.C_Spell
	local info = call(C and C.GetSpellCooldown, id)
	if type(info) == "table" then start, duration = info.startTime, info.duration
	else start, duration = call(_G.GetSpellCooldown, id) end
	start, duration = plain(start), plain(duration)
	if not start then return nil end
	if start == 0 or (duration or 0) <= 1.5 then return 0 end -- 1.5: the global cooldown
	local left = start + duration - (_G.GetTime and _G.GetTime() or 0)
	return left > 0 and left or 0
end

local function spellName(t)
	local C = _G.C_Spell
	local n = plain(call(C and C.GetSpellName, t.spell)) or plain((call(_G.GetSpellInfo, t.spell)))
	return type(n) == "string" and n or t.name
end

-- A timed quest is under way: a quest timer runs (GetQuestTimers), or a quest in the log that is neither complete nor
-- failed has a time limit in the database (timeLimit).
function Trip.Timed()
	if _G.GetQuestTimers then
		local ok, n, first = pcall(function() return select("#", _G.GetQuestTimers()), (_G.GetQuestTimers()) end)
		if ok and n and n > 0 and first ~= nil then return true end
	end
	local P, DB = ns.Player, ns.DB
	if P and P.Log and DB and DB.Quest then
		for id, e in pairs(P.Log() or {}) do
			if not e.complete and not e.failed then
				local ok, q = pcall(DB.Quest, id)
				if ok and type(q) == "table" and (tonumber(q.timeLimit) or 0) > 0 then return true end
			end
		end
	end
	return false
end

-- The hearthstone's landing: where the player stood when he bound it, and the inn's name; nil when not known.
local function bind()
	local P = ns.Player
	local spot = P and P.HearthSpot and P.HearthSpot()
	if not spot then return nil end
	local _, name = P.Hearth()
	return { instance = spot.instance or spot[1], x = spot.x or spot[2], y = spot.y or spot[3], z = spot.z or spot[4] }, plain(name)
end

-- What the player can cast now to start a trip: { { kind = "hearth" | "teleport", spot, seconds, name, place,
-- item | spell }, ... }; {} for a ghost or while a timed quest runs.
function Trip.Options(ghost)
	local out = {}
	if ghost or Trip.Timed() then return out end
	local spot, inn = bind()
	local P = ns.Player
	local prefs = ns.chardb and ns.chardb.prefs
	if spot and P and P.HearthReady and P.HearthReady() == 0 and not (prefs and prefs.hearth == false) then
		out[#out + 1] = { kind = "hearth", spot = spot, seconds = Trip.CAST, name = inn or "your inn", item = HEARTHSTONE }
	end
	for _, t in ipairs(Trip.TELEPORTS) do
		local to = t.to and { instance = t.to[1], x = t.to[2], y = t.to[3], z = t.to[4] } or (t.bind and spot)
		if to and spellKnown(t.spell) and (not t.reagent or itemCount(t.reagent) > 0) and spellCooldown(t.spell) == 0 then
			out[#out + 1] = { kind = "teleport", spot = to, seconds = Trip.CAST, name = spellName(t), spell = t.spell,
				place = t.bind and inn or nil }
		end
	end
	return out
end

local function firstCast(trip)
	for _, l in ipairs(trip and trip.legs or {}) do
		if l.kind == "hearth" or l.kind == "teleport" then return l end
	end
end

local function copy(t)
	local o = {}
	for k, v in pairs(t) do o[k] = v end
	return o
end

-- Plans the trip from s to t (plan: Graph.PlanTrip) with what the player can cast (list: Trip.Options), keeping the
-- hearthstone or a teleport only by the rules above. The trip without them is the one planned with opts as given;
-- a cast leg kept gets saved = the seconds it saves. Returns what plan returns.
function Trip.Plan(plan, s, t, opts, list)
	local base, unreachable = plan(s, t, opts)
	if not list or #list == 0 then return base, unreachable end
	local without = base and base.cost or huge
	local best = base
	for _, kind in ipairs({ "hearth", "teleport" }) do
		local sub = {}
		for _, tp in ipairs(list) do if tp.kind == kind then sub[#sub + 1] = tp end end
		if #sub > 0 then
			local o = copy(opts)
			o.teleports = sub
			local trip = plan(s, t, o)
			local leg = firstCast(trip)
			if leg then
				local saved = without - trip.cost
				local pays
				if kind == "hearth" then
					pays = without >= Trip.HEARTH_MIN_TRIP and saved >= Trip.HEARTH_MARGIN
				else
					pays = saved >= Trip.TELEPORT_MARGIN and saved >= without * Trip.TELEPORT_SHARE
				end
				if pays and (not best or trip.cost < best.cost) then
					leg.saved = saved
					best = trip
				end
			end
		end
	end
	if best then return best end
	return nil, unreachable
end

-- What the arrow and the chat say of a cast leg: "Hearth to Lakeshire: saves 6 min", "Cast Teleport: Orgrimmar,
-- saves 4 min".
function Trip.LegText(l)
	local mins = l.saved and l.saved < huge and floor(l.saved / 60) or nil
	local saves = mins and format(": saves %d min", mins) or ""
	if l.kind == "hearth" then return format("Hearth to %s%s", l.name or "your inn", saves) end
	return format("Cast %s%s", l.name or "your teleport", mins and format(", saves %d min", mins) or "")
end

-- The item to use for the trip's next leg (the hearthstone), for the guide window's item button; nil for none.
function Trip.CastItem()
	local trip = ns.Nav and ns.Nav.trip
	local l = trip and trip.next
	return l and l.kind == "hearth" and l.cast and l.cast.item or nil
end

-- True once when what the player can cast changed since the last look (the hearthstone came off cooldown, a teleport
-- was learned, a timed quest began or ended): Nav plans again. Looks at most once a second.
local lastKey, lastAt = nil, -huge
function Trip.Changed(ghost)
	local now = _G.GetTime and _G.GetTime() or 0
	if now - lastAt < CHECK_EVERY then return false end
	lastAt = now
	local parts = {}
	for _, o in ipairs(Trip.Options(ghost)) do parts[#parts + 1] = o.spell or o.kind end
	local key = table.concat(parts, ",")
	local changed = lastKey ~= nil and key ~= lastKey
	lastKey = key
	return changed
end
