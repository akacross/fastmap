-- fastmap adapter for the shared asynchronous texture loader.
local textures = require('akacross.textures')
local imgui = require('akacross.mimgui')

local M = { _VERSION = '0.2.3' }
-- asset messages go to the script's logger (logs\akacross.log); bound late
local logM = require('akacross.log')
local logAssets = logM.scope('assets')

-- Kept global while fastmap.fastmap still consumes the original entry API.
imguiTextures = {map = nil, mapHD = nil, mapIcons = nil}

local loader = textures.new{
    imgui = imgui,
    textures = imguiTextures,
    ready = function(name)
        local flag = safeToCreateTextures[name]
        return flag and flag[0] or false
    end,
    path = function(name, exists)
        local dds = Files[name .. 'Dds']
        if dds and exists(dds) then return dds end
        local fallback = Files[name]
        if fallback and exists(fallback) then return fallback end
    end,
    debug = function(message)
        if message:find('texture loader:', 1, true) then
            debugMessage(message, false, true)
        else
            logAssets.line(message)
        end
    end,
}

function M.pump() return loader:pump() end
function M.want(name) return loader:want(name) end
-- From the main loop only, once no frame can still draw it.
function M.release(name) return loader:release(name) end

return M
