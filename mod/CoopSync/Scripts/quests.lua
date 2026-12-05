-- Each player's quest state lives in their own PlayerState.PlayerGameProgress.Quests
-- .QuestState (quest id -> VoyageQuestData) and the world save carries the host's, so
-- a friend joining later gets every quest the host finished (bench 2026-12-05). A quest
-- the guest finished stayed in the guest's game only and came back unfinished from the
-- host's next save: players saw quests start over (issue #3, 2026-12-05). A finished
-- quest is now sent and the other game completes it too (CompleteQuest). The log
-- records every change of status and task progress for the bug reports.
local M = {}

local POLL_SECONDS = 3
local STATUS = { [0] = "None", "Available", "Unavailable", "Starting", "InProgress", "Ready", "Completed", "Failed", "Aborted" }

local net, log, localPC
local applied = {}          -- quest name -> true: completed here on the other's word
local lastPoll = -100
local known                 -- quest name -> "status tasks", nil until the first read

local function read()
    local pc = localPC()
    local ps = pc and pc.PlayerState
    if not (ps and ps:IsValid()) then return nil end
    local out = {}
    ps.PlayerGameProgress.Quests.QuestState:ForEach(function(k, v)
        local name = k:get().PrimaryAssetName:ToString()
        local d = v:get()
        local tasks = {}
        d.TaskProgress:ForEach(function(i, n) tasks[#tasks + 1] = i:get() .. "=" .. n:get() end)
        table.sort(tasks)
        local st = d.Status
        out[name] = (STATUS[st] or tostring(st)) .. (#tasks > 0 and (" " .. table.concat(tasks, ",")) or "")
    end)
    return out
end

function M.init(netModule, logFn, localPCFn)
    net, log, localPC = netModule, logFn, localPCFn
end

local function questAsset(name)
    for _, q in ipairs(FindObjects(0, "VoyageQuest", "", 0, 0, false) or {}) do
        local ok, hit = pcall(function()
            return q:IsValid() and q:GetFName():ToString() == name and not q:GetFullName():find("Default__", 1, true)
        end)
        if ok and hit then return q end
    end
end

function M.handle(msg)
    if msg[1] ~= "questdone" then return false end
    local name = msg[3]
    if known and known[name] and known[name]:sub(1, 9) == "Completed" then return true end
    applied[name] = true
    local ok, res = pcall(function()
        local quest = questAsset(name)
        local sub = FindFirstOf("VoyageQuestSubsystem")
        if not (quest and sub and sub:IsValid()) then return "finns inte här" end
        return tostring(sub:CompleteQuest(localPC(), quest, false))
    end)
    log("uppdrag %s: klart hos den andra, klaras här: %s", name, ok and res or tostring(res))
    return true
end

function M.tick(t)
    if t - lastPoll < POLL_SECONDS then return end
    lastPoll = t
    local ok, now = pcall(read)
    if not ok then
        if known ~= false then log("uppdrag: gick inte att läsa (%s)", tostring(now)) end
        known = false
        return
    end
    if not now then return end
    if not known then
        local list, n = {}, 0
        for name, s in pairs(now) do n = n + 1 list[#list + 1] = name .. " " .. s end
        table.sort(list)
        log("uppdrag: %d i världen: %s", n, table.concat(list, "; "))
        known = now
        return
    end
    for name, s in pairs(now) do
        if known[name] ~= s then
            log("uppdrag %s: %s -> %s", name, known[name] or "ny", s)
            if s:sub(1, 9) == "Completed" and not applied[name] then net.send("questdone", name) end
        end
    end
    for name, s in pairs(known) do
        if now[name] == nil then log("uppdrag %s: %s -> borta", name, s) end
    end
    known = now
end

function M.reset()
    known, lastPoll, applied = nil, -100, {}
end

return M
