-- Line-based link to coopnet.py through two append-only files.
-- out.log: written here, read by coopnet. in.log: written by coopnet, read here.
local M = {}

local OUT, IN
local inOffset = 0
local seq = 0
-- Both files stay open: opening a file that another process is writing cost
-- about 10 ms a time on Windows (each tick, and each message sent).
local outFile, inFile
-- The files are emptied as they are read, the same handshake as IO_LIMIT in
-- coopnet.py (GitHub #20): the reader asks with iofull|0|<gen>|<n>, the writer
-- drops the first n bytes and starts the file with iotrim|0|<gen>, which the
-- reader waits for.
local IO_LIMIT = 1048576
local inWait, inGen, outTrimmed = nil, 0, nil

local function fileSize(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local size = f:seek("end")
    f:close()
    return size
end

-- Skip whatever is already in in.log so a hot reload does not replay old messages.
function M.init(role)
    local dir = "ue4ss/Mods/CoopSync/io/" .. role .. "/"
    OUT, IN = dir .. "out.log", dir .. "in.log"
    inOffset = fileSize(IN)
end

-- While the test bench replays a recording here (uppspela.lua), nothing that
-- changes the world reaches the other game: replayed recycler output was
-- sent on as drops and threw the host's boat about (2026-11-15).
local QUIET_ALLOWED = { pos = true, ping = true, pong = true, hello = true, welcome = true }
M.quietUntil = 0

function M.send(kind, ...)
    if os.clock() < M.quietUntil and not QUIET_ALLOWED[kind] then return true end
    seq = seq + 1
    local parts = { kind, tostring(seq) }
    -- select, not ipairs({...}): ipairs stops at the first nil, which silently
    -- dropped every field after it. A nil between fields becomes an empty field;
    -- trailing nils are still left out, since receivers test those fields for nil.
    local last = select("#", ...)
    while last > 0 and select(last, ...) == nil do last = last - 1 end
    for i = 1, last do
        local v = select(i, ...)
        parts[#parts + 1] = v == nil and "" or tostring(v)
    end
    return M.writeLine(table.concat(parts, "|"))
end

function M.writeLine(line)
    if not outFile then outFile = io.open(OUT, "ab") end
    if not outFile then return false end
    local ok = pcall(function()
        outFile:write(line, "\n")
        outFile:flush()
    end)
    if not ok then pcall(function() outFile:close() end) outFile = nil return false end
    return true
end

local function trimOut(line)
    local gen, n = line:match("^iofull|0|(%d+)|(%d+)$")
    if not gen or gen == outTrimmed then return end
    outTrimmed, n = gen, tonumber(n)
    if outFile then pcall(function() outFile:close() end) outFile = nil end
    local f = io.open(OUT, "rb")
    if not f then return end
    local tail
    if (f:seek("end") or 0) >= n then
        f:seek("set", n)
        tail = f:read("a")
    end
    f:close()
    if not tail then return end
    outFile = io.open(OUT, "wb")
    if outFile then
        outFile:write("iotrim|0|", gen, "\n", tail)
        outFile:flush()
    end
end

-- Returns a list of messages, each a table {kind, seq, field1, ...}.
function M.receive()
    if not inFile then inFile = io.open(IN, "rb") end
    local f = inFile
    if not f then return {} end
    local okS, size = pcall(f.seek, f, "end")
    if not okS or not size then pcall(f.close, f) inFile = nil return {} end
    if inWait then
        f:seek("set", 0)
        -- Smaller than when it asked: emptied, or coopnet restarted.
        if size >= inWait and f:read("L") ~= "iotrim|0|" .. inGen .. "\n" then
            f:seek("set", inWait)
            local data = f:read(size - inWait) or ""
            for line in data:gmatch("([^\n]*)\n") do
                if line:sub(1, 9) == "iofull|0|" then trimOut(line) end
            end
            return {}
        end
        inWait, inOffset = nil, 0
    end
    if size < inOffset then inOffset = 0 end
    if size == inOffset then return {} end
    f:seek("set", inOffset)
    local data = f:read(size - inOffset)
    if not data then return {} end
    local lastNewline = data:match(".*()\n")
    if not lastNewline then return {} end
    inOffset = inOffset + lastNewline
    local msgs = {}
    for line in data:sub(1, lastNewline):gmatch("([^\n]*)\n") do
        if line:sub(1, 9) == "iofull|0|" then
            trimOut(line)
        elseif line:sub(1, 9) ~= "iotrim|0|" then
            local fields = {}
            for part in (line .. "|"):gmatch("([^|]*)|") do fields[#fields + 1] = part end
            if #fields >= 2 then msgs[#msgs + 1] = fields end
        end
    end
    if inOffset >= IO_LIMIT and inOffset == size then
        inWait, inGen = inOffset, inGen + 1
        M.writeLine("iofull|0|" .. inGen .. "|" .. inOffset)
    end
    return msgs
end

return M
