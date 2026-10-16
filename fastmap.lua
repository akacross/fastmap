-- SPDX-License-Identifier: GPL-3.0-or-later
script_name("fastmap")
script_description("Full-screen world map, minimap and a path-node GPS router.")
script_version("0.2.7")
script_authors("akacross")
script_url("https://gitlab.com/akacross/fastmap")

-- Profiler first (akacross.perf): it has to see every wait() and event handler
-- this script registers. Inert until /perf turns it on for every mod at once.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end

--[[
    fastmap - the FastMap/MiniMap overlay and the GPS router, extracted from
    autobind. See docs/EXTRACTION.md.

    6,586 lines of module code moved essentially untouched, because those
    modules read their state (`FastMap`, `Gps`, `menu`, `customMapData`,
    `baseSize`, `imguiTextures`) as globals at call time and this entry owns
    those globals in its own Lua state - the same trick that made the driving
    split cheap.

    The one shape that had to be reconciled is `menu`. akacross.window calls a
    window's visibility flag `open`; fastmap.lua reads `menu.X.window`. Rather
    than edit 6,586 lines, each descriptor carries BOTH names pointing at the
    same cdata, so the registry and the modules see the same bool.

    Coexistence with autobind is akacross.claims, not a flag: this declares
    `supersedes = {'autobind'}`, so while both are loaded autobind's own map
    and GPS go quiet, and unloading this hands them straight back.
]]

local thisScriptRef = thisScript()
local scriptName    = thisScriptRef.name
local scriptVersion = thisScriptRef.version
local shortName     = "fm"
local MOD_ID        = 'fastmap'
local REPO_URL      = 'https://gitlab.com/akacross/fastmap'
local RELEASE_REF   = 'v' .. scriptVersion

-- Exit gate. Set true in onScriptTerminate so the OnFrame draw callback stops
-- before the D3D teardown. docs/CRASH_ANALYSIS.md step 0 (the #7/#8/#9 family):
-- the fault fires on a plain /q quit, drawing into a device that is being
-- released, so a renderer that keeps running through teardown is the exposure.
-- carbCrosshair.lua:824 is the reference implementation.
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
    {name = 'fAwesome5',          var = 'fa', required = false},
}

--[[
    Self-heal: the files this mod ships, and where to refetch them.

    Deliberately NOT the DEPENDENCIES table. That one is the require manifest -
    deps.load() requires every entry in order, and the entry's load sequence
    depends on that order, so hanging file paths off it would mean requiring
    modules early just to know their filenames.

    This is a plain path list, checked with doesFileExist before anything is
    required. It covers every file the archive contains that is ours to serve:
    the akacross shared layer and lib/fastmap. Third-party libraries (mimgui,
    samp.events, lanes, vkeys) are excluded on purpose - they are not ours to
    redistribute from this repo, and a missing one is a broken install rather
    than a missing update.

    `akacross.style`, `akacross.interface` and `akacross.ui` are in this list
    but not in DEPENDENCIES: fastmap.settings requires them directly.
]]
--[[
    THE ASSETS THIS RELEASE DRAWS WITH, for the release manifest
    (akacross.deps TIER 2). Literal paths and URLs: the generator reads this
    table out of the FILE, so a concatenation would be invisible to it.

    They were fetched only when MISSING, which is why a REPUBLISHED atlas never
    reached an install that already had the old one - the icon strip's
    4094x68 -> 4096x128 repad is exactly that case. With a hash in the manifest
    a changed atlas is fetched.

    The HD map is `lazy`: 11 MB that only matters once someone turns HD on.

    The detail packs (fastmap.tiles) are NOT here since 0.2.4: they are
    optional upgrades the player downloads from Interface > Detail tiles, and
    an asset in this table is the updater's to fetch. See TILE_PACKS.
]]
local ASSETS = {
    {
        path = 'fastmap/sa_map.dds',
        url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map.dds',
        fallback = {
            path = 'fastmap/sa_map.png',
            url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map.png',
        },
    },
    {
        path = 'fastmap/sa_map_icons.dds',
        url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map_icons.dds',
        fallback = {
            path = 'fastmap/sa_map_icons.png',
            url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map_icons.png',
        },
    },
    {
        path = 'fastmap/sa_map_hd.dds',
        url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map_hd.dds',
        lazy = true,
        fallback = {
            path = 'fastmap/sa_map_hd.png',
            url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map_hd.png',
        },
    },
}

--[[
    THE DETAIL PACKS: upgrades, downloaded only when the player starts one
    (Interface > Detail tiles), each with its own switch. Nothing fetches them
    on its own - not the updater (they are not in ASSETS), not the map. The
    size and SHA-256 are the published bytes': a download is checked against
    both before it replaces anything, and a pack whose bytes are not these
    shows as having an update. The 1024 px pack is over GitLab's file limit, so
    it is served from akacross.com.
]]
local TILE_PACKS = {
    {key = 'mapTiles512', toggle = 'TilesMap512', label = 'Drawn map, 512 px', hd = false,
     url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map_tiles_512.pak',
     size = 25187344, sha256 = '4dddeb0f22128d0534b15d8b0b639ca45fd6a24a6506ca64c9c2a8f5904268c5'},
    {key = 'mapHDTiles512', toggle = 'TilesHD512', label = 'Satellite, 512 px', hd = true,
     url = 'https://gitlab.com/akacross/assets/-/raw/main/sa_map_hd_tiles_512.pak',
     size = 25187344, sha256 = '0aa3069ff039e14b48cd88d322967bdf8f3290904bb27da0e53ff46b47aaf1ca'},
    {key = 'mapHDTiles1024', toggle = 'TilesHD1024', label = 'Satellite, 1024 px', hd = true,
     url = 'https://akacross.com/download?file=sa_map_hd_tiles_1024.pak',
     size = 100684816, sha256 = '5477b68613c645f439be7b38df0833a957e260238ffad0b237d1dd65fda4dc32'},
}

local OWN_FILES = {
    'akacross/claims.lua', 'akacross/colors.lua', 'akacross/config.lua', 'akacross/carbJsonConfig.lua',
    'akacross/cursor.lua', 'akacross/deps.lua', 'akacross/gangzones.lua', 'akacross/hash.lua', 'akacross/functions.lua',
    'akacross/notifications.lua', 'akacross/log.lua',
    'akacross/font_atlas.lua', 'akacross/fonts.lua', 'akacross/hotkeys.lua', 'akacross/imgui_funcs.lua', 'akacross/interface.lua', 'akacross/keybinds.lua',
    'akacross/player.lua', 'akacross/scale.lua', 'akacross/style.lua', 'akacross/textures.lua', 'akacross/ui.lua', 'akacross/window.lua', 'akacross/omp_browser.lua',
    'akacross/overlay_client.lua', 'akacross/overlay_host.lua',
    'akacross/overlay_queue.lua', 'akacross/overlay_painter.lua',
    'akacross/overlay_windows.lua',
    'fastmap/capture.lua', 'fastmap/fastmap.lua', 'fastmap/radar.lua', 'fastmap/settings.lua',
    'fastmap/textures.lua', 'fastmap/tiles.lua',
    'fastmap/gps/astar.lua', 'fastmap/gps/config.lua', 'fastmap/gps/init.lua',
    'fastmap/gps/nodes.lua', 'fastmap/gps/poi.lua', 'fastmap/gps/render_map.lua',
    'fastmap/gps/route.lua',
    'akacross/draw.lua', 'akacross/draw_imgui.lua', 'akacross/overlay_toasts.lua',
    'akacross/render.lua',
    'akacross/app.lua',
    'akacross/update_ui.lua', 'akacross/updater.lua',
    'akacross/commands.lua',
    'akacross/perf.lua', 'akacross/perf_host.lua',   -- /perf, every mod at once
}

-- ---------------------------------------------------------------------------
-- Bootstrap (BOOT-2/3): the same bytes in every mod - only the identity locals
-- (MOD_ID, REPO_URL, RELEASE_REF), DEPENDENCIES and OWN_FILES above it differ.
-- lib/akacross/test/entry_check.lua fails any entry whose copy has drifted.
-- ---------------------------------------------------------------------------

-- Pinned to THIS release's tag, never a branch. A repair restores the bytes the
-- installed version shipped; fetching a missing file from main would install
-- newer code nobody asked for, which is an update - and updates are offered,
-- never pushed.
local LIB_URL = REPO_URL .. '/-/raw/' .. RELEASE_REF .. '/lib/'

-- Stage zero: fetch deps.lua itself when it is the file that is missing or too
-- old to run deps.prepare. Natives only - it repairs the thing it would import.
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end
    local path = getWorkingDirectory() .. '\\lib\\akacross\\deps.lua'
    local probe = io.open(path, 'rb')
    local text = probe and probe:read('*a') or ''
    if probe then probe:close() end
    if text:find('function deps.prepare', 1, true) then return false end
    if #text > 0 then
        -- an old copy is replaced at most once per version: a tag still
        -- serving it must not be refetched every launch
        local markerDir = getWorkingDirectory() .. '\\config\\' .. MOD_ID
        local mf = io.open(markerDir .. '\\.depsboot', 'rb')
        local seen = mf and mf:read('*a')
        if mf then mf:close() end
        if seen == scriptVersion then return false end
        createDirectory(markerDir)
        mf = io.open(markerDir .. '\\.depsboot', 'wb')
        if mf then mf:write(scriptVersion); mf:close() end
    end

    print('[' .. shortName:upper() .. '] lib/akacross/deps.lua is ' .. (#text > 0 and 'too old' or 'missing') .. ' - fetching it, then repairing the rest')
    createDirectory(getWorkingDirectory() .. '\\lib')
    createDirectory(getWorkingDirectory() .. '\\lib\\akacross')
    local staging = path .. '.new'
    os.remove(staging)
    downloadUrlToFile(LIB_URL .. 'akacross/deps.lua', staging, function(_, status)
        if status == 6 then
            lua_thread.create(function()
                wait(750)   -- status 6 fires before the handle closes
                if not loadfile(staging) then os.remove(staging) return end
                os.remove(path)
                if not os.rename(staging, path) then
                    -- Wine/Windows: rename fails while any handle is open
                    local src = io.open(staging, 'rb')
                    local dst = src and io.open(path, 'wb')
                    if dst then dst:write(src:read('*a')); dst:close() end
                    if src then src:close() end
                    os.remove(staging)
                end
                thisScriptRef:reload()
            end)
        end
    end)
    return true
end

if bootstrapDeps() then
    function main() wait(-1) end
    return
end

-- Everything after stage zero is deps.prepare: sync against this release's
-- manifest (fetched once when absent), self-heal missing files, then load
-- DEPENDENCIES in order. `repairing` means a download is under way and the
-- script reloads when it lands, so this instance parks.
local okDeps, deps = pcall(require, 'akacross.deps')
if not (okDeps and type(deps) == 'table' and deps.prepare) then
    print('[' .. shortName:upper() .. '] cannot start - lib/akacross/deps.lua is unavailable')
    return
end
local modules, depReport, repairing = deps.prepare{
    label        = shortName:upper(),
    mod          = MOD_ID,
    version      = scriptVersion,
    manifestUrls = {   -- this version's manifest only; deps rejects any other version
        LIB_URL .. MOD_ID .. '/manifest.lua',
    },
    files        = OWN_FILES,
    baseUrl      = LIB_URL,
    markerDir    = getWorkingDirectory() .. '\\config\\' .. MOD_ID,
    reinstallUrl = REPO_URL .. '/-/releases',
    reload       = function() thisScriptRef:reload() end,
    dependencies = DEPENDENCIES,
}
if repairing then
    function main() wait(-1) end
    return
end
-- deps.load has already printed what is missing and installed a main() that
-- repeats it in chat; a module cannot abort the chunk that required it.
if not depReport.ok then return end

local imgui       = modules.imgui
local scaleM      = modules.scaleM
local configM     = modules.configM
local windowM     = modules.windowM
local appM        = modules.appM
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

-- The script's logger (akacross.log): errors and warnings to moonloader.log,
-- info and above to logs\akacross.log as well, shared with the other mods.
local logM = modules.logM
local cmdM = modules.cmdM
local log = logM.setup{name = scriptName}
imgui_funcs       = modules.imgui_funcs  -- global: fastmap.lua reads it directly
colors            = modules.colors       -- global: fastmap.lua calls colors.convertColor

local new = imgui.new

--[[
    THE ACCENT, AND THE TITLE BAR FILL - the whole theme change for this mod.

    akacross.style 0.5.0 takes the accent pair as parameters, and deriveAccentColors
    pushes it through the section headings, the card edge and title, the
    checkmarks, the slider grabs, the tab highlights and the registry's default
    title bar. The metrics, the greys and the rounding stay the shared theme's,
    so this mod keeps tracking that file rather than drifting from a copy. There
    is no palette here.

    TWO COLOURS, BECAUSE THERE ARE TWO JOBS. ACCENT is the LIVE mark - check
    marks, slider grabs, the section headings, the card edge - and it is meant
    to be bright, because those are small. ACCENT_DIM is the RESTING FILL:
    tabs, headers, hover states, borders, separators. Those are large areas,
    and painting them at full accent turns a selected tab into a solid bar of
    pure colour with the label sitting on top of it. #1C6E78 is autofps's own
    dim half of the same pair, so this is that palette rather than a guess.

    style.apply takes both (0.5.0); pass one and it behaves like 0.4.0, pass
    none and the shared purple pair is unchanged.

    {r,g,b} floats: that is what style.toAccent takes (it also accepts an ImVec4
    out of a colour picker, which is how autobind feeds it a user setting). A
    hex integer is silently ignored and the shared purple comes back. Each mod
    declares its own pair rather than reading one from akacross.style, because
    autobind's accent is a USER SETTING - the shared module owns the role split,
    not the hue.

    The title bar is the dark panel colour (#1A2029, akacross.app's default)
    with the accent kept for things that are actually live.
]]
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78

-- akacross.functions does setfenv(1, extra_funcs), so everything that LOOKS
-- like a global definition in that file (keycheck, PressTypes, getZoneName,
-- ...) actually lands on the module table. Requiring it is not enough; this
-- call is what publishes the helpers into _G, and autobind has always made it
-- (autobind.lua:932).
--
-- Without it `keycheck` is nil and the keybind poll dies on the first press.
-- That was invisible until the binds had keys at all: the poll short-circuits
-- on `#bind.Keys > 0` first, so an empty keybinds.json hid it completely.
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

-- Asset paths. The loader prefers <name>Dds when the file exists: the DXT
-- variants carry a hand-built mip chain and cost ~zero decode against the
-- 1.5-1.8s a PNG of this size takes.
--
-- Each resolves against resource/fastmap/ first, then resource/autobind/.
-- The atlases now live in resource/fastmap/, so the fallback is dormant; it
-- stays for installs upgrading from a build where autobind still owned them.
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

-- autobind.utils owns the real one; this is the same two lines, so the mod does
-- not depend on the script it was split from.
--[[
    The chat tag.

    `formattedAddChatMessage` used to be written out here, and identically in
    four other entries - the shared runtime owns it now (akacross.functions).
    All this does is tell it which name to print.
]]
setChatTag(scriptName)

-- gps and the texture loader both call this. Kept global and cheap: gps guards
-- it with a type check, so a missing one would be silent rather than fatal.
debugEnabled = new.bool(false)
function debugMessage(msg, toLog, toChat)
    -- one finished line from anywhere in the mod (gps, the texture loader):
    -- the level comes from its words, so failures still reach moonloader.log
    if toLog ~= false then log.line(tostring(msg)) end
    if toChat and debugEnabled[0] then formattedAddChatMessage(tostring(msg)) end
end

-- NOTE: placeWaypoint is NOT defined here. It is a MoonLoader native
-- (`bool placeWaypoint(float x, float y, float z)`), which autobind simply
-- called. Defining a wrapper here shadowed the native with a broken one -
-- it forwarded to a `setWaypoint` that does not exist anywhere - so the first
-- map click, and the AutoWaypoint restore, killed the script.
-- removeWaypoint is a native too; neither needs anything from this entry.

-- ---------------------------------------------------------------------------
-- Globals the map modules read that autobind used to own
-- ---------------------------------------------------------------------------
-- Found by disassembling the moved modules and diffing every GGET against what
-- this entry defines, rather than by launching and reading the crash. The
-- previous split cost two launches to a missing `fontData`; this cost none.

-- _G. explicitly: `imgui` is a local in this file (bound from modules above),
-- so a bare `imgui = ...` would assign the local and leave the global nil -
-- and fastmap.lua reads the GLOBAL imgui in 192 places.
_G.imgui = modules.imgui

-- PLAYER_PED / PLAYER_HANDLE are MoonLoader globals, and the map modules use
-- both spellings: fastmap.lua reads PLAYER_PED directly, getVisiblePlayers
-- reads `ped`. Same handles either way, as autobind did at its line 971.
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

--[[
    The gate the texture loader checks before it will read an atlas off disk.

    THIS IS NOT SET BY THE LOADER. It is set by checkAssets() below, once the
    file is known to exist. Under autobind that job belonged to
    core.checkImageFiles, which did not come across with the map modules - so
    on the first build of this mod every flag stayed false, pumpTextureLoader
    skipped every texture forever, and the map drew its vector layers (turfs,
    compass) over an empty background. Nothing errored, because "not ready
    yet" and "never going to be ready" look identical to the loader.
]]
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

--- Flip the gate for every atlas already on disk. Returns the sets still
--- missing, so the caller can decide whether to fetch them.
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

-- Compatibility globals for fastmap.fastmap; validation lives in the shared
-- player module so every SA-MP native gets the same bounds check.
function isValidPlayerId(id)
    return playerM.isValidId(id)
end

function safeGetPlayerColor(id, default)
    return playerM.color(id, default)
end

--- Cell rect for one sprite in a packed atlas: which page it is on and where
--- on that page. Carried over verbatim from autobind - the first version here
--- guessed at an `a.computeAtlasRect` method that does not exist, so every
--- lookup returned nil and no map icon ever drew.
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

--- Streamed players within maxDist (-1 = unlimited), used for the map's player
--- blips. The map asks for "all"; autobind's other filters ("armor", "car")
--- belonged to the vest features and did not come across.
--- Sorted nearest-first, as the original was.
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
local TWPURPLE = {x = 0.50, y = 0.0, z = 0.50}

FastMap = {
    Enable = new.bool(false),
    UseHD = new.bool(false),
    FixedNorth = new.bool(true),
    Waypoint = new.bool(false),
    AutoWaypoint = new.bool(false),
    WaypointPos = imgui.ImVec2(0, 0),
    -- The MiniMap runs independently of the full map. They were one Enable,
    -- which meant you could not keep the minimap up without also arming the
    -- full-screen map, even though the minimap is the thing that replaces the
    -- game radar and the full map is a deliberate keypress.
    MiniMapEnable = new.bool(true),

    -- Overall icon scale, PER MAP. These were one shared value: the full map
    -- wants big readable markers, the minimap wants small ones, and a single
    -- slider could not satisfy both. The per-icon ratios below stay shared -
    -- they say which marker type is bigger than which, which is not a per-map
    -- opinion.
    IconScale = new.float[1](2.0),
    MiniMapIconScale = new.float[1](1.2),

    -- Icons for things off the visible area get pinned to the edge instead of
    -- vanishing. Per map: useful on the minimap, cluttering on the full map.
    IconsOnEdge = new.bool(true),
    MiniMapIconsOnEdge = new.bool(true),

    -- Frame thickness, per map. Previously hardcoded in the window descriptors
    -- (12 and 6) with no way to change either.
    BorderSize = new.float[1](12.0),
    MiniMapBorderSize = new.float[1](6.0),

    -- Corner rounding, per map. The map tiles are a square draw-list, so this
    -- is applied as WindowRounding AND as an inset clip / stroke: a style var
    -- alone is hidden under the tiles. MiniMap is a HUD widget and wants a
    -- tighter radius; FastMap is near-fullscreen and still needs a bite you
    -- can see at the corners. 0 restores the old square frame.
    Rounding = new.float[1](18.0),
    MiniMapRounding = new.float[1](16.0),

    -- Circle overrides Rounding: the frame becomes the circle inscribed in the
    -- window, its radius taken off the short side, so a window that is not
    -- square keeps a margin down its long one. The map is cut to it, blips pin
    -- to it, and lib/fastmap/fastmap.lua strokes the border itself - ImGui has
    -- no circular window to borrow one from.
    Circle = new.bool[1](false),
    MiniMapCircle = new.bool[1](false),

    -- Extra pixels added to each map icon's drawn quad. Defaults match the old
    -- window-frame values because the icon renderer used to READ the frame
    -- thickness for this - the two were one number, so thickening the border
    -- grew every icon. They are separate now; these defaults keep the icons
    -- exactly the size they have always been.
    IconPadding = new.float[1](12.0),
    MiniMapIconPadding = new.float[1](6.0),

    -- Starting zoom of the full map, persisted. The wheel still zooms freely;
    -- this is what it opens at.
    Zoom = new.float[1](2.0),

    -- The mini map has no zoom setting of its own any more. Like the radar it
    -- replaces, its radius is the radar range - 180 on foot, out to 350 with
    -- speed or a plane's altitude - and these three presets MULTIPLY that
    -- range (fastmap.radar explains why a multiplier and not an override).
    -- The zoom key steps through them, GTA V style, and the change eases in.
    -- 1.0 is the game's own radar. MiniMapZoomPreset is 0-based: the middle
    -- one is the default, and the first press zooms out.
    MiniMapZoomPresets = new.float[3](0.6, 1.0, 1.8),
    MiniMapZoomPreset = new.int(1),

    -- The mini map's own scale, over the RESOLUTION factor - deliberately not
    -- the UI scale slider, exactly as the driving mod's gauge works. The mini
    -- map is a game overlay sitting where the radar was, not menu chrome; tying
    -- it to the UI slider meant making the settings text readable also moved
    -- and resized the thing you were reading it next to.
    MiniMapScale = new.float[1](1.0),
    -- Redraw at the monitor's refresh rate: the mini map instead of a fixed
    -- 60 Hz (menu.MiniMap.refresh), the full map while it sits open instead
    -- of 30 (menu.FastMap.idle). Off by default: it costs frame time on a
    -- fast screen, for smoothness only a fast screen shows.
    MatchRefresh = new.bool(false),
    -- Use each detail pack once it is downloaded (Interface > Detail tiles).
    -- On by default: switching one off keeps the file and draws the overview.
    TilesMap512 = new.bool(true),
    TilesHD512 = new.bool(true),
    TilesHD1024 = new.bool(true),

    -- separate border-frame colors for the two map windows (editable in the
    -- Fast Map settings tab); default to the theme accent.
    BorderColor = imgui.ImVec4(TWPURPLE.x, TWPURPLE.y, TWPURPLE.z, 1.0),
    MiniMapBorderColor = imgui.ImVec4(TWPURPLE.x, TWPURPLE.y, TWPURPLE.z, 1.0),
    -- FastMap fills the screen minus this padding (px) on each edge.
    EdgePadding = new.float[1](24.0),
    -- MiniMap base size (design px at 1.0x UI scale); rendered size = base x factor.
    MiniMapSize = new.float[2](350.0, 350.0),
    -- How the map key behaves. 0 = HOLD (open while held, close on release),
    -- 1 = TOGGLE (press to open, press again to close).
    --
    -- Defaults to 0 because that is what autobind did - it closed the map on
    -- wasKeyReleased - so an existing install keeps the behaviour it had. A
    -- fastmap.json written before this key existed simply keeps the default,
    -- since cjc merges the file over the in-memory table.
    KeyMode = new.int(0),
    -- Per-marker-type sizes, PER MAP. These were one shared set on the theory
    -- that they are only RATIOS - which marker type is bigger than which - and
    -- that each map's IconScale above would take it from there. That is not how
    -- they are used: the two maps are different sizes at different zooms, so
    -- making the player marker readable on a 350px minimap makes it a blob on
    -- the full map, and a single set could not satisfy both any more than a
    -- single IconScale could.
    --
    -- Same defaults on both sides: they are what the shared set always was, so
    -- nothing moves on a fresh install. An existing fastmap.json that has
    -- IconSizes and no MiniMapIconSizes gets its tuned set copied across at
    -- load (seedMiniMapIconSizes below), so an upgrade does not silently reset
    -- half of what the user configured.
    IconSizes = {
        Checkpoint = new.float[1](3.5),
        Icon = new.float[1](2.5),
        Vehicle = new.float[1](2.0),
        Player = new.float[1](3.2),
        MainPlayer = new.float[1](2.0),
        Compass = new.float[1](3.8)
    },
    MiniMapIconSizes = {
        Checkpoint = new.float[1](3.5),
        Icon = new.float[1](2.5),
        Vehicle = new.float[1](2.0),
        Player = new.float[1](3.2),
        MainPlayer = new.float[1](2.0),
        Compass = new.float[1](3.8)
    }
}

-- The marker-type keys, in the order the settings UI lists them. One list so
-- the config, the renderer and the UI cannot drift apart.
ICON_SIZE_KEYS = {"Checkpoint", "Icon", "Vehicle", "Player", "MainPlayer", "Compass"}

--[[
    How the maps look: the Compass and Style tabs, saved in style.json.

    Per map, like every setting both maps have: a compass or an outline that
    reads well on a full-screen map is rarely right on a 350px mini map. The
    defaults are what the maps drew before any of this was a setting, so an
    upgrade changes nothing on screen. Colours are ImVec4 and carry alpha.

    A function, not a literal, so the settings tabs can ask for a fresh set to
    reset one map's values to.
]]
local function newMapStyle()
    return {
        Compass = {
            Show = new.bool(true),
            NorthOnly = new.bool(false),
            Box = imgui.ImVec4(0, 0, 0, 0.6),
            Border = imgui.ImVec4(1, 1, 1, 1),
            Letter = imgui.ImVec4(1, 1, 1, 1),
            BorderWidth = new.float[1](2.0),
            Rounding = new.float[1](0.22),    -- of the box's side: 0 square, 0.5 round
            LetterScale = new.float[1](1.0),
            Inset = new.float[1](0.0),        -- px further in from the map's edge
            Opacity = new.float[1](1.0),
        },
        -- times the alpha the server gave each zone
        GangZoneOpacity = new.float[1](1.0),
        Markers = {
            -- every height marker's outline and your arrow's; its alpha is
            -- multiplied by the marker's own, so a half-hidden player keeps a
            -- half-hidden outline
            Outline = imgui.ImVec4(0, 0, 0, 1),
            OutlineWidth = new.float[1](1.0), -- times each marker type's own width
            You = imgui.ImVec4(0xAF / 255, 0xAF / 255, 0xAF / 255, 0.95),
            Vehicle = imgui.ImVec4(0x8A / 255, 0xBF / 255, 0xF5 / 255, 0.5),
        },
        -- the map image only; markers, turfs and the route are not dimmed
        MapBrightness = new.float[1](1.0),
        MapOpacity = new.float[1](1.0),
    }
end

Style = {
    FastMap = newMapStyle(),
    MiniMap = newMapStyle(),
    -- The compass letters' face on both maps: the atlas bakes it once. A family
    -- name from the font picker; empty is the mod's own face.
    CompassFont = '',
}

-- Built by the module so every key and default lives next to the code that
-- reads it; the entry only owns the global.
Gps = require('fastmap.gps.config').build()

Settings = {
    uiScale = new.float[1](1.0),
}

Windows = {
    positions = {
        FastMap = imgui.ImVec2(screenRes.x / 2, screenRes.y / 2),
        MiniMap = imgui.ImVec2(screenRes.x - (screenRes.x * 0.5), screenRes.y - (screenRes.y * 0.5)),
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
    -- The core "fast" path: route to the map waypoint with one key. The graph
    -- is warmed at load, so this is one A* and nothing else. Same defaults
    -- autobind used.
    GpsWaypoint = {Toggle = new.bool(true), Keys = {VK_MENU, VK_N}, Types = {'KeyDown', 'KeyPressed'}},
    GpsClear = {Toggle = new.bool(true), Keys = {VK_MENU, VK_J}, Types = {'KeyDown', 'KeyPressed'}},
    -- Steps the mini map through its three zoom presets, GTA V style. A bind
    -- missing from an older keybinds.json keeps this default: the clear hook
    -- only empties the binds the file restores.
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
        -- The full map takes the screen while it is up: it is the one window
        -- that should be over every other mod's, not merely over this mod's.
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
        --[[
            Scenery while it is on its own: under every window there is, and
            the whole script sits down there with it.

            Over the full map once that opens, though. The map is screen-sized,
            so at the bottom the minimap would be completely buried - nothing
            to see and nothing to grab. Lifting it only while the map is up is
            why this is a function: a permanently high number would carry the
            whole script above every other mod whenever the minimap alone is
            showing, since a script submits one layer for all its windows.
        ]]
        layer = function()
            if menu.FastMap.open[0] then return windowM.LAYER_TOP + 10 end
            return windowM.LAYER_BOTTOM
        end,
        --[[
            Moved and resized only while the layout is edited (akacross.window
            layout edit: Interface tab > Edit layout / Edit all mods, /layout),
            never by a stray click - the full map being up is the case that
            gate exists for, since the minimap sits over the map there. The
            wheel sets the Mini map scale (resize, attached below with the
            size callback).
        ]]
        movable = true, label = 'Mini map',
        -- While editing, grabbable on its own box even though another window
        -- is under the cursor; see akacross.window's _overlayGrabbable.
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
        -- 4: a cell 1024 px across, which the satellite map's 1024 px detail
        -- tiles fill at about 1:1. It was 3 while the atlas was the only image
        -- and even that blurred. The Start zoom slider reads this limit.
        maxZoom = new.float(4.0),
        zooming = new.bool(false),
        zoomAnchorWorldX = nil,
        zoomAnchorWorldY = nil,
        zoomAnchorCursorX = nil,
        zoomAnchorCursorY = nil,
        -- ALIAS, not a copy: the module reads this every frame, so pointing it
        -- at the config cdata means the setting needs no syncing and persists
        -- for free.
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

-- The bind set (akacross.hotkeys): made before the config loads, so it holds
-- the shipped chords; `menu` adds the bindable Menu key (unbound). The map
-- key's hold/toggle mode is drawn under the rows.
local bindSet = hotkeysM.set{binds = Keybinds, rows = KEYBIND_ROWS, menu = Windows.states.Settings, log = log,
    extras = function() settingsM.renderMapKeyMode(FastMap) end}

-- textures.lua kept these as globals because fastmap.lua indexes
-- imguiTextures directly, exactly as it did under autobind.
waitAndLoadTexture = texturesM.want

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------
-- COPY, never move: autobind still reads its own until the feature is deleted
-- from it, and a user who unloads this mod must find their settings intact.
-- Idempotent - only ever writes a file that does not exist.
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

--[[
    One-time seed of MiniMapIconSizes from IconSizes.

    The marker sizes used to be one shared set. Splitting them means an existing
    fastmap.json carries IconSizes and knows nothing about MiniMapIconSizes, so
    a plain load would leave the minimap on defaults while the full map kept the
    user's tuning - a silent half-reset of something they deliberately set.

    Detected in the CLEAR hook because that is the only place the raw file text
    is available (cjc merges the file over the table, so afterwards there is no
    way to tell a copied default from a stored value). The hook only records
    what it saw; the copy happens after load(), when IconSizes holds the values
    the file actually restored.

    Idempotent: once the copy is saved, the file has both keys and the condition
    is false forever after.
]]
local seedMiniMapIconSizes = false

-- register() must see the defaults: cjc snapshots them for reset on first load
-- The release (akacross.updater): the offer-only update flow every mod shares -
-- the check, the offer, /fastmap update, the update window, the "updated from X"
-- notice. Its state is config/fastmap/update.json; the UI half is akacross.update_ui.
-- The in-game changelog (META-4), newest first: /fastmap version and the
-- "updated to" notice read it. Player-facing lines only.
local CHANGELOG = {
    ["0.2.7"] = {
        "Hides under open.mp's in-game server browser (F9) again with open.mp launcher 1.7, whose updated client it did not recognise.",
        "Uses a little less time per frame while it is on screen: the game's chat, dialog and pause state is checked up to ten times a second instead of every frame (still every frame while a menu is open).",
    },
    ["0.2.6"] = {
        "Hidden while open.mp's in-game server browser (F9) is open, so nothing draws over it; it comes back when the browser closes.",
        "The mini map can be dragged again in /layout and in fastmap's own layout edit: another mod's element over any part of it (such as hitinformer's damage boxes) used to lock it in place. Now only an element under the cursor takes the click.",
        "Includes 0.2.5, which was never published on its own.",
    },
    ["0.2.5"] = {
        "Switching a detail pack on or off, installing one or removing one no longer frees its tiles while the screen may still be showing them (a possible graphics crash).",
        "/fastmap version shows this list.",
    },
    ["0.2.4"] = {
        "The detail tiles are optional upgrades: Interface tab > Detail tiles downloads each pack only when you press Download, with its progress, and checks it before using it. Nothing is downloaded on its own any more; the base maps still are.",
        "Each detail pack has its own switch, and a downloaded pack can be removed again. A pack you already have keeps working.",
        "The satellite 1024 px tiles (96 MB) can be downloaded for the first time.",
        "/fastmap version shows this list.",
    },
    ["0.2.3"] = {
        "A republished map image replaces your old copy instead of being skipped because a file is already there.",
        "A missing or damaged file is repaired from this version's own copy, never a newer one.",
        "Notifications use the akacross font from the first frame.",
        "Settings save themselves two seconds after you stop changing them, and when the game closes.",
        "A Menu key you can bind to open this window (unbound by default).",
        "Updates are offered, never installed on their own: Interface tab > Updates shows what an update would download, and /fastmap update installs it. Checking at startup is off by default.",
        "Map detail tiles stream through one background reader instead of a new one per tile, which could run the game out of memory and crash it about half a minute after joining.",
        "The full map redraws 30 times a second while you just leave it open, and every frame while you use it.",
        "Menus and on-screen panels redraw only when something changes or you use them, which leaves more frames for the game; /perf shows what every akacross mod costs per frame.",
        "A key you have just bound no longer fires on the same press that bound it.",
        "Closing the game no longer releases graphics objects into a device that is shutting down (a crash on exit).",
        "The mini map moves and resizes only while you edit the layout (Interface tab > Edit layout for this mod, Edit all mods for every mod at once, or /layout): drag to move, scroll over it to resize, Escape or Done to finish. Opening the settings window no longer makes it movable.",
        "While the settings window is open or you edit the layout, the mini map shows even when it is switched off or the radar is hidden, so you can place it.",
        "Match Refresh Rate (Full Map or Mini Map tab, off by default): the mini map, and the full map while it sits open, redraw at your monitor's refresh rate instead of 60 and 30 times a second, so on a faster screen they move as smoothly as the world, for a little frame time.",
        "/fastmap version shows this list.",
    },
}

local release = updaterM.release{
    changeLog = CHANGELOG,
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
        -- Clear ONLY the binds the file will restore. Wiping all of them
        -- means any bind added in a later version - one the saved file has
        -- never heard of - loads with no keys at all.
        clear = hotkeysM.clearSaved,
    })

migrateFromAutobind()
release:register(cfg)   -- config/fastmap/update.json
cfg:load()
cfg:autosave{quiet = 2000}

-- A file in which every bind is empty (the first build's clear hook wrote one)
-- gets the shipped chords back; see akacross.hotkeys.
bindSet:repair(cfg, 'keybinds')

if seedMiniMapIconSizes then
    for _, k in ipairs(ICON_SIZE_KEYS) do
        FastMap.MiniMapIconSizes[k][0] = FastMap.IconSizes[k][0]
    end
    log.info("marker sizes split per map; the mini map inherited your existing set")
end

-- Never restored open: a settings window in your face every launch is a
-- nuisance, and it is one command away.
Windows.states.Settings[0] = false

-- ---------------------------------------------------------------------------
-- Assets
-- ---------------------------------------------------------------------------
-- 39 MB of atlases. autobind used to fetch these; it stopped when the map
-- moved out, so this mod fetches its own. Built on akacross.deps tier 1, which
-- already carries the parts that are easy to get wrong: the 404-page and
-- truncated-Lua validator, the settle-and-retry around MoonLoader firing
-- status 6 before the file is flushed, and the Wine-safe staged install.
--
-- OPTIONAL, like everywhere else: with deps absent the mod still runs, it just
-- cannot self-heal a missing atlas and says so.
local ASSETS_URL = "https://gitlab.com/akacross/assets/-/raw/main/"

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

    -- DDS only: it is the variant the loader prefers and the one that costs
    -- ~nothing to decode. If a DDS 404s, validate() rejects the error page and
    -- discards it, and the PNG is retried on the next launch rather than
    -- doubling this download to 68 MB up front.
    local files = {}
    for _, set in ipairs(missing) do
        -- basename off either separator: the paths are built with backslashes,
        -- but Wine and the moondev harness both hand back forward slashes.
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
    THE DETAIL PACKS, ON REQUEST (TILE_PACKS above).

    A pack's state is what the disk says, read at most every two seconds:
      missing    not downloaded
      installed  present, the published size, and its recorded checksum (the
                 <pack>.sha256 written after a download) is TILE_PACKS' - or
                 there is no record and the size matches: a pack fetched on
                 first use by 0.2.3 or earlier, from the same bytes
      update     present but not those bytes: a newer pack is published
    and while a download is under way:
      downloading  bytes so far of the total, from downloadUrlToFile's progress
      checking     the size, the pack's own structure (tiles.check) and the
                   SHA-256, hashed 64 KB at a time with a frame between slices
                   so 100 MB never stalls the game
      failed       why, until the player tries again

    The download goes to <pack>.part and replaces the pack only once all three
    checks pass, so a dropped connection never leaves a short pack under the
    real name. The old pack's tiles are released first (tiles.reset).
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

--- Size, structure and SHA-256 of a finished download, then into place.
--- Runs in its own thread: it yields between hash slices.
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
    -- release the old pack's tiles (an update) before its file is replaced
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
    -- a pack is used when it is downloaded and its switch is on; a missing
    -- one draws the overview and is never fetched from here
    resolve = packUsable,
}

--[[
    Interface > Detail tiles: one row per pack - its switch, then what it can
    do now (download, the progress, update, remove). Nothing here is fetched
    until the player presses Download.
]]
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
-- The entry owns fontData exactly as autobind did; the map modules read it as
-- a global at call time.
--[[
    TWO faces. Anything drawn into the world gets its own, because none of it
    follows the UI scale any more.

    mapOverlay is for text drawn ON the maps - today the compass labels. Those
    used AddText/CalcTextSize, which take the font ImGui currently has PUSHED:
    the menu face, at the menu scale. So moving the UI slider resized the
    compass, and every font-atlas rebuild changed the size of the box drawn
    around it.

    It is baked ONCE at a generous size and every caller minifies from it. That
    is deliberate: the compass is sized from the map's icon scale, which the
    user can move at any time, and a face that had to track it would need an
    atlas rebuild on every drag. Minification is clean; upscaling looks soft.
]]
local MAP_OVERLAY_GLYPH_PX = 32.0

local function mapOverlayFontPx()
    return math.min(MAP_OVERLAY_GLYPH_PX * scaleM.auto(), 96.0)
end

--- Published for the map module, which has no scaleM of its own. It is the
--- RESOLUTION factor only: overlay text should grow with the display and with
--- nothing else - not the UI slider, and not the map's icon scale.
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

--[[
    The UI half every mod shares (akacross.app): the menu face with icons is
    Fonts[0], then x2large (icons too) and the map-overlay face in the compass
    font, re-baked together on every scale commit. `fontData` stays the global
    the map modules read.
]]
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
    -- base map + icons are always wanted (the MiniMap is on by default); mapHD
    -- is requested by fastmap when the HD toggle is on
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
-- NO `local mousePos` here. The map modules read the GLOBAL mousePos to pan and
-- zoom (fastmap.lua tracks it against lastMouseX/lastMouseY while isDragging),
-- and a local of the same name would shadow it: the local got the per-frame
-- update, the global stayed at (0,0) forever, and the map could not be
-- scrolled with the cursor even though window dragging still worked.
--
-- One vector, handed to the registry by reference, updated once per frame.
local noBackground = imgui.ImVec4(0, 0, 0, 0)

--[[
    The overlay visibility guard, carried over from autobind's
    menuDefaultConditions.

    checkChatDialogScoreboardConsolePause(chat, dialog, scoreboard, console,
    pause) - each flag means "guard against this", and it returns true when it
    is safe to draw. Overlays deliberately do NOT guard on chat or dialog: the
    map staying up while you type is the point. They DO hide behind the
    scoreboard and the pause menu, which draw over everything anyway.

    Plus the two autobind added alongside it: chat display mode 0 means the
    player has hidden the HUD entirely, and F10 is the screenshot key.
]]
local function overlaysAllowed()
    return checkChatDialogScoreboardConsolePause(false, false, true, false, true)
        and sampGetChatDisplayMode() > 0
        and not isKeyDown(VK_F10)
end

local function mapVisible()
    return claimSet:owns('map.render') and FastMap.Enable[0] and overlaysAllowed()
end

menu.FastMap.conditions = function() return mapVisible() end
--[[
    The full map is the middle of the screen, always: its position is derived
    here, every time the sizes are rebuilt, and it is not draggable.

    It used to be a saved, draggable anchor like every other window's, set to
    the screen centre once, at the first load. Nothing ever put it back. A
    drag of the map window, or clamp() moving a centre saved at another
    resolution, parks it against the edge bound, and the map stays there in
    every session after: a 1920x1080 config holding 942, 522 is the map pinned
    18 px up and left, which is the border/2 bound exactly (default border 12,
    gap 24). With the map filling the screen a drag could only ever move it
    within that margin, so there was nothing to lose by taking it away.

    The gap is at least half the frame's width, so the frame never runs off
    the edge and clamp() has no reason to move a centred map.
]]
menu.FastMap.sizer = function(size)
    local pad = math.max(FastMap.EdgePadding[0], FastMap.BorderSize[0] / 2)
    size.x, size.y = screenRes.x - pad * 2, screenRes.y - pad * 2
    local pos = menu.FastMap.pos
    pos.x, pos.y = screenRes.x / 2, screenRes.y / 2
end
-- Both maps draw their own frame. ImGui's is held at zero rather than fed the
-- border and rounding settings: it has no circular window, and its rounded rect
-- is a 12-gon, so lib/fastmap/fastmap.lua strokes the outline it already cut
-- the map to. WindowBg stays transparent - the map's own edge is the shape now,
-- so there is no sliver for a background to cover, and an unloaded atlas stays
-- see-through as documented.
local function mapWindowStyle(p)
    p:color(imgui.Col.WindowBg, noBackground)
    p:varFloat(imgui.StyleVar.WindowBorderSize, 0)
    p:varFloat(imgui.StyleVar.WindowRounding, 0)
    p:varVec2(imgui.StyleVar.WindowPadding, imgui.ImVec2(0, 0))
end

menu.FastMap.style = mapWindowStyle
menu.FastMap.draw = function() fastmapM.renderMap("FastMap") end
-- Per-open bookkeeping autobind did in its menuData edge loop. Without it the
-- map keeps whatever icon sizing and gangzone pool it had last time, and
-- centerPlayerOnMap stays latched true so reopening never re-centres on you.
menu.FastMap.onOpen = function()
    fastmapM.fastmapIconSizesUpdate("FastMap")
    pcall(function() require('fastmap.capture').refreshGangZonePool() end)
end
-- One-shot latch: fastmapCenterOnPlayer centres once while this is false and
-- then sets it true, which is what releases the map for free panning. Clearing
-- it on close is what makes the NEXT open centre on you again.
menu.FastMap.onClose = function() centerPlayerOnMap[0] = false end

--[[
    The MiniMap no longer hides while the full map is open.

    It used to, and the two comments here disagreed about it for a while: the
    Enable was split precisely so the minimap could run independently, and then
    the conditions still switched it off the moment the full map appeared. The
    visible cost was that the minimap could not be repositioned while the map
    was up - there was nothing on screen to grab.

    It is lifted over the full map instead of buried under it (see `layer` on
    the descriptor). Under a screen-sized window there would be nothing to see
    or drag either.
]]
--[[
    And hidden whenever the game would not draw its radar: the pause menu, a
    full fade, cutscene borders, a script or SA-MP hiding the radar, the vital
    stats replacing it, walking through a door, Radar Mode Off, and the rest of
    the list in fastmap.radar.hiddenReason (docs/RADAR_PARITY.md has each one
    against its line in gta-reversed). Flashing and partial fades are not here:
    they are per-frame looks, drawn by the map itself, not reasons to close
    the window.
]]
--[[
    And shown anyway while it is being placed - the settings window open or
    the layout edited - switched off or with the radar hidden (indoors it is
    the disc and blips the radar would show there), so there is always one to
    put where it belongs. Not when another copy owns the map, and not over the
    chat, a dialog or the scoreboard (overlaysAllowed).
]]
local function placingMiniMap()
    return Windows.states.Settings[0] or windowM.editing()
end
menu.MiniMap.conditions = function()
    if not (claimSet:owns('map.render') and overlaysAllowed()) then return false end
    if placingMiniMap() then return true end
    return FastMap.MiniMapEnable[0] and radarM.hiddenReason() == nil
end
--- Resolution factor x the mini map's own scale. NOT scaleM.i(), which folds
--- in the UI slider and the DPI - see MiniMapScale.
local function miniMapFactor()
    return FastMap.MiniMapScale[0] * scaleM.auto()
end

menu.MiniMap.sizer = function(size)
    local f = miniMapFactor()
    size.x = math.floor(FastMap.MiniMapSize[0] * f + 0.5)
    size.y = math.floor(FastMap.MiniMapSize[1] * f + 0.5)
    scaleM.clampToScreen(size)
end
-- DoFade draws over the HUD, so a fading screen dims the radar with it. Alpha
-- reaches every colour the map builds with GetColorU32; the textures, which
-- are drawn with a literal white, take a matching tint (fastmap.lua drawTint).
menu.MiniMap.style = function(p)
    mapWindowStyle(p)
    p:varFloat(imgui.StyleVar.Alpha, radarM.alpha())
end
menu.MiniMap.draw = function() fastmapM.renderMap("MiniMap") end
--[[
    Redrawn 60 times a second while nothing interacts with it (akacross.window
    REFRESH); the overlay host shows the last frame in between. With Match
    refresh rate on (Mini Map tab, off by default) it follows the monitor
    instead (displayHz): on a 144 Hz screen a fixed 60 moves the map 60 times a
    second while the world around it moves 144, a judder when driving or
    turning, and at the screen's rate every frame it shows has a fresh map
    while a game running faster than the screen (300+ fps) still does not
    redraw it for frames nobody sees. About 0.5 ms a draw in /perf, so ~0.15 ms
    a frame more at 144 Hz - which is why it is a choice.
]]
local MINIMAP_HZ, FULLMAP_IDLE_HZ = 60, 30
menu.MiniMap.refresh = function()
    return FastMap.MatchRefresh[0] and windowM.displayHz() or MINIMAP_HZ
end
-- the full map is a menu: drawn every frame while used, and 30 times a second
-- while it just sits open (akacross.window IDLE) - players and cars keep
-- moving, at the monitor's rate with Match Refresh Rate on
menu.FastMap.idle = function()
    return FastMap.MatchRefresh[0] and windowM.displayHz() or FULLMAP_IDLE_HZ
end

windows:add('FastMap', menu.FastMap)
       :add('MiniMap', menu.MiniMap)

-- The settings window is TABBED and explicitly sized, not auto-resizing.
--
-- Auto-resize was fine while this held one short panel. With the Fast Map and
-- GPS panels together it is several hundred controls tall - far past the screen
-- on any resolution, with the footer buttons pushed off the bottom where they
-- cannot be reached. So: a fixed design size scaled by the UI factor, clamped
-- to the screen, each tab's body in its own scrolling child, and the footer
-- OUTSIDE that child so Save/Close are always on screen no matter how far a
-- panel scrolls.
-- ---------------------------------------------------------------------------
-- The status card
-- ---------------------------------------------------------------------------
--[[
    What the window is configuring, live, at the top of it - the pattern autofps
    settled on and akacross.style.card now carries for every mod here.

    The fact this mod needs surfaced is the ATLASES. They are a 39 MB download
    that happens once, in the background, and until it lands the map draws
    nothing - which from the settings panel is indistinguishable from the map
    being switched off, from another script owning the claim, or from
    overlaysAllowed() being false because the chat is hidden. Four causes, one
    symptom, and no way to tell them apart before this.

    Every string is cached on the value that decides it. style.card calls these
    once per frame.
]]

local cardCache = {onFor = nil, on = '', miniFor = nil, mini = '', statusFor = nil, status = ''}

local function cardTitle()
    local on = FastMap.Enable[0]
    if cardCache.onFor ~= on then
        cardCache.onFor = on
        cardCache.on = on and 'FAST MAP ON' or 'FAST MAP OFF'
    end
    return cardCache.on
end

--- The mini map runs independently of the full map, so its state is its own
--- fact rather than a detail of the line below.
local function cardRight()
    local on = FastMap.MiniMapEnable[0]
    if cardCache.miniFor ~= on then
        cardCache.miniFor = on
        cardCache.mini = on and 'mini map on' or 'mini map off'
    end
    return cardCache.mini
end

--- The most disabling reason wins. Missing atlases come FIRST because they are
--- the only one the user cannot fix from this window.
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

--[[
    Sized by the tallest tab, measured in moondev at 1.00x: Route Line, with
    553 leaving ~20px between its last row and the footer line, the same room
    the other menus in the family get.

    Routing is taller only while GPS is disabled: its red "no NODES*.DAT"
    banner and Retry row add ~57px, and it scrolls by a little in that state.
    With the path data present it has ~40px to spare.
]]
local SETTINGS_DESIGN = {w = 760, h = 553}
local FOOTER_H = 34   -- design px reserved below the tab bodies


--- Height for a tab body: measured, never guessed. akacross.style owns the
--- rule now - this was one of ten identical copies, and the clipped-footer
--- story that used to be written out here is in its comment.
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
    -- Scaled, then clamped: on a small display the clamp wins and the panels
    -- scroll instead of the window hanging off the edge.
    sizer = function(size)
        size.x = scaleM.i(SETTINGS_DESIGN.w)
        size.y = scaleM.i(SETTINGS_DESIGN.h)
        scaleM.clampToScreen(size, 0.92)
    end,
    draw = function()
        styleM.card(CARD)
        updateUiM.banner(release)

        if imgui.BeginTabBar("##fmTabs") then
            -- A tab per map. They share no settings any more, so one tab meant
            -- the mini map's half sat permanently below the fold of a scroll it
            -- had no reason to share.
            if imgui.BeginTabItem("Full Map") then
                if imgui.BeginChild("##fmFullBody", bodySize(), false) then
                    settingsM.renderFullMapSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Mini Map") then
                if imgui.BeginChild("##fmMiniBody", bodySize(), false) then
                    settingsM.renderMiniMapSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            -- How both maps look, per map (Style in this file).
            if imgui.BeginTabItem("Compass") then
                if imgui.BeginChild("##fmCompassBody", bodySize(), false) then
                    settingsM.renderCompassSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Style") then
                if imgui.BeginChild("##fmStyleBody", bodySize(), false) then
                    settingsM.renderStyleSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            --[[
                Three GPS tabs, not one (0.1.6).

                The GPS panel carried Routing, Recalculation and Route Line
                together: thirty-one control rows in a window whose tab bar
                exists precisely so that nothing has to scroll. Worse, the
                status line that reports WHY the GPS is disabled sat at the top
                and the "Rebuild Graph" button that fixes it sat at the bottom,
                so the two could not be on screen at once.

                They split on what each one decides: Routing picks the road,
                Tracking follows it, Route Line paints it.
            ]]
            if imgui.BeginTabItem("Routing") then
                if imgui.BeginChild("##fmGpsBody", bodySize(), false) then
                    settingsM.renderGpsSettings()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Tracking") then
                if imgui.BeginChild("##fmGpsTrackBody", bodySize(), false) then
                    settingsM.renderGpsTracking()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Route Line") then
                if imgui.BeginChild("##fmGpsLineBody", bodySize(), false) then
                    settingsM.renderGpsRouteLine()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Keybinds") then
                if imgui.BeginChild("##fmBindBody", bodySize(), false) then
                    bindSet:render()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Interface") then
                if imgui.BeginChild("##fmUiBody", bodySize(), false) then
                    -- Body is akacross.interface, same as driving's. The one
                    -- fastmap-specific control is the map texture, passed in as
                    -- the tail: ONE texture backs both maps, so it is a
                    -- whole-mod setting rather than either map's.
                    settingsM.renderInterface(function()
                        require('akacross.style').section("Map texture")
                        if imgui.Checkbox(("Use HD map texture %s##FastMapUseHD")
                                :format(FastMap.UseHD[0] and "On" or "Off"), FastMap.UseHD) then
                            -- Request on the edge, exactly as /fastmap hd does:
                            -- the HD atlas is not loaded at startup, so without
                            -- this the toggle does nothing until a relaunch.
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
            -- The reset rewrote Settings.uiScale underneath the Interface tab's
            -- pending value, which would otherwise offer to Apply the old scale
            -- straight back over the default.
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
    -- marker sizes are derived from the per-map size set x zoom x per-map
    -- scale, so a change has to re-derive them for both maps (the callback is
    -- shared - it does not know which map's slider moved)
    fastmapM.fastmapIconSizesUpdate("FastMap")
    fastmapM.fastmapIconSizesUpdate("MiniMap")
end
settingsM.setSizeCallback(sizeChanged)
-- the layout edit's wheel over the mini map: its own scale, as the slider sets it
menu.MiniMap.resize = {get = function() return FastMap.MiniMapScale end, min = 0.4, max = 3.0, onChange = sizeChanged}

-- Starting zoom of the full map, from the saved settings. The wheel still
-- moves it freely afterwards; this is only what it opens at. The mini map's
-- zoom is derived per frame from the radar range, so it has nothing to seed.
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

--- Select the next mini map zoom preset, wrapping after the third. The
--- change itself eases in (fastmap.radar.easeZoom); this only moves the
--- target. Returns the new 0-based index.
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
        -- Only while there is a mini map to zoom: a hidden one would take the
        -- press silently and open at a zoom you never saw it change to.
        if not (FastMap.MiniMapEnable[0] and menu.MiniMap.open[0]) then return end
        cycleMiniMapZoom()
    end,
    FastMap = function()
        if not FastMap.Enable[0] then return end
        if FastMap.KeyMode[0] == KEYMODE_TOGGLE then
            menu.FastMap.open[0] = not menu.FastMap.open[0]
        else
            -- Hold: the press only ever OPENS. The release below closes it, so
            -- a press cannot toggle it shut while the key is still down.
            menu.FastMap.open[0] = true
        end
    end,
}

--[[
    Feed key presses to the rebind capture in the settings window.

    A settings panel cannot see raw key messages by itself, and polling
    isKeyDown from the render pass would catch the very click that armed the
    rebind. onWindowMessage is the only place the press arrives once, with its
    virtual-key code, before the game acts on it.

    The message is consumed while capturing, so binding M does not also open
    the map on the press that bound it.
]]
function onWindowMessage(msg, wparam, lparam)
    -- An armed rebind takes the key first (Escape included: it cancels the
    -- rebind rather than closing the menu).
    if bindSet:message(msg, wparam) then return end
    -- Escape closes the focused menu instead of opening the game's pause screen.
    if windowM.escapeKey(msg, wparam, lparam) then return end
end

--[[
    Hold-mode release, every tick and UNGUARDED, ahead of the bind poll.

    If this sat behind the bind gate, opening chat while the key was held would
    strand the map open: the release would arrive during a guarded frame and be
    dropped. Closing is never the unsafe direction. autobind placed its
    equivalent outside its guard for the same reason.
]]
local function releaseHeldMap()
    local mapBind = Keybinds.FastMap
    if FastMap.KeyMode[0] == KEYMODE_HOLD and mapBind and #mapBind.Keys > 0 then
        if wasKeyReleased(mapBind.Keys[#mapBind.Keys]) then
            menu.FastMap.open[0] = false
        end
    end
end

-- The map binds act only while this script owns the map key; the five input
-- guards and a focused text field are the set's own (akacross.hotkeys).
local function bindsAllowed() return claimSet:owns('keybind.map') end

-- ---------------------------------------------------------------------------
-- World-space route layer
-- ---------------------------------------------------------------------------
function onD3DPresent()
    if terminating then return end
    if not claimSet:owns('gps.route') then return end
    local ok, err = pcall(gpsM.drawWorld)
    if not ok then
        debugMessage(("gps drawWorld error: %s"):format(tostring(err)), true, false)
    end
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


    -- Open the gate for whatever is already on disk, then fetch the rest. Run
    -- here rather than at load: downloadUrlToFile wants the game up, and the
    -- progress lines are only useful once there is somewhere to print them.
    -- With an installed release manifest the map and icon atlases are synced
    -- by HASH (deps.syncAssets, BOOT-5), so a republished DDS replaces an old
    -- copy; whatever is still missing after that (the HD map, or everything
    -- in a working copy with no manifest) takes the fetch-when-missing path.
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

    -- gps wants Paths for the graph cache and the POI file; it takes a core-ish
    -- table rather than reaching for a global.
    gpsM.init({Paths = Paths})

    --[[
        TWO commands, each with subcommands, instead of seven flat ones.

        The old set had grown by accretion and did not describe itself:
        /fastmap opened the SETTINGS rather than the map, the gps verbs were
        spelled /gpsclear /gps3d /gpsdiag /gpsrebuild while the routing verb
        took arguments, and /gpsoff was a TOGGLE named "off" - running it twice
        turned GPS back on.

        Now: /gps owns the router, /fastmap owns the map. Each dispatches on its
        first word, and the help text is GENERATED from the same table that
        dispatches, so the two cannot drift.
    ]]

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
    -- /gps - the router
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
        -- Saved immediately so the setting survives the reload: with Enable off
        -- at startup the module never loads its graph at all, which is what
        -- makes this useful for ruling the subsystem in or out.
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

        -- A name. An ambiguous query returns the ranked shortlist rather than a
        -- message, so it can be listed instead of guessed at.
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
    -- Values are saved straight away; the key and the settings tab edit the
    -- same three cells.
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

    -- Bare /fastmap opens the settings: it is what the command was already
    -- doing, and the map itself has a key.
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

    --[[
        Post-connect init, in its own thread so the main loop (texture pump,
        keybinds, settings window) keeps running at the menu instead of
        blocking until a server is joined.

        radarTrace is CRadar::ms_RadarTrace. EVERY map icon is read out of that
        array - blips, checkpoints, the player markers - so while it is nil all
        three icon layers bail at their `if radarTrace == nil` guard and the map
        draws terrain and turfs with nothing on it. That is exactly what the
        empty map looked like, and no amount of fixing the atlas would have
        helped: the atlas was loading fine all along.

        Cast here rather than at load: the cdef lives in fastmap.lua (the
        module), and the address is only meaningful once the world exists.
    ]]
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

        -- Restore the last waypoint across a reconnect, if the user asked for
        -- it. Carried over from autobind's init block.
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

    -- Each step is its own nested /perf row (thread:fastmap/<step>), so the
    -- loop's cost is pinned on the step that has it. Off, a step is one flag
    -- check and a call. The steps are made once, not per frame.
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
        -- The minimap is what REPLACES the game radar, so it drives this; the
        -- full map covers the screen anyway. Either one enabled means the game
        -- radar stays off - by stubbing CHud::DrawRadar, not with displayRadar,
        -- so the flag scripts and SA-MP hide the radar with stays theirs and
        -- the mini map can obey it (fastmap.radar.hideGameRadar). Idempotent,
        -- so calling it every tick costs a comparison.
        radarM.hideGameRadar(claimSet:owns('map.render') and (FastMap.MiniMapEnable[0]
            or (FastMap.Enable[0] and menu.FastMap.open[0])))
    end
    local function screen()
        -- screenRes was read once, at load. A resolution change in the game's
        -- display menu left the full map sized and centred for the old one;
        -- the scale rebuild re-runs every sizer, the factor and the fonts.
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
        -- after the overview's pump: it frees tiles, and it must run here in
        -- the main loop, never inside a frame that may have drawn them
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
        -- Close the exit gate first: everything below can yield or fault,
        -- and the renderer must not still be drawing while it does.
        terminating = true
        pcall(cmdM.release, quitGame)   -- our chat commands; none while the game quits
        -- the radar is game state, not ours: never leave it hidden
        pcall(radarM.hideGameRadar, false)
        pcall(function() cfg:flush() end)   -- file I/O, safe on quit too
        claimSet:shutdown()
    end
end

function onScriptLoad() claimSet:loaded() end   -- another script came up: look now
