-- Bug reports. coopnet copies, cleans, packs and posts the logs (report.py);
-- this sends the request and keeps the state the menus show. During a session
-- the other game is asked to send its own logs under the same id. Not connected, or
-- no answer, it is asked when the same two play together again: a report from a player
-- alone at the title screen came without the other's logs (20261226-034557-8899). The
-- other's coopnet keeps its last three runs and sends them along.
local M = {}
local T = require("text")
local net = require("net")
local lobby = require("lobby")
local hostlost = require("hostlost")
local okRelease, RELEASE = pcall(require, "release")

local log = function() end
local state, detail = "", ""
local sentAt = 0
-- coopnet answers sent or failed; none means coopnet is not running.
local ANSWER_WAIT = 90
local disabled = false
M.pendingCrash = false   -- the last run crashed and its report is not sent
M.pendingLast = false    -- the last run's logs are kept and not sent
M.inWorld = false        -- a world was played this run: "now" holds its logs


local function clean(s) return ((s or ""):gsub("[|\r\n,]", " ")) end

local function peerConnected()
    return lobby.role() ~= nil and lobby.peerName ~= nil and hostlost.since() < 15
end

-- owed: reports whose other half has not come, { id, text, name, at, tries }. In a file:
-- after a crash the two meet again in another run of the game.
local PARTNER_DAYS, OWED_DAYS, MAX_TRIES, MAX_OWED = 3, 7, 2, 5
local ASK_AFTER, ASK_GAP = 5, 60
local owedPath
local partner, partnerAt = nil, 0
local owed, askAt, askedAt = {}, nil, {}
local asked = {}                -- ids the other game asked for: answered once its logs are up

local function saveOwed()
    local f = owedPath and io.open(owedPath, "w")
    if not f then return end
    if partner then f:write("partner|", partner, "|", partnerAt, "\n") end
    for _, o in ipairs(owed) do f:write(table.concat({ "owed", o.id, o.name, o.at, o.tries, o.text }, "|"), "\n") end
    f:close()
end

function M.init(logFn, ioName)
    log = logFn
    if not ioName then return end
    owedPath = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/rapport_andra.txt"
    local f = io.open(owedPath, "r")
    if not f then return end
    for line in f:lines() do
        local name, at = line:match("^partner|([^|]+)|(%d+)")
        if name then partner, partnerAt = name, tonumber(at) end
        local id, who, t, tries, text = line:match("^owed|([%w%-]+)|([^|]+)|(%d+)|(%d+)|(.*)$")
        if id and os.time() - tonumber(t) < OWED_DAYS * 86400 then
            owed[#owed + 1] = { id = id, name = who, at = tonumber(t), tries = tonumber(tries), text = text }
        end
    end
    f:close()
end

local function met(name)
    if name ~= partner or os.time() - partnerAt > 600 then
        partner, partnerAt = name, os.time()
        saveOwed()
    end
    askAt = askAt or os.time() + ASK_AFTER
end

local function ask(o)
    o.tries, askedAt[o.id] = o.tries + 1, os.time()
    net.send("bugreport", o.id, o.text)
end

local function askOwed()
    if not (askAt and os.time() >= askAt) then return end
    askAt = nil
    local keep = {}
    for _, o in ipairs(owed) do
        if o.name == partner and os.time() - (askedAt[o.id] or 0) >= ASK_GAP then
            ask(o)
            log("felrapport %s: den andras loggar begärs nu", o.id)
        end
        -- An older version sends its logs without answering.
        if o.tries < MAX_TRIES then keep[#keep + 1] = o end
    end
    owed = keep
    saveOwed()
end

-- What the report adds besides the logs: short fields for the header, a picture
-- of the game when it is sent, and what this player did in the last 30 s. Most
-- reports needed a question back about these (user 2026-12-02).
local headerFns, stateFns = {}, {}
local notes, NOTE_SECONDS, NOTE_MAX = {}, 30, 100

function M.addHeader(fn) headerFns[#headerFns + 1] = fn end
function M.addState(name, fn) stateFns[#stateFns + 1] = { name, fn } end

function M.note(text)
    notes[#notes + 1] = { os.time(), text }
    if #notes > NOTE_MAX then table.remove(notes, 1) end
end

local function extraHeader()
    local out = {}
    for _, fn in ipairs(headerFns) do
        local ok, s = pcall(fn)
        if ok and s and s ~= "" then out[#out + 1] = (tostring(s):gsub("[|\r\n]", " ")) end
    end
    return #out > 0 and (" " .. table.concat(out, " ")) or ""
end

local function logPicture()
    log("läge vid rapport:")
    for _, s in ipairs(stateFns) do
        local ok, v = pcall(s[2])
        log("  %s: %s", s[1], ok and tostring(v) or ("fel: " .. tostring(v)))
    end
    local t, any = os.time(), false
    log("senaste %d s:", NOTE_SECONDS)
    for _, n in ipairs(notes) do
        if t - n[1] <= NOTE_SECONDS then
            log("  -%d s %s", t - n[1], n[2])
            any = true
        end
    end
    if not any then log("  (inget ändrat)") end
end

local function sendAs(id, which, text)
    if disabled then state = "disabled" return end
    if which ~= "last" then pcall(logPicture) end
    local header = string.format("version=%s role=%s link=%s peer=%s", okRelease and RELEASE or lobby.VERSION,
        lobby.role() or "menu", lobby.hostMode or "-", peerConnected() and "connected" or "not connected")
        .. (which ~= "last" and extraHeader() or "")
    net.send("report", "send", id, which, clean(lobby.playerName) .. "," .. clean(lobby.peerName), header, clean(text))
    state, detail, sentAt = "sending", "", os.time()
    log("felrapport %s (%s) begärd", id, which)
end

-- At the title screen the logs of a world played this run are still being
-- written ("now"); "last" is the run before, kept by coopnet when it ended.
function M.which() return M.inWorld and "now" or "last" end

function M.send(which, text)
    local id = os.date("%Y%m%d-%H%M%S") .. string.format("-%04x", math.random(0, 0xffff))
    sendAs(id, which, text)
    if disabled or not partner or os.time() - partnerAt > PARTNER_DAYS * 86400 then return end
    local o = { id = id, name = partner, at = os.time(), tries = 0, text = clean(text) }
    owed[#owed + 1] = o
    if #owed > MAX_OWED then table.remove(owed, 1) end
    if peerConnected() then ask(o)
    else log("felrapport %s: den andra är inte ansluten, loggarna begärs nästa gång", id) end
    saveOwed()
end

local function answered(id)
    for i, o in ipairs(owed) do
        if o.id == id then table.remove(owed, i) saveOwed() return end
    end
end

function M.dismiss()
    net.send("report", "dismiss")
    M.pendingCrash, M.pendingLast = false, false
end

-- Where hello, welcome and pname carry the other player's name. coopnet keeps
-- every name of the session to clean a "last" report sent after they left.
local NAME_FIELD = { hello = 5, welcome = 5, pname = 3 }
local namesSent

function M.handle(msg)
    askOwed()
    local f = NAME_FIELD[msg[1]]
    if f and (msg[f] or "") ~= "" then
        met(clean(msg[f]))
        local names = clean(lobby.playerName) .. "," .. clean(msg[f])
        if names ~= namesSent then
            namesSent = names
            net.send("report", "names", names)
        end
        return false
    end
    if msg[1] == "bugreport" then
        sendAs(msg[3], "peer", "(from the other player) " .. (msg[4] or ""))
        asked[msg[3] or ""] = true
        return true
    end
    if msg[1] == "bugreportok" then answered(msg[3]) return true end
    if msg[1] ~= "report" then return false end
    if msg[2] ~= "0" then return true end
    local what = msg[3]
    if what == "sent" then
        state = "sent"
        if asked[msg[4]] then
            asked[msg[4]] = nil
            net.send("bugreportok", msg[4])
        end
        M.pendingCrash, M.pendingLast = false, false
    elseif what == "failed" then
        state, detail = "failed", msg[5] or ""
        log("felrapport misslyckades: %s", detail)
    elseif what == "disabled" then
        disabled = true
    elseif what == "pending" then
        M.pendingCrash, M.pendingLast = msg[4] == "1", true
    end
    return true
end

function M.disabled() return disabled end
function M.reset() state, detail = "", "" end
function M.sent() return state == "sent" end
function M.canSend() return state ~= "sent" and state ~= "sending" end

function M.status()
    if disabled then return T("report_disabled") end
    if state == "sending" and os.time() - sentAt > ANSWER_WAIT then state, detail = "failed", "no answer from coopnet" end
    if state == "sending" then return T("report_sending") end
    if state == "sent" then return T("report_sent") end
    if state == "failed" then return T("report_failed", detail) end
    return ""
end

return M
