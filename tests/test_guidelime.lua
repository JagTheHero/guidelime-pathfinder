-- Guidelime's step as the goal (Guidelime.lua): Guidelime's arrow, its spot checked against Questie's database, and
-- Questie's map icons for steps without a spot. The rest of the add-on (Nav/) is Waywise's navigation, with its own
-- tests (test_addon.lua, test_graph.lua, test_ground.lua, test_churn.lua: copied by Waywise's
-- tools/backport_pathfinder.py). Usage: lua51 tests/test_guidelime.lua addon/Guidelime_Pathfinder
local print = function(...) io.write(table.concat({ ... }, " "), "\n") end
package.path = arg[0]:gsub("[^/]+$", "") .. "?.lua;" .. package.path
local M = require("mock_wow")
local dir = arg[1]
local fails = 0
local function check(cond, msg)
	if cond then print("ok   " .. msg) else fails = fails + 1; print("FAIL " .. msg) end
end

GuidelimeArrow = M.NewFrame()
GuidelimeArrow:Show()
GuidelimeData = {}
M.only = { Nav = true }
-- what 0.7.3 saved: its toggles, the flight paths each character found, the height to start from
GuidelimePathfinderDB = { enabled = true, marker = false, dots = true, minimap = true, worldmap = false, dotSpacing = 5,
	flights = { ["Player-5826-0ABCDEF"] = { [2] = "Stormwind, Elwynn", [6] = "Ironforge, Dun Morogh" } },
	ground = { 0, -8913, 554, 94.2, "0.7.3" } }
local ns = M.LoadAddon(dir, "Guidelime_Pathfinder")
M.Fire("ADDON_LOADED", "Guidelime_Pathfinder")
M.Fire("PLAYER_LOGIN")
local Nav = ns.Nav
local slash = SlashCmdList.GUIDELIMEPATHFINDER
check(GuidelimePathfinder == ns and ns.db == GuidelimePathfinderDB and ns.chardb == GuidelimePathfinderCharDB and SLASH_GUIDELIMEPATHFINDER1 == "/gpath",
	"namespace, saved variables and /gpath")
local db = ns.db
check(db.marker == false and db.worldmap == false and db.dotSpacing == 5 and db.flights["Player-5826-0ABCDEF"][6] and db.routeStyle == "balanced",
	"0.7.3's saved settings and flight paths carry over, new settings get their defaults")
check(not (M.prints[#M.prints] or ""):find("error", 1, true), "and nothing goes wrong loading them")
db.marker, db.worldmap = true, true

-- instance 5: no path data, a straight line is the way
M.instance, M.px, M.py, M.pz = 5, 0, 0, 0
local sets = 0
local setGoal = Nav.SetGoal
Nav.SetGoal = function(g) sets = sets + 1 return setGoal(g) end
local function steps(n) for _ = 1, n or 12 do M.Step(0.1) end end
local function goalAt(x, y)
	local t = Nav.target
	return t.x and math.abs(t.x - x) < 1 and math.abs(t.y - y) < 1 and Nav.path ~= nil
end

GuidelimeArrow.element = { wx = -150, wy = 300, instance = 5 }
steps()
check(goalAt(-150, 300) and ns.Guidelime.source == "guidelime", "Guidelime's arrow is the goal")
local before, pathBefore = sets, Nav.path
GuidelimeArrow.element = { wx = -150, wy = 300, instance = 5 } -- (Guidelime makes a new table for the same spot)
steps(40)
check(sets == before and Nav.path == pathBefore, "the same spot again and again: the goal and the route stay (no replanning)")
GuidelimeArrow.element = { wx = 60, wy = 520, instance = 5 }
steps()
check(goalAt(60, 520), "the next step's spot")

-- /gpath alone turns navigation on and off, as before
slash("")
check(ns.db.enabled == false and Nav.path == nil, "/gpath alone turns navigation off")
slash("")
steps()
check(ns.db.enabled == true and goalAt(60, 520), "and on again")

-- Waywise loaded too: both move the same map pin
local n0 = #M.prints
M.addonsLoaded.Waywise = true
ns.Fire("WW_READY")
ns.Fire("WW_READY")
local told = 0
for i = n0 + 1, #M.prints do if M.prints[i]:find("Waywise is loaded too", 1, true) then told = told + 1 end end
check(told == 1, "Waywise loaded too: the player is told once")
M.addonsLoaded.Waywise = nil

-- no target
GuidelimeArrow.element = nil
steps()
check(Nav.path == nil and Nav.WhyNoTarget():find("Guidelime's current step has no map position", 1, true), "no step position and no Questie: status says why")

-- Questie fallback: the step has no map position, but Questie has icons for the quest the step names
GuidelimeWindow = M.NewFrame()
GuidelimeWindow:Show()
GuidelimeWindow.pinnedStepsFrame = M.NewFrame()
GuidelimeWindow.steps = {}
local function stepFrame(i, text, checked)
	local f = M.NewFrame()
	f:Show()
	f.visible, f.checked, f.parent = true, checked, GuidelimeWindow
	f.textBox = M.NewFrame()
	f.textBox.text = text
	GuidelimeWindow.steps[i] = f
	return f
end
local questFrames = {}
QuestieLoader = { ImportModule = function(_, name) if name == "QuestieMap" then return { questIdFrames = questFrames } end end }
local icons = 0
local function icon(questId, questName, kind, wx, wy, extra)
	icons = icons + 1
	local name = "QuestieFrame" .. icons
	local f = { data = { Id = questId, Type = kind, QuestData = { name = questName }, Name = "Kobold Vermin" },
		x = (M.zone.left - wx) / M.zone.w * 100, y = (M.zone.top - wy) / M.zone.h * 100, UiMapID = M.zone.id, miniMapIcon = false }
	for k, v in pairs(extra or {}) do f[k] = v end
	_G[name] = f
	questFrames[questId] = questFrames[questId] or {}
	questFrames[questId][name] = name
	return f
end
icon(7001, "Kobold Camp Cleanup", "monster", 100, 200)
icon(7001, "Kobold Camp Cleanup", "monster", -300, 50)
icon(7001, "Kobold Camp Cleanup", "monster", 5, 5).data.ObjectiveData = { Completed = true }
icon(7001, "Kobold Camp Cleanup", "monster", 2, 2, { miniMapIcon = true })
icon(7002, "Far Away Quest", "complete", 10, 10)
stepFrame(3, "|TInterface\\Icons\\a:12|t|cFF59C4F1Old Quest|r", true)
stepFrame(4, "|TInterface\\Icons\\b:12|t[7] |cFF59C4F1Kobold Camp Cleanup|r\n    - |Tx:12|t Kobold Vermin: 0/10")
local nextStep = stepFrame(5, "|cFF666666|TInterface\\Icons\\c:12|tTurn in Far Away Quest")
M.px, M.py = 0, 0
steps()
check(goalAt(100, 200) and ns.Guidelime.source == "questie", "Questie fallback heads for the nearest objective icon of the active step's quest")
check(#(Nav.Goal().spots) == 2, "its icons are one goal (two: not the done one, nor the minimap's)")
M.prints = {}
slash("status")
local said = table.concat(M.prints, "\n")
check(said:find("Kobold Camp Cleanup: Questie's map icons for Guidelime's step (the nearest of 2 places)", 1, true), "status names the Questie goal (" .. said:gsub("\n", " / "):sub(1, 300) .. ")")
before = sets
M.px, M.py = -100, 125
steps()
check(goalAt(100, 200) and sets == before, "the pick stays put while another icon is only a little closer, with no new goal")
-- Questie redraws its icons (new frames, another order) and adds one far off: the same goal, then one with the
-- spot headed for still picked
for k in pairs(questFrames[7001]) do _G[k] = nil end
questFrames[7001] = nil
icon(7001, "Kobold Camp Cleanup", "monster", -300, 50)
icon(7001, "Kobold Camp Cleanup", "monster", 100, 200)
before = sets
steps()
check(goalAt(100, 200) and sets == before, "Questie redraws the same icons in another order: the same goal")
M.px, M.py = -110, 122 -- (the other icon 21 yd nearer: kept only as the spot headed for)
steps()
check(goalAt(100, 200), "the pick stays put with the other icon 21 yards nearer")
icon(7001, "Kobold Camp Cleanup", "monster", 900, 900)
steps()
check(goalAt(100, 200) and sets == before + 1, "an icon added far off: a new goal, and the spot headed for stays picked")
M.px, M.py = -250, 60
steps()
check(goalAt(-300, 50), "switches when another icon is much closer")
GuidelimeWindow.steps[4].checked = true
nextStep.textBox.text = "|TInterface\\Icons\\c:12|tTurn in |cFF59C4F1Far Away Quest|r"
steps()
check(goalAt(10, 10), "next active step: heads for the turn-in")
GuidelimeArrow.element = { wx = 50, wy = 500, instance = 5 }
steps(3)
check(goalAt(50, 500), "Guidelime's own position wins when the step has one")
GuidelimeArrow.element = nil
GuidelimeWindow:Hide()
steps()
check(Nav.path == nil and Nav.WhyNoTarget():find("open Guidelime's window", 1, true), "window closed: no fallback, and status says why")

-- what the step does with a quest picks the icon. Darkshore has five quests named "Beached Sea Turtle": a turn-in
-- goes to the turn-in, not to another one's quest giver on the beach nearby, and an accept the other way round.
GuidelimeWindow:Show()
GuidelimeWindow.steps = {}
for k in pairs(questFrames) do questFrames[k] = nil end
local function pct(wx, wy) return { (M.zone.left - wx) / M.zone.w * 100, (M.zone.top - wy) / M.zone.h * 100 } end
local quests, npcs, questLog = {}, {}, {}
local modules = {
	QuestieMap = { questIdFrames = questFrames },
	QuestiePlayer = { currentQuestlog = questLog },
	QuestieDB = {
		QueryQuestSingle = function(id, field) return quests[id] and quests[id][field] end,
		QueryNPCSingle = function(id, field) return npcs[id] and npcs[id][field] end,
		QueryObjectSingle = function() end,
	},
	ZoneDB = { GetUiMapIdByAreaId = function() return M.zone.id end, IsDungeonZone = function() return false end },
}
QuestieLoader = { ImportModule = function(_, name) return modules[name] end }
icon(7101, "Beached Sea Turtle", "available", 100, 200)
icon(7102, "Beached Sea Turtle", "complete", 50, 500)
local GOSSIP = "|TInterface\\GossipFrame\\%s:12|t"
local step = stepFrame(6, GOSSIP:format("ActiveQuestIcon") .. "Turn in |cFF59C4F1Beached Sea Turtle|r")
M.px, M.py = 0, 0
steps()
check(goalAt(50, 500), "turn-in: Questie's turn-in icon, not the quest giver of a quest with the same name nearer by")
step.textBox.text = GOSSIP:format("AvailableQuestIcon") .. "Accept |cFF59C4F1Beached Sea Turtle|r"
steps()
check(goalAt(100, 200), "accept: Questie's quest giver icon")
step.textBox.text = GOSSIP:format("UI-CheckBox-Check") .. "Accept |cFF59C4F1Beached Sea Turtle|r"
steps()
check(Nav.path == nil, "a quest the step shows as done is not a target")
-- objectives left: Questie draws no turn-in icon yet; the quest's finisher in its database, if it is in the log
for k in pairs(questFrames[7102]) do _G[k] = nil end
questFrames[7102] = nil
quests[7102] = { name = "Beached Sea Turtle", finishedBy = { { 9101 } } }
npcs[9101] = { name = "Gwennyth Bly'Leggonde", spawns = { [148] = { pct(-300, 50) } } }
step.textBox.text = GOSSIP:format("IncompleteQuestIcon") .. "Turn in |cFF59C4F1Beached Sea Turtle|r"
steps()
check(Nav.path == nil, "objectives left, quest not in the log: no target")
questLog[7102] = true
steps()
check(goalAt(-300, 50), "objectives left, quest in the log: heads for the quest's finisher")
GuidelimeWindow.steps = {}

-- Guidelime's own spot for a turn-in or a quest giver, checked against Questie's: a few yards off, the NPC's own
-- spot (the route ends where it stands); far off (moved on WoW: Forever), the NPC, said once
quests[7103] = { finishedBy = { { 9102 } } }
npcs[9102] = { name = "Thundris Windweaver", spawns = { [148] = { pct(100, 200) } } }
GuidelimeArrow.element = { wx = 112, wy = 214, instance = M.instance, attached = { questId = 7103, t = "TURNIN", title = "Tools of the Highborne" } }
steps()
check(goalAt(100, 200) and ns.Guidelime.source == "guidelime", "a Guidelime turn-in spot a few yards off: the NPC's own spot")
quests[7104] = { startedBy = { { 9103 } } }
npcs[9103] = { name = "Gubber Blump", spawns = { [148] = { pct(-300, 50) } } }
M.prints = {}
GuidelimeArrow.element = { wx = 50, wy = 500, instance = M.instance, attached = { questId = 7104, t = "ACCEPT", title = "Fruit of the Sea" } }
steps()
local note = "Guidelime's spot for Fruit of the Sea is 570 yd from Gubber Blump in Questie's data; heading there instead"
local count = 0
for _, line in ipairs(M.prints) do if line:find(note, 1, true) then count = count + 1 end end
check(goalAt(-300, 50) and count == 1, "a Guidelime quest giver spot far off: Questie's NPC, said once (" .. table.concat(M.prints, " / ") .. ")")
GuidelimeArrow.element = { wx = 50, wy = 500, instance = M.instance, attached = { questId = 7104, t = "ACCEPT", completed = true } }
steps(3)
check(goalAt(50, 500), "no check once Guidelime counts the quest element done")

-- a map pin the player places wins over Guidelime's step until there, then back to the step
C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(M.zone.id, (M.zone.left - 80) / M.zone.w, (M.zone.top - 90) / M.zone.h))
steps(3)
check(Nav.service and Nav.service.pin and goalAt(80, 90), "a map pin the player places is the goal")
GuidelimeArrow.element = { wx = 60, wy = 520, instance = 5 }
steps(3)
check(Nav.service and Nav.service.pin and goalAt(80, 90), "a new Guidelime step does not take over from the pin")
M.px, M.py = 78, 88
steps(3)
check(not Nav.service and goalAt(60, 520), "at the pin: back to Guidelime's step")

-- the town services and dungeon entrances come with the add-on (Services.lua, from Waywise's database)
local banks = ns.DB.Services("bank", "A")
local sfk = ns.DB.Dungeons()["Shadowfang Keep"]
check(#banks > 5 and banks[1].spots[1].x and ns.DB.Npc(banks[1].id) and ns.DB.Npc(banks[1].id).name, string.format("Services.lua: %d banks for the Alliance, with names", #banks))
check(sfk and sfk.entrances[1][2] == 1568.4 and sfk.entrances[1][4] == 76.9, "Services.lua: dungeon entrances with their height")

-- town services only Questie names (drink, bags...): /gpath go finds them too; one the add-on's own list has
-- (mining trainer) is not asked about twice
npcs[9201] = { name = "Drinks Vendor Dan", friendlyToFaction = "AH", spawns = { [148] = { pct(200, 100) } } }
npcs[9202] = { name = "Horde Drinks", friendlyToFaction = "H", spawns = { [148] = { pct(20, 10) } } }
modules.Townsfolk = { townsfolk = { Drink = { 9201, 9202 }, ["Mining Trainer"] = { 9201 } } }
M.faction = "Alliance"
GuidelimeArrow.element = nil
M.px, M.py = 0, 0
M.prints = {}
slash("go drink")
steps(3)
check(Nav.service and goalAt(200, 100) and (M.prints[#M.prints] or ""):find("Drinks Vendor Dan", 1, true),
	"/gpath go drink: Questie's drink vendor of the player's side (" .. (M.prints[#M.prints] or "") .. ")")
slash("go")
M.prints = {}
slash("go mining")
check(not (M.prints[#M.prints] or ""):find("could be", 1, true), "/gpath go mining: one mining trainer, not two kinds (" .. (M.prints[#M.prints] or "") .. ")")
slash("go")
M.prints = {}
slash("go banana")
local listed = M.prints[#M.prints] or ""
check(listed:find("banker", 1, true) and listed:find("drink", 1, true), "/gpath go <unknown>: lists the services, Questie's too (" .. listed:sub(1, 160) .. ")")
modules.Townsfolk = nil

GuidelimeArrow.element, GuidelimeWindow, QuestieLoader = nil, nil, nil
print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
