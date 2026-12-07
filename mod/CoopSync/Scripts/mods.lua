-- Bridge for other mods (e.g. RemoteSwitch): they run in their own Lua state, so
-- they talk to CoopSync through three files in io/<io>/:
--   mods_role.txt  "host", "guest" or empty, written here
--   mods_out.txt   lines "<mod>|field|..." appended by the mod, sent to the other game
--   mods_in.txt    the same lines from the other game, appended here for the mod
-- A field "#<save id>" is an object id: translated to the other game's id on the
-- way out and back to the local one on the way in ("#?" when it is not here).
local M = {}

local net, log, props
local dir
local outOffset = 0
local lastRead = 0
local READ_SECONDS = 0.5

local function write(name, text, mode)
    local f = io.open(dir .. name, mode)
    if not f then return end
    f:write(text)
    f:close()
end

local function size(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local s = f:seek("end")
    f:close()
    return s
end

function M.init(netModule, logFn, propsModule, ioName)
    net, log, props = netModule, logFn, propsModule
    dir = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/"
    write("mods_role.txt", "", "w")
    write("mods_in.txt", "", "w")
    outOffset = size(dir .. "mods_out.txt")
end

function M.setRole(r)
    write("mods_role.txt", r or "", "w")
    -- Lines a mod wrote while there was no session are not sent.
    outOffset = size(dir .. "mods_out.txt")
end

function M.tick()
    local t = os.clock()
    if t - lastRead < READ_SECONDS then return end
    lastRead = t
    local f = io.open(dir .. "mods_out.txt", "rb")
    if not f then return end
    local s = f:seek("end")
    if s < outOffset then outOffset = 0 end
    if s == outOffset then f:close() return end
    f:seek("set", outOffset)
    local data = f:read(s - outOffset)
    f:close()
    local last = data and data:match(".*()\n")
    if not last then return end
    outOffset = outOffset + last
    for line in data:sub(1, last):gmatch("([^\n]*)\n") do
        local fields = {}
        for part in (line:gsub("\r", "") .. "|"):gmatch("([^|]*)|") do
            if part:sub(1, 1) == "#" and part ~= "#?" then
                fields[#fields + 1] = "#" .. props.wire(part:sub(2))
            else
                fields[#fields + 1] = part
            end
        end
        if #fields >= 2 and fields[1] ~= "" then net.send("mod", table.unpack(fields)) end
    end
end

function M.handle(msg)
    if msg[1] ~= "mod" then return false end
    local out = {}
    for i = 3, #msg do
        local part = msg[i]
        if part:sub(1, 1) == "#" and part ~= "#?" then
            local local_
            pcall(function()
                local pc = props.findById(part:sub(2))
                if pc and pc:IsValid() then local_ = tostring(pc.PersistentUniqueId) end
            end)
            part = "#" .. (local_ or "?")
        end
        out[#out + 1] = part
    end
    write("mods_in.txt", table.concat(out, "|") .. "\n", "ab")
    return true
end

return M
