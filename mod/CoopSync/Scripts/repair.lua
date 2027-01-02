-- Repairs. A module (a broken solar panel on a quay) repaired in one game
-- stayed broken in the other (2026-11-16). Modules near the own player are
-- watched; when one's durability rises the new value is sent (rep) and the
-- other game repairs its module up to it with the game's own Repair.
-- Durability lost over time is left to each game; a sudden fall (a module that
-- breaks) is sent the same way and the other game breaks its module down to it:
-- the boat's diesel engine was broken in one game only (user 2026-12-17).
local M = {}

local native = require("native")

local MODULE_CLASS = "/Script/Voyage.VoyageModuleComponent"
local NEAR = 2000           -- cm: repairing is done standing next to a module
local SCAN_EVERY = 5
local POLL_EVERY = 0.5
local RISE = 0.5            -- durability units counted as a repair
local FALL = 0.2            -- share of the maximum lost within one poll counted as breaking

local net, log, localPC, now, props, boxes
local near = {}             -- module component path -> last durability seen
local lastScan, lastPoll = -100, -100
local ECHO_SECONDS = 2
local echo = {}             -- module component path -> { value, untilT }: set from the other game

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

local function scan()
    lastScan = now()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    local p = pawn:K2_GetActorLocation()
    local found = {}
    -- 0x30: no class defaults or templates (see boxes.scan); the name check stays.
    local ok, comps = pcall(native.all, "VoyageModuleComponent", 0x30)
    for _, c in ipairs((ok and comps) or {}) do
        pcall(function()
            if not c:IsValid() then return end
            -- Templates first: calls on them have crashed the game.
            local path = pathOf(c)
            if path:find("Default__", 1, true) or path:find("_GEN_VARIABLE", 1, true) then return end
            local owner = c:GetOwner()
            if not (owner and owner:IsValid()) then return end
            local l = owner:K2_GetActorLocation()
            if (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2 < NEAR * NEAR then
                found[path] = near[path] or c:GetDurability()
            end
        end)
    end
    near = found
end

local function poll()
    lastPoll = now()
    for path, last in pairs(near) do
        local c = StaticFindObject(path)
        if c and c:IsValid() then
            local ok, d = pcall(function() return c:GetDurability() end)
            if ok and d then
                local okM, max = pcall(function() return c:GetMaxDurability() end)
                local fell = okM and max and max > 0 and d < last - FALL * max
                -- Only for a moment: kept for good, an own repair to the same value was never sent.
                local e = echo[path]
                if e and now() > e.untilT then e, echo[path] = nil, nil end
                if (d > last + RISE or fell) and not (e and math.abs(e.value - d) < RISE) then
                    local id = boxes.idOfActor(c:GetOwner())
                    if id then
                        net.send("rep", props.wire(id), string.format("%.2f", d))
                        log("%s: %s %.1f -> %.1f av %.1f, skickad", fell and "trasig" or "lagning",
                            c:GetOwner():GetFName():ToString(), last, d, c:GetMaxDurability())
                    end
                end
                near[path] = d
            end
        else
            near[path] = nil
        end
    end
end

local function apply(id, target)
    local pc = props.findById(id)
    local owner = pc and pc:IsValid() and pc:GetOwner()
    if not (owner and owner:IsValid()) then log("lagning: modul %s finns inte här", tostring(id)) return end
    local c = owner:GetComponentByClass(StaticFindObject(MODULE_CLASS))
    if not (c and c:IsValid()) then log("lagning: %s har ingen modulkomponent", tostring(id)) return end
    local before = c:GetDurability()
    local path = pathOf(c)
    if before > target + RISE then
        echo[path] = { value = target, untilT = now() + ECHO_SECONDS }
        local ok, err = pcall(function() c:Break(before - target) end)
        local after = c:GetDurability()
        if near[path] then near[path] = after end
        log("trasig: %s %.1f -> %.1f (mål %.1f, trasig %s): %s", owner:GetFName():ToString(), before, after, target,
            tostring(c:IsBroken()), ok and "ok" or tostring(err))
        return
    end
    if before >= target - 0.1 then return end
    echo[path] = { value = target, untilT = now() + ECHO_SECONDS }
    local ok, err = pcall(function() c:Repair(target - before) end)
    local after = c:GetDurability()
    -- Repair may take a share instead of units; then the rest goes in once more.
    if ok and after < target - 0.1 and after > before then
        pcall(function() c:Repair((target - after) * (target - before) / (after - before)) end)
        after = c:GetDurability()
    end
    if near[path] then near[path] = after end
    log("lagning: %s %.1f -> %.1f (mål %.1f, trasig %s): %s", owner:GetFName():ToString(), before, after, target,
        tostring(c:IsBroken()), ok and "ok" or tostring(err))
end

function M.init(netModule, logFn, localPCFn, nowFn, propsModule, boxesModule)
    net, log, localPC, now, props, boxes = netModule, logFn, localPCFn, nowFn, propsModule, boxesModule
end

function M.reset() near, echo, lastScan, lastPoll = {}, {}, -100, -100 end

function M.tick()
    if now() - lastScan >= SCAN_EVERY then scan() end
    if now() - lastPoll >= POLL_EVERY then poll() end
end

function M.handle(msg)
    if msg[1] ~= "rep" then return false end
    apply(msg[3], tonumber(msg[4]) or 0)
    return true
end

return M
