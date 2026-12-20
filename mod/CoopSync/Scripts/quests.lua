-- Each player's quest state lives in their own PlayerState.PlayerGameProgress.Quests
-- .QuestState (quest id -> VoyageQuestData) and the world save carries the host's, so
-- a friend joining later gets every quest the host finished (bench 2026-12-05). A quest
-- the guest finished stayed in the guest's game only and came back unfinished from the
-- host's next save: players saw quests start over (issue #3, 2026-12-05). A finished
-- quest is now sent and the other game completes it too (CompleteQuest). The log
-- records every change of status and task progress for the bug reports.
-- A step done by the guest before the host counted only in the guest's game, and
-- the host could then never finish the quest (issue #4 point 6, 2026-12-05): each
-- task one game completes is sent. CompleteTask does nothing to the quests' own logic
-- tasks (type 18, e.g. BP_QuestLogic_LazarusRackState: true, no change; bench
-- 2026-12-05), so each game keeps the tasks the other finished, and once every task is
-- done in one game or the other the quest is completed in both (CompleteQuest).
local M = {}

local POLL_SECONDS = 3
local STATUS = { [0] = "None", "Available", "Unavailable", "Starting", "InProgress", "Ready", "Completed", "Failed", "Aborted" }

local net, log, localPC
local applied = {}          -- quest name -> true: completed here on the other's word
local appliedTask = {}      -- "quest#task" -> true: task completed here on the other's word
local otherTasks = {}       -- quest name -> { [task index] = true } done in the other game
local lastPoll = -100
local known                 -- quest name -> "status tasks", nil until the first read
-- A step the other completed that the game keeps open here (its own logic
-- runs it): noted on screen once if it is still open GRACE s later; a step
-- the mission's logic reads from the world is completed here a little later
-- by itself (meigrafd's questopen.lua, report 20261218-215834).
local GRACE = 30
local stillOpen = {}        -- "quest#task" -> { name, idx, at }
local noted = {}            -- "quest#task" -> true: said once
M.peerName = function() return "?" end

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

local questCache = {}
local function questAsset(name)
    local c = questCache[name]
    if c and c:IsValid() then return c end
    for _, q in ipairs(FindObjects(0, "VoyageQuest", "", 0, 0, false) or {}) do
        local ok, hit = pcall(function()
            return q:IsValid() and q:GetFName():ToString() == name and not q:GetFullName():find("Default__", 1, true)
        end)
        if ok and hit then questCache[name] = q return q end
    end
end

local function taskDone(name, idx)
    local quest = questAsset(name)
    local sub = FindFirstOf("VoyageQuestSubsystem")
    if not (quest and sub and sub:IsValid()) then return nil end
    local qo = sub:GetQuestObject(localPC(), quest)
    if not (qo and qo:IsValid()) then return nil end
    return qo:IsTaskCompleted(idx)
end

local function tasksOf(s)
    local out = {}
    for i, n in (s or ""):gmatch("(%d+)=(%d+)") do out[tonumber(i)] = tonumber(n) end
    return out
end

-- Every task that is not optional done here or in the other game: the quest is done.
local function unionDone(name)
    local theirs = otherTasks[name]
    if not theirs or applied[name] then return end
    if known and known[name] and known[name]:sub(1, 9) == "Completed" then return end
    local quest = questAsset(name)
    local sub = FindFirstOf("VoyageQuestSubsystem")
    if not (quest and sub and sub:IsValid()) then return end
    local qo = sub:GetQuestObject(localPC(), quest)
    if not (qo and qo:IsValid()) then return end
    local need, missing = 0, 0
    quest.TasksArray:ForEach(function(i, t)
        if t:get().bOptional then return end
        need = need + 1
        if not (theirs[i - 1] or qo:IsTaskCompleted(i - 1)) then missing = missing + 1 end
    end)
    if need == 0 or missing > 0 then return end
    applied[name] = true
    local res = sub:CompleteQuest(localPC(), quest, false)
    log("uppdrag %s: alla uppgifter klara hos någon av oss, klaras här: %s", name, tostring(res))
    net.send("questdone", name)
end

local function handleTask(name, idx)
    otherTasks[name] = otherTasks[name] or {}
    otherTasks[name][idx] = true
    local key = name .. "#" .. idx
    local ok, res = pcall(function()
        if taskDone(name, idx) then return "redan klar" end
        local quest = questAsset(name)
        local sub = FindFirstOf("VoyageQuestSubsystem")
        if not (quest and sub and sub:IsValid()) then return "finns inte här" end
        appliedTask[key] = true
        return tostring(sub:CompleteTask(localPC(), quest, idx))
    end)
    log("uppdrag %s: uppgift %d klar hos den andra, klaras här: %s", name, idx, ok and res or tostring(res))
    if ok and res ~= "redan klar" and res ~= "finns inte här" and not noted[key] then
        stillOpen[key] = { name = name, idx = idx, at = os.clock() }
    end
    local okU, errU = pcall(unionDone, name)
    if not okU then log("uppdrag %s: %s", name, tostring(errU)) end
end

function M.handle(msg)
    if msg[1] == "questtask" then
        handleTask(msg[3], tonumber(msg[4]))
        return true
    end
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

local function checkOpen()
    local t = os.clock()
    for key, e in pairs(stillOpen) do
        if t - e.at >= GRACE then
            stillOpen[key] = nil
            local okD, done = pcall(taskDone, e.name, e.idx)
            if okD and not done and not noted[key] then
                noted[key] = true
                local who = M.peerName()
                log("uppdrag %s: uppgift %d som %s gjort står kvar som öppen här, notis visad", e.name, e.idx, who)
                pcall(require("notice").questStep, who)
            end
        end
    end
end

function M.tick(t)
    if t - lastPoll < POLL_SECONDS then return end
    lastPoll = t
    if next(stillOpen) then checkOpen() end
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
            if s:sub(1, 9) == "Completed" and not applied[name] then
                net.send("questdone", name)
            elseif known[name] then
                local before = tasksOf(known[name])
                for idx, n in pairs(tasksOf(s)) do
                    local key = name .. "#" .. idx
                    if n > (before[idx] or 0) and not appliedTask[key] then
                        local okT, done = pcall(taskDone, name, idx)
                        if okT and done then
                            appliedTask[key] = true
                            net.send("questtask", name, idx)
                        end
                    end
                end
                if otherTasks[name] then pcall(unionDone, name) end
            end
        end
    end
    for name, s in pairs(known) do
        if now[name] == nil then log("uppdrag %s: %s -> borta", name, s) end
    end
    known = now
end

function M.reset()
    known, lastPoll, applied, appliedTask, questCache, otherTasks = nil, -100, {}, {}, {}, {}
    stillOpen, noted = {}, {}
end

return M
