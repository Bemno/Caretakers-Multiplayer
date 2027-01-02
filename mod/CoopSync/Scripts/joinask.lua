-- Steam's "Join game" while a world is running. Loading the host's world on top of it
-- crashed the guest (2026-11-17), so the way goes through the title screen, and leaving
-- costs what is not saved: the game's own yes/no dialog asks first (as in hostlost.lua).
local M = {}
local T = require("text")

-- What a press on either button calls, with the button. ConfirmDialog never reaches a hook:
-- the game calls it from its own code (tried in the game 2026-12-28).
local PRESSED_HOOK = "/Script/Voyage.VoyageBaseDialogWidget:OnConfirmButtonClicked"
local TWO_BUTTONS = "/Game/Data/UI/Dialogs/DA_Dialog_Delete_SaveGameSlot.DA_Dialog_Delete_SaveGameSlot"
-- Only Yes leaves the world; No, and closing the question any other way (Esc), stay.
local YES, NO = 1, 2
local SETTLED = 10             -- s in the world before the question may come

local log, localPC, lobby
local wanted                   -- the host asked about
local shownPath                -- the dialog while it is up
local yesText                  -- what our yes button says: how it is known when pressed
local answer                   -- set by the hook, acted on in tick
local hooked = false

function M.init(logFn, localPCFn, lobbyModule)
    log, localPC, lobby = logFn, localPCFn, lobbyModule
end

-- A newer request while the question is up is the one the answer counts for.
function M.ask(peer) wanted = peer end

local function drop() wanted, shownPath, answer = nil, nil, nil end

local function hook()
    if hooked then return end
    local ok, err = pcall(RegisterHook, PRESSED_HOOK, function(ctx, button)
        pcall(function()
            if not shownPath or ctx:get():GetFullName():match("%S+%s+(%S+)") ~= shownPath then return end
            answer = button:get().MainTB:GetText():ToString() == yesText and YES or NO
        end)
    end)
    -- Without the hook no answer would ever come: no question then.
    if not ok then error(err) end
    hooked = true
end

local function show()
    hook()
    local data = StaticFindObject(TWO_BUTTONS)
    if not (data and data:IsValid()) then data = LoadAsset(TWO_BUTTONS) end
    local d = require("UEHelpers").GetGameInstance():ShowCommonDialog(localPC(), data)
    if not (d and d:IsValid()) then error("ingen dialog") end
    -- Borrowed from "delete save slot": it must not stay up with that text.
    local ok, err = pcall(function()
        local body = FText(T(lobby.role() == "guest" and "join_ask_guest" or "join_ask_body"))
        d.TitleTB:SetText(FText(T("join_ask_title")))
        d.BodyRTB:SetText(body)
        yesText = T("join_ask_yes")
        d:SetDialogButtonText(FText(yesText), YES)
        d:SetDialogButtonText(FText(T("join_ask_no")), NO)
    end)
    if not ok then
        pcall(function() d:RemoveFromParent() end)
        error(err)
    end
    shownPath = d:GetFullName():match("%S+%s+(%S+)")
    log("gå med: frågan visas (%s)", tostring(shownPath))
end

-- Every tick, in singleplayer too. inWorldFor: s in the running world, nil on the title screen.
function M.tick(inWorldFor)
    if not wanted then return end
    if not inWorldFor then drop() return end
    if answer then
        local peer, yes = wanted, answer == YES
        drop()
        log("gå med: %s", yes and "ja, lämnar världen" or "nej, stannar")
        if yes then lobby.leaveAndJoin(peer) end
        return
    end
    if shownPath then
        -- Closed some other way than by a button. The closed dialog stays valid for a while.
        local d = StaticFindObject(shownPath)
        if not (d and d:IsValid() and d:IsInViewport()) then
            log("gå med: frågan stängd utan svar, stannar")
            drop()
        end
        return
    end
    if inWorldFor < SETTLED then return end
    local ok, err = pcall(show)
    if not ok then
        log("gå med: dialogfel %s", tostring(err))
        drop()
    end
end

return M