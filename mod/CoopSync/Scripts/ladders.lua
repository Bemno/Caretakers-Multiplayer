-- Extendable ladders (BP_Ladder_Extendable_C and _Wall_C): one player extending a
-- ladder extends it for the other too (user 2026-11-30). Ladders are placed in the
-- level with the same _UAID_ path in both games. The state is polled: Extend() is
-- reached from the interaction, from damage (ExtendWhenDamaged) and from a push, and
-- the receiver calls Extend() itself (bench 2026-11-30: false -> true in 4 s).
local M = {}

local CLASS = "BP_Ladder_Extendable_C"
local CHECK_EVERY = 1
local LIST_EVERY = 15

local net, log
local ladders = {}          -- path -> last seen IsExtended
local pending = {}          -- path -> true: extended by the other player, not loaded here yet
local lastCheck, lastList = -100, -100

local function pathOf(l)
    return l:GetFullName():match("%S+%s+(%S+)")
end

local function relist(t)
    lastList = t
    for _, l in ipairs(FindAllOf(CLASS) or {}) do
        pcall(function()
            if not l:IsValid() then return end
            local p = pathOf(l)
            if p and not p:find("Default__", 1, true) and ladders[p] == nil then
                ladders[p] = l.IsExtended == true
                if pending[p] then
                    pending[p], ladders[p] = nil, true      -- true first: not sent back
                    if not (l.IsExtended or l.IsExtending) then
                        l:Extend()
                        log("stege fälld av den andra tidigare: %s", p:match("[^.]+$"))
                    end
                end
            end
        end)
    end
end

function M.init(netModule, logFn)
    net, log = netModule, logFn
end

function M.tick(t)
    if t - lastList >= LIST_EVERY then relist(t) end
    if t - lastCheck < CHECK_EVERY then return end
    lastCheck = t
    for p, was in pairs(ladders) do
        local l = StaticFindObject(p)
        if l and l:IsValid() then
            local now = l.IsExtended == true or l.IsExtending == true
            if now and not was then
                net.send("ladder", p)
                log("stege fälld här, skickad: %s", p:match("[^.]+$"))
            end
            ladders[p] = now
        else
            ladders[p] = nil
        end
    end
end

function M.handle(msg)
    if msg[1] ~= "ladder" then return false end
    local l = StaticFindObject(msg[3])
    if not (l and l:IsValid()) then
        if msg[3] then pending[msg[3]] = true end
        log("stege saknas här än: %s", tostring(msg[3]))
        return true
    end
    ladders[msg[3]], pending[msg[3]] = true, nil
    if l.IsExtended or l.IsExtending then return true end
    local ok, err = pcall(function() l:Extend() end)
    log("stege fälld av den andra: %s %s", msg[3]:match("[^.]+$"), ok and "ok" or tostring(err))
    return true
end

function M.reset()
    ladders, pending, lastCheck, lastList = {}, {}, -100, -100
end

return M
