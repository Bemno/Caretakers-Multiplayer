-- From meigrafd's fork (GPL-3.0), 0.3.32.
-- UE4SS hands out an object that is not there (a path not loaded here, a
-- component's owner already gone) as a wrapper around nothing. Its IsValid
-- says false, and calling one of the game's functions on it is a Lua error.
-- GetFName, GetClass and GetSuperStruct look at nothing of the kind: they read
-- address 0x18 or 0x10 and the game is gone, past every pcall (UE4SS 4.0.0,
-- LuaUObject.cpp construct_fname, construct_uclass). Six crashes ended there
-- (2026-12-13 four, 2026-12-15 two: what the player stands on, and a weld to a
-- part that was not loaded here).
--
-- The mod asks for a name or a class in some 180 places. They keep checking
-- by themselves; here the three calls are made safe for all of them: on
-- nothing they raise a Lua error, as the game's functions do.
--
-- UE4SS keeps the functions of a kind of object in one table that every object
-- of the kind carries as its third user value (LuaMadeSimple.hpp,
-- transfer_stack_object); the wrapped ones are put in there. Only this mod's
-- Lua state has these tables, other mods are not touched.
local M = {}

local log = function() end
function M.init(logFn) log = logFn end
local rawFind = StaticFindObject
M.rawFind = rawFind
local CALLS = { "GetFName", "GetClass", "GetSuperStruct" }
-- One object of each kind that can be a wrapper around nothing: a plain
-- object, a class, an actor, a world.
local KINDS = { "/Script/CoreUObject.Default__Object", "/Script/CoreUObject.Object", "/Script/Engine.Default__Actor",
    "/Script/Engine.Default__World" }
local NOWHERE = "/Script/CoreUObject.CoopSyncNoSuchObject"

local guarded = {}          -- function table -> true
M.raw = {}                  -- call name -> UE4SS's own, for an object known to be there
M.done = false

local function functionsOf(o)
    if type(debug) ~= "table" or type(debug.getuservalue) ~= "function" then return nil end
    local ok, t = pcall(debug.getuservalue, o, 3)
    if ok and type(t) == "table" and type(rawget(t, "GetAddress")) == "function" then return t end
    return nil
end

local function guard(t)
    if guarded[t] then return end
    guarded[t] = true
    local address = rawget(t, "GetAddress")
    for _, name in ipairs(CALLS) do
        local call = rawget(t, name)
        if type(call) == "function" then
            M.raw[name] = M.raw[name] or call
            rawset(t, name, function(o)
                if address(o) == 0 then error(name .. " asked of an object that is not there", 2) end
                return call(o)
            end)
        end
    end
end

-- Once, at the first tick: the samples are the engine's own, there from its
-- start. (One missing would cost a failed lookup, 12-16 ms, at every try.)
function M.arm()
    if M.done then return true end
    M.done = true
    if type(rawFind) ~= "function" then return false end
    for _, path in ipairs(KINDS) do
        local o = rawFind(path)
        local t = o and o:IsValid() and functionsOf(o)
        if t then guard(t)
        else log("nullguard: %s har inga funktioner att skydda, namnet frågas oskyddat", path) end
    end
    -- The wrapper around nothing itself: only looked at, nothing is called.
    local null = rawFind(NOWHERE)
    local t = null and functionsOf(null)
    M.sure = null == nil or (t ~= nil and guarded[t] == true)
    if M.sure then log("nullguard: på")
    else log("nullguard: ett objekt som inte finns är av en annan sort, namnet frågas oskyddat") end
    return M.sure
end

return M
