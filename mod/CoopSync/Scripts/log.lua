-- The mod's one log: every module writes its lines through this file, so
-- what a line looks like is decided here and nowhere else.
--
--   local log = require("log")
--   log.error(fmt, ...)   something failed; on disk at once
--   log.warn(fmt, ...)    unexpected, the mod carries on
--   log.info(fmt, ...)    what always matters: the session (roles, players,
--                         joins, kicks, worlds, saves, settings); log(fmt, ...)
--                         is the same
--   log.debug(fmt, ...)   debugging: traces, measurements, objects found,
--                         hooks set up, per-event chatter
--
-- With up to eight players performance comes before debugging, so debug
-- lines are off by default: log.debug then returns before formatting
-- anything, and work done only for debug lines asks log.debugOn first.
-- On/off: the host setting "debuglog" (hostset.lua), in a session the host's
-- value for everyone; outside one, this game's own.
--
-- A line in the console and the file: "[ERROR] text", "[WARN] text",
-- "[INFO] text", "[DEBUG] text" (the file with the time in front).
local M = {}

M.debugOn = false

-- Set by main.lua: sink(level, fmt, ...) writes one line.
M.sink = nil

M.TAG = { error = "[ERROR] ", warn = "[WARN] ", info = "[INFO] ", debug = "[DEBUG] " }

-- The line for a level, as it is written.
function M.line(level, fmt, ...)
    return M.TAG[level] .. string.format(fmt, ...)
end

-- What of an error's text goes into a log line: its first line. UE4SS's
-- property errors have their reason on the second ("[push_weakobjectproperty]
-- Error:", then " Operation::GetParam is not supported", then a stack dump),
-- and the log showed the first alone, the same for every reason; for those
-- the reason comes along.
function M.errorLine(text)
    text = tostring(text)
    local first, rest = text:match("^([^\n]*)\n?(.*)$")
    if first:find("Error:%s*$") then
        local why = rest:match("^%s*([^\n]-)%s*\n") or rest:match("^%s*([^\n]-)%s*$")
        if why and why ~= "" then first = first .. " " .. why end
    end
    return first
end

function M.error(fmt, ...) if M.sink then M.sink("error", fmt, ...) end end
function M.warn(fmt, ...) if M.sink then M.sink("warn", fmt, ...) end end
function M.info(fmt, ...) if M.sink then M.sink("info", fmt, ...) end end
function M.debug(fmt, ...)
    if not M.debugOn or not M.sink then return end
    M.sink("debug", fmt, ...)
end

-- The log a module's init was given: this one, or (the tests) a plain
-- function(fmt, ...) that takes the module's error, warn and info lines
-- instead. Debug lines always go through this file, and so does a setting
-- (debugOn) written through the one a module was given.
function M.of(fn)
    if type(fn) == "table" then return fn end
    if type(fn) ~= "function" then return M end
    return setmetatable({ error = fn, warn = fn, info = fn },
        { __index = M, __newindex = M, __call = function(_, fmt, ...) return fn(fmt, ...) end })
end

-- The UE4SS text console (ConsoleEnabled = 1) shows UTF-8 beyond ASCII as
-- broken characters; the log files are UTF-8 and stay as they are. The
-- console gets Latin letters without their accents instead, anything else
-- outside ASCII as "?".
local ASCII = {
    ["\195\165"] = "a", ["\195\164"] = "a", ["\195\182"] = "o", ["\195\133"] = "A", ["\195\132"] = "A", ["\195\150"] = "O",
    ["\195\188"] = "u", ["\195\156"] = "U", ["\195\159"] = "ss", ["\195\169"] = "e", ["\195\168"] = "e", ["\195\170"] = "e",
    ["\195\137"] = "E", ["\195\160"] = "a", ["\195\162"] = "a", ["\195\167"] = "c", ["\195\180"] = "o", ["\195\174"] = "i",
    ["\195\175"] = "i", ["\195\177"] = "n", ["\195\179"] = "o", ["\195\161"] = "a", ["\195\173"] = "i", ["\195\186"] = "u",
    ["\195\184"] = "o", ["\195\152"] = "O", ["\195\166"] = "ae", ["\195\134"] = "AE",
    ["\226\128\166"] = "...", ["\226\128\147"] = "-", ["\226\128\148"] = "-",
}
function M.ascii(s)
    if not s:find("[\128-\255]") then return s end
    return (s:gsub("[\192-\247][\128-\191]*", function(c) return ASCII[c] or "?" end):gsub("[\128-\255]", "?"))
end

return setmetatable(M, { __call = function(_, fmt, ...) return M.info(fmt, ...) end })
