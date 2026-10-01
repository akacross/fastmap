-- Reconnect-safe access to SA-MP's gangzone pool.
local ffi = require('ffi')
local M = { _VERSION = '0.1.2' }
-- Lines go to the script's logger (akacross.log: moonloader.log for warnings
-- and errors, logs\akacross.log for info and above); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('gangzones') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[gangzones] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


--[[
    Declared one struct per pcall. As one block, a state where another library
    had already declared stGangzone (SAMP.Lua's structures, fastmap's cdefs)
    aborted the whole cdef at the first struct, stGangzonePool was never
    declared, and every refresh threw "undeclared or implicit tag
    'stGangzonePool'". Separately, an existing declaration is simply kept.
]]
pcall(ffi.cdef, [[
    struct stGangzone {
        float fPosition[4];
        uint32_t dwColor;
        uint32_t dwAltColor;
    };
]])
pcall(ffi.cdef, [[
    struct stGangzonePool {
        struct stGangzone *pGangzone[1024];
        int iIsListed[1024];
    };
]])

local poolPtr, poolData
local castFailed = false   -- report once, not every refresh

function M.refresh()
    if sampGetGamestate() ~= 3 then
        poolPtr, poolData = nil, nil
        return nil, nil
    end
    local ptr = sampGetGangzonePoolPtr()
    if not ptr or ptr == 0 then
        poolPtr, poolData = nil, nil
    elseif ptr ~= poolPtr then
        -- If the struct still cannot be named, there is no pool to read:
        -- callers already treat nil as "no gangzones", which is the safe
        -- answer, rather than throwing out of every loop that asks.
        local ok, data = pcall(ffi.cast, 'struct stGangzonePool*', ptr)
        if ok then
            poolPtr, poolData = ptr, data
        else
            poolPtr, poolData = nil, nil
            if not castFailed then
                castFailed = true
                L.warn('gangzone pool unavailable: %s', tostring(data))
            end
        end
    end
    return poolData, poolPtr
end

return M
