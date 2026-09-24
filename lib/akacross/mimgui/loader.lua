local M = {_VERSION = '0.1.3'}
local selected, instance
local builds = {
    ['1.72'] = 'akacross.mimgui.v1_72',
    ['1.92.8'] = 'akacross.mimgui.v1_92_8',
}

-- Keep clicks out of a context whose window another script's covers.
-- Installed from here, around the runtime, because the versioned bundles
-- are only installed when missing and so never receive an edit. Soft: a
-- failure leaves every mouse message delivered, exactly as before.
-- Only modules the runtime itself already loaded: this never loads one.
local function installGate(dx9, imguiM, version)
    if type(dx9) ~= 'table' or type(imguiM) ~= 'table' then return end
    local okGate, gateM = pcall(require, 'akacross.mimgui.gate')
    if okGate then
        local ok, err = pcall(gateM.install, instance, dx9, imguiM, version)
        if not ok then M.gateError = err end
    else
        M.gateError = gateM
    end
end

-- Call before importing any UI module to override settings for one script.
-- A failed native load still requires a fresh Lua state: ffi.cdef cannot undo.
function M.load(version)
    local explicit = version
    version = version or selected or require('akacross.mimgui.settings').version
    assert(builds[version], 'mimgui: unsupported version ' .. tostring(version) .. ' (use 1.72 or 1.92.8)')
    assert(not selected or selected == version,
        'mimgui: reload the script to switch from ' .. tostring(selected) .. ' to ' .. version)
    if instance then return instance end
    -- A script written before this selector may require stock mimgui itself
    -- ahead of the shared UI modules. Its FFI types now own this Lua state,
    -- so no akacross build can load beside it, and refusing would take every
    -- UI module down with it. Stock is 1.72, the API these modules are
    -- written against, and they already feature-test what only the modified
    -- build adds (DeferPresent, RenderForeign), so share it instead. Only an
    -- explicit request for another version is a mistake worth failing on.
    local stock = package.loaded['mimgui']
    if type(stock) == 'table' then
        if explicit and explicit ~= '1.72' then
            error('mimgui: this script already loaded stock mimgui (1.72); it cannot also load ' .. explicit, 2)
        end
        selected, instance, M.stock = '1.72', stock, true
        installGate(package.loaded['mimgui.dx9'], package.loaded['mimgui.imgui'], '1.72')
        return instance
    end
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
    installGate(package.loaded[builds[version] .. '.dx9'],
        package.loaded[builds[version] .. '.imgui'], version)
    return instance
end

--- Which build is live, for anything that needs to report or branch on it.
function M.version() return selected end

return M
