-- Voice lines with subtitles (quest dialogue, the boat phone's calls) play in the
-- game whose quest logic or phone ran them; the other player heard nothing (GitHub
-- #19, user 2026-12-15). Quest logic (BP_QuestLogic_PlayAudio_C) plays them with
-- VoyageVoiceQueueSubsystem:PlayQueuedVoice, which also shows the subtitles: that call
-- is hooked, the sound is sent, and the other game plays the same sound the same way.
-- Quests are completed in the other game too (quests.lua), and its own quest logic can
-- then play the same line: a sent line waits DELAY s and is dropped if this game
-- played it in the meantime, and a line is played at most once per SAME s.
local M = {}

local FN = "/Script/Voyage.VoyageVoiceQueueSubsystem:PlayQueuedVoice"
local DELAY, SAME = 5, 60

local net, log, now, localPC
local hooked, ours = false, false
local heard = {}      -- sound path -> when it last played here
local waiting = {}    -- { path, at }

local function pathOf(o)
    local p
    pcall(function() if o and o:IsValid() then p = o:GetFullName():match("%S+%s+(%S+)") end end)
    return p
end

local function hook()
    if hooked then return end
    hooked = true
    local ok, err = pcall(RegisterHook, FN, function(_, _, sound)
        if ours then return end
        local p
        pcall(function() p = pathOf(sound:get()) end)
        if not (p and p:find("/Audio/VO/", 1, true)) then return end
        local seen = heard[p]
        heard[p] = now()
        if seen and now() - seen < SAME then return end
        net.send("voice", p)
        log("röst: %s spelas här, skickas", p)
    end)
    log("röst: krok %s", ok and "ok" or tostring(err))
end

-- Plays a voice line here with its subtitles; ctx is any object in this world.
function M.play(path, ctx)
    local s = StaticFindObject(path)
    if not (s and s:IsValid()) then
        local ok, loaded = pcall(LoadAsset, path)
        s = ok and loaded or StaticFindObject(path)
    end
    if not (s and s:IsValid()) then log("röst: %s finns inte här", path) return false end
    local vq = FindFirstOf("VoyageVoiceQueueSubsystem")
    if not (vq and vq:IsValid()) then return false end
    ours = true
    local ok, err = pcall(function() vq:PlayQueuedVoice(ctx or localPC(), s) end)
    ours = false
    heard[path] = now()
    log("röst: %s från den andra spelas här%s", path, ok and "" or (": " .. tostring(err)))
    return ok
end

function M.init(netModule, logFn, nowFn, localPCFn)
    net, log, now, localPC = netModule, logFn, nowFn, localPCFn
end

function M.reset()
    waiting = {}
end

function M.tick()
    hook()
    for i = #waiting, 1, -1 do
        local w = waiting[i]
        if now() >= w.at then
            table.remove(waiting, i)
            if heard[w.path] and now() - heard[w.path] < SAME then
                log("röst: %s har redan spelats här", w.path)
            else
                M.play(w.path)
            end
        end
    end
end

function M.handle(msg)
    if msg[1] ~= "voice" then return false end
    if msg[3] and msg[3] ~= "" then waiting[#waiting + 1] = { path = msg[3], at = now() + DELAY } end
    return true
end

return M
