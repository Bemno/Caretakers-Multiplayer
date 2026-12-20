-- Multiplayer options (user 2026-12-07): settings the host chooses for both games.
-- Each player's own choices are saved in io/<role>/installningar.txt and used when
-- they host; the host sends its choices at every join and change (opts|0|k=v,...),
-- and a guest uses those while it plays in the host's world.
local M = {}
local T = require("text")

-- A click moves a setting to its next value. Add new settings here and read them
-- with M.get(key, role == "guest").
M.DEFS = {
    -- Minutes between the host's saves; the guest saves when the host has. 0 = never.
    { key = "autosave", values = { 5, 10, 15, 20, 30, 0 }, default = 10, text = "opt_autosave", zeroText = "opt_autosave_never",
      header = "opt_autosave_h", valueText = "opt_minutes", zeroValueText = "opt_never", help = "help_autosave" },
    -- Players hurt each other with weapons (user 2026-12-07). 0 = off. Hidden until weapons
    -- can hit the puppet: its capsule answers only Pawn and it cannot be damaged (2026-12-19).
    { key = "friendlyfire", hidden = true, values = { 0, 1 }, default = 0, text = "opt_ff_on", zeroText = "opt_ff_off",
      header = "opt_ff_h", valueText = "opt_on", zeroValueText = "opt_off", help = "help_ff" },
    -- The other player's name above their head, through walls (user 2026-12-20).
    -- Personal: each player chooses, the host's value never applies to the guest.
    { key = "names", personal = true, values = { 1, 0 }, default = 1, text = "opt_names_on", zeroText = "opt_names_off",
      header = "opt_names_h", valueText = "opt_on", zeroValueText = "opt_off", help = "help_names" },
}

local net, log, path
local own, host = {}, nil

local function def(key)
    for _, d in ipairs(M.DEFS) do if d.key == key then return d end end
end

local function valid(d, v)
    for _, x in ipairs(d.values) do if x == v then return true end end
    return false
end

local function encode(t)
    local out = {}
    for _, d in ipairs(M.DEFS) do out[#out + 1] = d.key .. "=" .. tostring(t[d.key] or d.default) end
    return table.concat(out, ",")
end

local function decode(s)
    local t = {}
    for k, v in (s or ""):gmatch("([%w_]+)=([^,]*)") do
        local d = def(k)
        local n = tonumber(v)
        if d and n and valid(d, n) then t[k] = n end
    end
    return t
end

function M.init(netModule, logFn, ioName)
    net, log = netModule, logFn
    path = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/installningar.txt"
    local f = io.open(path, "r")
    if f then
        own = decode(f:read("*l"))
        f:close()
    end
    log("inställningar: %s", encode(own))
end

function M.get(key, asGuest)
    local d = def(key)
    if asGuest and not d.personal and host and host[key] ~= nil then return host[key] end
    local v = own[key]
    if v == nil then v = d.default end
    return v
end

function M.text(key, asGuest)
    local d, v = def(key), M.get(key, asGuest)
    if v == 0 and d.zeroText then return T(d.zeroText) end
    return T(d.text, v)
end

-- Sent by the host to a guest that has joined, and again after every change.
function M.send()
    net.send("opts", encode(own))
end

-- The value alone, for the multiplayer window's list box (its header names the setting).
function M.valueText(key, v)
    local d = def(key)
    if v == 0 and d.zeroValueText then return T(d.zeroValueText) end
    return T(d.valueText, v)
end

local function store(key, v)
    own[key] = v
    local f = io.open(path, "w")
    if f then f:write(encode(own)) f:close() end
    log("inställning %s = %s", key, tostring(own[key]))
    if not def(key).personal then M.send() end
end

function M.personal(key)
    local d = def(key)
    return d ~= nil and d.personal == true
end

function M.cycle(key)
    local d = def(key)
    local cur = M.get(key)
    local i = 1
    for n, x in ipairs(d.values) do if x == cur then i = n end end
    store(key, d.values[i % #d.values + 1])
end

function M.set(key, v)
    local d = def(key)
    if d and valid(d, v) and v ~= M.get(key) then store(key, v) end
end

-- A guest leaving the host's world goes back to its own choices.
function M.forgetHost() host = nil end

function M.handle(msg)
    if msg[1] ~= "opts" then return false end
    host = decode(msg[3])
    log("värdens inställningar: %s", encode(host))
    return true
end

return M
