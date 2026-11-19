-- Where Guidelime's current step is: the goal the navigation (Nav/, the same as Waywise's) walks to.
--
-- Guidelime's arrow has the step's spot. Its spot for a quest giver or a turn-in is checked against Questie's
-- database (its WoW: Forever data): near one of the quest's NPCs or objects, that one's own spot; far from all of
-- them, Guidelime's spot is wrong for Forever and those are the goal (said once). Steps Guidelime has no spot for
-- (the custom WoW: Forever quests) are looked up in Questie: the quests the active steps in Guidelime's window name,
-- and the map icons Questie draws for them that fit what the step does (the quest giver for an accept, the turn-in,
-- or with objectives left the quest's finisher, for a turn-in; objectives otherwise). All of a step's spots are one
-- goal: the navigation heads for the nearest and keeps it until another is much closer.
local _, ns = ...
local Nav = ns.Nav
local HBD = ns.HBD
local floor, sqrt, abs = math.floor, math.sqrt, math.abs
local format = string.format

local POLL = 0.25         -- seconds between looks at Guidelime's step
local FALLBACK_EVERY = 1  -- seconds between looks at Questie's icons
local CHECK_REACH = 40    -- yards from one of the quest's NPCs or objects within which Guidelime's spot is that one's

local function questie(module) return QuestieLoader and QuestieLoader:ImportModule(module) end

-- What the icon Guidelime puts in front of each quest a step names says (its addon.icons); any other icon is an
-- objective's.
local ICON_KINDS = { AvailableQuestIcon = "accept", questunavailable = "accept", ActiveQuestIcon = "turnin",
	IncompleteQuestIcon = "turnin", ["UI-CheckBox-Check"] = "done", ["UI-GroupLoot-Pass-Up"] = "done" }

local function plainText(s)
	s = s:gsub("|T.-|t", " "):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
	return (s:gsub("%[[^%]]*%]", " "):gsub("%(#%d+%)", ""))
end

-- A step's text in parts, one per icon: { kind = what the icon says (nil before the first), text }.
local function stepParts(text)
	local parts, pos, kind = {}, 1, nil
	while true do
		local s, e, icon = text:find("|T([^:|]+)[^|]*|t", pos)
		local chunk = text:sub(pos, (s or 0) - 1)
		if chunk:find("%w") then parts[#parts + 1] = { kind = kind, text = plainText(chunk) } end
		if not s then return parts end
		kind = ICON_KINDS[icon:match("([^\\/]+)$")] or "complete"
		pos = e + 1
	end
end

-- The steps Guidelime shows as active, in parts: pinned optional steps last, otherwise in guide order.
local function activeSteps()
	local win = _G.GuidelimeWindow
	if not win or not win.steps or not win:IsShown() then return end
	local inactive = GuidelimeData and GuidelimeData.fontColorInactive or "|cFF666666"
	local list = {}
	for i, f in pairs(win.steps) do
		if f.visible and f.textBox and f:IsShown() and not f:GetChecked() then
			local text = f.textBox:GetText() or ""
			-- inactive steps start with the inactive colour (after an optional line number)
			if not text:sub(1, #inactive + 6):find(inactive, 1, true) then
				list[#list + 1] = { i = i, parts = stepParts(text), pinned = f:GetParent() == win.pinnedStepsFrame }
			end
		end
	end
	table.sort(list, function(a, b)
		if a.pinned ~= b.pinned then return b.pinned end
		return a.i < b.i
	end)
	return list
end

local questNames = {}
local function questName(questMap, questId)
	if questNames[questId] then return questNames[questId] end
	for _, name in pairs(questMap and questMap.questIdFrames[questId] or {}) do
		local f = _G[name]
		local q = f and f.data and f.data.Id == questId and f.data.QuestData
		if q and q.name then
			questNames[questId] = q.name
			return q.name
		end
	end
	local DB = questie("QuestieDB")
	local name = DB and DB.QueryQuestSingle and DB.QueryQuestSingle(questId, "name")
	questNames[questId] = name
	return name
end

-- does a Questie map icon of this type fit what the step does with its quest?
local function iconFits(kind, icon)
	if kind == "accept" then return icon == "available" end
	if kind == "turnin" then return icon == "complete" end
	if kind == "complete" then return icon ~= "available" end
	return true
end

-- Where an NPC or object stands, from Questie's database (query: QueryNPCSingle or QueryObjectSingle), added to out
-- as { instance, x, y } in world coordinates.
local function spawnSpots(query, id, out)
	local Z = questie("ZoneDB")
	for area, list in pairs(Z and query(id, "spawns") or {}) do
		local uiMap = not Z.IsDungeonZone(area) and Z:GetUiMapIdByAreaId(area)
		for _, c in ipairs(uiMap and list or {}) do
			local x, y, inst
			if c[1] >= 0 then x, y, inst = HBD:GetWorldCoordinatesFromZone(c[1] / 100, c[2] / 100, uiMap) end
			if x then out[#out + 1] = { instance = inst, x = x, y = y } end
		end
	end
	return out
end

-- Where a quest starts (field "startedBy") or ends ("finishedBy"): its NPCs' and objects' spots, with names.
local function questSpots(questId, field)
	local DB = questie("QuestieDB")
	local by = DB and DB.QueryQuestSingle and DB.QueryQuestSingle(questId, field)
	local out = {}
	for k, query in ipairs({ DB and DB.QueryNPCSingle or false, DB and DB.QueryObjectSingle or false }) do
		for _, id in ipairs(query and by and by[k] or {}) do
			local n = #out
			spawnSpots(query, id, out)
			for i = n + 1, #out do out[i].name = query(id, "name") end
		end
	end
	return out
end

-- The first active step with Questie icons that fit it: all of them, and the quest's name. nil, why when none.
local function fallbackSpots()
	local questMap = questie("QuestieMap")
	if not questMap or not questMap.questIdFrames then return nil, "Questie is not loaded" end
	local steps = activeSteps()
	if not steps then return nil, "open Guidelime's window so the step can be looked up in Questie" end
	local questiePlayer = questie("QuestiePlayer")
	local log = questiePlayer and questiePlayer.currentQuestlog or {}
	local ids = {}
	for questId in pairs(questMap.questIdFrames) do ids[questId] = true end
	for questId in pairs(log) do ids[questId] = true end
	for _, step in ipairs(steps) do
		local spots, label = {}, nil
		local function add(x, y, inst, quest)
			if x then
				spots[#spots + 1] = { instance = inst, x = x, y = y }
				label = label or quest
			end
		end
		for _, part in ipairs(step.parts) do
			if part.kind ~= "done" then
				for questId in pairs(ids) do
					local name = questName(questMap, questId)
					if name and #name >= 3 and part.text:find(name, 1, true) then
						local icons = 0
						for _, frameName in pairs(questMap.questIdFrames[questId] or {}) do
							local f = _G[frameName]
							local d = f and f.data
							if d and d.Id == questId and not f.miniMapIcon and f.x and f.UiMapID and iconFits(part.kind, d.Type)
								and not (d.ObjectiveData and d.ObjectiveData.Completed) then
								icons = icons + 1
								local x, y, inst = HBD:GetWorldCoordinatesFromZone(f.x / 100, f.y / 100, f.UiMapID)
								add(x, y, inst, name)
							end
						end
						-- a turn-in Questie draws no icon for yet (objectives left): the quest's finisher
						if part.kind == "turnin" and icons == 0 and log[questId] then
							for _, sp in ipairs(questSpots(questId, "finishedBy")) do add(sp.x, sp.y, sp.instance, name) end
						end
					end
				end
			end
		end
		if #spots > 0 then return spots, label end
	end
	return nil, "Questie shows no map icons for the quests in Guidelime's active steps"
end

-- Guidelime's spot for a quest giver or a turn-in, checked against Questie's database: the spots to head for
-- instead (one when Guidelime's is near it), or nil to keep Guidelime's.
local checked = setmetatable({}, { __mode = "k" })
local function checkedSpots(el)
	local q = el.attached
	local field = q and q.questId and not q.completed and (q.t == "TURNIN" and "finishedBy" or q.t == "ACCEPT" and "startedBy")
	if not field or not QuestieLoader then return end
	local c = checked[el]
	if c == nil then
		c = false
		local spots, near, nearD = {}, nil, nil
		for _, sp in ipairs(questSpots(q.questId, field)) do
			if sp.instance == el.instance then
				spots[#spots + 1] = sp
				local d = sqrt((sp.x - el.wx) ^ 2 + (sp.y - el.wy) ^ 2)
				if not nearD or d < nearD then near, nearD = sp, d end
			end
		end
		if near and nearD <= CHECK_REACH then
			c = { near }
		elseif near then
			c = spots
			ns.Print(format("Guidelime's spot for %s is %d yd from %s in Questie's data; heading there instead",
				q.title or questName(nil, q.questId) or "this quest", floor(nearD + 0.5), near.name or "its NPC"))
		end
		checked[el] = c
	end
	return c or nil
end

-- The goal for Guidelime's current step, the same table while the step and its spots are the same (Nav.SetGoal
-- starts over with a new one). source: "guidelime" or "questie"; why: when there is none.
local G = { source = nil, why = nil }
ns.Guidelime = G
local lastKey, lastGoal
local fallbackAt, fallbackSpotsList, fallbackLabel = -math.huge, nil, nil

local function keyOf(spots)
	local parts = {}
	for i, s in ipairs(spots) do parts[i] = format("%d:%d:%d", s.instance or s[1], floor(s.x or s[2]), floor(s.y or s[3])) end
	table.sort(parts) -- (Questie's icons come in no fixed order)
	return table.concat(parts, ";")
end

function G.Goal()
	G.source, G.why = nil, nil
	local arrow = _G.GuidelimeArrow
	local el = arrow and arrow.element
	if el and not el.completed and el.wx and el.wy then
		local tomtom = GuidelimeData and GuidelimeData.useTomTomArrow and TomTom
		if not arrow:IsShown() and not tomtom then
			G.why = "Guidelime's arrow is hidden (show it in Guidelime's options)"
			return nil
		end
		G.source = "guidelime"
		local spots = checkedSpots(el) or { { instance = el.instance, x = el.wx, y = el.wy } }
		local q = el.attached
		local title = q and (q.title or (q.questId and questName(nil, q.questId)))
		return spots, (title and (title .. ": ") or "") .. "Guidelime's step"
	end
	local now = GetTime()
	if now - fallbackAt >= FALLBACK_EVERY then
		fallbackAt = now
		local why
		fallbackSpotsList, why = fallbackSpots()
		fallbackLabel = fallbackSpotsList and why or nil
		G.fallbackWhy = not fallbackSpotsList and why or nil
	end
	if fallbackSpotsList then
		G.source = "questie"
		return fallbackSpotsList, (fallbackLabel and (fallbackLabel .. ": ") or "") .. "Questie's map icons for Guidelime's step"
	end
	G.why = (not arrow and "Guidelime's arrow frame is not loaded"
		or not el and "Guidelime's current step has no map position"
		or el.completed and "Guidelime's current step is already done"
		or "Guidelime's current step has no world position") .. ", and no Questie fallback: " .. (G.fallbackWhy or "waiting for the next update")
	return nil
end

local function update()
	local spots, label = G.Goal()
	local key = spots and keyOf(spots)
	if key ~= lastKey then
		lastKey = key
		lastGoal = spots and { spots = spots, label = label, kind = "npc" } or nil
		Nav.SetGoal(lastGoal)
	end
end
G.Update = update

-- (no reason of the navigation's own: Guidelime's)
local navWhy = Nav.WhyNoTarget
function Nav.WhyNoTarget()
	local why = navWhy()
	if not Nav.Goal() and G.why then return G.why end
	return why
end

local poll = CreateFrame("Frame")
local since, said = 0, {}
poll:SetScript("OnUpdate", function(_, elapsed)
	since = since + elapsed
	if since < POLL then return end
	since = 0
	local ok, err = pcall(update)
	if not ok and not said[tostring(err)] then -- (once each: Guidelime or Questie changed under it)
		said[tostring(err)] = true
		ns.Print("|cffff4040error|r reading Guidelime's step: " .. tostring(err))
	end
end)

-- Town services Questie knows by name that the add-on's own list (Services.lua) has no word for (drink, ammo,
-- reagents, bags...): /gpath go finds them too, as before 0.8. Kinds "questie:<Questie's name>".
local QUESTIE = "questie:"

-- Questie's name -> NPC (or object) ids, as its townsfolk menu has them
local function serviceLists()
	local T = questie("Townsfolk")
	local char = Questie and Questie.db and Questie.db.char
	local lists = {}
	for _, src in ipairs({ T and T.townsfolk, char and char.townsfolk, char and char.vendorList }) do
		for name, ids in pairs(src or {}) do
			if type(name) == "string" and type(ids) == "table" and #ids > 0 and not lists[name] then lists[name] = ids end
		end
	end
	return lists
end

local DB = ns.DB
function DB.MoreServices()
	local out = {}
	for name in pairs(QuestieLoader and serviceLists() or {}) do out[#out + 1] = { QUESTIE .. name, name:lower() } end
	table.sort(out, function(a, b) return a[2] < b[2] end)
	return out
end

local ownServices = DB.Services
function DB.Services(kind, side)
	if type(kind) ~= "string" or kind:sub(1, #QUESTIE) ~= QUESTIE then return ownServices(kind, side) end
	local name = kind:sub(#QUESTIE + 1)
	local ids = serviceLists()[name] or {}
	local Q, C = questie("QuestieDB"), questie("QuestieCorrections")
	local blacklist = C and C.questNPCBlacklist or {}
	local object = name == "Mailbox" or name == "Meeting Stones"
	local query = Q and (object and Q.QueryObjectSingle or Q.QueryNPCSingle)
	local out = {}
	for _, id in ipairs(query and ids or {}) do
		local friendly = not object and query(id, "friendlyToFaction")
		local s = friendly == "A" and "A" or friendly == "H" and "H" or "B"
		if not blacklist[id] and (not side or s == "B" or s == side) then
			local spots = spawnSpots(query, id, {})
			if spots[1] then out[#out + 1] = { kind = object and "object" or "npc", id = id, spots = spots, side = s, name = query(id, "name") } end
		end
	end
	return out
end

-- /gpath replan, as before 0.8 (/gpath reroute)
ns.Slash("replan", function()
	if Nav.at.x and Nav.Goal() then Nav.Plan(Nav.at.x, Nav.at.y) end
end)
