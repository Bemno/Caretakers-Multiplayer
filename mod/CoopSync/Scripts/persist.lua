-- Changes to the host's world through the game's persistent subsystem
-- (UVoyagePersistentSubsystem), as the game makes them; from meigrafd's fork
-- (GPL-3.0, persist.lua). A level-placed actor removed with K2_DestroyActor
-- came back after save and load (bench 2026-12-10, forstort.lua): the
-- subsystem never heard of it. DestroyActor tells it.
-- The subsystem is looked up per call (a UObject kept to a later tick has
-- crashed UE4SS), shared within one tick through native.first.
local M = {}

M.SAME_TICK = 0.004
local lastPs, lastAt = nil, -100

local function sub()
    local t = os.clock()
    if lastPs and t - lastAt < M.SAME_TICK then return lastPs end
    local ok, ps = pcall(function()
        local x = require("native").first("VoyagePersistentSubsystem")
        return x and x:IsValid() and x or nil
    end)
    lastPs, lastAt = ok and ps or nil, t
    return lastPs
end

-- "persistent", or "plain" where the subsystem is missing or refused (then
-- K2_DestroyActor, as before).
function M.destroy(a)
    local ps = sub()
    if ps and pcall(function() ps:DestroyActor(a, 0) end) then return "persistent" end
    a:K2_DestroyActor()
    return "plain"
end

-- Through the subsystem, which records the parent for the save. False when it
-- is missing or did not attach; the caller then attaches as before.
function M.attach(child, parent)
    local ps = sub()
    if not ps then return false end
    local ok, done = pcall(function() return ps:AttachActor(child, parent, false) end)
    return ok and done ~= false
end

-- Kept out of the save (a guest's copy: the host's world is the one saved).
function M.keepOut(a)
    local ps = sub()
    return ps ~= nil and pcall(function() ps:SetActorNonPersistent(a) end)
end

-- The dismantle tool, the Rhino grinder and the recycler all ask the game's
-- BP_VoyageEffectSubsystem:CanRecycle first, which answers false for an actor
-- tagged NoRecycle (meigrafd's fork 0.3.37). The guest's tool emptied the copy of
-- the host's backpack on the host's puppet onto the ground (his report
-- 20261220-211952).
M.NO_RECYCLE = "NoRecycle"
function M.keepWhole(a)
    local ok, err = pcall(function()
        local has = false
        a.Tags:ForEach(function(_, e)
            if e:get():ToString() == M.NO_RECYCLE then has = true end
        end)
        if not has then a.Tags[#a.Tags + 1] = FName(M.NO_RECYCLE) end
    end)
    return ok, err
end

function M.allowRecycle(a)
    return pcall(function()
        local rest = {}
        a.Tags:ForEach(function(_, e)
            local t = e:get():ToString()
            if t ~= M.NO_RECYCLE then rest[#rest + 1] = t end
        end)
        a.Tags:Empty()
        for i, t in ipairs(rest) do a.Tags[i] = FName(t) end
    end)
end

function M.detach(child)
    local ps = sub()
    return ps ~= nil and pcall(function() ps:DetachActor(child, false) end)
end

return M
