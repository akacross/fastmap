--[[
    fastmap.capture - the gangzone pool reader, and nothing else.

    autobind.capture is a turf-capture feature: auto-capture scheduling, capture
    dialog handling, faction tracking. The map overlay needs exactly one
    function out of it - the pool pointer, so it can draw the turf rectangles -
    so that one function came across rather than the other 180 lines.

    The `struct stGangzonePool` cdef lives in fastmap.lua, which is always
    loaded before this: fastmap requires this module lazily, on the first frame
    that draws gangzones, long after its own ffi.cdef has run.
]]

local ffi = require('ffi')

local M = { _VERSION = '0.1.0' }

local gangZonePoolPtr, gangZoneData

--[[
    refreshGangZonePool() -> data, ptr

    Re-casts only when the pool pointer actually moves. SA-MP reallocates the
    pool across a reconnect, so caching the cdata without checking the pointer
    would leave the overlay reading freed memory.

    Returns nil when not in-game: gamestate 3 is "connected and spawned", and
    the pool does not exist before that.
]]
function M.refreshGangZonePool()
    if sampGetGamestate() ~= 3 then
        gangZonePoolPtr, gangZoneData = nil, nil
        return nil, nil
    end
    local p = sampGetGangzonePoolPtr()
    if not p or p == 0 then
        gangZonePoolPtr, gangZoneData = nil, nil
    elseif p ~= gangZonePoolPtr then
        gangZonePoolPtr = p
        gangZoneData = ffi.cast('struct stGangzonePool*', p)
    end
    return gangZoneData, gangZonePoolPtr
end

return M
