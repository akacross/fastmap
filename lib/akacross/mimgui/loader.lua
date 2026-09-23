local M = {_VERSION = '0.1.1'}
local selected, instance
local builds = {
    ['1.72'] = 'akacross.mimgui.v1_72',
    ['1.92.8'] = 'akacross.mimgui.v1_92_8',
}

-- Call before importing any UI module to override settings for one script.
-- A failed native load still requires a fresh Lua state: ffi.cdef cannot undo.
function M.load(version)
    version = version or selected or require('akacross.mimgui.settings').version
    assert(builds[version], 'mimgui: unsupported version ' .. tostring(version) .. ' (use 1.72 or 1.92.8)')
    assert(not selected or selected == version,
        'mimgui: reload the script to switch from ' .. tostring(selected) .. ' to ' .. version)
    if instance then return instance end
    selected = version
    instance = require(builds[version])
    -- Code in this repo is written against the 1.72 API. The newer bundle
    -- renamed cimgui's overload suffixes and dropped the _nonUDT2 variants,
    -- so bridge those names before anything requires a UI module. compat72
    -- also restores stroke argument order and adapts texture handles without
    -- per-draw exception probes.
    if version == '1.92.8' then
        local ok, compat = pcall(require, 'akacross.mimgui.compat72')
        if ok then
            local _, added = compat.apply(instance)
            M.compat = {applied = added, missing = compat.missing}
        else
            M.compat = {applied = 0, error = compat}
        end
    end
    return instance
end

--- Which build is live, for anything that needs to report or branch on it.
function M.version() return selected end

return M
