local ADDON, ns = ...

-- EXPERIMENTAL ground dots. Addons cannot project world points to the screen, but the game projects one
-- point for us: the in-world navigation marker. Knowing where that point is in the world, where the
-- player stands and how far the camera is zoomed out, we solve the camera's yaw and pitch so that our
-- own projection lands exactly on the marker, then project the path ahead with the same camera (pulled in where
-- the ground is in the way, as the game does).
-- The field of view follows the cameraFov CVar: the game's vertical field of view is 0.6 x cameraFov
-- (fitted to /gpath probe data: within a pixel at every zoom and pitch measured).
-- Nothing rather than something wrong: no dots while the floor under the player is not sure (ns.Track.Sure), where
-- there is no ground data, or where the camera cannot be trusted (the game pulls it in for a ceiling or a wall, which
-- the solve from one point cannot see; two solves that disagree: the self-check below). A dot is drawn only on ground
-- that was checked against the game's collision surface when the data was built (ns.Graph.DrawZ: the square it is in
-- is within a third of a yard of the surface everywhere, at the height the add-on works out for it); the player's own
-- feet must be on such ground too, or level with such ground a step away (Dots.PlayerZ), as everything is drawn
-- relative to them.
-- The beacon is this add-on's own marker: a beam standing on the exact ground point of the route's next corner,
-- projected like the dots (the game's own waypoint is drawn at the player's height whatever the ground there, so it
-- is kept only as the point the camera is solved from, its picture hidden: ns.Marker).

local Dots = {}
ns.Dots = Dots

local sin, cos, tan, sqrt, abs, min, max, rad, pi = math.sin, math.cos, math.tan, math.sqrt, math.abs, math.min, math.max, math.rad, math.pi
local DOT = "Interface\\AddOns\\" .. ADDON .. "\\Media\\dot"
local COLOR = { 0.62, 1, 0.25 }
local MAX_DOTS = 48
local VFOV_PER_FOV = 0.6
-- A marker nearer than the camera's distance has two cameras that put it on the same spot: the real one
-- and its mirror on the far side of the player looking back (often under the floor). Of the cameras that fit,
-- the one nearest the way the character faces wins (the game swings the camera behind a moving character);
-- one under the player's floor counts BELOW_COST per yard under it.
local BELOW_COST, FLOOR_SLACK = 4, 0.5
local KEEP_CAMERA = 0.25 -- seconds the last solved camera is used while the marker's spot is not ours yet
local MOVED_WAIT = 0.15  -- seconds after the waypoint moves in which the game may still show the spot before
local DRAW_NEAR = 1      -- yards: the checked ground must be this near the height the walk along the route gives
-- The self-check: when the game's waypoint moves to another spot, the camera solved from the new spot must put the
-- old spot where the game drew it a moment before (CHECK_GAP seconds at most). It is a test only of a camera that
-- holds still: between the two frames before the move and between the two after it, the solved camera must not have
-- turned more than CHECK_STEADY of the screen's height (counted in pixels a frame, not in radians a second: at a low
-- frame rate a slow turn is many pixels a frame, and would be taken for a camera that does not fit).
-- CHECK_PX of the screen's height or more apart (the probes' cameras fit to under 0.7% of it 95 times in 100) is a
-- miss: the camera model may be wrong here (a pull-in the data does not know, another camera height). One miss
-- hides nothing: the marker is asked to move the waypoint again within CHECK_AGAIN seconds for a second look
-- (Dots.WantsLook). Nothing is drawn in the world once two looks in a row missed, or CHECK_BAD of the last
-- CHECK_LAST did, until two in a row fit; meanwhile a look is asked for every CHECK_RETRY seconds, standing still
-- too, so the dots are back within seconds of the camera fitting again.
local CHECK_GAP, CHECK_STEADY, CHECK_PX, CHECK_BAD, CHECK_LAST, CHECK_AGAIN, CHECK_RETRY = 0.3, 0.003, 0.01, 3, 6, 0.4, 1
local BEACON = "Interface\\AddOns\\" .. ADDON .. "\\Media\\marker-beacon"
local PIN = "Interface\\AddOns\\" .. ADDON .. "\\Media\\pin-next"
local BEACON_TALL, BEACON_MIN, BEACON_MAX = 14, 40, 420 -- the beam's height in yards; in pixels at least, at most
local BEACON_NEAR = 4    -- yards: nearer than this the beam is not drawn (the player is on it)
local EDGE = 48          -- pixels from the screen's edge the pin sits at when the beacon is off screen
-- The game pulls the camera in where the line back from the player to it runs into the ground (a slope behind the
-- player, looking up from low down): it stays CAM_CLEAR yards over the ground, checked every CAM_STEP yards.
local CAM_CLEAR, CAM_STEP = 0.3, 0.5
-- The camera is doubted where the line back to it rises to within CEILING yards under a floor that is more than HEAD
-- yards over the player's floor there (it came through a ceiling), or, indoors, leaves the player's floor (through a wall).
local HEAD, CEILING = 2.5, 1
local plain = ns.Plain

local layer = CreateFrame("Frame", nil, UIParent)
layer:SetAllPoints()
layer:SetFrameStrata("BACKGROUND")
local pool = {}

local cam = { yaw = nil, pitch = 0.3, t = nil }
local check = { n = 0, bad = 0, streak = 0, passes = 0, recent = {}, off = false, asked = -100 } -- the self-check's state
Dots.check = check

-- camera basis and position (world axes: E = east, N = north, U = up), focal length and screen centre
local fx, fy, fz, rx, ry, ux, uy, uz, Cx, Cy, Cz, focal, scx, scy

local function setCamera(yaw, pitch, Fx, Fy, Fz, d)
	local cyw, syw, cp, sp = cos(yaw), sin(yaw), cos(pitch), sin(pitch)
	fx, fy, fz = -syw * cp, cyw * cp, -sp
	rx, ry = cyw, syw
	ux, uy, uz = ry * fz, -rx * fz, rx * fy - ry * fx
	Cx, Cy, Cz = Fx - d * fx, Fy - d * fy, Fz - d * fz
end

local function project(E, N, U)
	local vx, vy, vz = E - Cx, N - Cy, U - Cz
	local cf = vx * fx + vy * fy + vz * fz
	if cf < 0.3 then return end
	local cr = vx * rx + vy * ry
	local cu = vx * ux + vy * uy + vz * uz
	return scx + focal * cr / cf, scy + focal * cu / cf, cf, vz / sqrt(vx * vx + vy * vy + vz * vz)
end

-- Gauss-Newton on two unknowns. `set(a, b)` configures the camera; returns a, b when the marker matches.
local function solve2(a, b, set, ox, oy, mE, mN, mU)
	local function res(p, q)
		set(p, q)
		local sx, sy = project(mE, mN, mU)
		if sx then return sx - ox, sy - oy end
	end
	for _ = 1, 8 do
		local r1, r2 = res(a, b)
		if not r1 then return end
		if r1 * r1 + r2 * r2 < 0.25 then return a, b end
		local e = 1e-3
		local a1, a2 = res(a + e, b)
		local b1, b2 = res(a, b + e)
		if not a1 or not b1 then return end
		local j11, j21, j12, j22 = (a1 - r1) / e, (a2 - r2) / e, (b1 - r1) / e, (b2 - r2) / e
		local det = j11 * j22 - j12 * j21
		if abs(det) < 1e-9 then return end
		local da = -(j22 * r1 - j12 * r2) / det
		local db = -(-j21 * r1 + j11 * r2) / det
		local s = max(abs(da), abs(db))
		if s > 0.4 then da, db = da * 0.4 / s, db * 0.4 / s end
		a, b = a + da, b + db
	end
	local r1, r2 = res(a, b)
	if r1 and r1 * r1 + r2 * r2 < 9 then return a, b end
end

local function cvarFov()
	local v = C_CVar and C_CVar.GetCVar and C_CVar.GetCVar("cameraFov") or (GetCVar and GetCVar("cameraFov"))
	return ns.Plain(v) and tonumber(v) or 90
end

-- W, H: the world view's size in UI units. /gpath fov (degrees across) overrides the CVar.
local function focalFor(W, H)
	local fov = ns.db.fov
	if fov and fov > 0 then return (W / 2) / tan(rad(fov) / 2) end
	return (H / 2) / tan(rad(cvarFov() * VFOV_PER_FOV) / 2)
end

-- The camera last solved, for probes and for reading the screen backwards: { yaw, pitch, d (yards back from the
-- pivot), focus = the pivot (HereBeDragons x, y and height), pz (the player's ground), focal, center (the world
-- view's middle, UI units), age (seconds) }. nil when none was solved in the last CAMERA_FRESH seconds: no route, the
-- game's waypoint off screen, combat, a floor that is not sure (Dots.why says which).
local CAMERA_FRESH = 0.5
function Dots.Camera()
	if not cam.yaw or not cam.t or not focal or GetTime() - cam.t > CAMERA_FRESH then return end
	return { yaw = cam.yaw, pitch = cam.pitch, d = cam.d, focus = { -cam.Fx, cam.Fy, cam.Fz }, pz = cam.mz, focal = focal,
		center = { scx, scy }, age = GetTime() - cam.t }
end

-- The line of sight through the screen point (sx, sy) (UI units, as the dots are placed): where the camera is and
-- which way the line goes, in HereBeDragons x, y and height: x, y, z, dx, dy, dz (a unit vector). nil without a camera.
function Dots.Ray(sx, sy)
	if not Dots.Camera() then return end
	setCamera(cam.yaw, cam.pitch, cam.Fx, cam.Fy, cam.Fz, cam.d)
	local a, b = (sx - scx) / focal, (sy - scy) / focal
	local E, N, U = fx + a * rx + b * ux, fy + a * ry + b * uy, fz + b * uz
	local len = sqrt(E * E + N * N + U * U)
	return -Cx, Cy, Cz, -E / len, N / len, U / len
end

function Dots.FovText()
	return format("auto (from cameraFov %d)", cvarFov())
end

local function wrap(a)
	return (a + pi) % (2 * pi) - pi
end

-- How far back from the pivot F the camera at (yaw, pitch) really is: the zoom, or less where the line back to it
-- runs into the ground on the player's level (at height pz).
local function cameraDistance(instance, F, yaw, pitch, zoom, pz)
	if zoom <= CAM_STEP or not ns.Graph.HasGround(instance) then return zoom end
	local bx, by, bz = sin(yaw) * cos(pitch), -cos(yaw) * cos(pitch), sin(pitch)
	for d = CAM_STEP, zoom, CAM_STEP do
		local g = ns.Graph.GroundZ(instance, -(F[1] + bx * d), F[2] + by * d, pz, d)
		if g and F[3] + bz * d < g + CAM_CLEAR then return max(CAM_STEP, d - CAM_STEP) end
	end
	return zoom
end
Dots.CameraDistance = cameraDistance

-- The camera (yaw, pitch) that puts marker m on screen at (ox, oy), pivoting at F at distance d: every fit
-- from guesses around the facing and the last camera, scored by how far it turns from the facing and how far
-- under the player's floor it puts the camera. Returns yaw, pitch or nil.
local function solveCamera(facing, F, d, ox, oy, m, floor)
	local set = function(yaw, pitch) setCamera(yaw, pitch, F[1], F[2], F[3], d) end
	local bestYaw, bestPitch, bestScore
	local function try(y0, p0)
		local yaw, pitch = solve2(y0, p0, set, ox, oy, m[1], m[2], m[3])
		if not yaw or abs(pitch) >= 1.55 then return end
		local below = max(0, floor - FLOOR_SLACK - (F[3] + d * sin(pitch)))
		local score = abs(wrap(yaw - facing)) + BELOW_COST * below
		if not bestScore or score < bestScore then bestYaw, bestPitch, bestScore = wrap(yaw), pitch, score end
	end
	if cam.yaw then try(cam.yaw, cam.pitch) end
	for _, dy in ipairs({ 0, 0.8, -0.8, pi }) do
		for _, p0 in ipairs({ cam.pitch, 0.9, -0.3 }) do try(facing + dy, p0) end
	end
	return bestYaw, bestPitch
end

-- Whether the camera at (yaw, pitch), d yards back from the pivot F of a player on the floor at height pz, is one
-- the game would have pulled in for a ceiling or a wall (the walk grid tells floors, not walls: indoors, the end of
-- the player's floor on the way back is taken for one). Looked at again only when the player or the camera moves.
local doubt = {}
local function cameraDoubt(instance, F, yaw, pitch, d, pz)
	local c = doubt
	if c.instance == instance and abs(c.x - F[1]) < 0.5 and abs(c.y - F[2]) < 0.5 and abs(c.z - pz) < 0.5 and abs(wrap(c.yaw - yaw)) < 0.03
			and abs(c.pitch - pitch) < 0.03 and abs(c.d - d) < 0.3 then
		return c.result
	end
	c.instance, c.x, c.y, c.z, c.yaw, c.pitch, c.d = instance, F[1], F[2], pz, yaw, pitch, d
	local G = ns.Graph
	local bx, by, bz = sin(yaw) * cos(pitch), -cos(yaw) * cos(pitch), sin(pitch)
	local indoor = G.LayerTag(instance, -F[1], F[2], pz)
	local z, result = pz, false
	for k = 1, d do
		local x, y = -(F[1] + bx * k), F[2] + by * k
		local g = G.GroundZ(instance, x, y, z, 1) -- the player's floor going on under the line (a slope is no ceiling)
		if indoor and not g then result = true break end
		z = g or z
		if G.LayerBetween(instance, x, y, z + HEAD, F[3] + bz * k + CEILING) then result = true break end
	end
	c.result = result
	return result
end
Dots.CameraDoubt = cameraDoubt

-- Whether the self-check wants the game's waypoint moved to another spot now, for another look: after a miss, and
-- every CHECK_RETRY seconds while nothing is drawn for it. (Asked once: the marker moves it if it can.)
function Dots.WantsLook(now)
	local c = check
	if not (c.off or c.streak > 0) or now - c.asked < (c.off and CHECK_RETRY or CHECK_AGAIN) then return false end
	c.asked = now
	return true
end

-- Whether the game could show its waypoint at (x, y) on screen (it draws it at the player's height), not nearer an
-- edge than `inset` of the screen's width and height: by the camera solved within the last second, else by a camera
-- behind the character (where the game puts it while the player walks). For choosing an anchor that can be seen.
-- nil where that cannot be told (no position, the game hiding the camera in combat). With `yaw`: by a camera looking
-- that way instead (a guess of the marker's).
local GUESS_AFTER = 1
function Dots.WouldShow(x, y, inset, yaw)
	local px, py = ns.Nav.Position()
	local zoom, facing, mounted = GetCameraZoom(), GetPlayerFacing(), IsMounted()
	if not px or not zoom or not plain(zoom) or (facing ~= nil and not plain(facing)) or (mounted ~= nil and not plain(mounted)) then return end
	local pitch = cam.pitch
	if not yaw then
		yaw = facing
		if cam.yaw and cam.t and GetTime() - cam.t <= GUESS_AFTER then yaw = cam.yaw end
	end
	if not yaw then return end
	local ui, wf = UIParent:GetEffectiveScale(), WorldFrame:GetEffectiveScale()
	local wcx, wcy = WorldFrame:GetCenter()
	local W, H = WorldFrame:GetWidth() * wf / ui, WorldFrame:GetHeight() * wf / ui
	scx, scy = wcx * wf / ui, wcy * wf / ui
	focal = focalFor(W, H)
	setCamera(yaw, pitch, -px, py, ns.db.focusHeight + (mounted and 0.9 or 0), zoom)
	local sx, sy = project(-x, y, 0)
	if not sx then return false end
	return abs(sx - scx) <= W * (0.5 - inset) and abs(sy - scy) <= H * (0.5 - inset)
end

-- The way the camera looks, as far as it is known (Dots.WouldShow's): the one solved within the last second, else the
-- way the character faces; nil in combat where the game hides that.
function Dots.Yaw()
	if cam.yaw and cam.t and GetTime() - cam.t <= GUESS_AFTER then return cam.yaw end
	local facing = GetPlayerFacing()
	if facing ~= nil and plain(facing) then return facing end
end

-- The side of the screen's centre the game holds its waypoint at while it cannot show it where it is (the side its
-- place is on): 1 right, -1 left; nil when that cannot be told (held at the top or bottom, hidden in combat).
function Dots.Side()
	local nav = C_Navigation.GetFrame and C_Navigation.GetFrame()
	local nx = nav and nav:GetCenter()
	if not nx or not plain(nx) then return end
	local ui, wf = UIParent:GetEffectiveScale(), WorldFrame:GetEffectiveScale()
	local off = nx * nav:GetEffectiveScale() / ui - WorldFrame:GetCenter() * wf / ui
	if abs(off) < WorldFrame:GetWidth() * wf / ui * 0.1 then return end
	return off > 0 and 1 or -1
end

-- The height the player's feet are drawn at: the checked ground under them on the floor that is sure. Beside a wall,
-- a kerb or a post the square under the feet cannot be checked (a player seldom walks the middle of the street: a
-- quarter of the steps in a city are on such squares); there the tracked height counts when checked ground a step
-- away (FEET_STEP yards, eight ways) is level with it within FEET_LEVEL yards. (On simulated walks over the real
-- surfaces the tracked height is then within a third of a yard of the true one 9 times in 10, and within three
-- quarters 39 in 40.) nil where nothing may be drawn in the world: no ground data, the floor not sure, or ground under
-- the player that is not known (a stair, an edge, something rougher than the data).
local FEET_STEP, FEET_LEVEL = 1.5, 0.35
local FEET_X, FEET_Y = {}, {}
for k = 1, 8 do FEET_X[k], FEET_Y[k] = FEET_STEP * sin(k * pi / 4), FEET_STEP * cos(k * pi / 4) end
local feet = {} -- the last answer (asked several times a frame)
function Dots.PlayerZ(instance, px, py)
	local Track, G = ns.Track, ns.Graph
	if not G.HasGround(instance) or not Track.Sure() then return end
	local z = Track.Z()
	if feet.instance == instance and feet.x == px and feet.y == py and feet.z == z then return feet.result end
	feet.instance, feet.x, feet.y, feet.z, feet.result = instance, px, py, z, nil
	local dz = G.DrawZ(instance, px, py, z)
	if dz and abs(dz - z) <= DRAW_NEAR then
		feet.result = dz
		return dz
	end
	for k = 1, 8 do
		local d = G.DrawZ(instance, px + FEET_X[k], py + FEET_Y[k], z)
		if d and abs(d - z) <= FEET_LEVEL then
			feet.result = z
			return z
		end
	end
end

-- The route's ground ahead of the player at (px, py), as the dots show it: fn(x, y, z, along, hidden, lineZ) every
-- dot spacing along the dots' line (ns.Track.SampleGround), hidden where the ground there is not known exactly (no
-- dot). (lineZ: the height on the straight line between corners, for probes.) Returns false, without calling fn,
-- where no dots are drawn at all (Dots.PlayerZ); else the player's ground height.
function Dots.Ground(p, instance, px, py, fn)
	local pz = Dots.PlayerZ(instance, px, py)
	if not pz then return false end
	local G = ns.Graph
	ns.Track.SampleGround(p, instance, px, py, pz, ns.db.dotSpacing, ns.db.dotRange, function(x, y, z, along, lineZ, unsure)
		if along >= 2 then
			local dz = not unsure and G.DrawZ(instance, x, y, z)
			if dz and abs(dz - z) > DRAW_NEAR then dz = nil end
			return fn(x, y, dz or z, along, not dz, lineZ)
		end
	end)
	return pz
end

-- Where the beacon stands: the exact ground point of the route's next corner (x, y, z), or of a point a yard or two
-- beside it where the corner's own ground is not known exactly (a doorstep, a stair). nil where no beacon is drawn:
-- nothing may be drawn in the world (Dots.PlayerZ), no route with heights, or no checked ground at the corner.
local AROUND = { 0, 0, 1.5, 0, -1.5, 0, 0, 1.5, 0, -1.5, 1.5, 1.5, -1.5, 1.5, 1.5, -1.5, -1.5, -1.5 }
function Dots.Beacon(p, instance, px, py)
	if not (p and p.graph and p.z and p.k and p.x[p.k]) or not Dots.PlayerZ(instance, px, py) then return end
	local G = ns.Graph
	local x, y, z = p.x[p.k], p.y[p.k], p.z[p.k]
	local g = G.GroundZ(instance, x, y, z, 0) or z -- (a corner is on its layer, within the path nodes' own height off it)
	for i = 1, #AROUND, 2 do
		local dz = G.DrawZ(instance, x + AROUND[i], y + AROUND[i + 1], g)
		if dz and abs(dz - g) <= DRAW_NEAR + (i > 1 and 1 or 0) then return x + AROUND[i], y + AROUND[i + 1], dz end
	end
end

local function dot(i)
	local t = pool[i]
	if not t then
		t = layer:CreateTexture(nil, "BACKGROUND")
		t:SetTexture(DOT)
		t:SetVertexColor(COLOR[1], COLOR[2], COLOR[3])
		pool[i] = t
	end
	return t
end

local beam, pin
local function beacon(show)
	if not beam then
		if not show then return end
		beam = layer:CreateTexture(nil, "ARTWORK")
		beam:SetTexture(BEACON)
		beam:SetBlendMode("ADD")
		beam:SetVertexColor(COLOR[1], COLOR[2], COLOR[3])
		pin = layer:CreateTexture(nil, "ARTWORK")
		pin:SetTexture(PIN)
	end
	if show ~= "beam" then beam:Hide() end
	if show ~= "pin" then pin:Hide() end
	return beam, pin
end

-- One look of the self-check (see CHECK_GAP): the two cameras put the spot `apart` pixels from each other.
local function checked(apart, H)
	local c = check
	c.n = c.n + 1
	local miss = apart >= CHECK_PX * H
	local r = c.recent
	r[#r + 1] = miss
	if #r > CHECK_LAST then table.remove(r, 1) end
	local bad = 0
	for i = 1, #r do bad = bad + (r[i] and 1 or 0) end
	c.streak, c.passes = miss and c.streak + 1 or 0, miss and 0 or c.passes + 1
	if not c.off then
		c.off = c.streak >= 2 or bad >= CHECK_BAD
	elseif c.passes >= 2 then -- two looks in a row that fit: drawn again, the misses before forgotten
		c.off = false
		for i = #r, 1, -1 do r[i] = nil end
	end
	if miss then c.bad = c.bad + 1 end
	local sense = ns.db and ns.db.navSense
	if sense then
		sense.camera = sense.camera or { 0, 0 }
		sense.camera[1], sense.camera[2] = sense.camera[1] + 1, sense.camera[2] + (miss and 1 or 0)
	end
end

-- Why nothing is drawn in the world this frame (Dots.why, for /gpath status, /gpath probe and the report; nil while dots
-- are drawn): a few fixed words, no allocation. Dots.tally: seconds on a route this session with dots drawn
-- (tally.drawn) and without, by the reason.
local OFF, NO_ROUTE, NONE_AHEAD = "switched off", "no route", "no ground ahead that is known exactly"
local tally = { drawn = 0 }
Dots.tally = tally
local function no(why)
	Dots.why = why
	return 0
end

local function draw()
	local db, p = ns.db, ns.Nav.path
	if not db.dots or not db.marker then return no(OFF) end
	if not p or not p.seg then return no(NO_ROUTE) end
	if p.fallback then return no("no walkable route (a straight line)") end
	if ns.Marker.probing then return no("probing") end
	if not ns.Marker.IsActive() then return no("the game's waypoint is not ours") end
	local nav = C_Navigation.GetFrame()
	local valid, clamped = C_Navigation.HasValidScreenPosition(), C_Navigation.WasClampedToScreen()
	if not nav or not plain(valid) or not plain(clamped) then return no("the game hides the waypoint's place (combat)") end
	if not valid or clamped then return no("the anchor ahead on the route is off screen") end
	local px, py, instance = ns.Nav.Position()
	if not px then return no("no position") end
	-- (in combat the restricted client may hide these: no dots then)
	local gd = C_Navigation.GetDistance and C_Navigation.GetDistance()
	local zoom, facing, mounted = GetCameraZoom(), GetPlayerFacing(), IsMounted()
	if (gd ~= nil and not plain(gd)) or (zoom ~= nil and not plain(zoom)) or (facing ~= nil and not plain(facing)) or (mounted ~= nil and not plain(mounted)) then
		return no("the game hides the camera (combat)")
	end
	-- the ground under the player: only a floor that is sure; with no ground data, nothing (Dots.flat, for tests of
	-- the camera: a flat plane at the path's height)
	local ground = ns.Graph.HasGround(instance)
	if ground and not ns.Track.Sure() or not ground and not Dots.flat then
		cam.yaw = nil
		return no(ground and "the floor under you is not sure" or "no ground data here")
	end

	local ui = UIParent:GetEffectiveScale()
	local wf = WorldFrame:GetEffectiveScale()
	local wcx, wcy = WorldFrame:GetCenter()
	local W, H = WorldFrame:GetWidth() * wf / ui, WorldFrame:GetHeight() * wf / ui
	scx, scy = wcx * wf / ui, wcy * wf / ui
	local nx, ny = nav:GetCenter()
	if not plain(nx) or not plain(ny) then return no("the game hides the waypoint's place (combat)") end
	local ns_ = nav:GetEffectiveScale() / ui
	local ox, oy = nx * ns_, ny * ns_
	focal = focalFor(W, H)

	local pz
	if ground then
		pz = Dots.PlayerZ(instance, px, py)
		if not pz then
			cam.yaw = nil
			return no("the ground under you is not known exactly")
		end
	else
		pz = select(3, ns.Nav.PointOnSeg(p, p.seg, p.segT or 0))
	end
	-- Where the game shows the marker: just after it moves on, the game may still show (and measure) it at the
	-- last corner for a frame, so of the spot it was put on and the one before, the one at the game's distance.
	-- The game draws a user waypoint at the player's own height, whatever height it was given (measured
	-- with /gpath probe), so the marker sits pz + 0 while the camera pivots at pz + focus height.
	local m, md, spot
	for _, at in ipairs({ ns.Marker.at, ns.Marker.before }) do
		local d2 = sqrt((at[1] - px) ^ 2 + (at[2] - py) ^ 2)
		if not gd or abs(gd - d2) <= max(1.5, 0.05 * d2) then
			m, md, spot = { -at[1], at[2], pz }, d2, at
			break
		end
	end
	if m and md < 6 then return no("the anchor is too near") end -- marker too close to solve against
	-- just moved, and both spots are at the game's distance: no telling which one the game shows this frame (the last
	-- camera for a moment)
	local was = ns.Marker.before
	if m and gd and spot == ns.Marker.at and was and GetTime() - (ns.Marker.moved or -100) < MOVED_WAIT then
		local d2 = sqrt((was[1] - px) ^ 2 + (was[2] - py) ^ 2)
		if abs(gd - d2) <= max(1.5, 0.05 * d2) then m = nil end
	end
	local h = db.focusHeight + (mounted and 0.9 or 0)
	local F = { -px, py, pz + h }
	local d = zoom or 0
	facing = facing or 0
	local now = GetTime()

	-- no spot at the game's distance (it has not caught up yet): the last camera for a moment
	local yaw, pitch
	if m then
		yaw, pitch = solveCamera(facing, F, d, ox, oy, m, pz)
		-- pulled in by the ground: solve again from there with the nearer camera, until it settles
		for _ = 1, 3 do
			local cd = yaw and cameraDistance(instance, F, yaw, pitch, zoom or 0, pz)
			if not cd or abs(cd - d) < 0.25 then break end
			d = cd
			local y2, p2 = solve2(yaw, pitch, function(a, b) setCamera(a, b, F[1], F[2], F[3], d) end, ox, oy, m[1], m[2], m[3])
			if not y2 then break end
			yaw, pitch = wrap(y2), p2
		end
	end
	if yaw then
		-- the self-check: the game's waypoint has just moved to another spot; this camera must put the spot before
		-- where the game drew it then
		local last = cam.spot
		local steady = CHECK_STEADY * H
		if last and spot ~= last then
			-- moved: how far apart the two cameras put the spot before; judged a frame on, when the camera is seen
			-- to have held still after the move as well as before it
			cam.look = nil
			if cam.t and now - cam.t <= CHECK_GAP and cam.stepT == cam.t and cam.step <= steady
					and abs(wrap(facing - cam.facing)) * focal <= steady -- (the camera turns with the character)
					and sqrt((last[1] - px) ^ 2 + (last[2] - py) ^ 2) >= 6
					and abs(F[1] - cam.Fx) + abs(F[2] - cam.Fy) < 5 and abs(d - cam.d) < 0.5 then -- (no teleport, no zooming)
				setCamera(yaw, pitch, cam.Fx, cam.Fy, cam.Fz, cam.d) -- from where the player stood then
				local sx, sy = project(-last[1], last[2], cam.mz)
				if sx then cam.look = sqrt((sx - cam.ox) ^ 2 + (sy - cam.oy) ^ 2) end
			end
		elseif cam.yaw and cam.t and now > cam.t then
			-- the same spot as a frame ago: how far the camera turned between the two, in pixels
			cam.step, cam.stepT = (abs(wrap(yaw - cam.yaw)) + abs(pitch - cam.pitch)) * focal, now
			if cam.look then
				if now - cam.t <= CHECK_GAP and cam.step <= steady then checked(cam.look, H) end
				cam.look = nil
			end
		end
		cam.yaw, cam.pitch, cam.t, cam.d, cam.spot, cam.ox, cam.oy, cam.facing = yaw, pitch, now, d, spot, ox, oy, facing
		cam.Fx, cam.Fy, cam.Fz, cam.mz = F[1], F[2], F[3], pz
	elseif cam.yaw and cam.t and now - cam.t <= KEEP_CAMERA then
		yaw, pitch, d = cam.yaw, cam.pitch, cam.d or d
	else
		cam.yaw = nil
		return no(m and "the camera does not fit the waypoint" or "the game's waypoint is not where the anchor was put")
	end
	if ground and cameraDoubt(instance, F, yaw, pitch, d, pz) then return no("the camera may be pulled in by a ceiling or a wall") end
	if check.off then return no("the camera does not fit what the game shows (looking again every second)") end
	Dots.why = nil
	setCamera(yaw, pitch, F[1], F[2], F[3], d)
	-- one frame of the solve and the drawn dots, for /gpath probe
	local cap = Dots.capture
	if cap then
		Dots.capture = nil
		cap.solved = { nav = { ox, oy }, marker = m, focus = F, zoom = d, facing = facing, yaw = yaw, pitch = pitch, focal = focal, W = W, H = H, center = { scx, scy }, navDistance = gd }
		cap.dots = {}
	end
	local rec = Dots.record or (cap and cap.dots)

	local n = 0
	local range, size = db.dotRange, db.dotSize
	local function show(x, y, z, along, hidden, lineZ)
		if n >= MAX_DOTS then return false end
		if hidden then return end -- no dot in the air where the ground is not known
		local sx, sy, cf, dirz = project(-x, y, z + 0.05)
		if not sx then return end
		n = n + 1
		if rec then rec[n] = { x, y, z + 0.05, sx, sy, lineZ } end
		local t = dot(n)
		local s = min(40, max(3, size * focal / cf))
		t:SetSize(s, s * min(1, max(0.15, -dirz)))
		t:ClearAllPoints()
		t:SetPoint("CENTER", UIParent, "BOTTOMLEFT", sx, sy)
		local fadeIn = min(1, (along - 2) / 6)
		local fadeOut = min(1, (range - along) / (range * 0.35))
		t:SetAlpha(0.85 * fadeIn * fadeOut)
		t:Show()
	end
	if ground then
		Dots.Ground(p, instance, px, py, show)
		-- the beacon on the next corner's ground; off screen, a pin at the screen's edge towards it
		local bx, by, bz = nil, nil, nil
		if db.beacon ~= false then bx, by, bz = Dots.Beacon(p, instance, px, py) end
		if bx and sqrt((bx - px) ^ 2 + (by - py) ^ 2) >= BEACON_NEAR then
			local sx, sy, cf = project(-bx, by, bz)
			local l, r, b, t = scx - W / 2 + EDGE, scx + W / 2 - EDGE, scy - H / 2 + EDGE, scy + H / 2 - EDGE
			if sx and sx >= l and sx <= r and sy >= b and sy <= t then
				local tex = beacon("beam")
				local hgt = min(BEACON_MAX, max(BEACON_MIN, BEACON_TALL * focal / cf))
				tex:SetSize(hgt / 2, hgt)
				tex:ClearAllPoints()
				tex:SetPoint("BOTTOM", UIParent, "BOTTOMLEFT", sx, sy)
				tex:Show()
				Dots.beaconAt = { bx, by, bz, sx, sy }
			else
				-- its direction from the screen's centre (behind the camera: where turning shows it soonest)
				local vx, vy, vz = -bx - Cx, by - Cy, bz - Cz
				local cr, cu = vx * rx + vy * ry, vx * ux + vy * uy + vz * uz
				local len = max(1e-6, sqrt(cr * cr + cu * cu))
				local k = min((W / 2 - EDGE) / max(1e-6, abs(cr / len)), (H / 2 - EDGE) / max(1e-6, abs(cu / len)))
				local _, tex = beacon("pin")
				tex:SetSize(40, 40)
				tex:ClearAllPoints()
				tex:SetPoint("CENTER", UIParent, "BOTTOMLEFT", scx + cr / len * k, scy + cu / len * k)
				tex:Show()
				Dots.beaconAt = { bx, by, bz, scx + cr / len * k, scy + cu / len * k, true }
			end
			Dots.beaconShown = true
		end
	else
		ns.Track.SampleGround(p, instance, px, py, nil, db.dotSpacing, range, function(x, y, z, along) if along >= 2 then return show(x, y, z, along) end end)
	end
	if n == 0 then Dots.why = NONE_AHEAD end
	return n
end

-- An error in the drawing must not show every frame: nothing is drawn for ERROR_WAIT seconds, then it is tried
-- again; after ERROR_MAX errors it stays off until /reload. Each is counted (Dots.errors) and sent on as
-- WW_ERROR("Nav/Dots", message) (the diagnostics part listens), said in chat once.
local ERROR_WAIT, ERROR_MAX = 5, 5
local offUntil, said = -100, false
Dots.errors = 0
layer:SetScript("OnUpdate", function(_, elapsed)
	Dots.beaconShown = false
	local ok, res = false, nil
	if Dots.errors < ERROR_MAX and GetTime() >= offUntil then
		ok, res = pcall(draw)
		if not ok then
			Dots.errors = Dots.errors + 1
			offUntil = GetTime() + ERROR_WAIT
			pcall(ns.Fire, "WW_ERROR", "Nav/Dots", tostring(res))
			if not said then
				said = true
				ns.Print("ground dots hit an error and pause for a moment (off until /reload if it keeps happening): " .. tostring(res))
			end
		end
	end
	if not Dots.beaconShown then
		Dots.beaconAt = nil
		beacon(false)
	end
	for i = (ok and res or 0) + 1, #pool do pool[i]:Hide() end
	local why = ok and Dots.why or "an error in the drawing"
	if ok and res > 0 then tally.drawn = tally.drawn + (elapsed or 0)
	elseif why ~= OFF and why ~= NO_ROUTE then tally[why] = (tally[why] or 0) + (elapsed or 0) end
end)

-- For /gpath status and the report: whether the ground path is drawn now (why not), the camera self-check's counts, and
-- how the time on a route went this session.
function Dots.Lines()
	local out = { format("ground path: %s; camera self-check %d looks, %d apart%s", Dots.why and ("not drawn: " .. Dots.why) or "drawn",
		check.n, check.bad, check.off and " (does not fit: nothing drawn)" or "") }
	local total, list = 0, {}
	for why, secs in pairs(tally) do
		total = total + secs
		if why ~= "drawn" then list[#list + 1] = why end
	end
	if total >= 1 then
		table.sort(list, function(a, b) return tally[a] > tally[b] end)
		local parts = { format("drawn %d%%", tally.drawn / total * 100 + 0.5) }
		for i = 1, min(#list, 5) do parts[#parts + 1] = format("%s %d%%", list[i], tally[list[i]] / total * 100 + 0.5) end
		out[#out + 1] = format("  on a route for %d min this session: %s", total / 60 + 0.5, table.concat(parts, "; "))
	end
	return out
end

-- /gpath probe: measures the game's camera for offline fitting. Takes a screenshot with the dots, then moves
-- the marker through points around the player and records where the game draws it on screen each time.
-- Saved in GuidelimePathfinderDB.probes (written to disk on /reload or logout).
local PROBE_ANGLES = { 0, 25, -25, 50, -50 }
local PROBE_DISTANCES = { 6, 12, 24, 48 }
local PROBE_RAISED = { { 12, 0, 5 }, { 24, 0, 10 }, { 12, 25, 5 }, { 24, -25, 10 }, { 12, 0, -3 } }
local PROBE_FRAMES = 8 -- frames per point; the last half are recorded
local PROBE_CVARS = { "cameraFov", "cameraDistanceMaxZoomFactor", "cameraPivot", "test_cameraOverShoulder",
	"test_cameraDynamicPitch", "test_cameraHeadMovementStrength", "cameraIndirectVisibility", "cameraWaterCollision",
	"renderScale", "uiScale", "useUiScale", "gxWindowedResolution", "gxFullscreenResolution", "gxMaximize", "screenshotFormat" }

local probe
local prober = CreateFrame("Frame")
prober:Hide()

local function cvar(name)
	local ok, v = pcall(function() return C_CVar and C_CVar.GetCVar(name) or GetCVar(name) end)
	return ok and v or nil
end

local function navSample()
	local nav = C_Navigation.GetFrame()
	local ui = UIParent:GetEffectiveScale()
	local nx, ny, s = nil, nil, 1
	if nav then
		nx, ny = nav:GetCenter()
		s = nav:GetEffectiveScale() / ui
	end
	return {
		nx and nx * s, ny and ny * s,
		C_Navigation.HasValidScreenPosition() and 1 or 0, C_Navigation.WasClampedToScreen() and 1 or 0,
		C_Navigation.GetDistance(), GetPlayerFacing(), GetCameraZoom(), IsMouselooking() and 1 or 0,
	}
end

local function finishProbe(msg)
	local pr = probe
	probe = nil
	prober:Hide()
	ns.Marker.probing = false
	ns.Marker.pathId, ns.Marker.k = nil, nil -- put the marker back on the path at the next tick
	if not ns.Nav.path then ns.Marker.Release() end
	if not pr then return end
	pr.rec.result = msg
	local list = ns.db.probes or {}
	ns.db.probes = list
	list[#list + 1] = pr.rec
	while #list > 6 do table.remove(list, 1) end -- (a developer's tool, /gpath probe: only the last few are kept)
	ns.Print(format("probe %d saved (%s, %d points). Type /reload so it is written to disk.", #list, msg, #pr.rec.points))
end

prober:SetScript("OnUpdate", function()
	local pr = probe
	if not pr then prober:Hide() return end
	pr.frame = pr.frame + 1
	if pr.stage == "capture" then
		-- the dots layer filled Dots.capture during this frame (or could not draw); take the picture next
		if pr.frame >= 2 then
			pr.rec.capture = pr.capture.solved and pr.capture or nil
			pr.rec.navBefore = navSample()
			pr.rec.screenshot = date("%m%d%y_%H%M%S")
			Screenshot()
			pr.stage, pr.frame = "shot", 0
		end
	elseif pr.stage == "shot" then
		if pr.shotDone or pr.frame > 90 then
			ns.Marker.probing = true
			pr.stage, pr.frame, pr.i = "points", 0, 0
		end
	elseif pr.stage == "points" then
		local pt = pr.rec.points[pr.i]
		if pt and pr.frame > PROBE_FRAMES / 2 then pt.s[#pt.s + 1] = navSample() end
		if pr.i == 0 or pr.frame >= PROBE_FRAMES then
			pr.i, pr.frame = pr.i + 1, 0
			local nxt = pr.list[pr.i]
			if not nxt then return finishProbe("done") end
			if not ns.Marker.Place(nxt[1], nxt[2], nxt[3]) then return finishProbe("no map for a probe point") end
			pr.rec.points[pr.i] = { w = nxt, s = {} }
		end
	end
end)
prober:RegisterEvent("SCREENSHOT_SUCCEEDED")
prober:RegisterEvent("SCREENSHOT_FAILED")
prober:SetScript("OnEvent", function(_, event)
	if probe then probe.shotDone = event end
end)

function Dots.Probe()
	if probe then return end
	local px, py, instance = ns.Nav.Position()
	if not px then ns.Print("probe: no player position here (or it is hidden in combat)") return end
	local p = ns.Nav.path
	local pz
	if p and p.seg then _, _, pz = ns.Nav.PointOnSeg(p, p.seg, p.segT or 0) end
	local u1, u2, u3, u4 = UnitPosition("player")
	local gz = ns.Graph.NearestZ(instance, px, py, IsIndoors())
	local z0 = ns.Track.Z() or pz or gz or u3 or 0
	local facing = GetPlayerFacing() or 0
	local ui = UIParent:GetEffectiveScale()
	local wcx, wcy = WorldFrame:GetCenter()
	local physW, physH = GetPhysicalScreenSize()
	local rec = {
		version = ns.VERSION,
		build = { GetBuildInfo() },
		player = { x = px, y = py, instance = instance, pathZ = pz, graphZ = gz, groundZ = ns.Track.Z(), unitPosition = { u1, u2, u3, u4 }, facing = facing,
			zoom = GetCameraZoom(), mounted = IsMounted(), indoors = IsIndoors(), race = select(2, UnitRace("player")),
			sex = UnitSex("player"), map = C_Map.GetBestMapForUnit("player") },
		screen = { ui = ui, uiW = UIParent:GetWidth(), uiH = UIParent:GetHeight(), worldW = WorldFrame:GetWidth(),
			worldH = WorldFrame:GetHeight(), worldScale = WorldFrame:GetEffectiveScale(), worldCenter = { wcx, wcy },
			physical = { physW, physH }, screenW = GetScreenWidth(), screenH = GetScreenHeight() },
		cvars = {},
		settings = { focusHeight = ns.db.focusHeight, fov = ns.db.fov },
		points = {},
	}
	for _, name in ipairs(PROBE_CVARS) do rec.cvars[name] = cvar(name) end
	if p then
		rec.path = { n = p.n, k = p.k, seg = p.seg, segT = p.segT, graph = p.graph, corners = {} }
		for i = max(1, p.k - 3), min(p.n, p.k + 6) do rec.path.corners[#rec.path.corners + 1] = { i, p.x[i], p.y[i], p.z and p.z[i] } end
	end
	rec.floor = ns.Track.Snapshot()
	rec.why = Dots.why or false -- what kept the dots off before the probe (false: they were drawn)
	rec.check = { n = check.n, bad = check.bad, streak = check.streak, off = check.off }
	local wp = C_Map.GetUserWaypoint()
	if wp then rec.waypoint = { wp.uiMapID, wp.position.x, wp.position.y, wp.z } end

	local list = {}
	local function add(dist, ang, dz)
		local a = facing + rad(ang)
		list[#list + 1] = { px + dist * sin(a), py + dist * cos(a), z0 + dz }
	end
	for _, dist in ipairs(PROBE_DISTANCES) do
		for _, ang in ipairs(PROBE_ANGLES) do add(dist, ang, 0) end
	end
	for _, r in ipairs(PROBE_RAISED) do add(r[1], r[2], r[3]) end

	probe = { rec = rec, list = list, stage = "capture", frame = 0, capture = {} }
	Dots.capture = probe.capture
	ns.Print("probing the camera: hold still and keep the mouse off the camera for 4 seconds...")
	prober:Show()
end
