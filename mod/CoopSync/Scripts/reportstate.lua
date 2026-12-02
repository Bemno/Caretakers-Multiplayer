-- What a bug report carries besides the logs (user 2026-12-02): header fields
-- (fps, round trip, window), a picture of the game when it is sent (the own
-- player, the boats) and what the player did in the last 30 s. Most reports
-- needed a question back about these.
local M = {}
local bugreport = require("bugreport")
local boat = require("boat")
local gear = require("gear")
local vehicles = require("vehicles")

local localPC, puppetFn, roleFn, levelFn, rttFn
local WINDOW_MODES = { [0] = "fullscreen", [1] = "borderless", [2] = "windowed" }
local GRAB = "/Script/Voyage.PhysicsGrabComponent"

local function className(o) return o:GetClass():GetFName():ToString() end

local function heldClass(pawn)
    local g = pawn:GetComponentByClass(StaticFindObject(GRAB))
    if not (g and g:IsValid() and g:IsGrabbing()) then return nil end
    local c = g.GrabbedComponent:Get()
    local o = c and c:IsValid() and c:GetOwner()
    return o and o:IsValid() and className(o) or "?"
end

-- The own player as short words; each change is noted for the report.
local function playerState()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return { pawn = "ingen" } end
    local st = { pawn = className(pawn) }
    pcall(function() st.held = heldClass(pawn) end)
    pcall(function()
        -- EMovementMode: 3 falling, 4 swimming (IsSwimming is not callable through UE4SS).
        local mode = pawn.CharacterMovement.MovementMode
        st.swim = mode == 4 or nil
        st.fall = mode == 3 or nil
        local mb = pawn.BasedMovement.MovementBase
        st.on = mb and mb:IsValid() and className(mb:GetOwner()) or nil
    end)
    st.weapon = gear.weaponInHand and true or nil
    return st
end

local function describePlayer()
    local st = playerState()
    local parts = { st.pawn }
    if st.held then parts[#parts + 1] = "håller " .. st.held end
    if st.weapon then parts[#parts + 1] = "vapen i handen" end
    if st.swim then parts[#parts + 1] = "simmar" end
    if st.fall then parts[#parts + 1] = "faller" end
    parts[#parts + 1] = "står på " .. (st.on or "inget")
    local pawn = localPC().Pawn
    if pawn and pawn:IsValid() then
        local l = pawn:K2_GetActorLocation()
        parts[#parts + 1] = string.format("plats %.0f %.0f %.0f", l.X, l.Y, l.Z)
        local puppet = puppetFn()
        if puppet and puppet:IsValid() then
            local p = puppet:K2_GetActorLocation()
            parts[#parts + 1] = string.format("%.1f m från den andra", math.sqrt((l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2) / 100)
        end
    end
    if vehicles.peerSeated() then parts[#parts + 1] = "den andra sitter i ett fordon" end
    return table.concat(parts, ", ")
end

local NOTE_WORDS = {
    pawn = function(v) return "styr nu " .. v end,
    held = function(v) return v and ("tog " .. v) or "släppte det som hölls" end,
    swim = function(v) return v and "började simma" or "slutade simma" end,
    on = function(v) return "står nu på " .. (v or "inget") end,
    weapon = function(v) return v and "tog fram vapen" or "lade undan vapen" end,
}
local noteWas, noteAt, mooredWas = nil, 0, nil

-- Once a second while in a world.
function M.tick()
    if os.clock() - noteAt < 1 then return end
    noteAt = os.clock()
    local st = playerState()
    if noteWas then
        for k, words in pairs(NOTE_WORDS) do
            if st[k] ~= noteWas[k] then bugreport.note(words(st[k])) end
        end
    end
    noteWas = st
    if mooredWas ~= nil and boat.moored ~= mooredWas then bugreport.note(boat.moored and "båten förtöjd" or "förtöjningen släppt") end
    mooredWas = boat.moored
end

function M.init(localPCFn, puppetFunc, roleFunc, levelFunc, rttFunc)
    localPC, puppetFn, roleFn, levelFn, rttFn = localPCFn, puppetFunc, roleFunc, levelFunc, rttFunc
    bugreport.addHeader(function() return boat.fps and string.format("fps=%.0f", boat.fps) end)
    bugreport.addHeader(function()
        local r = rttFn()
        return r and string.format("rtt=%.0f/%.0fms", r.avg, r.max)
    end)
    bugreport.addHeader(function()
        local s = StaticFindObject("/Script/Engine.Default__GameUserSettings"):GetGameUserSettings()
        local r = s:GetScreenResolution()
        return string.format("window=%s %dx%d", WINDOW_MODES[s:GetFullscreenMode()] or "?", r.X, r.Y)
    end)
    bugreport.addState("roll", function() return string.format("%s, värld %s", tostring(roleFn()), tostring(levelFn())) end)
    bugreport.addState("jag", describePlayer)
    bugreport.addState("båt", boat.describe)
end

return M
