-- Door sync: both players may open and close doors. Every BP_DoorBase_C is polled
-- (wanted state and position), since a door dragged by hand does not always go
-- through a hookable function. A changed wanted state is sent as open/closed, a
-- moving position as the position; the receiver glides toward it instead of
-- jumping, and stays quiet for a while afterwards so the change is not echoed.
-- Doors are matched by object path, the same in both games (same save).
-- Model: Not The Last Caretaker (docs/andra-moddar.md).
-- Locks (VoyageDoorActor.Locked) are set by quest logic (BP_QuestLogic_Set_Door_Locked_C)
-- in the game whose quest moved on, and are polled and sent the same way (doorlock);
-- a lock for a door not loaded here waits until it is (bench 2026-12-15).
local M = {}

local DOOR = "/Game/Blueprints/Modules/Utility/Door/BP_DoorBase.BP_DoorBase_C"
local QUIET = 0.6
local POS_EPS = 0.004
local POS_EVERY = 0.06
local PER_TICK = 40

local net, log
local doors, order, scanAt, cursor = {}, {}, -100, 1
local missing = {}
local pendingLock = {}      -- path -> locked, for doors not loaded here yet
local pendingOpen = {}      -- path -> open, for doors not loaded here yet (user 2026-12-17)

local function applyLock(d, locked)
    if (d.a.Locked == true) == locked then return end
    d.a:SetDoorLocked(locked)
    d.locked = locked
    log("dörr %s: %s av den andra", d.path, locked and "låst" or "upplåst")
end

local function now() return os.clock() end

local function pathOf(door)
    return door:GetFullName():match("%S+%s+(%S+)")
end

-- DoorStateDesired: 0 closed, 1 opening, 2 open, 3 closing.
local function wantOpen(door)
    local d = door.DoorStateDesired
    if d == 1 or d == 2 then return 1 elseif d == 0 or d == 3 then return 0 end
    return nil
end

local function rescan()
    scanAt = now()
    local cls = StaticFindObject(DOOR)
    if not (cls and cls:IsValid()) then return end
    local seen = {}
    for _, a in ipairs(FindAllOf("BP_DoorBase_C") or {}) do
        pcall(function()
            if not a:IsValid() or a:GetFullName():find("Default__", 1, true) then return end
            local path = pathOf(a)
            seen[path] = true
            local d = doors[path]
            if d and d.a:IsValid() and d.a:GetAddress() == a:GetAddress() then return end
            doors[path] = { a = a, path = path, want = wantOpen(a), last = a.DoorPosition, quiet = 0, next = 0, locked = a.Locked == true }
            if pendingLock[path] ~= nil then
                applyLock(doors[path], pendingLock[path])
                pendingLock[path] = nil
            end
            if pendingOpen[path] ~= nil then
                local open = pendingOpen[path]
                pendingOpen[path] = nil
                M.handle({ "doorstate", "", path, open and "2" or "0" })
                log("dörr %s: väntande läge satt (%s)", path, open and "öppen" or "stängd")
            end
        end)
    end
    order = {}
    for path in pairs(doors) do
        if seen[path] then order[#order + 1] = path else doors[path] = nil end
    end
end

local function hasPower(door)
    local ok, on = pcall(function()
        local m = door.ModuleComponent
        return m and m:IsValid() and m:HasPower()
    end)
    return ok and on
end

local function glide(d, t)
    local p = d.a.DoorPosition
    -- Grabbed here in the meantime: the local hand wins.
    if d.lastSet and math.abs(p - d.lastSet) > 0.2 then
        d.target, d.lastSet = nil, nil
        d.last, d.quiet = p, t + QUIET
        return
    end
    local diff = d.target - p
    if math.abs(diff) < POS_EPS then
        if p ~= d.target then d.a:SetDoorPosition(d.target, true) end
        d.target, d.lastSet = nil, nil
    else
        local n = p + diff * 0.45
        if math.abs(d.target - n) < 0.01 then n = d.target end
        d.a:SetDoorPosition(n, true)
        d.lastSet = n
    end
    d.last, d.quiet = d.a.DoorPosition, t + QUIET
end

local function poll(d, t)
    local locked = d.a.Locked == true
    if locked ~= d.locked then
        d.locked = locked
        net.send("doorlock", d.path, locked and "1" or "0")
        log("dörr %s %s här, skickas", d.path, locked and "låstes" or "låstes upp")
    end
    local w = wantOpen(d.a)
    if w ~= nil and w ~= d.want then
        d.want = w
        if t >= d.quiet then net.send("doorstate", d.path, w == 1 and "2" or "0") end
    end
    local p = d.a.DoorPosition
    if not d.last then d.last = p return end
    if math.abs(p - d.last) > POS_EPS or (p ~= d.last and (p <= 0 or p >= 1)) then
        if t < d.quiet then
            d.last = p
        elseif t >= d.next then
            d.last, d.next = p, t + POS_EVERY
            net.send("doorpos", d.path, string.format("%.4f", p))
            -- One line per drag: an unpowered door pulled by hand at a new game's start
            -- did not open for the other (user 2026-12-17), and nothing showed it.
            if t - (d.dragLog or -100) > 3 then log("dörr %s dras här: %.2f, ström %s", d.path, p, tostring(hasPower(d.a))) end
            d.dragLog = t
        end
    end
end

function M.init(netModule, logFn)
    net, log = netModule, logFn
end

-- Elevators (MovingPlatform_C). Their buttons are plain switches synced by
-- power.lua, so each game runs the ride itself (bench 2026-12-05: Up on the host
-- moved both). Pressed a little apart in time, Stop leaves them at different
-- heights; the host sends where each elevator stopped (liftpos) and the guest
-- moves its own there once it has stopped too.
M.host = false
local lifts, liftScan, liftAt = {}, -100, 0

-- Stopped is read from the distance, not the component's State (0 at an end,
-- 1 moving, 3 stopped half-way on the bench 2026-12-05).
local function liftPlace(l)
    local d = l.want
    l.want = nil
    if math.abs(l.a.PlatformDistance - d) < 5 then return end
    local from = l.a.PlatformDistance
    l.a.PlatformDistance = d
    l.a.MovingPlatformComponent:UpdatePlatformLocation()
    l.d = l.a.PlatformDistance
    log("hiss %s: stannade på %.0f här, %.0f hos värden, flyttad", l.name, from, d)
end

local function liftTick(t)
    if t - liftAt < 0.25 then return end
    liftAt = t
    if t - liftScan > 5 then
        liftScan = t
        local seen = {}
        for _, a in ipairs(FindAllOf("MovingPlatform_C") or {}) do
            pcall(function()
                if not a:IsValid() or a:GetFullName():find("Default__", 1, true) then return end
                local path = pathOf(a)
                seen[path] = true
                local l = lifts[path]
                if not (l and l.a:IsValid() and l.a:GetAddress() == a:GetAddress()) then
                    lifts[path] = { a = a, name = a:GetFName():ToString(), d = a.PlatformDistance, moving = false, want = l and l.want }
                end
            end)
        end
        for path in pairs(lifts) do if not seen[path] then lifts[path] = nil end end
    end
    for path, l in pairs(lifts) do
        local ok, err = pcall(function()
            if not l.a:IsValid() then lifts[path] = nil return end
            local d = l.a.PlatformDistance
            local moving = l.d ~= nil and math.abs(d - l.d) > 0.5
            if M.host then
                if l.moving and not moving then net.send("liftpos", path, string.format("%.1f", d)) end
            elseif not moving and l.want then
                liftPlace(l)
                d = l.d
            end
            l.d, l.moving = d, moving
        end)
        if not ok then lifts[path] = nil log("hissfel %s: %s", path, tostring(err)) end
    end
end

function M.flush()
    local t = now()
    liftTick(t)
    if t - scanAt > 5 then rescan() end
    local n = #order
    if n == 0 then return end
    for _, d in pairs(doors) do
        if d.target then
            local ok, err = pcall(glide, d, t)
            if not ok then d.target = nil log("dörrfel glid %s: %s", d.path, tostring(err)) end
        end
    end
    for _ = 1, math.min(n, PER_TICK) do
        if cursor > n then cursor = 1 end
        local d = doors[order[cursor]]
        cursor = cursor + 1
        if d and not d.target then
            local ok = pcall(function()
                if d.a:IsValid() then poll(d, t) end
            end)
            if not ok then doors[d.path] = nil end
        end
    end
end

local function findDoor(path)
    local d = doors[path]
    if d and d.a:IsValid() then return d end
    local a = StaticFindObject(path)
    if a and a:IsValid() then
        d = { a = a, path = path, want = wantOpen(a), last = a.DoorPosition, quiet = 0, next = 0, locked = a.Locked == true }
        doors[path] = d
        order[#order + 1] = path
        return d
    end
    if not missing[path] then
        missing[path] = true
        log("dörr saknas här: %s", path)
    end
    return nil
end

local function handleLift(msg)
    local d = tonumber(msg[4])
    if M.host or not d then return end
    local l = lifts[msg[3]]
    if not l then
        local a = StaticFindObject(msg[3])
        if not (a and a:IsValid()) then return end
        l = { a = a, name = a:GetFName():ToString(), moving = false }
        lifts[msg[3]] = l
    end
    l.want = d
    local ok, err = pcall(function()
        if not l.moving then liftPlace(l) end
    end)
    if not ok then log("hissfel %s: %s", msg[3], tostring(err)) end
end

function M.handle(msg)
    local kind = msg[1]
    if kind == "liftpos" then handleLift(msg) return true end
    if kind == "doorlock" then
        local locked = msg[4] == "1"
        local a = StaticFindObject(msg[3])
        if not (a and a:IsValid()) then pendingLock[msg[3]] = locked return true end
        local d = doors[msg[3]] or { a = a, path = msg[3] }
        local ok, err = pcall(applyLock, d, locked)
        if not ok then log("dörrfel lås: %s", tostring(err)) end
        return true
    end
    if kind ~= "doorstate" and kind ~= "doorpos" then return false end
    local d = findDoor(msg[3])
    if not d then
        local v = tonumber(msg[4])
        if kind == "doorstate" and v then pendingOpen[msg[3]] = v == 1 or v == 2 end
        if kind == "doorpos" and v then pendingOpen[msg[3]] = v > 0.5 end
        return true
    end
    local v = tonumber(msg[4])
    if not v then return true end
    local ok, err = pcall(function()
        local t = now()
        if kind == "doorpos" then
            if v < 0 or v > 1 then return end
            if t - (d.dragGot or -100) > 3 then log("dörr %s dras av den andra: %.2f, här %.2f", d.path, v, d.a.DoorPosition) end
            d.dragGot = t
            d.target, d.lastSet = v, nil
            d.quiet = t + QUIET
            return
        end
        -- Older versions sent the raw state; 1 and 2 both mean open.
        local open = v == 1 or v == 2
        d.want = open and 1 or 0
        d.quiet = t + QUIET
        if d.target then return end
        d.a:SetDoorState(open and 2 or 0)
        if not hasPower(d.a) then d.a:SetDoorPosition(open and 1.0 or 0.0, true) end
        d.last = d.a.DoorPosition
    end)
    if not ok then log("dörrfel %s: %s", kind, tostring(err)) end
    return true
end

-- A new world in the same game run.
function M.reset()
    doors, order, scanAt, cursor, missing = {}, {}, -100, 1, {}
    pendingLock, pendingOpen = {}, {}
    lifts, liftScan, liftAt = {}, -100, 0
end

return M
