-- The report's text box: several lines, in a SizeBox that gives it its height (player
-- request 2026-12-27). The game's own box holds one line.
local M = {}
M.MAX = 1000        -- characters; a Discord post holds 2000 with the header
local HEIGHT, WIDTH = 160, 900
local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
local GAME_BOX = "/Game/UI/Focusable/BP_FocusableTextBox.BP_FocusableTextBox_C"

-- nil when it could not be made: the caller falls back to the game's box.
function M.create(owner, tree, hint)
    local outer
    local ok = pcall(function()
        local function new(cls) return StaticConstructObject(StaticFindObject(cls), tree, 0, 0, 0, nil, false, false, nil) end
        local size, back, box = new("/Script/UMG.SizeBox"), new("/Script/UMG.Border"), new("/Script/UMG.MultiLineEditableTextBox")
        size:SetHeightOverride(HEIGHT)
        size:SetWidthOverride(WIDTH)
        box.AutoWrapText = true
        -- Without the game's own look it is white with pale text.
        box.WidgetStyle = StaticFindObject(WBL):Create(owner, StaticFindObject(GAME_BOX), nil).EditableTextBox.WidgetStyle
        box:SetHintText(FText(hint))
        -- On the black Multiplayer window the box had no edge to be seen, and its text began
        -- left of the rows under it.
        back:SetBrushColor({ R = 0.02, G = 0.02, B = 0.02, A = 0.9 })
        back:SetPadding({ Left = 6, Top = 6, Right = 6, Bottom = 6 })
        back:AddChild(box)
        size:AddChild(back)
        outer = size
    end)
    return ok and outer or nil
end

-- The part that holds the text and takes the focus, in either kind of box.
function M.inner(w)
    if w:GetClass():GetFName():ToString() == "SizeBox" then return w:GetChildAt(0):GetChildAt(0) end
    return w.EditableTextBox
end

function M.cut(text)
    local n = utf8.len(text or "")
    if not n or n <= M.MAX then return text end
    return text:sub(1, utf8.offset(text, M.MAX + 1) - 1)
end

return M
