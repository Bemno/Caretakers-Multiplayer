-- A guest far from the host (idea and numbers from meigrafd's fork, 0.3.x):
-- creatures, swarms, egg sacks and floating loot are the host's, the guest's
-- own spawners are stopped and what its game makes anyway is removed. The
-- host's game simulates around its own player, so a guest that sailed off met
-- no creature at all (bench 2026-12-09: the spawners near the host's puppet
-- stay idle too).
--
-- A guest more than FAR cm from the host's puppet for HOLD s is alone: its own
-- game makes and keeps its creatures and loot there (npc.lua, swarms.lua and
-- ocean.lua ask M.on()). Back within NEAR cm the host's apply again and the
-- modules' usual clean-up removes the guest's own ones.
local M = { FAR = 60000, NEAR = 45000, HOLD = 5, EVERY = 0.5 }

local log, localPC, roleFn, puppetFn
local S = { alone = false, farSince = nil, at = -100 }

function M.init(logFn, localPCFn, roleFunction, puppetFunction)
    log, localPC, roleFn, puppetFn = logFn, localPCFn, roleFunction, puppetFunction
end

local function hostDistance()
    local me, host = localPC().Pawn, puppetFn()
    if not (me and me:IsValid() and host and host:IsValid()) then return nil end
    local a, b = me:K2_GetActorLocation(), host:K2_GetActorLocation()
    return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2)
end

local function update()
    if roleFn() ~= "guest" then S.alone, S.farSince = false, nil return end
    local ok, d = pcall(hostDistance)
    if not ok or not d then return end
    local now = os.clock()
    if S.alone then
        if d < M.NEAR then
            S.alone, S.farSince = false, nil
            log("ensam: nära värden igen (%.0f m), värdens varelser gäller", d / 100)
        end
    elseif d <= M.FAR then
        S.farSince = nil
    else
        S.farSince = S.farSince or now
        if now - S.farSince >= M.HOLD then
            S.alone = true
            log("ensam: %.0f m från värden, egna varelser och eget skräp här", d / 100)
        end
    end
end

function M.on()
    local t = os.clock()
    if t - S.at >= M.EVERY then
        S.at = t
        update()
    end
    return S.alone
end

function M.reset() S.alone, S.farSince, S.at = false, nil, -100 end

return M
