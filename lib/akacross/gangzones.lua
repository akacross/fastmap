-- Reconnect-safe access to SA-MP's gangzone pool.
local ffi = require('ffi')
local M = { _VERSION = '0.1.0' }

pcall(ffi.cdef, [[
    struct stGangzone {
        float fPosition[4];
        uint32_t dwColor;
        uint32_t dwAltColor;
    };

    struct stGangzonePool {
        struct stGangzone *pGangzone[1024];
        int iIsListed[1024];
    };
]])

local poolPtr, poolData

function M.refresh()
    if sampGetGamestate() ~= 3 then
        poolPtr, poolData = nil, nil
        return nil, nil
    end
    local ptr = sampGetGangzonePoolPtr()
    if not ptr or ptr == 0 then
        poolPtr, poolData = nil, nil
    elseif ptr ~= poolPtr then
        poolPtr = ptr
        poolData = ffi.cast('struct stGangzonePool*', ptr)
    end
    return poolData, poolPtr
end

return M
