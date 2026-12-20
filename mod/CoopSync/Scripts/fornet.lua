-- meigrafd's modules (codelocks, portals, mapmarks, sigsync) are written for
-- his net.lua with up to eight players: player numbers, sendHost/sendTo and
-- an object store. Here there are two players, so every message goes to the
-- other one, the host is player 1 and the guest player 2.
local M = { HOST = 1 }

local net, lobby
local stored = {}       -- kind -> key -> the fields after the key, "|"-joined

local function remember(kind, key, ...)
    if kind ~= "sigset" or key == nil then return end
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if v ~= nil then parts[#parts + 1] = tostring(v) end
    end
    stored[kind] = stored[kind] or {}
    stored[kind][key] = table.concat(parts, "|")
end

function M.send(kind, ...)
    remember(kind, ...)
    return net.send(kind, ...)
end

function M.sendHost(kind, ...) return M.send(kind, ...) end
function M.sendTo(_, kind, ...) return M.send(kind, ...) end

function M.stateValue(kind, key)
    return stored[kind] and stored[kind][key]
end

-- The sender of a message from the other game, as his modules expect it.
function M.from(msg)
    msg.from = lobby.role() == "host" and 2 or 1
    if msg[1] == "sigset" and msg[5] == "" then msg[5] = nil end
    if msg[1] == "sigset" then
        local fields = {}
        for i = 4, 5 do if msg[i] ~= nil and msg[i] ~= "" then fields[#fields + 1] = msg[i] end end
        stored.sigset = stored.sigset or {}
        stored.sigset[msg[3]] = table.concat(fields, "|")
    end
    return msg
end

local MODS = { "codelocks", "portals", "mapmarks", "sigsync" }
local KINDS = {
    lock = true, lockask = true, locks = true,
    mapmark = true, markask = true, marks = true,
    pta = true, ptask = true, ptas = true, ptd = true, pto = true, ptc = true, ptx = true,
    sigset = true, sensv = true,
    rkhatch = true, rkst = true, rkact = true,
}

function M.handle(msg)
    if not KINDS[msg[1]] then return false end
    M.from(msg)
    for _, name in ipairs(MODS) do
        if require(name).handle(msg) then return true end
    end
    require("rocket").handle(msg)
    return true
end

-- Host: the guest's world has settled (power.lua's "ready").
function M.ready()
    if lobby.role() ~= "host" then return end
    require("rocket").handle(M.from({ "ready", "" }))
end

function M.tick()
    local role = lobby.role()
    M.me = role == "host" and 1 or (role == "guest" and 2 or nil)
    if not M.me then return end
    local t = os.clock()
    for _, name in ipairs(MODS) do require(name).tick(t) end
    require("notice").tick(t, true)
    local rocket = require("rocket")
    rocket.setHost(role == "host")
    rocket.tick()
end

function M.reset()
    stored = {}
    for _, name in ipairs(MODS) do require(name).reset() end
    require("notice").reset()
    require("rocket").reset()
end

function M.init(netModule, lobbyModule, logFn, localPC)
    net, lobby = netModule, lobbyModule
    require("codelocks").init(M, lobbyModule, logFn)
    require("portals").init(M, lobbyModule, logFn)
    require("mapmarks").init(M, lobbyModule, logFn)
    require("sigsync").init(M, logFn, localPC)
    require("notice").init(logFn, localPC)
    require("rocket").init(M, logFn, os.clock, false)
    require("quests").peerName = function() return lobby.peerName or "?" end
end

return M
