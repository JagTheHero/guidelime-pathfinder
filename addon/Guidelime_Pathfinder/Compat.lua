local ADDON, ns = ...

-- WoW: Forever runs the restricted modern client: some API values (unit health, names, GUIDs, levels, XP, speed,
-- facing, positions in places) can be "secret" while in combat. A secret value may be stored and passed on, but
-- comparing it, computing with it, indexing or concatenating it raises an error. Every part checks such a value with
-- ns.Plain / ns.Num before using it (Collect has its own Collect.plain, the same test).

-- true when v is an ordinary value the add-on may look at (not nil, not secret)
function ns.Plain(v)
	-- ask about secrecy first: even comparing a secret value with nil may raise an error
	local secret = _G.issecretvalue
	if secret and secret(v) then return false end
	return v ~= nil
end

-- v when it is a plain number, else `fallback`
function ns.Num(v, fallback)
	if ns.Plain(v) and type(v) == "number" then return v end
	return fallback
end
