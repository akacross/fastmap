-- SPDX-License-Identifier: GPL-3.0-or-later
script_name("fastmap")
script_description("Full-screen world map, minimap and a path-node GPS router.")
script_version("0.2.14")
script_authors("akacross")
script_url("https://github.com/akacross/fastmap")

-- Profiler first (akacross.perf): it has to see every wait() and event handler
-- this script registers. Inert until /perf turns it on for every mod at once.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end

--[[
    fastmap - the FastMap/MiniMap overlay and the GPS router (docs/FASTMAP.md).
    The map modules read their state (`FastMap`, `Gps`, `menu`,
    `customMapData`, `baseSize`, `imguiTextures`) as globals, which this entry
    owns in its Lua state. Each window descriptor carries both `open`
    (akacross.window) and `window` (the map modules) on the same cdata.
    Coexistence with autobind is akacross.claims: `supersedes = {'autobind'}`.
]]

local thisScriptRef = thisScript()
local scriptName    = thisScriptRef.name
local scriptVersion = thisScriptRef.version
local shortName     = "fm"
local MOD_ID        = 'fastmap'
local REPO_URL      = 'https://updates.akacross.com/akacross/fastmap'
local RELEASE_REF   = 'v' .. scriptVersion

-- Exit gate: set in onScriptTerminate so the draw callback stops before the D3D
-- teardown (docs/CRASH_ANALYSIS.md step 0).
local terminating = false

-- ---------------------------------------------------------------------------
-- Dependencies
-- ---------------------------------------------------------------------------
local DEPENDENCIES = {
    {name = 'moonloader',         var = 'moonloader'},
    {name = 'ffi',                var = 'ffi'},
    {name = 'memory',             var = 'memory'},
    {name = 'bit',                var = 'bit'},
    {name = 'akacross.mimgui',             var = 'imgui'},
    {name = 'vkeys',              var = 'vk'},
    {name = 'samp.events',        var = 'sampev', required = false},
    {name = 'lanes',              var = 'lanes',  required = false}, -- async texture reads
    {name = 'akacross.colors',    var = 'colors'},      -- clr_* globals (this one IS a load side effect)
    {name = 'akacross.functions', var = 'extra_funcs'}, -- keycheck etc, via install_globals below
    {name = 'akacross.scale',     var = 'scaleM'},
    {name = 'akacross.config',    var = 'configM'},
    {name = 'akacross.window',    var = 'windowM'},
    {name = 'akacross.app',       var = 'appM'},
    {name = 'akacross.updater',       var = 'updaterM'},   -- the release flow (UI-free)
    {name = 'akacross.update_ui',     var = 'updateUiM'},   -- its banner, section and window
    {name = 'akacross.style',     var = 'styleM'},
    {name = 'akacross.ui',        var = 'uiM'},
    {name = 'akacross.cursor',    var = 'cursorM'},
    {name = 'akacross.notifications', var = 'notification'},
    {name = 'akacross.log', var = 'logM'},
    {name = 'akacross.commands', var = 'cmdM'},   -- chat commands, handed back on terminate
    {name = 'akacross.hotkeys',   var = 'hotkeysM'},    -- the bind set (editor: akacross.keybinds)
    {name = 'akacross.imgui_funcs', var = 'imgui_funcs'},
    {name = 'akacross.font_atlas',  var = 'fontAtlasM'},
    {name = 'akacross.player',      var = 'playerM'},
    {name = 'akacross.claims',    var = 'claimsM'},
    {name = 'akacross.draw',      var = 'drawM'},       -- the GPS world ribbon (mimgui)
    {name = 'fAwesome5',          var = 'fa', required = false},
}

--[[
    The assets this release draws with, for the release manifest. Literal
    paths and URLs: the generator reads this table from the file. A changed
    hash means a republished atlas, which is fetched. The HD map is `lazy`
    (11 MB, only for HD). The detail packs are not here: they are optional
    downloads (TILE_PACKS).
]]
local ASSETS = {
    {
        path = 'fastmap/sa_map.dds',
        url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map.dds',
        fallback = {
            path = 'fastmap/sa_map.png',
            url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map.png',
        },
    },
    {
        path = 'fastmap/sa_map_icons.dds',
        url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map_icons.dds',
        fallback = {
            path = 'fastmap/sa_map_icons.png',
            url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map_icons.png',
        },
    },
    {
        path = 'fastmap/sa_map_hd.dds',
        url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map_hd.dds',
        lazy = true,
        fallback = {
            path = 'fastmap/sa_map_hd.png',
            url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map_hd.png',
        },
    },
}

-- The detail packs: downloaded only when the player starts one (Interface >
-- Detail tiles), each with its own switch - never by the updater or the map. A
-- download is checked against the published size and SHA-256 before it
-- replaces anything. The 1024 px pack is over GitLab's file limit: akacross.com.
local TILE_PACKS = {
    {key = 'mapTiles512', toggle = 'TilesMap512', label = 'Drawn map, 512 px', hd = false,
     url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map_tiles_512.pak',
     size = 25187344, sha256 = '4dddeb0f22128d0534b15d8b0b639ca45fd6a24a6506ca64c9c2a8f5904268c5'},
    {key = 'mapHDTiles512', toggle = 'TilesHD512', label = 'Satellite, 512 px', hd = true,
     url = 'https://updates.akacross.com/akacross/assets/-/raw/main/sa_map_hd_tiles_512.pak',
     size = 25187344, sha256 = '0aa3069ff039e14b48cd88d322967bdf8f3290904bb27da0e53ff46b47aaf1ca'},
    {key = 'mapHDTiles1024', toggle = 'TilesHD1024', label = 'Satellite, 1024 px', hd = true,
     url = 'https://akacross.com/download?file=sa_map_hd_tiles_1024.pak',
     size = 100684816, sha256 = '5477b68613c645f439be7b38df0833a957e260238ffad0b237d1dd65fda4dc32'},
}

-- ---------------------------------------------------------------------------
-- Bootstrap (BOOT-2/3): the same bytes in every mod - only the identity locals
-- (MOD_ID, REPO_URL, RELEASE_REF) and DEPENDENCIES above it differ. All it can
-- leave to the shared runtime is deps.boot (sync this release's manifest,
-- repair, load); what stays here fetches lib/akacross/deps.lua itself when it
-- is missing or too old to boot. Natives only: it repairs what it would import.
-- lib/akacross/test/entry_check.lua fails any entry whose copy has drifted.
-- ---------------------------------------------------------------------------
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then return false end
    local wd = getWorkingDirectory()
    local path = wd .. '\\lib\\akacross\\deps.lua'
    local f = io.open(path, 'rb')
    local text = f and f:read('*a') or ''
    if f then f:close() end
    if text:find('function deps.boot', 1, true) then return false end

    -- this release's manifest, for THIS version only: it names deps.lua's URL
    -- (the shared runtime's tag the release was built with)
    local function manifestAt(file)
        local h = io.open(file, 'rb')
        local chunk = h and loadstring(h:read('*a') or '')
        if h then h:close() end
        if not chunk then return nil end
        local ok, m = pcall(setfenv(chunk, {}))
        return ok and type(m) == 'table' and m.version == scriptVersion and type(m.files) == 'table' and m or nil
    end
    -- download, prove it, install, reload
    local function fetch(url, target, proven)
        local staging = target .. '.new'
        createDirectory(target:match('^(.*)\\'))
        os.remove(staging)
        downloadUrlToFile(url, staging, function(_, status)
            if status ~= 6 then return end
            lua_thread.create(function()
                wait(750)   -- status 6 fires before the handle closes
                if not proven(staging) then os.remove(staging) return end
                os.remove(target)
                if not os.rename(staging, target) then
                    -- Wine/Windows: rename fails while any handle is open
                    local src = io.open(staging, 'rb')
                    local dst = src and io.open(target, 'wb')
                    if dst then dst:write(src:read('*a')); dst:close() end
                    if src then src:close() end
                    os.remove(staging)
                end
                thisScriptRef:reload()
            end)
        end)
    end

    local say = '[' .. shortName:upper() .. '] lib/akacross/deps.lua is ' .. (#text > 0 and 'too old' or 'missing')
    local manifestPath = wd .. '\\lib\\' .. MOD_ID .. '\\manifest.lua'
    local m = manifestAt(manifestPath)
    if not m then
        print(say .. " - fetching this release's manifest to find it")
        fetch(REPO_URL .. '/-/raw/' .. RELEASE_REF .. '/lib/' .. MOD_ID .. '/manifest.lua', manifestPath, manifestAt)
        return true
    end
    local spec = m.files['akacross/deps.lua']
    local url = type(spec) == 'table' and type(spec.url) == 'string' and spec.url:find('^https://') and spec.url
    if not url then return false end
    if #text > 0 then
        -- an old copy is replaced at most once per version: a tag still
        -- serving it must not be refetched every launch
        local marker = wd .. '\\config\\' .. MOD_ID .. '\\.depsboot'
        local mf = io.open(marker, 'rb')
        local seen = mf and mf:read('*a')
        if mf then mf:close() end
        if seen == scriptVersion then return false end
        createDirectory(wd .. '\\config\\' .. MOD_ID)
        mf = io.open(marker, 'wb')
        if mf then mf:write(scriptVersion); mf:close() end
    end
    print(say .. ' - fetching it, then repairing the rest')
    fetch(url, path, function(file) return loadfile(file) ~= nil end)
    return true
end
if bootstrapDeps() then
    function main() wait(-1) end
    return
end

-- deps.boot: sync against this release's manifest (fetched once when absent),
-- repair what is missing, then load DEPENDENCIES in order. `repairing` means a
-- download is under way and the script reloads when it lands, so this
-- instance parks; a failed load has printed what is missing and installed a
-- main() that repeats it in chat - a module cannot end the chunk that called it.
local okDeps, deps = pcall(require, 'akacross.deps')
if not (okDeps and type(deps) == 'table' and deps.boot) then
    print('[' .. shortName:upper() .. '] cannot start - lib/akacross/deps.lua is unavailable')
    return
end
local modules, depReport, repairing = deps.boot{
    mod = MOD_ID, repo = REPO_URL, ref = RELEASE_REF, version = scriptVersion,
    label = shortName:upper(), script = thisScriptRef, dependencies = DEPENDENCIES,
}
if repairing then
    function main() wait(-1) end
    return
end
if not depReport.ok then return end

local imgui       = modules.imgui
local scaleM      = modules.scaleM
local configM     = modules.configM
local windowM     = modules.windowM
local appM        = modules.appM
local drawM       = modules.drawM
local updaterM   = modules.updaterM
local updateUiM  = modules.updateUiM
local styleM      = modules.styleM
local uiM         = modules.uiM
local cursorM     = modules.cursorM
local notification = modules.notification
local hotkeysM    = modules.hotkeysM
local fontAtlasM  = modules.fontAtlasM
local playerM     = modules.playerM
local claimsM     = modules.claimsM
local sampev      = modules.sampev
local fa          = modules.fa

-- The script's logger (akacross.log).
local logM = modules.logM
local cmdM = modules.cmdM
local log = logM.setup{name = scriptName}
imgui_funcs       = modules.imgui_funcs  -- global: fastmap.lua reads it directly
colors            = modules.colors       -- global: fastmap.lua calls colors.convertColor

local new = imgui.new

--[[
    The accent pair (akacross.style): ACCENT for small live marks (checks,
    grabs, headings, the card edge), ACCENT_DIM for large resting fills (tabs,
    headers, hovers, borders) - autofps's cyan pair. {r,g,b} floats (a hex
    integer is ignored). The title bar is akacross.app's dark #1A2029.
]]
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78

-- akacross.functions defines its helpers on the module table (setfenv); this
-- publishes them into _G - without it keycheck is nil and the keybind poll
-- dies on the first press.
require('akacross.functions').install_globals()

-- ---------------------------------------------------------------------------
-- Entry-owned globals the modules read at call time
-- ---------------------------------------------------------------------------
local screenX, screenY = getScreenResolution()
screenRes = imgui.ImVec2(screenX, screenY)

local workingDir = getWorkingDirectory()
Paths = {
    config   = workingDir .. '\\config\\',
    settings = workingDir .. '\\config\\fastmap\\',
    resource = workingDir .. '\\resource\\',
    assets   = workingDir .. '\\resource\\fastmap\\',
    fonts    = workingDir .. '\\resource\\fonts\\',
}
for _, dir in pairs(Paths) do
    if not doesDirectoryExist(dir) then createDirectory(dir) end
end

-- Asset paths. The loader prefers <name>Dds when present (a built mip chain, no
-- decode). Each resolves against resource/fastmap/, then resource/autobind/
-- (installs from when autobind owned the atlases).
local legacyAssets = workingDir .. '\\resource\\autobind\\'
local function asset(name)
    local mine = Paths.assets .. name
    if doesFileExist(mine) then return mine end
    local legacy = legacyAssets .. name
    if doesFileExist(legacy) then return legacy end
    return mine -- neither present: report the path we would prefer
end

Files = {
    map        = asset('sa_map.png'),
    mapHD      = asset('sa_map_hd.png'),
    mapIcons   = asset('sa_map_icons.png'),
    mapDds     = asset('sa_map.dds'),
    mapHDDds   = asset('sa_map_hd.dds'),
    mapIconsDds= asset('sa_map_icons.dds'),
    -- detail levels, streamed per cell by fastmap.tiles; no PNG variant
    mapTiles512    = Paths.assets .. 'sa_map_tiles_512.pak',
    mapHDTiles512  = Paths.assets .. 'sa_map_hd_tiles_512.pak',
    mapHDTiles1024 = Paths.assets .. 'sa_map_hd_tiles_1024.pak',
    fawesome5  = Paths.fonts .. 'fa-solid-900.ttf',
    samsungSans= Paths.fonts .. 'SamsungSans-Medium.ttf',
    trebucbd   = getFolderPath(0x14) .. '\\trebucbd.ttf',
}

-- The chat tag for akacross.functions' formattedAddChatMessage.
setChatTag(scriptName)

-- gps and the texture loader call this; gps type-checks it.
debugEnabled = new.bool(false)
function debugMessage(msg, toLog, toChat)
    -- One finished line from anywhere in the mod; its level comes from its
    -- words.
    if toLog ~= false then log.line(tostring(msg)) end
    if toChat and debugEnabled[0] then formattedAddChatMessage(tostring(msg)) end
end

-- placeWaypoint and removeWaypoint are MoonLoader natives: never shadow them.

-- ---------------------------------------------------------------------------
-- Globals the map modules read (checked against every GGET in them)
-- ---------------------------------------------------------------------------

-- _G. explicitly: `imgui` is a local here, and the map modules read the global.
_G.imgui = modules.imgui

-- The map modules use both spellings of the player handles.
ped, h = playerPed, playerHandle

-- Map view state
mapOuterMarginSizeInTiles = 34 -- Max 34
centerPlayerOnMap = new.bool(false)
isDragging = new.bool(false)
lastMouseX = new.float(0)
lastMouseY = new.float(0)
mousePos = imgui.ImVec2(0, 0)
windowSpacing = imgui.ImVec2(0, 0)
radarTrace = nil
wasWaypointPlaced = new.bool(false)

-- Ocean tile UVs in the map atlas: the four corners of the water-only tile,
-- reused to fill everything outside the island bounds.
fastmapOceanOffsets = imgui.ImVec4(0.5833333333333334, 0.9166666666666666, 0.6666666666666666, 1.0)

-- Sentinel coordinates whose icons are never drawn (off-world markers the
-- server parks out of sight).
ignoreMapIcons = {
    {x = 0, y = 999999},
    {x = 999999, y = 0},
    {x = -999999, y = 0},
    {x = 0, y = -999999}
}

-- The gate the texture loader checks before reading an atlas: set by
-- checkAssets() once the file is on disk, never by the loader (a flag left
-- false means an empty background, with no error).
safeToCreateTextures = {
    map = new.bool(false),
    mapHD = new.bool(false),
    mapIcons = new.bool(false)
}

-- Sets of {DDS, PNG} that make one usable texture. Either file is enough; the
-- loader prefers the DDS.
local ASSET_SETS = {
    {name = "Map",       flag = "map",      dds = "mapDds",       png = "map"},
    {name = "Map HD",    flag = "mapHD",    dds = "mapHDDds",     png = "mapHD"},
    {name = "Map Icons", flag = "mapIcons", dds = "mapIconsDds",  png = "mapIcons"},
}

--- Open the gate for every atlas on disk. Returns the sets still missing.
local function checkAssets()
    local missing = {}
    for _, set in ipairs(ASSET_SETS) do
        if doesFileExist(Files[set.dds]) or doesFileExist(Files[set.png]) then
            safeToCreateTextures[set.flag][0] = true
        else
            missing[#missing + 1] = set
        end
    end
    return missing
end

-- For fastmap.fastmap; the bounds check is akacross.player's.
function isValidPlayerId(id)
    return playerM.isValidId(id)
end

function safeGetPlayerColor(id, default)
    return playerM.color(id, default)
end

--- Cell rect for one sprite in a packed atlas: its page and place on that page.
function computeAtlasRect(a, id)
    local W, H = a.atlas_sizes[1][1], a.atlas_sizes[1][2]
    local cw, ch = a.cell_size[1], a.cell_size[2]
    local p = a.padding or 0
    local cols = math.floor((W + p) / (cw + p))
    local per = cols * math.floor((H + p) / (ch + p))
    local base = a.first_id or 0
    local rel = id - base
    if rel < 0 then return nil end
    local idx = rel % per
    return {
        atlas = math.floor(rel / per),
        x = p + (idx % cols) * (cw + p),
        y = p + math.floor(idx / cols) * (ch + p),
        w = cw, h = ch,
    }
end

--- UV rect for one sprite. Returns nothing for an id beyond the last atlas
--- page, which the callers treat as "do not draw".
function getTextureRect(a, id)
    local rec = computeAtlasRect(a, id)
    if not rec then return end
    local page = (rec.atlas or 0) + 1

    local sizes = a.atlas_sizes[page]
    if not sizes then return end
    local W, H = sizes[1], sizes[2]
    local u0, v0 = rec.x / W, rec.y / H
    local u1, v1 = (rec.x + rec.w) / W, (rec.y + rec.h) / H

    return u0, v0, u1, v1
end

--- Streamed players within maxDist (-1 = unlimited), nearest first, for the
--- map's player blips.
function getVisiblePlayers(maxDist)
    local out = {}
    local myX, myY, myZ = getCharCoordinates(ped)
    for _, peds in pairs(getAllChars()) do
        if peds ~= ped then
            local px, py, pz = getCharCoordinates(peds)
            local distance = getDistanceBetweenCoords3d(px, py, pz, myX, myY, myZ)
            if maxDist == -1 or distance < maxDist then
                local result, playerId = sampGetPlayerIdByCharHandle(peds)
                if result and not sampIsPlayerPaused(playerId) then
                    out[#out + 1] = {
                        playerId = playerId,
                        playerName = sampGetPlayerNickname(playerId),
                        playerColor = safeGetPlayerColor(playerId),
                        skinId = getCharModel(peds),
                        distance = distance,
                        pos = {x = px, y = py, z = pz},
                    }
                end
            end
        end
    end
    table.sort(out, function(a, b) return a.distance < b.distance end)
    return out
end

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------
FastMap = {
    Enable = new.bool(true),
    UseHD = new.bool(true),
    FixedNorth = new.bool(false),
    Waypoint = new.bool(false),
    AutoWaypoint = new.bool(false),
    WaypointPos = imgui.ImVec2(0, 0),
    -- The MiniMap runs independently of the full map.
    MiniMapEnable = new.bool(true),

    -- Overall icon scale, per map; the per-icon ratios below are shared.
    IconScale = new.float[1](2.0),
    MiniMapIconScale = new.float[1](4.8),

    -- Off-area icons pinned to the edge. Per map.
    IconsOnEdge = new.bool(true),
    MiniMapIconsOnEdge = new.bool(true),

    -- Frame thickness, per map.
    BorderSize = new.float[1](10.0),
    MiniMapBorderSize = new.float[1](8.0),

    -- Corner rounding, per map, applied as WindowRounding AND an inset clip and
    -- stroke (a style var alone is hidden under the tiles). 0 is square.
    Rounding = new.float[1](18.0),
    MiniMapRounding = new.float[1](42.0),

    -- Circle overrides Rounding: the circle inscribed in the window (radius off
    -- the short side). The map is cut to it, blips pin to it, and
    -- lib/fastmap/fastmap.lua strokes it (ImGui has no circular window).
    Circle = new.bool[1](false),
    MiniMapCircle = new.bool[1](true),

    -- Extra pixels on each map icon's quad.
    IconPadding = new.float[1](12.0),
    MiniMapIconPadding = new.float[1](12.0),

    -- The full map's starting zoom; the wheel still zooms freely.
    Zoom = new.float[1](2.0),

    -- The mini map's radius is the radar range (180 on foot, out to 350 with
    -- speed or altitude) times one of these presets (fastmap.radar explains
    -- the multiplier). The zoom key steps through them, GTA V style, easing in.
    -- 1.0 is the game's radar. MiniMapZoomPreset is 0-based (the closest is the
    -- default).
    MiniMapZoomPresets = new.float[3](0.46, 1.0, 1.8),
    MiniMapZoomPreset = new.int(0),

    -- The mini map's own scale over the RESOLUTION factor, not the UI slider (a
    -- game overlay where the radar was, not menu chrome).
    MiniMapScale = new.float[1](0.75),
    -- Redraw at the monitor's refresh rate: the mini map instead of 60 Hz
    -- (menu.MiniMap.refresh), the full map open instead of 30
    -- (menu.FastMap.idle).
    MatchRefresh = new.bool(true),
    -- Use each detail pack once downloaded (Interface > Detail tiles); off keeps
    -- the file and draws the overview.
    TilesMap512 = new.bool(false),
    TilesHD512 = new.bool(true),
    TilesHD1024 = new.bool(true),

    -- The two map windows' frame colours.
    BorderColor = imgui.ImVec4(0, 0, 0, 1.0),
    MiniMapBorderColor = imgui.ImVec4(0, 0, 0, 1.0),
    -- FastMap fills the screen minus this padding (px) on each edge.
    EdgePadding = new.float[1](155.0),
    -- MiniMap base size (design px at 1.0x UI scale); rendered size = base x factor.
    MiniMapSize = new.float[2](602.0, 368.0),
    -- The map key: 0 = HOLD (open while held), 1 = TOGGLE.
    KeyMode = new.int(0),
    -- Per-marker-type sizes, per map (one set cannot suit a 350px minimap and
    -- the full map). An older fastmap.json without MiniMapIconSizes gets its
    -- IconSizes copied across at load (seedMiniMapIconSizes).
    IconSizes = {
        Checkpoint = new.float[1](3.5),
        Icon = new.float[1](2.5),
        Vehicle = new.float[1](2.0),
        Player = new.float[1](3.2),
        MainPlayer = new.float[1](2.0),
        Compass = new.float[1](4.0)
    },
    MiniMapIconSizes = {
        Checkpoint = new.float[1](3.79),
        Icon = new.float[1](2.5),
        Vehicle = new.float[1](2.0),
        Player = new.float[1](2.72),
        MainPlayer = new.float[1](1.94),
        Compass = new.float[1](3.36)
    }
}

-- The marker-type keys, in settings order: one list for config, renderer and UI.
ICON_SIZE_KEYS = {"Checkpoint", "Icon", "Vehicle", "Player", "MainPlayer", "Compass"}

-- How the maps look (the Compass and Style tabs, style.json), per map. Colours
-- are ImVec4 with alpha. A function, so a tab can reset one map ('FastMap' or
-- 'MiniMap') to a fresh set.
local function newMapStyle(name)
    local mini = name == 'MiniMap'
    return {
        Compass = {
            Show = new.bool(mini),
            NorthOnly = new.bool(mini),
            Box = imgui.ImVec4(0, 0, 0, mini and 1.0 or 0.6),
            Border = imgui.ImVec4(1, 1, 1, 1),
            Letter = imgui.ImVec4(1, 1, 1, 1),
            BorderWidth = new.float[1](mini and 0.0 or 2.0),
            Rounding = new.float[1](mini and 0.5 or 0.22),    -- of the box's side: 0 square, 0.5 round
            LetterScale = new.float[1](mini and 0.91 or 1.0),
            Inset = new.float[1](0.0),        -- px further in from the map's edge
            Opacity = new.float[1](mini and 0.75 or 1.0),
        },
        -- times the alpha the server gave each zone
        GangZoneOpacity = new.float[1](mini and 0.8 or 0.5),
        Markers = {
            -- Every height marker's outline and your arrow's; multiplied by the
            -- marker's own alpha.
            Outline = imgui.ImVec4(0, 0, 0, 1),
            OutlineWidth = new.float[1](1.0), -- times each marker type's own width
            You = imgui.ImVec4(0xAF / 255, 0xAF / 255, 0xAF / 255, 0.95),
            Vehicle = imgui.ImVec4(0x8A / 255, 0xBF / 255, 0xF5 / 255, 0.5),
        },
        -- the map image only; markers, turfs and the route are not dimmed
        MapBrightness = new.float[1](mini and 0.7 or 1.0),
        MapOpacity = new.float[1](1.0),
    }
end

Style = {
    FastMap = newMapStyle('FastMap'),
    MiniMap = newMapStyle('MiniMap'),
    -- The compass letters' face on both maps (baked once): a family from the
    -- picker, empty for the mod's own face.
    CompassFont = '',
}

-- Built by the module, next to the code that reads it; the entry owns the
-- global.
Gps = require('fastmap.gps.config').build()

Settings = {
    uiScale = new.float[1](1.0),
}

Windows = {
    positions = {
        FastMap = imgui.ImVec2(screenRes.x / 2, screenRes.y / 2),
        MiniMap = imgui.ImVec2(screenRes.x * 0.1505, screenRes.y * 0.8324),   -- where the radar was
        Settings = imgui.ImVec2(screenRes.x / 2, screenRes.y / 2),
    },
    states = {
        FastMap = new.bool(false),
        MiniMap = new.bool(true),
        Settings = new.bool(false),
    },
}

Keybinds = {
    FastMap = {Toggle = new.bool(true), Keys = {VK_M}, Types = {'KeyPressed'}},
    -- Route to the map waypoint with one key (the graph is warmed at load).
    GpsWaypoint = {Toggle = new.bool(true), Keys = {VK_MENU, VK_N}, Types = {'KeyDown', 'KeyPressed'}},
    GpsClear = {Toggle = new.bool(true), Keys = {VK_MENU, VK_J}, Types = {'KeyDown', 'KeyPressed'}},
    -- Steps the mini map through its three zoom presets.
    MiniMapZoom = {Toggle = new.bool(true), Keys = {VK_Z}, Types = {'KeyPressed'}},
}

local KEYBIND_ROWS = {
    {key = 'FastMap', label = 'Open Fast Map', trigger = 'KeyPressed',
     desc = 'Defaults to M. Hold or toggle - see the mode below.'},
    {key = 'GpsWaypoint', label = 'Route To Waypoint', trigger = 'KeyPressed',
     desc = 'Routes to the map waypoint in one press. Defaults to ALT + N.'},
    {key = 'GpsClear', label = 'Clear Route', trigger = 'KeyPressed',
     desc = 'Drops the active route. Defaults to ALT + J.'},
    {key = 'MiniMapZoom', label = 'Mini Map Zoom', trigger = 'KeyPressed',
     desc = 'Steps the mini map through its three zoom presets (Mini Map tab). Defaults to Z.'},
}

-- ---------------------------------------------------------------------------
-- Window descriptors
-- ---------------------------------------------------------------------------
-- Each carries `open` (what akacross.window reads) and `window` (what
-- fastmap.lua reads) pointing at the SAME cdata bool, plus the `borderSize` /
-- `dragging` / `size` fields the map modules index through `menu[name]`.
local function descriptor(name, spec)
    spec.open = Windows.states[name]
    spec.window = spec.open           -- alias, not a copy
    spec.pos = Windows.positions[name]
    return spec
end

menu = {
    FastMap = descriptor('FastMap', {
        pivot = imgui.ImVec2(0.5, 0.5),
        size = imgui.ImVec2(0, 0),    -- filled by the sizer: screen minus EdgePadding
        -- No `dragging`: the full map is never moved, see its sizer.
        titlebarHeight = new.int(-1),
        borderSize = FastMap.BorderSize,
        overlay = new.bool(true),
        role = windowM.ROLE_WINDOW,
        allowCursor = new.bool(true),
        -- The full map takes the screen: over every other mod's windows.
        layer = windowM.LAYER_TOP,
    }),
    MiniMap = descriptor('MiniMap', {
        pivot = imgui.ImVec2(0.5, 0.5),
        size = imgui.ImVec2(0, 0),
        titlebarHeight = new.int(-1),
        borderSize = FastMap.MiniMapBorderSize,
        overlay = new.bool(true),
        role = windowM.ROLE_OVERLAY,
        allowCursor = new.bool(false),
        -- Scenery alone, at the bottom - but over the full map once that opens
        -- (a screen-sized window would bury it). A function: a permanently high
        -- layer would lift the whole script above every other mod.
        layer = function()
            if menu.FastMap.open[0] then return windowM.LAYER_TOP + 10 end
            return windowM.LAYER_BOTTOM
        end,
        -- Moved and resized only while the layout is edited (the full map being
        -- up is why); the wheel sets the Mini map scale (`resize`, below).
        movable = true, label = 'Mini map',
        -- Grabbable on its own box while editing, even over another window.
        dragOverWindows = true,
    }),
}

baseSize = new.int(256)


-- Per-map view state (zoom, anchors, icon sizes). childSize aliases the window
-- descriptor's size vector, so a resize is picked up without copying.
customMapData = {
    FastMap = {
        childSize = menu.FastMap.size,
        zoom = new.float(2.0),
        targetZoom = new.float(2.0),
        minZoom = new.float(0.525),
        -- 4: a cell 1024 px across, which the 1024 px detail tiles fill at
        -- about 1:1. The Start zoom slider reads this limit.
        maxZoom = new.float(4.0),
        zooming = new.bool(false),
        zoomAnchorWorldX = nil,
        zoomAnchorWorldY = nil,
        zoomAnchorCursorX = nil,
        zoomAnchorCursorY = nil,
        -- An alias of the config cdata: no syncing needed.
        displayIconsOnEdge = FastMap.IconsOnEdge,
        sizes = {
            Checkpoint = new.float(0),
            Icon = new.float(0),
            Vehicle = new.float(0),
            Player = new.float(0),
            MainPlayer = new.float(0),
            Compass = new.float(0)
        },
        borderSizes = {
            Checkpoint = new.float(1.5),
            Vehicle = new.float(1.5),
            Player = new.float(2.0),
            MainPlayer = new.float(3.0),
            Compass = new.float(2.0),
            Icon = FastMap.IconPadding   -- alias: persisted and live
        }
    },
    MiniMap = {
        childSize = menu.MiniMap.size,
        zoom = new.float(2.0),
        targetZoom = new.float(2.0),
        minZoom = new.float(0.525),
        maxZoom = new.float(3.0),
        zooming = new.bool(false),
        zoomAnchorWorldX = nil,
        zoomAnchorWorldY = nil,
        zoomAnchorCursorX = nil,
        zoomAnchorCursorY = nil,
        displayIconsOnEdge = FastMap.MiniMapIconsOnEdge,
        sizes = {
            Checkpoint = new.float(0),
            Icon = new.float(0),
            Vehicle = new.float(0),
            Player = new.float(0),
            MainPlayer = new.float(0),
            Compass = new.float(0)
        },
        borderSizes = {
            Checkpoint = new.float(1.5),
            Vehicle = new.float(1.5),
            Player = new.float(2.0),
            MainPlayer = new.float(3.0),
            Compass = new.float(2.0),
            Icon = FastMap.MiniMapIconPadding
        }
    }
}

-- ---------------------------------------------------------------------------
-- Modules
-- ---------------------------------------------------------------------------
-- Order matters: fastmap.lua runs its ffi.cdef at load, and fastmap.capture
-- casts against `struct stGangzonePool` from it.
local texturesM = require('fastmap.textures')
local tilesM    = require('fastmap.tiles')
local fastmapM  = require('fastmap.fastmap')
local radarM    = require('fastmap.radar')
radarM.setLog(log)
local gpsM      = require('fastmap.gps')
local settingsM = require('fastmap.settings')

-- The bind set (akacross.hotkeys), made before the config loads; `menu` adds
-- the (unbound) Menu key. The map key's hold/toggle mode is drawn under the
-- rows.
local bindSet = hotkeysM.set{binds = Keybinds, rows = KEYBIND_ROWS, menu = Windows.states.Settings, log = log,
    extras = function() settingsM.renderMapKeyMode(FastMap) end}

-- Globals: fastmap.lua indexes imguiTextures directly.
waitAndLoadTexture = texturesM.want

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------
-- Copy, never move: autobind still reads its own. Only writes a file that does
-- not exist.
local function migrateFromAutobind()
    local from = Paths.config .. 'autobind\\'
    configM.copyMissing{
        from = from,
        to = Paths.settings,
        -- The graph cache takes ~30 seconds to rebuild, so migrate it too.
        files = {'fastmap.json', 'gps.json', 'gps_poi.json', 'gps_graph.bin'},
        onCopy = function(name)
            local suffix = name == 'gps_graph.bin' and ' (road graph cache)' or ' from autobind'
            log.info("migrated %s%s", name, suffix)
        end,
    }
end

-- One-time seed of MiniMapIconSizes from IconSizes, for a file written before
-- the split. Detected in the clear hook (only it sees the raw text); copied
-- after load(), once IconSizes holds the file's values. Saved once, so it
-- never runs again.
local seedMiniMapIconSizes = false

-- The release (akacross.updater): config/fastmap/update.json; the UI half is
-- akacross.update_ui.

local release = updaterM.release{
    label = 'FastMap', mod = MOD_ID, repo = REPO_URL, version = scriptVersion,
    scriptPath = thisScriptRef.path, command = '/fastmap', log = log,
    say = function(t) formattedAddChatMessage(t) end,
    toast = function(text, kind) notification.Notification(scriptName, text, kind or 'info', 8.0) end,
    reload = function() thisScriptRef:reload() end,
}

local cfg = configM.open('fastmap')
    :register('fastmap', FastMap, {
        schema = {version = 1},
        clear = function(_, raw)
            seedMiniMapIconSizes = raw:find('"IconSizes"', 1, true) ~= nil
                and raw:find('"MiniMapIconSizes"', 1, true) == nil
        end
    })
    :register('gps', Gps, {schema = {version = 1}})
    :register('style', Style, {schema = {version = 1}})
    :register('settings', Settings, {schema = {version = 1, ranges = {uiScale = {0.5, 2.0}}}})
    :register('windows', Windows, {schema = {version = 1}})
    :register('keybinds', Keybinds, {
        schema = {version = 1},
        -- Clears only the binds the file restores.
        clear = hotkeysM.clearSaved,
    })

migrateFromAutobind()
release:register(cfg)   -- config/fastmap/update.json
cfg:load()
cfg:autosave{quiet = 2000}

-- A file in which every bind is empty gets the shipped chords back.
bindSet:repair(cfg, 'keybinds')

if seedMiniMapIconSizes then
    for _, k in ipairs(ICON_SIZE_KEYS) do
        FastMap.MiniMapIconSizes[k][0] = FastMap.IconSizes[k][0]
    end
    log.info("marker sizes split per map; the mini map inherited your existing set")
end

-- Never restored open.
Windows.states.Settings[0] = false

-- ---------------------------------------------------------------------------
-- Assets
-- ---------------------------------------------------------------------------
-- 39 MB of atlases, fetched through akacross.deps tier 1 (validated, settled,
-- staged). Optional: without deps the mod runs and says it cannot fetch.
local ASSETS_URL = "https://updates.akacross.com/akacross/assets/-/raw/main/"

local function newAssetInstaller()
    return deps.newInstaller{
        resourceDir = Paths.assets,
        resourceUrl = ASSETS_URL,
        log = log.scope('assets').line,
        onProgress = function(p)
            if p.status == "downloading" and p.total > 0 then
                log.info("assets %d/%d %s", p.done, p.total, p.current or "")
            end
        end,
    }
end

local function downloadAssets(missing)
    if #missing == 0 then return end

    if not (okDeps and deps and deps.newInstaller) then
        log.warn("%d map asset(s) missing and akacross.deps is unavailable; "
            .. "put sa_map*.dds (or .png) in %s", #missing, Paths.assets)
        return
    end

    -- DDS only (the loader's preference): a 404 page is rejected by validate()
    -- and the PNG is tried next launch.
    local files = {}
    for _, set in ipairs(missing) do
        -- Basename off either separator (Wine and moondev hand back slashes).
        files[#files + 1] = {
            url = ASSETS_URL .. Files[set.dds]:match("([^\\/]+)$"),
            path = Files[set.dds],
        }
    end

    log.warn("fetching %d missing map asset(s), this is a large download", #files)

    newAssetInstaller():download(files, function(ok, invalid)
        for _, f in ipairs(invalid or {}) do
            log.error("asset failed: %s (%s)", f.url, tostring(f.reason))
        end
        -- Re-check either way: a partial success still unlocks what did arrive.
        checkAssets()
        if ok then
            log.info("map assets ready")
            texturesM.want("map")
            texturesM.want("mapIcons")
        end
    end)
end

--[[
    The detail packs, on request. A pack's state, from the disk at most every
    two seconds:
      missing      not downloaded
      installed    the published size, and its recorded checksum
                   (<pack>.sha256) is TILE_PACKS' - or no record and the size
                   matches (a pack fetched by 0.2.3 or earlier)
      update       present but other bytes: a newer pack is published
    and while a download runs:
      downloading  bytes so far of the total
      checking     size, structure (tiles.check) and SHA-256, hashed 64 KB at a
                   time with a frame between slices
      failed       why, until the player retries
    Downloads go to <pack>.part and replace the pack only after all three
    checks; the old pack's tiles are released first (tiles.reset).
]]
local packStatus = {}   -- key -> {state, done, total, why} while downloading / checking / failed
local packDisk = {}     -- key -> {state, at}: the disk's answer, cached
local PACK_DISK_TTL = 2

local function packByKey(key)
    for _, pack in ipairs(TILE_PACKS) do if pack.key == key then return pack end end
end

local function fileSize(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local size = f:seek('end')
    f:close()
    return size
end

local function readRecord(path)
    local f = io.open(path .. '.sha256', 'rb')
    if not f then return nil end
    local hex = (f:read('*a') or ''):match('%x+')
    f:close()
    return hex and hex:lower() or nil
end

--- missing | installed | update, cached for PACK_DISK_TTL seconds.
local function packDiskState(pack)
    local cached = packDisk[pack.key]
    local now = os.clock()
    if cached and now - cached.at < PACK_DISK_TTL then return cached.state end
    local path = Files[pack.key]
    local size = fileSize(path)
    local state
    if not size then
        state = 'missing'
    elseif size ~= pack.size then
        state = 'update'
    else
        local record = readRecord(path)
        state = (record == nil or record == pack.sha256) and 'installed' or 'update'
    end
    packDisk[pack.key] = {state = state, at = now}
    return state
end

--- The state the settings row shows: a download's, else the disk's.
local function packState(pack)
    local st = packStatus[pack.key]
    if st then return st.state, st end
    return packDiskState(pack)
end

local function packUsable(key)
    local pack = packByKey(key)
    if not pack or not FastMap[pack.toggle][0] then return nil end
    local path = Files[key]
    return doesFileExist(path) and path or nil
end

local function packFailed(pack, st, why, part)
    if part then os.remove(part) end
    st.state, st.why = 'failed', why
    log.error('detail pack %s: %s', pack.label, why)
end

--- Size, structure and SHA-256 of a finished download, then into place, in its
--- own thread (it yields between hash slices).
local function checkAndInstallPack(pack, part, st)
    wait(250)   -- let the downloader flush and close the file
    local path = Files[pack.key]
    local size = fileSize(part)
    if size ~= pack.size then
        return packFailed(pack, st, ('arrived with %s bytes, expected %d'):format(tostring(size), pack.size), part)
    end
    local whole, why = tilesM.check(part)
    if not whole then return packFailed(pack, st, 'damaged (' .. tostring(why) .. ')', part) end
    local okHash, hashM = pcall(require, 'akacross.hash')
    if okHash and type(hashM) == 'table' and hashM.new then
        st.state, st.done, st.total = 'checking', 0, size
        local f = io.open(part, 'rb')
        if not f then return packFailed(pack, st, 'could not read the download', part) end
        local h, slice = hashM.new(), os.clock()
        while true do
            local chunk = f:read(65536)
            if not chunk or #chunk == 0 then break end
            h:update(chunk)
            st.done = st.done + #chunk
            if os.clock() - slice > 0.004 then wait(0); slice = os.clock() end
        end
        f:close()
        local hex = h:final()
        if hex ~= pack.sha256 then
            return packFailed(pack, st, 'its checksum is not the published pack\'s', part)
        end
    end
    -- Release the old pack's tiles before its file is replaced.
    tilesM.reset(pack.key)
    wait(300)
    os.remove(path)
    local moved, err = os.rename(part, path)
    if not moved then return packFailed(pack, st, 'could not install it: ' .. tostring(err), part) end
    local rec = io.open(path .. '.sha256', 'wb')
    if rec then rec:write(pack.sha256, '\n'); rec:close() end
    packStatus[pack.key], packDisk[pack.key] = nil, nil
    tilesM.reset(pack.key)   -- picked up now, not after the next recheck
    log.info('detail pack %s installed (%.1f MB)', pack.label, pack.size / 1048576)
    formattedAddChatMessage(('Detail tiles: %s is installed.'):format(pack.label))
end

--- Start downloading a pack: the player asked (Interface > Detail tiles).
local function downloadPack(pack)
    local st = packStatus[pack.key]
    if st and (st.state == 'downloading' or st.state == 'checking') then return end
    st = {state = 'downloading', done = 0, total = pack.size}
    packStatus[pack.key] = st
    local part = Files[pack.key] .. '.part'
    os.remove(part)
    local gotData, started = false, false
    log.info('downloading the detail pack %s from %s', pack.label, pack.url)
    downloadUrlToFile(pack.url, part, function(id, status, p1, p2)
        if status == 5 then                 -- STATUS_DOWNLOADINGDATA: bytes so far, of the total
            st.done = tonumber(p1) or st.done
            if tonumber(p2) and p2 > 0 then st.total = p2 end
        elseif status == 6 then             -- STATUS_ENDDOWNLOADDATA: all of it arrived
            gotData = true
            if not started then
                started = true
                lua_thread.create(checkAndInstallPack, pack, part, st)
            end
        elseif status == 58 and not gotData then   -- STATUSEX_ENDDOWNLOAD without the data
            packFailed(pack, st, 'the download did not finish', part)
        end
    end)
end

--- Delete a downloaded pack (the player asked); it can be downloaded again.
local function removePack(pack)
    tilesM.reset(pack.key)
    lua_thread.create(function()
        wait(500)   -- the reset has run, and no tile read holds the file
        local path = Files[pack.key]
        local ok, err = os.remove(path)
        os.remove(path .. '.sha256')
        packStatus[pack.key], packDisk[pack.key] = nil, nil
        if ok then
            log.info('detail pack %s removed', pack.label)
        else
            log.error('could not remove %s: %s', pack.label, tostring(err))
        end
    end)
end

-- What a download interrupted by a quit left behind: never resumed, so gone.
for _, pack in ipairs(TILE_PACKS) do os.remove(Files[pack.key] .. '.part') end

tilesM.setup{
    imgui = imgui,
    -- per style, the pack keys in Files, smallest tiles first
    levels = {
        map = {"mapTiles512"},
        mapHD = {"mapHDTiles512", "mapHDTiles1024"},
    },
    -- Used when downloaded and switched on; a missing pack draws the overview.
    resolve = packUsable,
}

-- Interface > Detail tiles: one row per pack - its switch, then download,
-- progress, update or remove. Nothing is fetched until Download.
local tileProgressSize = imgui.ImVec2(0, 0)
local function renderDetailTiles()
    local style = require('akacross.style')
    style.section("Detail tiles")
    imgui.TextDisabled("Sharper maps close up. Optional downloads: nothing is fetched until you start it.")
    local col = scaleM.f(250)
    for _, pack in ipairs(TILE_PACKS) do
        local toggle = FastMap[pack.toggle]
        if imgui.Checkbox(("%s %s##fmTiles%s"):format(pack.label, toggle[0] and "On" or "Off", pack.key), toggle) then
            tilesM.reset(pack.key)
        end
        imgui_funcs.CustomTooltip(("Use the %s detail tiles once they are downloaded%s.\nOff keeps the file and draws the plain map."):format(
            pack.label, pack.hd and ", with the HD map texture on" or ", with the drawn map"))
        imgui.SameLine(col)
        local state, st = packState(pack)
        local mb = ("%.0f MB"):format(pack.size / 1048576)
        if state == 'missing' then
            if imgui.Button(("Download (%s)##fmTilesDl%s"):format(mb, pack.key)) then downloadPack(pack) end
            imgui_funcs.CustomTooltip(("Download %s of detail tiles from\n%s"):format(mb, pack.url:match("^https?://([^/]+)") or pack.url))
        elseif state == 'downloading' or state == 'checking' then
            local total = (st.total and st.total > 0) and st.total or pack.size
            local frac = math.max(0, math.min(1, (st.done or 0) / total))
            tileProgressSize.x, tileProgressSize.y = scaleM.f(220), 0
            local label = state == 'downloading'
                and ("%.1f / %.1f MB"):format((st.done or 0) / 1048576, total / 1048576)
                or ("Checking %d%%"):format(math.floor(frac * 100))
            imgui.ProgressBar(frac, tileProgressSize, label)
        elseif state == 'update' then
            if imgui.Button(("Update (%s)##fmTilesUp%s"):format(mb, pack.key)) then downloadPack(pack) end
            imgui_funcs.CustomTooltip("A newer pack is published. The one you have is used until the new one is downloaded and checked.")
            imgui.SameLine()
            if imgui.SmallButton(("Remove##fmTilesRm%s"):format(pack.key)) then removePack(pack) end
        elseif state == 'failed' then
            imgui.TextColored(imgui.ImVec4(1.0, 0.45, 0.35, 1.0), "Failed")
            imgui_funcs.CustomTooltip(tostring(st.why))
            imgui.SameLine()
            if imgui.SmallButton(("Try again##fmTilesRetry%s"):format(pack.key)) then
                packStatus[pack.key] = nil
                downloadPack(pack)
            end
        else -- installed
            imgui.TextDisabled(("Installed, %s"):format(mb))
            imgui.SameLine()
            if imgui.SmallButton(("Remove##fmTilesRm%s"):format(pack.key)) then removePack(pack) end
            imgui_funcs.CustomTooltip("Delete the downloaded file. You can download it again any time.")
        end
    end
end

-- ---------------------------------------------------------------------------
-- Ownership
-- ---------------------------------------------------------------------------
-- The claim set (akacross.claims): supersedes autobind's copy, refreshed by
-- the main loop, handed back on unload. Logs who it stands down for.
local claimSet = claimsM.join{script = scriptName, supersedes = {'autobind'},
    claims = {'map.render', 'gps.route', 'keybind.map'}, log = log}

-- ---------------------------------------------------------------------------
-- Fonts
-- ---------------------------------------------------------------------------
-- The entry owns fontData; the map modules read it as a global. mapOverlay is
-- the face for text drawn ON the maps (the compass), independent of the UI
-- scale: baked once at a generous size and minified by every caller (it follows
-- the icon scale, which can move any time).
local MAP_OVERLAY_GLYPH_PX = 32.0

local function mapOverlayFontPx()
    return math.min(MAP_OVERLAY_GLYPH_PX * scaleM.auto(), 96.0)
end

--- For the map module: the RESOLUTION factor only (not the UI slider or the
--- icon scale).
mapOverlayFactor = 1.0
local function refreshMapOverlayFactor()
    mapOverlayFactor = scaleM.auto()
end
refreshMapOverlayFactor()
scaleM.onRebuild(refreshMapOverlayFactor)

local app   -- akacross.app, made below: compassFontPath falls back to its font

local fontsM = require('akacross.fonts')
local function compassFontPath()
    local family = Style.CompassFont
    if type(family) == 'string' and family ~= '' and fontsM.isListedFamily(family) then
        local path = fontsM.resolve(family, 0)
        if path and doesFileExist(path) then return path end
    end
    return app.fontPath
end

-- The shared UI half (akacross.app): the menu face with icons is Fonts[0],
-- then x2large and the map-overlay face, re-baked together on every scale
-- commit. `fontData` stays the global the map modules read.
app = appM.new{
    imgui = imgui, scale = scaleM, style = styleM, window = windowM, cursor = cursorM,
    notification = notification, fontAtlas = fontAtlasM, icons = uiM, imguiF = imgui_funcs,
    name = scriptName, label = shortName:upper(), log = log,
    alive = function() return not terminating end,
    accent = ACCENT, accentDim = ACCENT_DIM, uiScale = Settings.uiScale,
    screenRes = screenRes, mousePos = mousePos,   -- the GLOBAL the map modules pan with
    fonts = {
        paths = {Files.samsungSans, Files.trebucbd},
        faces = {
            {name = 'menu', icons = true},
            {name = 'x2large', size = 18.0, icons = true},
            {name = 'mapOverlay', size = mapOverlayFontPx, path = compassFontPath},
        },
    },
    -- The base map and icons always (the MiniMap is on by default); mapHD when
    -- the HD toggle asks.
    onInit = function()
        texturesM.want("map")
        texturesM.want("mapIcons")
    end,
}
local windows = app.windows
fontData = app.fonts

-- ---------------------------------------------------------------------------
-- Windows
-- ---------------------------------------------------------------------------
-- No `local mousePos`: the map modules pan with the GLOBAL mousePos, and a local
-- would shadow it.
local noBackground = imgui.ImVec4(0, 0, 0, 0)

-- The overlay visibility guard: overlays stay up with chat or a dialog open,
-- and hide behind the scoreboard and the pause menu; also hidden with chat
-- display mode 0 (HUD hidden) and while F10 (screenshot) is down.
local function overlaysAllowed()
    return checkChatDialogScoreboardConsolePause(false, false, true, false, true)
        and sampGetChatDisplayMode() > 0
        and not isKeyDown(VK_F10)
end

local function mapVisible()
    return claimSet:owns('map.render') and FastMap.Enable[0] and overlaysAllowed()
end

menu.FastMap.conditions = function() return mapVisible() end
-- The full map is always centred, derived on every size rebuild, and not
-- draggable (a saved centre drifted to the edge bound). The gap is at least
-- half the frame, so clamp() never moves it.
menu.FastMap.sizer = function(size)
    local pad = math.max(FastMap.EdgePadding[0], FastMap.BorderSize[0] / 2)
    size.x, size.y = screenRes.x - pad * 2, screenRes.y - pad * 2
    local pos = menu.FastMap.pos
    pos.x, pos.y = screenRes.x / 2, screenRes.y / 2
end
-- Both maps draw their own frame: ImGui's is held at zero (no circular window,
-- and its rounded rect is a 12-gon); lib/fastmap/fastmap.lua strokes the
-- outline it cut the map to. WindowBg stays transparent.
-- PushStyleVar copies the vector: one kept zero, not a new ImVec2 per draw.
local MAP_WINDOW_PADDING = imgui.ImVec2(0, 0)
local function mapWindowStyle(p)
    p:color(imgui.Col.WindowBg, noBackground)
    p:varFloat(imgui.StyleVar.WindowBorderSize, 0)
    p:varFloat(imgui.StyleVar.WindowRounding, 0)
    p:varVec2(imgui.StyleVar.WindowPadding, MAP_WINDOW_PADDING)
end

menu.FastMap.style = mapWindowStyle
menu.FastMap.draw = function() fastmapM.renderMap("FastMap") end
-- Per-open bookkeeping: icon sizing, the gangzone pool, and re-centring.
menu.FastMap.onOpen = function()
    fastmapM.fastmapIconSizesUpdate("FastMap")
    pcall(function() require('fastmap.capture').refreshGangZonePool() end)
end
-- fastmapCenterOnPlayer centres once while this is false, then sets it; clearing
-- it on close re-centres the next open.
menu.FastMap.onClose = function() centerPlayerOnMap[0] = false end

--[[
    The mini map shows with the full map open (lifted over it, see `layer`),
    and hides whenever the game would not draw its radar (fastmap.radar's
    hiddenReason; docs/RADAR_PARITY.md). It is shown anyway while placed (the
    settings window open, the layout edited), unless another copy owns the
    map or overlaysAllowed() says no.
]]
local function placingMiniMap()
    return Windows.states.Settings[0] or windowM.editing()
end
menu.MiniMap.conditions = function()
    if not (claimSet:owns('map.render') and overlaysAllowed()) then return false end
    if placingMiniMap() then return true end
    return FastMap.MiniMapEnable[0] and radarM.hiddenReason() == nil
end
--- Resolution factor x the mini map's own scale (not scaleM.i(), which folds in
--- the UI slider and DPI).
local function miniMapFactor()
    return FastMap.MiniMapScale[0] * scaleM.auto()
end

menu.MiniMap.sizer = function(size)
    local f = miniMapFactor()
    size.x = math.floor(FastMap.MiniMapSize[0] * f + 0.5)
    size.y = math.floor(FastMap.MiniMapSize[1] * f + 0.5)
    scaleM.clampToScreen(size)
end
-- DoFade dims the radar with the HUD: alpha reaches every GetColorU32 colour,
-- and the textures take a matching tint (fastmap.lua drawTint).
menu.MiniMap.style = function(p)
    mapWindowStyle(p)
    p:varFloat(imgui.StyleVar.Alpha, radarM.alpha())
end
menu.MiniMap.draw = function() fastmapM.renderMap("MiniMap") end
-- Redrawn 60 times a second while idle (akacross.window refresh), the host
-- repainting in between; with Match refresh rate on, at the monitor's rate
-- (displayHz): no judder at 144 Hz, no redraws for frames nobody sees. About
-- 0.25 ms a draw (/perf). It redraws as each half pixel of movement passes
-- (fastmapM.minimapHz), and at least 20 times a second: other blips move at
-- the network's rate.
local MINIMAP_HZ, FULLMAP_IDLE_HZ, MINIMAP_STILL_HZ = 60, 30, 20
menu.MiniMap.refresh = function()
    local hz = FastMap.MatchRefresh[0] and windowM.displayHz() or MINIMAP_HZ
    return fastmapM.minimapHz(hz, MINIMAP_STILL_HZ)
end
-- The full map is a menu: every frame while used, 30 times a second while it
-- sits open (the monitor's rate with Match Refresh Rate).
menu.FastMap.idle = function()
    return FastMap.MatchRefresh[0] and windowM.displayHz() or FULLMAP_IDLE_HZ
end

windows:add('FastMap', menu.FastMap)
       :add('MiniMap', menu.MiniMap)

-- The settings window: tabbed and explicitly sized (scaled, clamped), each tab
-- in its own scrolling child, the footer outside it so Save/Close stay on
-- screen.
-- ---------------------------------------------------------------------------
-- The status card
-- ---------------------------------------------------------------------------
-- The fact surfaced is the atlases: until the 39 MB download lands the map
-- draws nothing, which otherwise looks like the map switched off, another
-- owner, or overlaysAllowed() false. Strings cached on what decides them.

local cardCache = {onFor = nil, on = '', miniFor = nil, mini = '', statusFor = nil, status = ''}

local function cardTitle()
    local on = FastMap.Enable[0]
    if cardCache.onFor ~= on then
        cardCache.onFor = on
        cardCache.on = on and 'FAST MAP ON' or 'FAST MAP OFF'
    end
    return cardCache.on
end

--- The mini map's state is its own fact.
local function cardRight()
    local on = FastMap.MiniMapEnable[0]
    if cardCache.miniFor ~= on then
        cardCache.miniFor = on
        cardCache.mini = on and 'mini map on' or 'mini map off'
    end
    return cardCache.mini
end

--- The most disabling reason wins; missing atlases first (not fixable here).
local function cardStatus()
    local taken = claimSet:deferring('map.render')
    local haveMap = safeToCreateTextures.map[0]
    local haveIcons = safeToCreateTextures.mapIcons[0]
    local key = taken
        or (not haveMap and 'nomap')
        or (not haveIcons and 'noicons')
        or (not (FastMap.Enable[0] or FastMap.MiniMapEnable[0]) and 'off')
        or (not overlaysAllowed() and 'hidden')
        or 'ready'

    if cardCache.statusFor ~= key then
        cardCache.statusFor = key
        if taken then
            cardCache.status = ('%s owns the map; this copy is standing down'):format(taken)
        elseif key == 'nomap' then
            cardCache.status = 'Map atlas not downloaded yet - the map will not draw'
        elseif key == 'noicons' then
            cardCache.status = 'Icon atlas not downloaded yet - blips will not draw'
        elseif key == 'off' then
            cardCache.status = 'Both maps are switched off'
        elseif key == 'hidden' then
            cardCache.status = 'Overlays are suppressed right now (HUD hidden, or F10 held)'
        else
            cardCache.status = 'Atlases loaded'
        end
    end
    return cardCache.status
end

local CARD = {
    title = cardTitle,
    right = cardRight,
    status = cardStatus,
    tooltip = 'Click to show or hide the full map.',
    onClick = function() FastMap.Enable[0] = not FastMap.Enable[0] end,
}

-- Sized by the tallest tab (Route Line) at 1.00x in moondev. Routing scrolls a
-- little while GPS is disabled (its banner and Retry row).
local SETTINGS_DESIGN = {w = 760, h = 553}
local FOOTER_H = 34   -- design px reserved below the tab bodies


--- Height for a tab body: measured (akacross.style).
local bodySize = styleM.tabBodySize

windows:add('Fast Map Settings', {
    open = Windows.states.Settings,
    pos = Windows.positions.Settings,
    pivot = imgui.ImVec2(0.5, 0.5),
    size = imgui.ImVec2(SETTINGS_DESIGN.w, SETTINGS_DESIGN.h),
    flags = imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoTitleBar
        + imgui.WindowFlags.NoSavedSettings,
    borderSize = new.float(1),
    dragging = new.bool(true),
    titlebarHeight = new.int(30),
    overlay = new.bool(false),
    role = windowM.ROLE_WINDOW,
    allowCursor = new.bool(true),
    -- Scaled, then clamped: on a small display the panels scroll.
    sizer = function(size)
        size.x = scaleM.i(SETTINGS_DESIGN.w)
        size.y = scaleM.i(SETTINGS_DESIGN.h)
        scaleM.clampToScreen(size, 0.92)
    end,
    draw = function()
        styleM.card(CARD)
        updateUiM.banner(release)

        if imgui.BeginTabBar("##fmTabs") then
            -- A tab per map: they share no settings.
            if imgui.BeginTabItem("Full Map") then
                if imgui.BeginChild("##fmFullBody", bodySize()) then
                    settingsM.renderFullMapSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Mini Map") then
                if imgui.BeginChild("##fmMiniBody", bodySize()) then
                    settingsM.renderMiniMapSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            -- How both maps look, per map (Style in this file).
            if imgui.BeginTabItem("Compass") then
                if imgui.BeginChild("##fmCompassBody", bodySize()) then
                    settingsM.renderCompassSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Style") then
                if imgui.BeginChild("##fmStyleBody", bodySize()) then
                    settingsM.renderStyleSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            -- Three GPS tabs: Routing picks the road, Tracking follows it, Route
            -- Line paints it (the status and its fix share a tab).
            if imgui.BeginTabItem("Routing") then
                if imgui.BeginChild("##fmGpsBody", bodySize()) then
                    settingsM.renderGpsSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Tracking") then
                if imgui.BeginChild("##fmGpsTrackBody", bodySize()) then
                    settingsM.renderGpsTracking()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Route Line") then
                if imgui.BeginChild("##fmGpsLineBody", bodySize()) then
                    settingsM.renderGpsRouteLine()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Keybinds") then
                if imgui.BeginChild("##fmBindBody", bodySize()) then
                    bindSet:render()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Interface") then
                if imgui.BeginChild("##fmUiBody", bodySize()) then
                    -- akacross.interface; the map texture is the tail (one
                    -- texture backs both maps).
                    settingsM.renderInterface(function()
                        require('akacross.style').section("Map texture")
                        if imgui.Checkbox(("Use HD map texture %s##FastMapUseHD")
                                :format(FastMap.UseHD[0] and "On" or "Off"), FastMap.UseHD) then
                            -- Request on the edge, as /fastmap hd does (HD is
                            -- not loaded at startup).
                            if FastMap.UseHD[0] then texturesM.want("mapHD") end
                        end
                        imgui_funcs.CustomTooltip("The satellite map instead of the drawn one, on both maps.\nZoomed in, both can draw sharper detail tiles: see Detail tiles below.")
                        renderDetailTiles()
                    end)
                        updateUiM.section(release)
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            imgui.EndTabBar()
        end

        -- Footer: outside every child, so it cannot be scrolled away from.
        imgui.Separator()
        if imgui.Button("Save") then
            cfg:save()
            notification.Notification(scriptName, "Settings saved.", "success", 5.0)
        end
        imgui.SameLine()
        if imgui.Button("Reset to defaults") then
            cfg:reset()
            bindSet:reset()   -- cjc cannot reset binds; the set restores its own
            -- The reset rewrote Settings.uiScale under the Interface tab.
            settingsM.resync()
            app:requestScale()
            notification.Notification(scriptName, "Settings reset to defaults.", "warn", 6.0)
        end
        imgui.SameLine()
        if imgui.Button("Close") then Windows.states.Settings[0] = false end
    end,
})

settingsM.setScaleCallback(function() app:requestScale() end)
settingsM.setStyleDefaults(newMapStyle)
local function sizeChanged()
    windows:buildSizes()
    -- Marker sizes derive from the size set x zoom x scale: re-derive both maps
    -- (the callback does not know which slider moved).
    fastmapM.fastmapIconSizesUpdate("FastMap")
    fastmapM.fastmapIconSizesUpdate("MiniMap")
end
settingsM.setSizeCallback(sizeChanged)
-- the layout edit's wheel over the mini map: its own scale, as the slider sets it
menu.MiniMap.resize = {get = function() return FastMap.MiniMapScale end, min = 0.4, max = 3.0, onChange = sizeChanged}

-- The full map's starting zoom (the mini map's is derived from the radar range).
customMapData.FastMap.zoom[0] = FastMap.Zoom[0]
customMapData.FastMap.targetZoom[0] = FastMap.Zoom[0]

fastmapM.fastmapIconSizesUpdate("FastMap")
fastmapM.fastmapIconSizesUpdate("MiniMap")

updateUiM.attach(release, app)
app:start()

-- ---------------------------------------------------------------------------
-- Keybinds
-- ---------------------------------------------------------------------------
local KEYMODE_HOLD, KEYMODE_TOGGLE = 0, 1

--- Select the next mini map zoom preset, wrapping. The change eases in
--- (fastmap.radar.easeZoom). Returns the new 0-based index.
local ZOOM_PRESET_COUNT = 3
local function cycleMiniMapZoom()
    local idx = (FastMap.MiniMapZoomPreset[0] + 1) % ZOOM_PRESET_COUNT
    FastMap.MiniMapZoomPreset[0] = idx
    return idx
end

local keyFunctions = {
    GpsWaypoint = function()
        local ok, err = gpsM.routeToWaypoint()
        if not ok then
            formattedAddChatMessage("GPS: " .. tostring(err), clr_YELLOW)
        end
    end,
    GpsClear = function()
        gpsM.clear()
        formattedAddChatMessage("GPS: route cleared.")
    end,
    MiniMapZoom = function()
        -- Only with a mini map to zoom.
        if not (FastMap.MiniMapEnable[0] and menu.MiniMap.open[0]) then return end
        cycleMiniMapZoom()
    end,
    FastMap = function()
        if not FastMap.Enable[0] then return end
        if FastMap.KeyMode[0] == KEYMODE_TOGGLE then
            menu.FastMap.open[0] = not menu.FastMap.open[0]
        else
            -- Hold: the press only opens; the release closes.
            menu.FastMap.open[0] = true
        end
    end,
}

-- Key presses for the rebind capture (consumed, so binding M does not also open
-- the map).
function onWindowMessage(msg, wparam, lparam)
    -- An armed rebind takes the key first (Escape cancels it).
    if bindSet:message(msg, wparam, lparam) then return end
    -- Escape closes the focused menu instead of opening the game's pause screen.
    if windowM.escapeKey(msg, wparam, lparam) then return end
end

-- Hold-mode release, every tick and unguarded: behind the bind gate, a release
-- during chat would strand the map open.
local function releaseHeldMap()
    local mapBind = Keybinds.FastMap
    if FastMap.KeyMode[0] == KEYMODE_HOLD and mapBind and #mapBind.Keys > 0 then
        if wasKeyReleased(mapBind.Keys[#mapBind.Keys]) then
            menu.FastMap.open[0] = false
        end
    end
end

-- The map binds act only while this script owns the map key; the input guards
-- are the set's own.
local function bindsAllowed() return claimSet:owns('keybind.map') end

-- ---------------------------------------------------------------------------
-- World-space route layer
-- ---------------------------------------------------------------------------
-- Drawn by mimgui (akacross.draw). The predicate is polled from mimgui's
-- worker thread, so it reads what this present decided.
local worldShown = false
local function drawWorldPass()
    local ok, err = pcall(gpsM.drawWorld)
    if not ok then
        debugMessage(("gps drawWorld error: %s"):format(tostring(err)), true, false)
    end
end

function onD3DPresent()
    -- wantsWorld is false with no 3D route (the usual case, Draw3D defaults
    -- off). An always-true predicate kept this subscription rendering, and
    -- one subscription that cannot hold forces a real frame for the whole
    -- context, so the minimap redrew on every game frame.
    worldShown = not terminating and claimSet:owns('gps.route') and gpsM.wantsWorld()
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
function main()
    if not isSampLoaded() then return end
    -- the SA-MP API is SAMPFUNCS' (and it needs CLEO for its opcodes)
    if not isSampfuncsLoaded() then log.error('SAMPFUNCS (with CLEO) is required - not starting') return end
    while not isSampAvailable() do wait(100) end
    release:start()   -- the post-update notice, then the startup check when turned on
    -- While a 3D route is up, record it once per monitor frame. Extra game
    -- frames would also redraw the minimap: both subscriptions share this
    -- context, and the host repaints the last ribbon in between.
    drawM.attach(drawWorldPass, function() return worldShown end, {
        refresh = function() return windowM.displayHz() end,
    })


    -- Open the gate for what is on disk, then fetch the rest (from main: the game
    -- must be up). With a release manifest the atlases sync by hash
    -- (deps.syncAssets, BOOT-5); what is still missing (the HD map, or a working
    -- copy's everything) is fetched when missing.
    local missing = checkAssets()
    local synced = okDeps and deps.syncAssets and deps.syncAssets({
        mod = MOD_ID,
        log = log.scope('assets').line,
    }, function(ok, message, count)
        if not ok then log.warn("asset sync failed: %s", tostring(message)) end
        if (count or 0) > 0 then
            log.info("%d map asset(s) updated", count)
            texturesM.want("map")
            texturesM.want("mapIcons")
        end
        downloadAssets(checkAssets())
    end)
    if not synced then downloadAssets(missing) end

    -- gps takes Paths (graph cache, POI file) rather than a global.
    gpsM.init({Paths = Paths})

    -- Two commands with subcommands: /fgps (alias /route) for the router,
    -- /fastmap for the map. Each dispatches on its first word, and the help is
    -- generated from the dispatch table.

    local function say(msg, colour) formattedAddChatMessage(msg, colour) end

    --- Shared by both commands: run a verb table, or print its help.
    local function dispatch(verbs, order, cmd, params, fallback)
        params = (params or ""):gsub("^%s+", ""):gsub("%s+$", "")
        local word, rest = params:match("^(%S+)%s*(.*)$")
        local verb = word and verbs[word:lower()]

        if verb then return verb.run(rest, cmd) end
        if word and word:lower() == "help" then
            say(("/%s - commands:"):format(cmd), clr_YELLOW)
            for _, name in ipairs(order) do
                local v = verbs[name]
                say(("  /%s %-22s %s"):format(cmd, v.usage or name, v.desc), clr_GREY)
            end
            return
        end
        return fallback(params, cmd)
    end

    -- ---------------------------------------------------------------------
    -- /fgps - the router
    -- ---------------------------------------------------------------------
    local function toggleSetting(cfgKey, label)
        cfgKey[0] = not cfgKey[0]
        say(("%s: {%06x}%s"):format(label,
            cfgKey[0] and clr_REALGREEN or clr_RED,
            cfgKey[0] and "on" or "off"))
        return cfgKey[0]
    end

    local gpsVerbs, gpsOrder = {}, {"clear", "3d", "on", "off", "rebuild", "diag"}
    gpsVerbs["clear"] = {desc = "drop the active route", run = function()
        gpsM.clear(); say("GPS: route cleared.")
    end}
    gpsVerbs["stop"] = gpsVerbs["clear"]      -- undocumented synonym
    gpsVerbs["3d"] = {desc = "toggle the route painted on the road", run = function()
        toggleSetting(Gps.Draw3D, "GPS 3D route")
    end}
    gpsVerbs["on"] = {desc = "enable the router", run = function()
        if Gps.Enable[0] then say("GPS is already on.", clr_GREY) return end
        toggleSetting(Gps.Enable, "FastMap GPS")
        cfg:save('gps')
    end}
    gpsVerbs["off"] = {desc = "disable the router entirely", run = function()
        if not Gps.Enable[0] then say("GPS is already off.", clr_GREY) return end
        toggleSetting(Gps.Enable, "FastMap GPS")
        -- Saved at once: with Enable off at startup the graph never loads (ruling
        -- the subsystem out).
        cfg:save('gps')
        say("Saved. Reload for a run with the router never loaded at all.", clr_GREY)
    end}
    gpsVerbs["rebuild"] = {desc = "drop the cached road graph and reparse", run = function()
        gpsM.rebuild(); say("GPS: cache dropped, rebuilding the road graph.")
    end}
    gpsVerbs["diag"] = {desc = "print router diagnostics", run = function()
        for _, line in ipairs(gpsM.diagnose()) do say(line) end
    end}

    --- No verb matched, so the rest of the line is a DESTINATION.
    local function gpsRoute(params, cmd)
        if params == "" or params == "wp" or params == "waypoint" then
            local ok, err = gpsM.routeToWaypoint()
            if not ok then
                say("GPS: " .. tostring(err), clr_YELLOW)
                say(("USAGE: /%s <place | x y | #player | waypoint | last>   (/%s help)")
                    :format(cmd, cmd), clr_GREY)
            end
            return
        end

        if params == "last" then
            local ok, err = gpsM.routeToLast()
            if not ok then say("GPS: " .. tostring(err), clr_YELLOW) end
            return
        end

        local pid = params:match("^#(.+)$")
        if pid then
            local id = tonumber(pid)
            if not id then
                local found, playerid = findPlayer(pid, false)
                if not found then
                    say("GPS: no player matches '" .. pid .. "'.", clr_YELLOW)
                    return
                end
                id = playerid
            end
            local ok, err = gpsM.routeToPlayer(id)
            if not ok then say("GPS: " .. tostring(err), clr_YELLOW) end
            return
        end

        local cx, cy, cz = params:match("^(-?%d+%.?%d*)[%s,]+(-?%d+%.?%d*)[%s,]*(-?%d*%.?%d*)$")
        if cx and cy then
            local ok, err = gpsM.setDestination(tonumber(cx), tonumber(cy), tonumber(cz) or 0)
            if not ok then say("GPS: " .. tostring(err), clr_YELLOW) end
            return
        end

        -- An ambiguous name returns the ranked shortlist, listed.
        local ok, result = gpsM.setDestinationByName(params)
        if ok then return end
        if type(result) == "table" then
            say(("GPS: '%s' matches several places:"):format(params), clr_YELLOW)
            for i, m in ipairs(result) do
                say(("  %d. %s (%s)"):format(i, m.entry.name, m.entry.category), clr_GREY)
            end
            say("Type more of the name to pick one.", clr_GREY)
        else
            say("GPS: " .. tostring(result), clr_YELLOW)
        end
    end

    -- usage strings for the generated help, where the verb alone is not enough
    gpsVerbs["on"].usage, gpsVerbs["off"].usage = "on", "off"

    local function gpsCommand(cmd, params)
        dispatch(gpsVerbs, gpsOrder, cmd, params, gpsRoute)
    end

    -- ---------------------------------------------------------------------
    -- /fastmap - the map
    -- ---------------------------------------------------------------------
    local fmVerbs, fmOrder = {}, {"settings", "open", "close", "mini", "zoom", "hd", "log"}
    fmVerbs["settings"] = {desc = "open this settings window", run = function()
        Windows.states.Settings[0] = not Windows.states.Settings[0]
    end}
    fmVerbs["open"] = {desc = "open the full map", run = function()
        if not FastMap.Enable[0] then say("The full map is disabled (/fastmap settings).", clr_GREY) return end
        menu.FastMap.open[0] = true
    end}
    fmVerbs["close"] = {desc = "close the full map", run = function()
        menu.FastMap.open[0] = false
    end}
    fmVerbs["mini"] = {desc = "toggle the mini map", run = function()
        toggleSetting(FastMap.MiniMapEnable, "Mini map")
    end}
    -- /fm zoom            next preset (what the zoom key does)
    -- /fm zoom 2          select preset 2
    -- /fm zoom 3 1.8      set preset 3 to 1.8x the radar range, and select it
    -- Saved at once; the key and the settings tab edit the same cells.
    local function describePresets()
        local p, a = FastMap.MiniMapZoomPresets, FastMap.MiniMapZoomPreset[0]
        local parts = {}
        for i = 0, ZOOM_PRESET_COUNT - 1 do
            parts[#parts + 1] = ("%s%d: %.2fx"):format(i == a and ">" or "", i + 1, p[i])
        end
        return table.concat(parts, "   ")
    end
    fmVerbs["zoom"] = {usage = "zoom [1-3] [multiplier]",
        desc = "step or set the mini map zoom presets (x the radar range)", run = function(rest, cmd)
        local slot, value = (rest or ""):match("^%s*(%d)%s*([%d%.]*)%s*$")
        if (rest or ""):match("^%s*$") then
            cycleMiniMapZoom()
        elseif not slot or tonumber(slot) < 1 or tonumber(slot) > ZOOM_PRESET_COUNT then
            say(("USAGE: /%s zoom [1-%d] [multiplier]"):format(cmd, ZOOM_PRESET_COUNT), clr_GREY)
            return
        else
            local i = tonumber(slot) - 1
            if value ~= "" then
                local v = tonumber(value)
                if not v or v < 0.25 or v > 4.0 then
                    say("Zoom: the multiplier must be between 0.25 and 4.0.", clr_YELLOW)
                    return
                end
                FastMap.MiniMapZoomPresets[i] = v
            end
            FastMap.MiniMapZoomPreset[0] = i
        end
        cfg:save('fastmap')
        say("Mini map zoom  " .. describePresets(), clr_GREY)
    end}
    fmVerbs["hd"] = {desc = "toggle the high-resolution map texture", run = function()
        toggleSetting(FastMap.UseHD, "HD map texture")
        if FastMap.UseHD[0] then texturesM.want("mapHD") end
    end}

    -- listed for `help`; fastmapCommand answers it before any verb is parsed
    fmVerbs["log"] = {usage = "log [level|area]", desc = "what fastmap shows in chat (akacross.log)",
        run = function() end}

    -- Bare /fastmap opens the settings (the map has a key).
    local function fmFallback(params, cmd)
        if params ~= "" then
            say(("Unknown: /%s %s   (/%s help)"):format(cmd, params, cmd), clr_YELLOW)
            return
        end
        Windows.states.Settings[0] = not Windows.states.Settings[0]
    end

    local function fastmapCommand(cmd, params)
        params = params or ""
        local logArgs = params:match('^%s*[Ll][Oo][Gg]%f[%A]%s*(.-)%s*$')
        if logArgs then log.reply(logArgs, ('/%s log'):format(cmd)) return end
        if release:command(params) then return end   -- /fastmap update
        dispatch(fmVerbs, fmOrder, cmd, params, fmFallback)
    end

    cmdM.register("fgps",     function(p) gpsCommand("fgps", p) end)
    cmdM.register("route",   function(p) gpsCommand("route", p) end)
    cmdM.register("fastmap", function(p) fastmapCommand("fastmap", p) end)
    --cmdM.register("fm",      function(p) fastmapCommand("fm", p) end) -- way too short of a command, conflicts with other mods and some servers

    log.info("ready - /fgps and /fastmap (both take `help`)")
    -- a config file the schema had to reset was backed up first; say where
    for _, note in ipairs(cfg:notes()) do say(note, clr_YELLOW) end

    -- Post-connect init in its own thread, so the main loop keeps running at the
    -- menu. radarTrace is CRadar::ms_RadarTrace, which every map icon reads
    -- (nil: no icons). Cast here: the cdef is fastmap.lua's, and the address
    -- means something only once the world exists.
    lua_thread.create(function()
        while sampGetGamestate() ~= 3 do wait(500) end

        local ok, err = pcall(function()
            radarTrace = modules.ffi.cast("struct tRadarTrace*", 0xBA86F0)
        end)
        if not ok then
            log.error("could not read the radar trace: %s", tostring(err))
        end

        -- prime the gangzone pool cache the turf overlay reads
        pcall(function() require('fastmap.capture').refreshGangZonePool() end)

        -- Restore the last waypoint across a reconnect, when asked.
        if FastMap.AutoWaypoint[0] then
            if FastMap.Waypoint[0]
                and FastMap.WaypointPos.x ~= 0 and FastMap.WaypointPos.y ~= 0 then
                placeWaypoint(FastMap.WaypointPos.x, FastMap.WaypointPos.y, 0)
                debugMessage(("waypoint restored at %.1f, %.1f")
                    :format(FastMap.WaypointPos.x, FastMap.WaypointPos.y), true, true)
            end
        else
            FastMap.Waypoint[0] = false
        end

        debugMessage("fast map initialized", true, false)
    end)

    -- Each step is its own nested /perf row (thread:fastmap/<step>), made once.
    local perfOk, perfM = pcall(require, 'akacross.perf')
    local timed = (perfOk and type(perfM) == 'table' and perfM.timed)
        or function(_, fn, ...) return fn(...) end
    local function claims() claimSet:tick() end   -- claims refresh every 2 s
    local function config() cfg:poll(getGameTimer()) end
    local function keys()
        releaseHeldMap()
        bindSet:poll(keyFunctions, bindsAllowed)
    end
    local function radar()
        -- The minimap replaces the game radar, so either map enabled stubs
        -- CHud::DrawRadar (not displayRadar: that flag stays scripts' and SA-MP's,
        -- and the mini map obeys it; fastmap.radar.hideGameRadar). Idempotent.
        radarM.hideGameRadar(claimSet:owns('map.render') and (FastMap.MiniMapEnable[0]
            or (FastMap.Enable[0] and menu.FastMap.open[0])))
    end
    local function screen()
        -- A resolution change: the scale rebuild re-runs every sizer, the factor
        -- and the fonts.
        local sw, sh = getScreenResolution()
        if sw ~= screenRes.x or sh ~= screenRes.y then
            screenRes.x, screenRes.y = sw, sh
            app:requestScale()
        end
    end
    local function gps()
        if claimSet:owns('gps.route') then
            local ok, err = pcall(gpsM.tick)
            if not ok then
                debugMessage(("gps tick error: %s"):format(tostring(err)), true, false)
            end
        end
    end

    while true do
        wait(0)
        timed('thread:fastmap/claims', claims)
        timed('thread:fastmap/config', config)
        timed('thread:fastmap/keys', keys)
        timed('thread:fastmap/radar', radar)
        timed('thread:fastmap/textures', texturesM.pump)
        -- After the overview's pump: it frees tiles, in the main loop, never
        -- inside a frame that may have drawn them.
        timed('thread:fastmap/tiles', tilesM.pump)
        timed('thread:fastmap/screen', screen)
        timed('thread:fastmap/gps', gps)
    end
end

-- ---------------------------------------------------------------------------
-- Teardown
-- ---------------------------------------------------------------------------
function onScriptTerminate(scr, quitGame)
    if scr == thisScriptRef then
        -- Close the exit gate first.
        terminating = true
        worldShown = false
        pcall(drawM.detach)
        pcall(cmdM.release, quitGame)   -- our chat commands; none while the game quits
        -- the radar is game state, not ours: never leave it hidden
        pcall(radarM.hideGameRadar, false)
        pcall(function() cfg:flush() end)   -- file I/O, safe on quit too
        claimSet:shutdown()
    end
end

function onScriptLoad() claimSet:loaded() end   -- another script came up: look now
