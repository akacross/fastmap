-- LuaJIT's FFI declarations and metatypes belong to the whole Lua state.
local M = {_VERSION = '0.1.0'}
local claimed

function M.claim(namespace)
    if claimed then
        assert(claimed == namespace,
            'mimgui: cannot mix ' .. claimed .. ' and ' .. namespace .. '; reload the script to switch versions')
        return
    end
    local ffi = require('ffi')
    assert(not pcall(ffi.typeof, 'ImVec2'),
        'mimgui: another ImGui binding is already loaded; select a version before loading UI modules')
    claimed = namespace
    -- Leave the stock files untouched, but reject accidental mixing in this
    -- script before stock mimgui can redefine the same native structures.
    local function rejectStock()
        error('mimgui: ' .. namespace .. ' is active; use akacross.mimgui throughout this script', 2)
    end
    for _, name in ipairs({'mimgui', 'mimgui.init', 'mimgui.imgui', 'mimgui.dx9'}) do
        package.preload[name] = rejectStock
    end
end

return M
