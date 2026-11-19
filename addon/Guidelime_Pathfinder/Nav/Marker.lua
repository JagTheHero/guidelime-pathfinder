local ADDON, ns = ...

-- Drives the game's own in-world navigation marker (a super-tracked user waypoint): it sits on the next
-- corner of the path and moves on as each corner is reached. A map pin the player places becomes the route's goal
-- (Nav.GoPin), and the marker then takes the pin over (the game has only one).
-- The game draws a user waypoint at the player's own height, whatever height it is given (measured with /gpath probe:
-- raised and lowered waypoints land on the same pixel). So a marker on a corner up a hill or down a stair is drawn
-- under the ground there or in the air over it. While the floor under the player is sure, the marker therefore goes
-- on the farthest point of the way to the next corner whose ground is about level with the player (and moves on as
-- they climb); on the corner itself when that is level, or the floor is not sure.
-- The marker the player sees is this add-on's own beacon (ns.Dots: a beam on the exact ground of the next corner).
-- The game's waypoint stays, because it is the one world point the game projects for us and the camera is solved
-- from it, but its picture (the diamond and its distance on the screen) is hidden while it is ours, and it is then
-- only an anchor: a point of the route ahead of the player, moved on before the player gets near it, so the game
-- never counts it as reached (no "destination reached" at every corner, and nothing of the game's marker code is
-- replaced or written to: that would taint it, and tainted code fails on hidden values in combat).
-- The anchor has to be on screen: the game only says where it draws a waypoint it can show, and the dots need
-- that. So it is the point of the route nearest ANCHOR yards ahead that the camera can see (ns.Dots.WouldShow), which
-- on a street that turns is often nearer or farther than that; it is moved when the game cannot show it, before it
-- leaves the screen, and when the dots' camera check asks for another look (ns.Dots.WantsLook). With the camera
-- turned away from the way on, no such point of the route is on screen: the anchor is then a point straight ahead
-- of the camera, beside the route (Marker.beside), until a point of the route can be seen again.
-- GuidelimePathfinderDB.gameMarker = true shows the game's picture again, on the level spot or corner as described above
-- (whether hiding works on this client: docs/NAV_INGAME_CHECKS.md).
-- A waypoint this add-on did not place is the player's pin only when the world map was open as it appeared (they
-- clicked it there), or when no other waypoint add-on is loaded (GuidelimePathfinderDB.followPin = false: never); any other is
-- left alone, the marker standing back.

local Marker = {}
ns.Marker = Marker

local abs, min, sqrt, atan2, rad, sin, cos = math.abs, math.min, math.sqrt, math.atan2, math.rad, math.sin, math.cos
local own        -- {m = uiMapID, x, y} of the waypoint this addon placed
local override   -- the player removed the marker, or placed a pin with no world position; stand back until the next goal
local TOLERANCE = 2e-3
-- yards: ground this near the player's height is level with them; the nearest a level spot short of the corner is
-- worth putting the marker on; the farthest looked; how far a new spot must be from the marker's to move it; and
-- seconds between looks
local LEVEL, LEVEL_MIN, LEVEL_MAX, LEVEL_MOVE, LEVEL_EVERY = 2, 8, 200, 4, 1
local looked = -100
local ANCHOR, ANCHOR_MIN, ANCHOR_MAX = 35, 18, 70 -- yards ahead the anchor is put; nearer or farther than these it moves
-- yards between the route points tried as anchors and the farthest along the route; how far from the screen's edges
-- (a share of its size) a new anchor must be, and the old one may get before it is moved; seconds an anchor is left
-- alone after it was put; yards a second look's anchor must differ in distance (the dots tell the two spots apart by
-- the game's distance); the distances along tried in turn where the camera is not known, and seconds between rounds
local ANCHOR_STEP, ANCHOR_FAR, INSET, KEEP_INSET, SETTLE, LOOK_APART = 4, 90, 0.15, 0.04, 0.3, 5
local INSETS = { INSET, KEEP_INSET }
local BLIND, BLIND_WAIT = { 35, 22, 50, 70 }, 1.5
-- degrees the camera may be turned from an anchor the game cannot show, tried in turn before the usual spots (to the
-- side the game holds the waypoint at; either side in turn where it does not say)
local TURNS = { 55, 85, 120, 160 }
local blind, blindAt = 0, -100
local REACHED = 14 -- yards from the waypoint within which its going away is the game's doing (reached), not the player's
local OTHERS = { "TomTom", "Waywise" } -- add-ons that place waypoints of their own

local function mapPointFor(x, y)
	local m = C_Map.GetBestMapForUnit("player")
	for _ = 1, 6 do
		if not m or m == 0 then return end
		local mx, my = ns.HBD:GetZoneCoordinatesFromWorld(x, y, m, true)
		if mx and mx >= 0 and mx <= 1 and my >= 0 and my <= 1 and C_Map.CanSetUserWaypointOnMap(m) then
			return m, mx, my
		end
		local info = C_Map.GetMapInfo(m)
		m = info and info.parentMapID
	end
end

local function isOwn(wp)
	return own and wp and wp.uiMapID == own.m and abs(wp.position.x - own.x) < TOLERANCE and abs(wp.position.y - own.y) < TOLERANCE
end

function Marker.IsActive()
	return own ~= nil and C_SuperTrack.IsSuperTrackingUserWaypoint() and isOwn(C_Map.GetUserWaypoint())
end

-- Puts the super-tracked waypoint on a world point (HereBeDragons coordinates). False if no map takes it.
function Marker.Place(x, y, z)
	local m, mx, my = mapPointFor(x, y)
	if not m then return false end
	own = { m = m, x = mx, y = my }
	Marker.before, Marker.at = Marker.at, { x, y, z } -- world spots, for the ground dots
	Marker.moved = GetTime()
	C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(m, mx, my, z))
	C_SuperTrack.SetSuperTrackedUserWaypoint(true)
	return true
end

-- The farthest point of the way to the next corner whose ground is level with the player: x, y, z; nil when that is
-- the corner itself, when no point from LEVEL_MIN yards on is, or when the floor under the player is not sure.
local function levelSpot(p)
	local Track, at = ns.Track, ns.Nav.at
	if not (p.graph and at.x and ns.Graph.HasGround(at.instance) and Track.Sure()) then return end
	local k = p.k
	local toCorner = sqrt((p.x[k] - at.x) ^ 2 + (p.y[k] - at.y) ^ 2)
	local pz = Track.Z()
	local bx, by, bz, ba, last
	Track.SampleGround(p, at.instance, at.x, at.y, pz, 2, min(toCorner, LEVEL_MAX), function(x, y, z, along, _, unsure)
		last = along
		if not unsure and abs(z - pz) <= LEVEL then bx, by, bz, ba = x, y, z, along end
	end)
	if not ba or ba < LEVEL_MIN or (ba == last and toCorner <= LEVEL_MAX) then return end
	return bx, by, bz
end

-- shows or hides the game's picture of the waypoint (its frame's own regions and children: the game sets the
-- frame's alpha itself every frame)
local shown = true
local function gameVisual(show)
	if show == shown then return end
	local f = (C_Navigation.GetFrame and C_Navigation.GetFrame()) or SuperTrackedFrame
	if not f or not f.GetRegions then return end
	shown = show
	pcall(function()
		local a = show and 1 or 0
		for _, r in ipairs({ f:GetRegions() }) do r:SetAlpha(a) end
		for _, c in ipairs({ f:GetChildren() }) do c:SetAlpha(a) end
	end)
end
function Marker.GameVisualHidden() return not shown end

-- the point of the route `along` yards ahead of the player (on past its end, the way the last leg goes)
local function anchor(p, along)
	local at = ns.Nav.at
	if not at.x then return end
	local x, y, left, dx, dy = at.x, at.y, along or ANCHOR, 0, 1
	for i = p.k, p.n do
		local ex, ey = p.x[i] - x, p.y[i] - y
		local L = sqrt(ex * ex + ey * ey)
		if L > 1e-3 then dx, dy = ex / L, ey / L end
		if L >= left then return x + dx * left, y + dy * left end
		left, x, y = left - L, p.x[i], p.y[i]
	end
	return x + dx * left, y + dy * left
end

-- The point of the route the camera can see, as near ANCHOR yards ahead as there is one: x, y; nil when none can be
-- seen (or it cannot be told), by the dots' camera or one looking along `yaw`. Not nearer the player or farther than
-- an anchor may be. With `apart` (a second look
-- for the dots' camera check, the anchor now that far from the player): the one whose distance from the player
-- differs most from it, by LOOK_APART yards at least. (A camera that does not fit is told by two spots that differ:
-- a wrong camera height puts spots at 34 and 40 yards alike, spots at 20 and 40 not; and the dots tell the two
-- spots apart by the game's distance.)
local function seen(p, apart, yaw)
	local pl, Dots = ns.Nav.at, ns.Dots
	if not (pl.x and Dots and Dots.WouldShow) then return end
	for _, inset in ipairs(INSETS) do -- well inside the screen if any is, else anywhere on it
		local bx, by, best
		for along = ANCHOR_STEP * 2, ANCHOR_FAR, ANCHOR_STEP do
			local x, y = anchor(p, along)
			local d = sqrt((x - pl.x) ^ 2 + (y - pl.y) ^ 2)
			local score = apart and abs(d - apart) or -abs(along - ANCHOR)
			if d >= ANCHOR_MIN + 2 and d <= ANCHOR_MAX - 2 and (not apart or score >= LOOK_APART) and (not best or score > best) then
				local show = Dots.WouldShow(x, y, inset, yaw)
				if show == nil then return end
				if show then bx, by, best = x, y, score end
			end
		end
		if bx then return bx, by end
	end
end

-- A point the way a camera at `yaw` looks that it shows (the game draws its waypoint at the player's height): x, y.
-- The anchor when no point of the route far enough off is on screen (the camera turned away from the way on): only
-- the dots' camera needs it, the part of the route that is on screen is drawn all the same. With `apart`, not within
-- LOOK_APART yards of that distance (a second look).
local BESIDE = { 26, 20, 34, 44, 56 }
local function beside(yaw, apart)
	local pl, Dots = ns.Nav.at, ns.Dots
	if not (yaw and pl.x) then return end
	for _, inset in ipairs(INSETS) do
		for _, r in ipairs(BESIDE) do
			local x, y = pl.x + r * sin(yaw), pl.y + r * cos(yaw)
			if (not apart or abs(r - apart) >= LOOK_APART) and Dots.WouldShow(x, y, inset, yaw) then return x, y end
		end
	end
end

-- whether the game says it cannot show the waypoint where it is (off the screen, or held at its edge); false where
-- the game does not say (in combat)
local function unseen()
	local N = C_Navigation
	if not (N and N.HasValidScreenPosition and N.WasClampedToScreen) then return false end
	local valid, clamped = N.HasValidScreenPosition(), N.WasClampedToScreen()
	if not ns.Plain(valid) or not ns.Plain(clamped) then return false end
	return not valid or clamped
end

local function update(p)
	if Marker.probing then return end
	if not p or not ns.db.marker or override then return Marker.Release() end
	local k, now = p.k, GetTime()
	if ns.db.gameMarker ~= true then -- hidden: an anchor for the camera, kept ahead of the player and on screen
		local at, pl, Dots = Marker.at, ns.Nav.at, ns.Dots
		local x, y, off
		if Marker.pathId == p.id and at and pl.x and own then
			local d = sqrt((at[1] - pl.x) ^ 2 + (at[2] - pl.y) ^ 2)
			if d >= ANCHOR_MIN and d <= ANCHOR_MAX then
				-- in range: it stays unless the game cannot show it, it is about to leave the screen, a point of the
				-- route can take over from one beside it, or the dots' camera check wants a second look
				if now - (Marker.moved or -100) < SETTLE then return end
				if unseen() then
					-- The dots' camera says which points are on screen, when it agrees that the anchor is not and has
					-- not just been wrong about one (else the player has turned theirs since it was solved): then
					-- cameras turned further and further from the anchor in turn, then the usual spots, then a pause.
					local yaw
					if blind == 0 and Dots.WouldShow(at[1], at[2], 0) == false then
						blind, blindAt, yaw = 1, now, Dots.Yaw()
					else
						local round = #TURNS + #BLIND
						if blind == 0 then blind = 1 end
						if now - blindAt < ((blind - 1) % round == 0 and blind > 1 and BLIND_WAIT or SETTLE) then return end
						local i = (blind - 1) % round + 1
						blind, blindAt = blind + 1, now
						if i <= #TURNS then
							yaw = atan2(at[1] - pl.x, at[2] - pl.y) + (Dots.Side() or (i % 2 == 0 and 1 or -1)) * rad(TURNS[i])
						else
							x, y = anchor(p, BLIND[i - #TURNS])
						end
					end
					if yaw then
						x, y = seen(p, nil, yaw)
						if not x then x, y = beside(yaw) off = x ~= nil end
					end
				else
					blind = 0
					local leaving = Dots.WouldShow(at[1], at[2], KEEP_INSET) == false
					if Dots.WantsLook(now) then
						x, y = seen(p, d)
						if not x then x, y = beside(Dots.Yaw(), d) off = x ~= nil end
					elseif leaving or Marker.beside then
						x, y = seen(p)
						if not x and leaving then x, y = beside(Dots.Yaw()) off = x ~= nil end
					end
				end
				if not x then return end
			end
		end
		if now - looked < 0.2 then return end -- (a map that takes no waypoint: not every update)
		looked = now
		if not x then x, y = seen(p) end
		if not x then x, y = anchor(p) end
		if x and not Marker.Place(x, y) then x = nil end
		if x or Marker.Place(p.x[k], p.y[k], p.z and p.z[k] or nil) then
			Marker.pathId, Marker.k, Marker.partial, Marker.beside = p.id, k, true, off or false
		end
		return
	end
	local same = Marker.pathId == p.id and Marker.k == k
	if same and now - looked < LEVEL_EVERY then return end
	looked = now
	local x, y, z = levelSpot(p)
	local partial = x ~= nil
	if not partial then x, y, z = p.x[k], p.y[k], p.z and p.z[k] or nil end
	local at = Marker.at
	if same and at and Marker.partial == partial and (not partial or sqrt((at[1] - x) ^ 2 + (at[2] - y) ^ 2) < LEVEL_MOVE) then return end
	if Marker.Place(x, y, z) then Marker.pathId, Marker.k, Marker.partial = p.id, k, partial end
end

function Marker.Update(p)
	update(p)
	gameVisual(Marker.probing or ns.db.gameMarker == true or not Marker.IsActive())
end

function Marker.Release()
	gameVisual(true)
	if own and isOwn(C_Map.GetUserWaypoint()) then
		own = nil
		C_Map.ClearUserWaypoint()
	end
	own = nil
	Marker.pathId, Marker.k = nil, nil
end

function Marker.ResetOverride()
	override = false
end

local function loadedAddon(name)
	local is = (C_AddOns and C_AddOns.IsAddOnLoaded) or IsAddOnLoaded
	local ok, v = pcall(is or function() end, name)
	return ok and v and true or false
end

-- whether a waypoint that has just appeared is the player's own pin (see the top)
local function playersPin()
	if ns.db.followPin == false then return false end
	if WorldMapFrame and WorldMapFrame.IsShown and WorldMapFrame:IsShown() then return true end
	for _, name in ipairs(OTHERS) do
		if loadedAddon(name) then return false end
	end
	return true
end

function Marker.OnWaypointUpdated()
	local wp = C_Map.GetUserWaypoint()
	if isOwn(wp) or not (ns.db and ns.db.enabled) then return end
	if wp then
		own = nil
		Marker.pathId, Marker.k = nil, nil
		if not playersPin() then -- another add-on's: left alone
			override = true
		elseif not ns.Nav.GoPin(wp) then -- the player's own pin: the way there
			override = true
			ns.Print("your own map pin takes over; the path marker comes back with the next goal.")
		end
	elseif own then -- the game took the waypoint away as reached, or the player removed it
		local at, pl, p = Marker.at, ns.Nav.at, ns.Nav.path
		local reached = at and pl.x and sqrt((at[1] - pl.x) ^ 2 + (at[2] - pl.y) ^ 2) <= REACHED
		own = nil
		Marker.pathId, Marker.k = nil, nil
		if reached then
			-- on the way: it is placed again at the next update; at the route's end: stand back (the tick ends a
			-- pin or service within SERVICE_ARRIVED)
			if not (p and (p.k < p.n or (Marker.partial and ns.db.gameMarker == true))) then override = true end
		elseif not ns.Nav.StopPin() then
			override = true
			ns.Print("marker removed; it comes back with the next goal.")
		end
	end
end

-- Nothing of the game's marker code is hooked any more (kept for callers).
function Marker.HookBlizzard() end

-- Waywise places waypoints of its own: the two would take the marker from each other
pcall(ns.On, "WW_READY", function()
	if loadedAddon("Waywise") and ns.db and not ns.db.saidWaywise then
		ns.db.saidWaywise = true
		ns.Print("Waywise is loaded too, and both move the same map pin: please disable one of them.")
	end
end)
