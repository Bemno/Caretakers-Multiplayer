-- Is this object still there? A dead one answers false, without a line in the
-- report log. Two shapes turn up: nil (the game returned nothing) and a null
-- wrapper, on which every call fails with "Tried calling a member function but
-- the UObject instance is nullptr". A merged-away crate keeps one, and props.lua
-- had to pcall every validity check because of it - eight such lines in the
-- report log of 2026-12-07 (0.2.44). A dead object is a question, not an error.
local M = {}

-- Taken at load time: main.lua replaces the global pcall with its logging one, and
-- it requires the modules before it does, so this is still the plain pcall.
local rawPcall = pcall

local function probe(o) return o:IsValid() end

function M.of(o)
    if not o then return false end
    local ok, valid = rawPcall(probe, o)
    return (ok and valid) and true or false
end

-- A call that may fail on an object that still answers some of its methods:
-- the same plain pcall, so the failure is not a line in the report log.
function M.try(f, ...)
    return rawPcall(f, ...)
end

return M
