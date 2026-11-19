local ADDON, ns = ...
GuidelimePathfinder = ns

-- The add-on's namespace and the plumbing every part shares: one event bus for WoW events and our own WW_*
-- messages, saved variables, the /gpath slash commands, printing, and coroutines run a slice per frame.

ns.ADDON = ADDON
ns.VERSION = C_AddOns and C_AddOns.GetAddOnMetadata and C_AddOns.GetAddOnMetadata(ADDON, "Version")
ns.HBD = LibStub("HereBeDragons-2.0")

function ns.Print(...) print("|cff9fff3fGuidelime Pathfinder:|r", ...) end
function ns.Debug(...) if ns.db and ns.db.debug then ns.Print(...) end end

-- Event bus ---------------------------------------------------------------------------------------------------
-- ns.On(event, fn): fn(event, ...) on a WoW event or one of our messages (names starting "WW_");
-- ns.Fire(message, ...) sends one of ours. Handlers run in the order they were added.
local handlers = {}
local events = CreateFrame("Frame")

function ns.On(event, fn)
	local list = handlers[event]
	if not list then
		list = {}
		handlers[event] = list
		-- an event this client does not know must not abort the file that asked for it
		if not event:find("^WW_") and not pcall(events.RegisterEvent, events, event) then
			if ns.NoteError then ns.NoteError("unknown event " .. event, "ns.On") end
		end
	end
	list[#list + 1] = fn
end

local function dispatch(event, ...)
	local list = handlers[event]
	if not list then return end
	for i = 1, #list do
		local ok, err = pcall(list[i], event, ...)
		if not ok then
			if ns.NoteError then ns.NoteError(err, event) else geterrorhandler()(err) end
		end
	end
end

function ns.Fire(message, ...) dispatch(message, ...) end
events:SetScript("OnEvent", function(_, event, ...) dispatch(event, ...) end)

-- Saved variables: ns.db (GuidelimePathfinderDB, account wide), ns.chardb (GuidelimePathfinderCharDB); ready at WW_READY ----------------
ns.On("ADDON_LOADED", function(_, name)
	if name ~= ADDON then return end
	GuidelimePathfinderDB = GuidelimePathfinderDB or {}
	GuidelimePathfinderCharDB = GuidelimePathfinderCharDB or {}
	ns.db, ns.chardb = GuidelimePathfinderDB, GuidelimePathfinderCharDB
end)

local ready
ns.On("PLAYER_LOGIN", function()
	if ready then return end
	ready = true
	ns.Fire("WW_READY")
end)

-- Slash commands: /gpath <word> ..., /waywise the same ---------------------------------------------------------------
-- ns.Slash(word, fn, help): fn(rest of the line, as typed) for "/gpath word ..."; word "" is /gpath alone (the guide
-- window's toggle). help: one line for /gpath help.
local commands, order = {}, {}

function ns.Slash(word, fn, help)
	word = word:lower()
	if not commands[word] then order[#order + 1] = word end
	commands[word] = { fn = fn, help = help }
end

local function help()
	ns.Print("commands:")
	for _, word in ipairs(order) do
		local c = commands[word]
		if c.help then ns.Print("/gpath " .. (word ~= "" and (word .. " ") or "") .. "- " .. c.help) end
	end
end

SLASH_GUIDELIMEPATHFINDER1 = "/gpath"
SlashCmdList.GUIDELIMEPATHFINDER = function(msg)
	local word, rest = strsplit(" ", strtrim(msg or ""), 2)
	word = (word or ""):lower()
	local c = commands[word]
	if c then return c.fn(rest and strtrim(rest) or "") end
	if word == "" and commands.nav then return commands.nav.fn("") end
	help()
end
ns.Slash("help", help)

-- Slices: coroutines run a little each frame within a time budget ----------------------------------------------
-- ns.Slice(co) runs a coroutine: resumed again and again each frame while the frame's budget lasts, so it should
-- yield often (a yield is cheap); coroutine.yield(true) waits for the next frame. ns.Later(fn, ...) runs fn(...)
-- that way. Both return the coroutine.
local FRAME_BUDGET_MS = 2
local jobs = {}
local active, finished = {}, {}
local slicer = CreateFrame("Frame")
slicer:Hide()
slicer:SetScript("OnUpdate", function()
	local t0, n = debugprofilestop(), #jobs
	for i = 1, n do active[i] = jobs[i] end
	while n > 0 and debugprofilestop() - t0 < FRAME_BUDGET_MS do
		for i = n, 1, -1 do
			local co = active[i]
			local ok, wait = coroutine.resume(co)
			if not ok then
				-- keep the failing coroutine's own stack: it is lost once we return
				local where = debug and debug.traceback and debug.traceback(co, tostring(wait)) or wait
				if ns.NoteError then ns.NoteError(where, "slice") else geterrorhandler()(where) end
			end
			local over = not ok or coroutine.status(co) == "dead"
			if over then finished[co] = true end
			if over or wait == true then
				table.remove(active, i)
				n = n - 1
			end
		end
	end
	for i = #active, 1, -1 do active[i] = nil end
	for i = #jobs, 1, -1 do
		if finished[jobs[i]] then
			finished[jobs[i]] = nil
			table.remove(jobs, i)
		end
	end
	if #jobs == 0 then slicer:Hide() end
end)

function ns.Slice(co)
	jobs[#jobs + 1] = co
	slicer:Show()
	return co
end

function ns.Later(fn, ...)
	local n, args = select("#", ...), { ... }
	return ns.Slice(coroutine.create(function() return fn(unpack(args, 1, n)) end))
end

-- WW_POSITION (instance, x, y, z): the player moved; at most POSITION_EVERY seconds apart. z is the height ns.Track
-- follows (nil when unknown).
local POSITION_EVERY = 0.2
local poller = CreateFrame("Frame")
poller:Hide()
local since, lastX, lastY, lastInstance, lastZ = 0
poller:SetScript("OnUpdate", function(_, elapsed)
	since = since + elapsed
	if since < POSITION_EVERY then return end
	since = 0
	local x, y, instance
	if ns.Nav then x, y, instance = ns.Nav.Position() else x, y, instance = ns.HBD:GetPlayerWorldPosition() end -- (nil while hidden in combat)
	if not x then return end
	local z = ns.Track and ns.Track.Z()
	if x == lastX and y == lastY and instance == lastInstance and z == lastZ then return end
	lastX, lastY, lastInstance, lastZ = x, y, instance, z
	ns.Fire("WW_POSITION", instance, x, y, z)
end)
ns.On("WW_READY", function() poller:Show() end)
