-- Bug reports. coopnet copies, cleans, packs and posts the logs (report.py);
-- this sends the request and keeps the state the menus show. During a session
-- the other player is asked to send their logs under the same id; nothing goes before they
-- say yes. Not connected, or
-- no answer, it is asked when the same two play together again: a report from a player
-- alone at the title screen came without the other's logs (20261226-034557-8899). The
-- other's coopnet keeps its last three runs and sends them along.
local M = {}
local T = require("text")
local net = require("net")
local lobby = require("lobby")
local hostlost = require("hostlost")
local reportbox = require("reportbox")
local notice = require("notice")
local okRelease, RELEASE = pcall(require, "release")

local log = function() end
local state, detail = "", ""
local sentAt = 0
local ownId               -- this player's own report: the menus show how that one went
-- coopnet answers sent or failed; none means coopnet is not running.
local ANSWER_WAIT = 90
local disabled = false
M.pendingCrash = false   -- the last run crashed and its report is not sent
M.pendingLast = false    -- the last run's logs are kept and not sent
M.inWorld = false        -- a world was played this run: "now" holds its logs
M.dumps = false          -- the player ticked that the crash dumps go too: they are not cleaned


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
-- The other player's reports this player has not answered yet, { id, text, name }, and
-- the answers given: "yes" (not up yet), "sent" or "no".
local waiting, answers = {}, {}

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

local function sendAs(id, which, text, dumps)
    if disabled then state = "disabled" return end
    if which == "now" then pcall(logPicture) end
    local header = string.format("version=%s role=%s link=%s peer=%s", okRelease and RELEASE or lobby.VERSION,
        lobby.role() or "menu", lobby.hostMode or "-", peerConnected() and "connected" or "not connected")
        .. (which ~= "last" and extraHeader() or "")
    if which ~= "peer" then state, detail, sentAt, ownId = "sending", "", os.time(), id end
    net.send("report", "send", id, which .. (dumps and "+dumps" or ""), clean(lobby.playerName) .. "," .. clean(lobby.peerName), header, clean(text))
    log("felrapport %s (%s%s) begärd", id, which, dumps and ", med kraschdumpar" or "")
end

-- At the title screen the logs of a world played this run are still being
-- written ("now"); "last" is the run before, kept by coopnet when it ended.
function M.which() return M.inWorld and "now" or "last" end

function M.send(which, text)
    text = reportbox.cut(text)
    local id = os.date("%Y%m%d-%H%M%S") .. string.format("-%04x", math.random(0, 0xffff))
    sendAs(id, which, text, M.dumps)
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

local function sendPeer(id, text)
    asked[id] = true
    sendAs(id, "peer", "(from the other player) " .. text)
end

-- The other player sent a report. Asked again for one already answered (its reply was
-- lost, or the upload failed) the player is not asked twice.
local function peerAsks(id, text)
    if not id or not id:match("^[%w%-]+$") then return end
    local was = answers[id]
    if disabled or was == "no" or was == "sent" then net.send("bugreportok", id) return end
    if was == "yes" then sendPeer(id, text) return end
    for _, w in ipairs(waiting) do if w.id == id then return end end
    if #waiting >= MAX_OWED then return end
    pcall(logPicture)      -- how it was here when the other player reported
    waiting[#waiting + 1] = { id = id, text = text, name = clean(lobby.peerName or partner or "?") }
    log("felrapport %s: den andra spelaren ber om loggarna, frågan ställs", id)
    pcall(notice.logsAsked, waiting[#waiting].name)
end

-- Who asks for this player's logs, or nil: the menus put the question.
function M.asks()
    if disabled or not waiting[1] then return nil end
    return waiting[1].name
end

function M.answer(yes)
    local w = table.remove(waiting, 1)
    if not w then return end
    answers[w.id] = yes and "yes" or "no"
    log("felrapport %s: loggarna %s", w.id, yes and "skickas" or "skickas inte")
    if yes then sendPeer(w.id, w.text)
    -- Versions before the question wait for this reply too, and stop asking.
    else net.send("bugreportok", w.id) end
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
        peerAsks(msg[3], msg[4] or "")
        return true
    end
    if msg[1] == "bugreportok" then answered(msg[3]) return true end
    if msg[1] ~= "report" then return false end
    if msg[2] ~= "0" then return true end
    local what = msg[3]
    if what == "sent" then
        if msg[4] == ownId then state = "sent" end
        if asked[msg[4]] then
            asked[msg[4]], answers[msg[4]] = nil, "sent"
            net.send("bugreportok", msg[4])
        end
        M.pendingCrash, M.pendingLast = false, false
    elseif what == "failed" then
        if msg[4] == ownId then state, detail = "failed", msg[5] or "" end
        log("felrapport misslyckades: %s", msg[5] or "")
    elseif what == "disabled" then
        disabled = true
    elseif what == "pending" then
        M.pendingCrash, M.pendingLast = msg[4] == "1", true
    end
    return true
end

function M.disabled() return disabled end
function M.reset() state, detail, M.dumps = "", "", false end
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
