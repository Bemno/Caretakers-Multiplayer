-- The guest's own inventory. The guest loads the host's save, which carries the
-- host's inventory; that is replaced by the guest's own, kept in a file per
-- host and world on the guest's computer (empty the first time). The vault is
-- left alone: it follows the shared skills.
local M = {}

local INV_CLASS = "/Script/Voyage.VoyageBaseInventoryComponent"
local VAULT = 2             -- EVoyageInventoryType::PlayerVault
local SAVE_SECONDS = 20

local log, localPC, lobby, ioName, props
local restored = false
local keysLogged = false
local lastSave = 0
local savedAs             -- the world's id at the last write

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

local function filePath()
    local key = lobby.guestKey()
    return key and ("ue4ss/Mods/CoopSync/io/" .. ioName .. "/inv_" .. key .. ".txt")
end

local function namePath()
    local key = lobby.guestNameKey()
    return key and ("ue4ss/Mods/CoopSync/io/" .. ioName .. "/inv_" .. key .. ".txt")
end

-- The host's own player, kept by the mod: after a death the game saves the
-- world without the player (inventories, vault, battery, health all reset).
local function hostFilePath()
    local world = lobby.home()
    return world and ("ue4ss/Mods/CoopSync/io/" .. ioName .. "/spelare_" .. world .. ".txt")
end

-- Our own player in this world whichever of us hosts it: written as guest and as host.
local function personFile(id) return "ue4ss/Mods/CoopSync/io/" .. ioName .. "/person_" .. id .. ".txt" end
local function personPath()
    local id = lobby.worldId()
    return id and personFile(id)
end

local function copyFile(from, to, firstLine)
    local src = io.open(from, "r")
    local data = src and src:read("*a")
    if src then src:close() end
    if not data or data == "" then return end
    local dst = io.open(to, "w")
    if dst then dst:write(firstLine or "", data) dst:close() end
end

local function exists(path)
    local f = path and io.open(path, "r")
    if f then f:close() end
    return f ~= nil
end

-- Our own player in this world, or in the one it was saved from: a world saved into
-- another slot gets a new id, and a host who quit seconds later left no file for it, so
-- both players started with nothing (player report 2026-12-25).
local function savedPerson()
    if exists(personPath()) then return personPath() end
    for _, id in ipairs(lobby.worldFrom()) do
        if exists(personFile(id)) then
            log("inventarie: världen sparades om från %s, egna saker därifrån", id)
            return personFile(id)
        end
    end
end

local includeVault = false
local HOST_RESTORE_DELAY = 20
local hostSeen, hostBroken
local hostEmpty      -- the host's player had nothing as the world was entered
local UNREAD_WAIT = 10
local unread         -- since when its inventories could not be read

local function inventories()
    local list, seen = {}, {}
    for _, owner in ipairs({ localPC().Pawn, localPC() }) do
        local ok, comps = pcall(function() return owner:K2_GetComponentsByClass(StaticFindObject(INV_CLASS)) end)
        for _, c in ipairs((ok and comps) or {}) do
            local okG, obj = pcall(function() return c:get() end)
            local inv = (okG and obj) or c
            local okT, t = pcall(function() return inv.Type end)
            local addr = inv:GetAddress()
            if not seen[addr] and (includeVault or not (okT and t == VAULT)) then
                seen[addr] = true
                list[#list + 1] = inv
            end
        end
    end
    return list
end

-- One line per occupied slot: inventory|slot|item path|count|flags|version|bytes
local function snapshot()
    local lines, unreadable = {}, 0
    for _, inv in ipairs(inventories()) do
        local name = inv:GetFName():ToString()
        local byName = {}
        local okA, all = pcall(function() return inv:GetAllItems() end)
        -- Returned as a plain Lua table of item objects.
        for _, e in ipairs((okA and type(all) == "table" and all) or {}) do
            local okG, it = pcall(function() return e:get() end)
            it = (okG and it) or e
            if it:IsValid() then byName[it:GetFName():ToString()] = pathOf(it) end
        end
        -- Some inventories report a huge slot count; the guest hung looping it.
        for i = 0, math.min(inv:GetLastOccupiedSlot(), 2000) do
            if inv:IsSlotOccupied(i) then
                local o = {}
                if inv:GetSlot(i, o) then
                    local s = o.OutItemData or (o.AssetName and o)
                    if not s then
                        if not keysLogged then
                            keysLogged = true
                            local keys = {}
                            for k, v in pairs(o) do keys[#keys + 1] = tostring(k) .. "=" .. type(v) end
                            log("inventarie: GetSlot gav %s", table.concat(keys, ", "))
                        end
                    end
                    local path = s and byName[s.AssetName:ToString()]
                    if not s then
                        unreadable = unreadable + 1
                    elseif path then
                        local bytes = {}
                        local raw = s.Data.ItemData
                        if type(raw) == "table" then
                            -- UE4SS 4 gives RemoteUnrealParams; tostring wrote their addresses.
                            for _, v in ipairs(raw) do bytes[#bytes + 1] = tostring(type(v) == "number" and v or v:get()) end
                        else
                            pcall(function() raw:ForEach(function(_, v) bytes[#bytes + 1] = tostring(v:get()) end) end)
                        end
                        lines[#lines + 1] = table.concat({ name, i, path, s.Data.ItemCount, s.Data.Flags, s.Data.Version,
                            table.concat(bytes, ",") }, "|")
                    else
                        unreadable = unreadable + 1
                        log("inventarie: hittar inte föremålet %s i %s", s.AssetName:ToString(), name)
                    end
                end
            end
        end
    end
    return lines, unreadable
end

local SURV = "/Script/Voyage.VoyageSurvivalComponent"
local HEALTH, ELECTRICITY = 8, 0

local function survival(p) return p:GetComponentByClass(StaticFindObject(SURV)) end

-- GetSlot (and GetAttributeValue) have out parameters, which UE4SS 3.0.1
-- never frees (see boat.moveActor): an inventory whose item counts, last slot
-- and battery have not changed is read in full again only every FULL_EVERY.
local FULL_EVERY = 900
local lastPrint, lastFull, lastPath, lastThings = nil, -1e9, nil, nil
-- Wear, ammo and charge show only in the slots' timestamps, which can move all the time:
-- for those alone it is read in full this often at most.
local STAMPS_EVERY = 60
local lastStamps

-- Everything, the timestamps, and the things alone (without battery).
local function fingerprint()
    local parts, stamps = {}, {}
    for _, inv in ipairs(inventories()) do
        parts[#parts + 1] = string.format("%s:%d:%d", inv:GetFName():ToString(), inv:GetTotalNumItems(), inv:GetLastOccupiedSlot())
        -- A swap leaves the totals as they were, and the file kept the item given away.
        pcall(function()
            local slots, at = {}, {}
            inv.Items:ForEach(function(k, v)
                local s = v:get()
                slots[#slots + 1] = table.concat({ k:get(), s.AssetName:ToString(), s.Data.ItemCount }, ":")
                at[#at + 1] = k:get() .. ":" .. tostring(s.Data.Timestamp)
            end)
            table.sort(slots)
            table.sort(at)
            parts[#parts + 1], stamps[#stamps + 1] = table.concat(slots, ";"), table.concat(at, ";")
        end)
    end
    local things = table.concat(parts, "|")
    pcall(function()
        parts[#parts + 1] = string.format("%.0f", localPC().Pawn.PlayerModuleComponent:GetResourceAmount(ELECTRICITY) / 25)
    end)
    return table.concat(parts, "|"), table.concat(stamps, "|"), things
end

-- Guest: the file as it was when this world was entered, kept once per world
-- before the first write, in .bak1 (the newest) to .bak5 (from meigrafd's
-- fork: a write from the wrong world took all of a guest's things).
local BACKUPS_KEPT = 5
local backedUp = {}
local function backupOnce(path)
    if not path or backedUp[path] then return end
    backedUp[path] = true
    local src = io.open(path, "r")
    if not src then return end
    local data = src:read("a")
    src:close()
    if not data or data == "" then return end
    os.remove(path .. ".bak" .. BACKUPS_KEPT)
    for i = BACKUPS_KEPT - 1, 1, -1 do os.rename(path .. ".bak" .. i, path .. ".bak" .. (i + 1)) end
    local dst = io.open(path .. ".bak1", "w")
    if not dst then log("inventarie: ingen säkerhetskopia av %s", path) return end
    dst:write(data)
    dst:close()
    log("inventarie: %s sparad som den var i .bak1", path)
end

local function save(path, extra)
    if not path then return end
    local okF, fp, stamps, things = pcall(fingerprint)
    -- A new file (the host saved into another slot, so the world has a new name)
    -- is written even if nothing changed: skipped, the new slot's file stayed an
    -- old one and 2an lost the grinder and backpack at the next start (2026-12-01).
    if okF and fp == lastPrint and path == lastPath
        and os.time() - lastFull < (stamps == lastStamps and FULL_EVERY or STAMPS_EVERY) then return end
    local lines, unreadable = snapshot()
    -- A partial file would lose the rest of the guest's things next time.
    if unreadable > 0 then return end
    lastPrint, lastFull, lastPath, lastStamps = okF and fp or nil, os.time(), path, stamps
    lastThings = okF and things or nil
    if type(extra) == "function" then extra = extra() end
    if extra then table.insert(lines, 1, extra) end
    local f = io.open(path, "w")
    if not f then return end
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
end

local function bodyLine(p)
    local h = {}
    survival(p):GetAttributeValue(HEALTH, h)
    return string.format("#kropp|%.3f|%.3f", p.PlayerModuleComponent:GetResourceAmount(ELECTRICITY), h.OutValue or 0)
end

local function setBody(p, battery, health)
    local pm = p.PlayerModuleComponent
    local cur = pm:GetResourceAmount(ELECTRICITY)
    if battery > cur then
        if pm:AddResource(ELECTRICITY, battery - cur) <= 0 then pm:ForceAddResource(ELECTRICITY, battery - cur) end
    elseif battery < cur then
        pm:RemoveResource(ELECTRICITY, cur - battery, 0)
    end
    if health > 0 then survival(p):SetAttributeValue(HEALTH, health, true) end
end

-- How many, and whether every inventory could be read.
local function itemCount()
    local n, whole = 0, nil
    for _, inv in ipairs(inventories()) do
        local ok, all = pcall(function() return inv:GetAllItems() end)
        local read = ok and type(all) == "table"
        n, whole = n + (read and #all or 0), read and whole ~= false
    end
    return n, whole or false
end

local function loadItem(path)
    local item = StaticFindObject(path)
    if not (item and item:IsValid()) then
        pcall(LoadAsset, path:match("^(.-)%.") or path)
        item = StaticFindObject(path)
    end
    return item and item:IsValid() and item or nil
end

local pendingWorn  -- worn items laid down at restore, waiting for their state
local pendingEquip -- worn items put in the backpack at restore, waiting to be moved to their slot

local function equipTick()
    if not pendingEquip or os.clock() < pendingEquip.at then return end
    local items = pendingEquip.items
    pendingEquip = nil
    local byName = {}
    for _, inv in ipairs(inventories()) do byName[inv:GetFName():ToString()] = inv end
    local pack = byName.WeightInventory
    if not pack then return end
    for _, e in ipairs(items) do
        local target = byName[e.comp]
        local short = e.path:match("[^%.]+$") or e.path
        local o = {}
        local here = pack:IsSlotOccupied(e.packSlot) and pack:GetSlot(e.packSlot, o)
        local s = here and (o.OutItemData or o)
        if not (target and s and e.path:find(s.AssetName:ToString(), 1, true)) then
            log("inventarie: %s ligger inte kvar i ryggsäcken plats %d, flyttas inte", short, e.packSlot)
        elseif target:IsSlotOccupied(e.slot) then
            log("inventarie: %s plats %d upptagen, %s blir kvar i ryggsäcken", e.comp, e.slot, short)
        else
            -- The actor it spawns on the player is not a drop for the other game.
            props.dropQuietUntil = os.time() + 5
            local ok, r = pcall(function() return target:TransferSlot(pack, e.packSlot, e.slot, e.count) end)
            log("inventarie: %s på igen (%s plats %d): %s %s", short, e.comp, e.slot, tostring(ok), tostring(r))
        end
    end
end

local function restore(path, clear)
    local byName = {}
    for _, inv in ipairs(inventories()) do byName[inv:GetFName():ToString()] = inv end
    if clear then
        -- Emptying destroys the equipped items' actors, which share save ids
        -- with the host's (same save): their removal must not reach the host.
        props.muteGone(5)
        for name, inv in pairs(byName) do
            local ok, err = pcall(function() inv:ClearItems(true) end)
            if not ok then log("inventarie: tömma %s: %s", name, tostring(err)) end
        end
    end
    local f = path and io.open(path, "r")
    if not f then
        log("inventarie: inget sparat för %s, börjar tomt", tostring(path))
        return
    end
    local n, failed = 0, 0
    -- AddToSlot straight into the equipment or holster crashed (headlight, pistol,
    -- 2026-11), and laid on the ground behind the loading view worn things were
    -- lost (player report 2026-12-06). They go into the backpack, and the game's
    -- own TransferSlot moves them to their slot a moment later (equipTick).
    local lines, packedAt, wornLines = {}, {}, {}
    for line in f:lines() do
        if line:match("^EquipmentComponent|") or line:match("^WeaponHolsterComponent|") then
            wornLines[#wornLines + 1] = line
        else
            lines[#lines + 1] = line
        end
    end
    -- Last, so their free backpack slots do not take the slots of the backpack's own lines.
    for _, line in ipairs(wornLines) do
        local comp, wslot = line:match("^([^|]*)|(%d+)|")
        lines[#lines + 1] = (line:gsub("^[^|]*|%d+|", "WeightInventory|ledig|"))
        packedAt[#lines] = { orig = line, comp = comp, slot = tonumber(wslot) }
    end
    local packFailed = {}
    local toEquip = {}
    local wornItems = {}
    local function addWorn(line)
        local itemPath, count, flags, bytes = line:match("^[^|]*|%d+|([^|]*)|(%d+)|(%d+)|%-?%d+|(.*)$")
        local item = itemPath and loadItem(itemPath)
        local list = {}
        if bytes and not bytes:find("Remote", 1, true) then
            for b in bytes:gmatch("%d+") do list[#list + 1] = tonumber(b) end
        end
        if item then wornItems[#wornItems + 1] = { item = item, count = tonumber(count), path = itemPath, flags = tonumber(flags), bytes = list } end
    end
    for li, line in ipairs(lines) do
        local name, slot, itemPath, count, flags, version, bytes = line:match("^([^|]*)|([%dledig]+)|([^|]*)|(%d+)|(%d+)|(%-?%d+)|(.*)$")
        local inv = name and byName[name]
        if inv and slot == "ledig" then slot = tostring(inv:GetNextEmptySlot()) end
        local item = itemPath and loadItem(itemPath)
        local battery, health = line:match("^#kropp|([%d%.]+)|([%d%.]+)$")
        if battery then
            local ok, err = pcall(setBody, localPC().Pawn, tonumber(battery), tonumber(health))
            log("spelare: batteri %s, liv %s: %s", battery, health, ok and "ok" or tostring(err))
        elseif inv and item then
            local data = { ItemCount = tonumber(count), Flags = tonumber(flags), Version = tonumber(version) }
            local list = {}
            -- Old files hold addresses ("RemoteUnrealParam: 0000...") instead of bytes.
            if not bytes:find("Remote", 1, true) then
                for b in bytes:gmatch("%d+") do list[#list + 1] = tonumber(b) end
            end
            log("inventarie: lägger %s i %s plats %s", itemPath:match("[^%.]+$") or itemPath, name, slot)
            -- A byte list in the struct crashed the game (UE4SS 4, drops.lua): the
            -- item goes in without its state, which is then written into the slot.
            local okA, added = pcall(function() return inv:AddToSlot(item, tonumber(slot), data, true) end)
            if okA and added and added > 0 and #list > 0 then
                local okS, errS = pcall(function()
                    inv.Items:ForEach(function(k, v)
                        if k:get() ~= tonumber(slot) then return end
                        local arr = v:get().Data.ItemData
                        for i, b in ipairs(list) do arr[i] = b end
                    end)
                end)
                log("inventarie: tillstånd för %s (%d byte): %s", itemPath:match("[^%.]+$") or itemPath, #list, okS and "ok" or tostring(errS))
            end
            if okA and added and added > 0 then
                n = n + 1
                local p = packedAt[li]
                if p then toEquip[#toEquip + 1] = { comp = p.comp, slot = p.slot, packSlot = tonumber(slot), count = tonumber(count), path = itemPath } end
            else
                failed = failed + 1
                log("inventarie: kunde inte lägga %s i %s: %s", itemPath, name, tostring(added))
                packFailed[li] = true
            end
        elseif line ~= "" and line ~= "#start" then
            failed = failed + 1
            packFailed[li] = true
            log("inventarie: hoppar över %s", line:sub(1, 120))
        end
    end
    f:close()
    -- A full backpack: laid down as before rather than lost.
    for li, p in pairs(packedAt) do
        if packFailed[li] then log("inventarie: ryggsäcken tog inte %s, läggs på marken", p.comp) addWorn(p.orig) end
    end
    if #toEquip > 0 then pendingEquip = { at = os.clock() + 1, items = toEquip } end
    if #wornItems > 0 then
        -- Our own things laid down here are not drops for the other game.
        props.dropQuietUntil = os.time() + 5
        local okD, errD = pcall(function()
            local pawn = localPC().Pawn
            local l, fw = pawn:K2_GetActorLocation(), pawn:GetActorForwardVector()
            local items = {}
            for _, w in ipairs(wornItems) do items[w.item] = (items[w.item] or 0) + w.count end
            local transform = {
                Translation = { X = l.X + fw.X * 120, Y = l.Y + fw.Y * 120, Z = l.Z + 40 },
                Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 },
            }
            StaticFindObject("/Script/Voyage.Default__VoyageInventoryUtils"):SpawnActorsForItems(
                pawn:GetWorld(), transform, items, { bSimulatePhysics = true, bAwake = true }, 0)
            -- Spawned without their own state, weapons were sometimes recycled into
            -- materials when picked up (todo 21/11); the state is written into each
            -- one's slot once they exist (wornTick).
            local withState = {}
            for _, w in ipairs(wornItems) do if #w.bytes > 0 then withState[#withState + 1] = w end end
            if #withState > 0 then pendingWorn = { at = os.clock() + 1, loc = transform.Translation, items = withState, tries = 0 } end
        end)
        for _, w in ipairs(wornItems) do log("inventarie: buren %s läggs på marken: %s", w.path:match("[^%.]+$") or w.path, okD and "ok" or tostring(errD)) end
    end
    log("inventarie: återställt %d platser (%d misslyckades) från %s", n, failed, path)
end

-- The game puts a head lamp on every new player (InitialEquipmentItems) and binds key 2 to
-- it. The guest's things are emptied on its first join, so it had the key but no lamp
-- (nioko 2026-12-23). Given once per file, marked #start: also to a guest whose file is from
-- before this, but not again to one that has thrown its lamp away.
local startGiven = false
local function giveStart(path)
    startGiven = false
    local has = {}
    local f = path and io.open(path, "r")
    if f then
        for line in f:lines() do
            if line == "#start" then startGiven = true end
            has[#has + 1] = line
        end
        f:close()
    end
    if startGiven then return end
    local pack
    for _, inv in ipairs(inventories()) do
        if inv:GetFName():ToString() == "WeightInventory" then pack = inv end
    end
    localPC():GetWorld().AuthorityGameMode.InitialEquipmentItems:ForEach(function(k, v)
        local slot, item = k:get(), v:get()
        local itemPath = pathOf(item)
        for _, line in ipairs(has) do
            -- Any head lamp will do, but the armour one has no light.
            local lit = line:find("HeadLight", 1, true) and not line:find("ArmorHeadLight", 1, true)
            if line:find(itemPath, 1, true) or (itemPath:find("HeadLight", 1, true) and lit) then return end
        end
        local packSlot = pack:GetNextEmptySlot()
        local added = pack:AddToSlot(item, packSlot, { ItemCount = 1, Flags = 3, Version = 30 }, true)
        log("inventarie: startutrustning %s: %s", itemPath:match("[^%.]+$"), tostring(added))
        if not (added and added > 0) then return end
        pendingEquip = pendingEquip or { at = os.clock() + 1, items = {} }
        table.insert(pendingEquip.items, { comp = "EquipmentComponent", slot = slot, packSlot = packSlot, count = 1, path = itemPath })
    end)
    startGiven = true
end

local INV_COMP = "/Script/Voyage.VoyageBaseInventoryComponent"
local function wornTick()
    if not pendingWorn or os.clock() < pendingWorn.at then return end
    local pw = pendingWorn
    pw.tries, pw.at = pw.tries + 1, os.clock() + 1
    local cls = StaticFindObject(INV_COMP)
    for _, a in ipairs(FindObjects(0, "BP_DynamicMeshActor_C", "", 0, 0x30, false) or {}) do
        pcall(function()
            if not a:IsValid() then return end
            local l = a:K2_GetActorLocation()
            if (l.X - pw.loc.X) ^ 2 + (l.Y - pw.loc.Y) ^ 2 + (l.Z - pw.loc.Z) ^ 2 > 600 ^ 2 then return end
            local inv = a:GetComponentByClass(cls)
            if not (inv and inv:IsValid()) then return end
            for i, w in ipairs(pw.items) do
                if inv:GetNumItems(w.item) > 0 then
                    local done = false
                    inv.Items:ForEach(function(_, v)
                        if done then return end
                        local data = v:get().Data
                        local arr = data.ItemData
                        if arr:GetArrayNum() > 0 then return end
                        for j, b in ipairs(w.bytes) do arr[j] = b end
                        if w.flags then data.Flags = w.flags end
                        done = true
                    end)
                    if done then
                        log("inventarie: tillstånd för buren %s (%d byte) på marken", w.path:match("[^%.]+$") or w.path, #w.bytes)
                        table.remove(pw.items, i)
                        return
                    end
                end
            end
        end)
    end
    if #pw.items == 0 or pw.tries >= 5 then
        for _, w in ipairs(pw.items) do log("inventarie: hittade inte buren %s på marken", w.path) end
        pendingWorn = nil
    end
end

function M.init(logFn, localPCFn, lobbyModule, io, propsModule)
    log, localPC, lobby, ioName, props = logFn, localPCFn, lobbyModule, io, propsModule
end

local function hasLines(path)
    local f = path and io.open(path, "r")
    if not f then return false end
    local any = false
    for line in f:lines() do
        if line ~= "" and line:sub(1, 1) ~= "#" then any = true break end
    end
    f:close()
    return any
end

-- The host: a world loaded with an empty player while the mod's copy has
-- things is one saved after a death; the copy is put back.
local function hostTick(now, p)
    local path = hostFilePath()
    if not path then return end
    includeVault = true
    if not restored then
        -- Adding items spawns the equipped ones; at the moment the mod
        -- registers its hooks after the load that crashed UE4SS.
        if not hostSeen then
            includeVault = false
            local n, whole = itemCount()
            includeVault = true
            -- One that could not be read yet is not an empty player.
            unread = unread or now
            if not whole and now - unread < UNREAD_WAIT then return end
            hostSeen, hostEmpty = now, n == 0
        end
        if now - hostSeen < HOST_RESTORE_DELAY then return end
        restored = true
        lastSave = now
        if lobby.foreign() then
            includeVault = false
            local own = savedPerson() or personPath()
            log("spelare: världen är den andras sparning, egna saker från %s", tostring(own))
            local ok, err = pcall(restore, own, true)
            if ok then
                local okG, errG = pcall(giveStart, own)
                if not okG then log("inventarie: startutrustning: %s", tostring(errG)) end
                lobby.ownPlayer()
            else
                hostBroken = true
                log("spelare-fel vid återställning, sparar inte över filen: %s", tostring(err))
            end
            return
        end
        -- Without the vault: prog.lua refills it from the skills at load, so with it
        -- the count was never 0 and an emptied player was never put back (player
        -- reports 2026-12-07); 20 s later the empty player overwrote the copy.
        includeVault = false
        local n = itemCount()
        includeVault = true
        -- The slot's own file can be from another world that was in it before.
        if n == 0 and not exists(personPath()) then path = savedPerson() or path end
        -- Had things as the world was entered: put away since, not lost in a death.
        if n == 0 and hostEmpty and hasLines(path) then
            log("spelare: världen laddades utan spelare, lägger tillbaka från %s", path)
            local src = io.open(path, "r")
            local bak = src and io.open(path .. ".bak", "w")
            if bak then bak:write(src:read("*a")) bak:close() end
            if src then src:close() end
            local ok, err = pcall(restore, path, false)
            if not ok then
                hostBroken = true
                log("spelare-fel vid återställning, sparar inte över filen: %s", tostring(err))
            end
        else
            log("spelare: %d föremål i världen, ingen återställning", n)
        end
        return
    end
    if hostBroken or (now - lastSave < SAVE_SECONDS and savedAs == lobby.worldId()) then return end
    lastSave, savedAs = now, lobby.worldId()
    local okD, dead = pcall(function() return survival(p):IsDead() end)
    if not okD or dead then return end
    local ok, err = pcall(save, path, function() return bodyLine(p) end)
    if not ok then log("spelare-fel vid sparning: %s", tostring(err)) end
    if ok and personPath() then copyFile(path, personPath(), "#start\n") end
end

-- The guest's things, to its files.
local function guestSave()
    pcall(backupOnce, filePath())
    local ok, err = pcall(save, filePath(), startGiven and "#start" or nil)
    if not ok then log("inventarie-fel vid sparning: %s", tostring(err)) end
    if ok and namePath() then copyFile(filePath(), namePath()) end
    if ok and personPath() then copyFile(filePath(), personPath()) end
end

-- Whether things came or went since the last write. Written within seconds then, not at the
-- next SAVE_SECONDS: after a crash or the game's own quit button what was put in a box just
-- before was there and in the backpack, and what was picked up was gone. Once per change,
-- also when the write fails.
local LOOK_SECONDS = 5
local lastLook, tried = -100, nil
local function thingsChanged(now)
    if now - lastLook < LOOK_SECONDS then return false end
    lastLook = now
    local ok, _, _, things = pcall(fingerprint)
    if not ok or things == lastThings or things == tried then return false end
    tried = things
    return true
end

-- Called where the guest leaves the world (lobby.lua), while its character is still there.
-- Only into the file of the world it was last written for, and by the tick's own rules.
function M.flush()
    if not restored or lobby.role() ~= "guest" or not lobby.guestKey() or savedAs ~= lobby.worldId() then return end
    local ok, err = pcall(function()
        local p = localPC().Pawn
        if not (p and p:IsValid() and p:IsA(StaticFindObject("/Script/Engine.Character"))) then return end
        includeVault = false
        guestSave()
    end)
    if not ok then log("inventarie-fel vid sparning: %s", tostring(err)) end
end

-- Called on the mod tick once the world has settled (main.lua waits 30 s).
function M.tick(now)
    local okW, errW = pcall(wornTick)
    if not okW then pendingWorn = nil log("inventarie: tillstånd på marken: %s", tostring(errW)) end
    local okE, errE = pcall(equipTick)
    if not okE then log("inventarie: ta på igen: %s", tostring(errE)) end
    local p = localPC().Pawn
    if not (p and p:IsValid()) then return end
    -- In a vehicle (gyro, boat wheel, drone) the pawn is the vehicle: its empty
    -- boxes were read as the player's inventory and the file written empty
    -- (user 2026-12-01). Nothing is read or written until back in the body.
    if not p:IsA(StaticFindObject("/Script/Engine.Character")) then return end
    if lobby.role() == "host" then return hostTick(now, p) end
    if lobby.role() ~= "guest" or not lobby.guestKey() then return end
    includeVault = false
    if not restored then
        restored = true
        local path = filePath()
        local person = savedPerson()
        path = person or path
        -- Joined another way than last time (LAN instead of Steam, a new address): the
        -- same host's file by its name (issue #4 point 2, 2026-12-05).
        if not person and not hasLines(path) and hasLines(namePath()) then
            log("inventarie: inget sparat för %s, tar %s (samma värd och värld)", tostring(path), namePath())
            path = namePath()
        end
        -- Back as the guest in a copy of a world it hosted itself: its things are in
        -- its own host file for that world (user 2026-12-05, swapping host).
        local origin = lobby.ownOrigin()
        if origin and not person and not hasLines(path) then
            local own = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/spelare_" .. origin .. ".txt"
            if hasLines(own) then
                log("inventarie: förra värdens egna saker från %s", own)
                path = own
            end
        end
        local ok, err = pcall(restore, path, true)
        if not ok then log("inventarie-fel vid återställning: %s", tostring(err)) end
        if ok then
            local okG, errG = pcall(giveStart, path)
            if not okG then log("inventarie: startutrustning: %s", tostring(errG)) end
        end
        lastSave = now
        return
    end
    if now - lastSave >= SAVE_SECONDS or savedAs ~= lobby.worldId() or thingsChanged(now) then
        lastSave, savedAs = now, lobby.worldId()
        guestSave()
    end
end

-- A new world load starts over.
function M.reset()
    hostBroken, unread = nil, nil
    restored, hostSeen, hostEmpty, pendingWorn, pendingEquip, backedUp = false, nil, nil, nil, nil, {}
end

return M
