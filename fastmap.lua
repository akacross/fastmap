script_name("fastmap")
script_description("Full-screen world map, minimap and a path-node GPS router.")
script_version("0.1.7")
script_authors("akacross")
script_url("https://akacross.net/")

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
    {name = 'mimgui',             var = 'imgui'},
    {name = 'vkeys',              var = 'vk'},
    {name = 'samp.events',        var = 'sampev', required = false},
    {name = 'lanes',              var = 'lanes',  required = false}, -- async texture reads
    {name = 'akacross.colors',    var = 'colors'},      -- clr_* globals (this one IS a load side effect)
    {name = 'akacross.functions', var = 'extra_funcs'}, -- keycheck etc, via install_globals below
    {name = 'akacross.scale',     var = 'scaleM'},
    {name = 'akacross.config',    var = 'configM'},
    {name = 'akacross.window',    var = 'windowM'},
    {name = 'akacross.cursor',    var = 'cursorM'},
    {name = 'akacross.keybinds',  var = 'keybindsM'},   -- the rebind editor, shared with driving
    {name = 'akacross.imgui_funcs', var = 'imgui_funcs'},
    {name = 'akacross.claims',    var = 'claimsM', required = false},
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

    `akacross.style` and `akacross.interface` are in this list but not in
    DEPENDENCIES: fastmap.settings requires them directly, so a missing copy
    used to fail deep inside that module rather than being named up front.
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

local LIB_URL = 'https://gitlab.com/akacross/fastmap/-/raw/main/lib/'
local OWN_FILES = {
    'akacross/claims.lua', 'akacross/colors.lua', 'akacross/config.lua',
    'akacross/cursor.lua', 'akacross/deps.lua', 'akacross/hash.lua', 'akacross/functions.lua',
    'akacross/imgui_funcs.lua', 'akacross/interface.lua', 'akacross/keybinds.lua',
    'akacross/scale.lua', 'akacross/style.lua', 'akacross/window.lua',
    'fastmap/capture.lua', 'fastmap/fastmap.lua', 'fastmap/settings.lua',
    'fastmap/textures.lua',
    'fastmap/gps/astar.lua', 'fastmap/gps/config.lua', 'fastmap/gps/init.lua',
    'fastmap/gps/nodes.lua', 'fastmap/gps/poi.lua', 'fastmap/gps/render_map.lua',
    'fastmap/gps/route.lua',
}

--[[
    SELF-HEAL, and why it runs before a single require().

    An install missing part of lib/ used to be terminal: deps.load() named the
    modules it could not find and the mod refused to start, with no way back
    except unpacking the archive again. That is the exact failure a partial
    extraction produces - drop in the entry, miss lib/akacross, and every shared
    module is gone.

    So: check the files first, fetch what is absent, reload once.

    Order matters. This runs BEFORE require() of anything, because the point is
    to repair the very files require() is about to look for. It uses nothing but
    MoonLoader natives for the same reason - reaching for akacross.deps here
    would make the healer depend on a file it exists to restore.

    Reload rather than continue: the entry builds its config tables, window
    descriptors and keybinds at load time, so there is no seam to resume from
    once files arrive. A clean restart of the script is simpler than a partial
    one, and MoonLoader gives us exactly that.

    LOOP GUARD. A reload after a download that did not actually fix anything
    would loop forever - a 404, a dead network, a read-only lib/. The marker
    file records what was attempted; if the same files are still missing on the
    next pass, the mod reports and stays down instead of cycling.
]]
-- BOOTSTRAP: fetch the healer itself, if the healer is what is missing.
-- deps.selfHeal repairs lib/, and it lives in lib/akacross/deps.lua, so it is
-- the one file it cannot restore - and it is exactly the file a partial
-- extraction drops. Twelve lines of natives, then reload. This is the only
-- part that cannot be shared, because it is what makes the shared thing
-- loadable. See lib/akacross/deps.lua.
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end
    local path = getWorkingDirectory() .. '\\lib\\akacross\\deps.lua'
    local probe = io.open(path, 'rb')
    local text = probe and probe:read('*a') or ''
    if probe then probe:close() end
    -- Present AND able to resolve release manifests (deps 0.5.0 `sync`). An
    -- older copy is replaced at most once per script version: the marker stops
    -- a branch still serving the old file from being refetched every launch.
    if text:find('function deps.sync', 1, true) then return false end
    if #text > 0 then
        local markerDir = getWorkingDirectory() .. '\\config\\fastmap'
        local mf = io.open(markerDir .. '\\.depsboot', 'rb')
        local seen = mf and mf:read('*a')
        if mf then mf:close() end
        if seen == scriptVersion then return false end
        createDirectory(markerDir)
        mf = io.open(markerDir .. '\\.depsboot', 'wb')
        if mf then mf:write(scriptVersion); mf:close() end
    end

    print('[' .. 'FM' .. '] lib/akacross/deps.lua is ' .. (#text > 0 and 'too old' or 'missing') .. ' - fetching it, then repairing the rest')
    createDirectory(getWorkingDirectory() .. '\\lib')
    createDirectory(getWorkingDirectory() .. '\\lib\\akacross')
    local staging = path .. '.new'
    os.remove(staging)
    downloadUrlToFile(LIB_URL .. 'akacross/deps.lua', staging, function(_, status)
        -- Reload rather than continue: everything below this point has already
        -- decided what deps is.
        if status == 6 then
            lua_thread.create(function()
                wait(750)   -- settle: status 6 fires before the handle closes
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

--[[
    SELF-HEAL, through akacross.deps.

    This was ~80 lines here, and the same ~80 lines in four other entries. The
    implementation is deps.selfHeal now; what stays is the only part that was
    ever per-mod - which files, from where, and where to put the loop-guard
    marker.

    SOFT-REQUIRED, and it has to be: deps.lua is itself one of the files a
    broken install may be missing, so a healer that cannot be loaded simply
    does not run. That is the honest answer rather than a fallback copy, which
    is what the five copies were.
]]
local function selfHeal()
    local okHeal, healer = pcall(require, 'akacross.deps')
    if not (okHeal and type(healer) == 'table') then return false end
    --[[
        deps 0.5.0 resolves this release's manifest (lib/fastmap/manifest.lua)
        against every other installed mod's: missing, stale and incompatible
        libraries are repaired, and a library another mod needs older is left
        alone. It falls back to the missing-files-only heal below when no
        manifest for this version can be had (a working copy).
    ]]
    if healer.sync then
        return healer.sync{
            label        = 'FM',
            mod          = 'fastmap',
            version      = scriptVersion,
            manifestUrls = {
                'https://gitlab.com/akacross/fastmap/-/raw/main/lib/fastmap/manifest.lua',
                'https://gitlab.com/akacross/fastmap/-/raw/v' .. scriptVersion .. '/lib/fastmap/manifest.lua',
            },
            files        = OWN_FILES,
            baseUrl      = LIB_URL,
            markerDir    = getWorkingDirectory() .. '\\config\\fastmap',
            reinstallUrl = 'https://gitlab.com/akacross/fastmap/-/releases',
            reload       = function() thisScriptRef:reload() end,
        }
    end
    if not healer.selfHeal then return false end
    return healer.selfHeal{
        label        = 'FM',
        files        = OWN_FILES,
        baseUrl      = LIB_URL,
        markerDir    = getWorkingDirectory() .. '\\config\\fastmap',
        reinstallUrl = 'https://gitlab.com/akacross/fastmap/-/releases',
        reload       = function() thisScriptRef:reload() end,
    }
end
if selfHeal() then
    -- Downloading. Park this instance; the reload above starts a clean one.
    function main() wait(-1) end
    return
end

-- akacross.deps is OPTIONAL (docs/SHARED_RUNTIME.md): deleting it must never
-- stop a script loading. Same fallback shape as autofps and driving.
local modules, depReport
local okDeps, deps = pcall(require, 'akacross.deps')
if okDeps and type(deps) == 'table' and deps.load then
    modules, depReport = deps.load(DEPENDENCIES, {label = shortName:upper()})
else
    modules, depReport = {}, {ok = true, missing = {}}
    for _, dep in ipairs(DEPENDENCIES) do
        local ok, result = pcall(require, dep.name)
        if ok and result then
            modules[dep.var] = result
        elseif dep.required ~= false then
            depReport.ok = false
            depReport.missing[#depReport.missing + 1] = dep.name
        end
    end
    if not depReport.ok then
        print(("[%s] cannot start - missing required module(s): %s")
            :format(shortName:upper(), table.concat(depReport.missing, ", ")))
    end
end
if not depReport.ok then return end

local imgui       = modules.imgui
local scaleM      = modules.scaleM
local configM     = modules.configM
local windowM     = modules.windowM
local cursorM     = modules.cursorM
local keybindsM   = modules.keybindsM
local claimsM     = modules.claimsM
local sampev      = modules.sampev
local fa          = modules.fa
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

    TITLEBAR_FILL is the second argument. window 0.3.0's default onTitleBar lets
    the bar fill default to the ACTIVE ACCENT, which renders as a solid cyan
    strip; the look this matches puts the dark panel colour there and keeps the
    accent for things that are actually live.
]]
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78
local TITLEBAR_FILL = imgui.ImVec4(0x1A / 255, 0x20 / 255, 0x29 / 255, 1.0)  -- #1A2029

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
    if toLog ~= false then print(("[%s] %s"):format(shortName:upper(), tostring(msg))) end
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

-- From autobind.utils / autobind.lua. Small enough to carry rather than depend
-- on the script being split away from.
function isValidPlayerId(id)
    return type(id) == "number" and id >= 0 and id < 1004 and sampIsPlayerConnected(id)
end

function safeGetPlayerColor(id, default)
    if isValidPlayerId(id) then
        return sampGetPlayerColor(id)
    end
    return default or 0xFFFFFFFF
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

    -- Starting zoom, per map, persisted. The wheel still zooms freely; this is
    -- what each map opens at.
    Zoom = new.float[1](2.0),
    MiniMapZoom = new.float[1](1.0),

    -- The mini map's own scale, over the RESOLUTION factor - deliberately not
    -- the UI scale slider, exactly as the driving mod's gauge works. The mini
    -- map is a game overlay sitting where the radar was, not menu chrome; tying
    -- it to the UI slider meant making the settings text readable also moved
    -- and resized the thing you were reading it next to.
    MiniMapScale = new.float[1](1.0),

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
}

-- Captured here, before any config machinery has touched the table: the clear
-- hook empties these lists before cjc snapshots them, so cjc's own "default" for
-- a bind is no keys at all, and Reset to defaults would unbind the map key
-- instead of restoring it. See akacross.keybinds for the full explanation.
local KEYBIND_DEFAULTS = keybindsM.captureDefaults(Keybinds)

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
        dragging = new.bool(true),
        titlebarHeight = new.int(-1),
        borderSize = FastMap.BorderSize,
        overlay = new.bool(true),
        allowCursor = new.bool(true),
    }),
    MiniMap = descriptor('MiniMap', {
        pivot = imgui.ImVec2(0.5, 0.5),
        size = imgui.ImVec2(0, 0),
        dragging = new.bool(true),
        titlebarHeight = new.int(-1),
        borderSize = FastMap.MiniMapBorderSize,
        overlay = new.bool(true),
        allowCursor = new.bool(false),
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
        maxZoom = new.float(3.0),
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
local fastmapM  = require('fastmap.fastmap')
local gpsM      = require('fastmap.gps')
local settingsM = require('fastmap.settings')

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
    for _, name in ipairs({'fastmap.json', 'gps.json', 'gps_poi.json'}) do
        local dst = Paths.settings .. name
        local probe = io.open(dst, 'r')
        if probe then
            probe:close()
        else
            local src = io.open(from .. name, 'rb')
            if src then
                local body = src:read('*a')
                src:close()
                if body and #body > 0 then
                    local out = io.open(dst, 'wb')
                    if out then
                        out:write(body); out:close()
                        print(("[%s] migrated %s from autobind"):format(shortName:upper(), name))
                    end
                end
            end
        end
    end
    -- The road graph cache is 1.7 MB and takes ~30s to rebuild from NODES*.DAT.
    -- Copying it means the first launch is instant instead of a cold build.
    local cache = Paths.settings .. 'gps_graph.bin'
    if not doesFileExist(cache) and doesFileExist(from .. 'gps_graph.bin') then
        local src = io.open(from .. 'gps_graph.bin', 'rb')
        if src then
            local body = src:read('*a'); src:close()
            local out = io.open(cache, 'wb')
            if out then
                out:write(body); out:close()
                print(("[%s] migrated gps_graph.bin (road graph cache)"):format(shortName:upper()))
            end
        end
    end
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
local cfg = configM.open('fastmap')
    :register('fastmap', FastMap, {
        clear = function(_, raw)
            seedMiniMapIconSizes = raw:find('"IconSizes"', 1, true) ~= nil
                and raw:find('"MiniMapIconSizes"', 1, true) == nil
        end
    })
    :register('gps', Gps)
    :register('settings', Settings)
    :register('windows', Windows)
    :register('keybinds', Keybinds, {
        -- Clear ONLY the binds the file will restore. Wiping all of them
        -- means any bind added in a later version - one the saved file has
        -- never heard of - loads with no keys at all.
        clear = function(t, raw)
            for name, bind in pairs(t) do
                if type(bind) == 'table' and raw:find('"' .. name .. '"', 1, true) then
                    bind.Keys, bind.Types = {}, {}
                end
            end
        end
    })

migrateFromAutobind()
cfg:load()

-- Same first-build damage `driving` carries: a clear hook that wiped every bind
-- before the file existed, saved the emptied table, and reloaded it forever.
-- fastmap's own file survived, but an install from that build would have a dead
-- map key with nothing to hint why.
if keybindsM.noneBound(Keybinds) then
    keybindsM.restoreDefaults(Keybinds, KEYBIND_DEFAULTS)
    cfg:save('keybinds')
    print(("[%s] every keybind was empty (first-build config); restored the defaults")
        :format(shortName:upper()))
end

if seedMiniMapIconSizes then
    for _, k in ipairs(ICON_SIZE_KEYS) do
        FastMap.MiniMapIconSizes[k][0] = FastMap.IconSizes[k][0]
    end
    print(("[%s] marker sizes split per map; the mini map inherited your existing set")
        :format(shortName:upper()))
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

local function downloadAssets(missing)
    if #missing == 0 then return end

    if not (okDeps and deps and deps.newInstaller) then
        print(("[%s] %d map asset(s) missing and akacross.deps is unavailable; "
            .. "put sa_map*.dds (or .png) in %s")
            :format(shortName:upper(), #missing, Paths.assets))
        return
    end

    local installer = deps.newInstaller{
        resourceDir = Paths.assets,
        resourceUrl = ASSETS_URL,
        log = function(msg) print(("[%s] %s"):format(shortName:upper(), msg)) end,
        onProgress = function(p)
            if p.status == "downloading" and p.total > 0 then
                print(("[%s] assets %d/%d %s")
                    :format(shortName:upper(), p.done, p.total, p.current or ""))
            end
        end,
    }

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

    print(("[%s] fetching %d missing map asset(s), this is a large download")
        :format(shortName:upper(), #files))

    installer:download(files, function(ok, invalid)
        for _, f in ipairs(invalid or {}) do
            print(("[%s] asset failed: %s (%s)")
                :format(shortName:upper(), f.url, tostring(f.reason)))
        end
        -- Re-check either way: a partial success still unlocks what did arrive.
        checkAssets()
        if ok then
            print(("[%s] map assets ready"):format(shortName:upper()))
            texturesM.want("map")
            texturesM.want("mapIcons")
        end
    end)
end

-- ---------------------------------------------------------------------------
-- Ownership
-- ---------------------------------------------------------------------------
local function owns(what)
    if not claimsM then return true end
    return claimsM.owns(what)
end

if claimsM then
    claimsM.setup{script = scriptName, supersedes = {'autobind'}}
    claimsM.claim('map.render', 'gps.route', 'keybind.map')
    local taken = claimsM.deferring('map.render')
    if taken then
        print(("[%s] %s owns map.render; standing down"):format(shortName:upper(), taken))
    end
end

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

fontData = {
    x2large   = {base = 18.0, size = new.float(scaleM.font(18.0)), ptr = nil},
    mapOverlay= {base = MAP_OVERLAY_GLYPH_PX, size = new.float(MAP_OVERLAY_GLYPH_PX), ptr = nil},
}

local fontPaths = { Files.samsungSans, Files.trebucbd }
local fontDefaultPath, fontBakedFactor
local fontRebuildDisabled = false
local windows   -- forward declaration: commitUIScale runs before the registry exists

--[[
    Re-bake the atlas at the current factor. Mirrors autobind's
    rebuildFontAtlas, including the ordering that matters: release the D3D
    texture BEFORE building the new one, or the DX9 backend faults.

    MUST run on the render thread, and specifically in the OnFrame BEFORE-frame
    hook - doing it inside the draw callback tears the font out from under the
    frame ImGui is already building.
]]
local function rebuildFontAtlas()
    if not fontDefaultPath then return end
    if fontRebuildDisabled then
        if fontBakedFactor then
            imgui.GetIO().FontGlobalScale = scaleM.get() / fontBakedFactor
        end
        return
    end
    local ok, err = pcall(function()
        imgui.InvalidateFontsTexture()
        local fonts = imgui.GetIO().Fonts
        fonts:Clear()
        fontData.x2large.size[0] = scaleM.font(fontData.x2large.base)
        fontData.x2large.ptr = fonts:AddFontFromFileTTF(fontDefaultPath, fontData.x2large.size[0])
        fontData.mapOverlay.size[0] = mapOverlayFontPx()
        fontData.mapOverlay.ptr = fonts:AddFontFromFileTTF(fontDefaultPath, fontData.mapOverlay.size[0])
        if fa then
            imgui_funcs.loadFontIcons(true, fontData.x2large.size[0], fa.min_range, fa.max_range, Files.fawesome5)
        end
        imgui.CreateFontsTexture()
    end)
    if ok then
        fontBakedFactor = scaleM.get()
        imgui.GetIO().FontGlobalScale = 1.0
    else
        fontRebuildDisabled = true
        if fontBakedFactor then
            imgui.GetIO().FontGlobalScale = scaleM.get() / fontBakedFactor
        end
        print(("[%s] font atlas rebuild failed, fell back to FontGlobalScale: %s")
            :format(shortName:upper(), tostring(err)))
    end
end

uiScaleDirty = false
function commitUIScale()
    scaleM.recompute(Settings.uiScale[0])
    rebuildFontAtlas()
    pcall(function() require('akacross.style').apply(ACCENT, ACCENT_DIM) end)
    if windows then windows:buildSizes() end
end

imgui.OnInitialize(function()
    imgui.GetIO().IniFilename = nil

    --[[
        Seed the scale, fold in the OS DPI, THEN record what the atlas is about
        to bake at. The order is the whole point.

        This used to record fontBakedFactor before setDpi and then set
        FontGlobalScale = get()/baked = DPI, on the theory (autobind's, where it
        is correct) that the atlas was baked at the pre-DPI factor and DPI could
        be expressed as a multiplier instead of a re-bake. It is not correct
        here: the bake happens a few lines below, through scaleM.font(), which
        reads the factor AFTER the DPI fold. So DPI landed twice - once in the
        baked pixel size and once in FontGlobalScale - and every glyph came up
        DPI-times too large at boot.

        It was invisible on a 100% display (DPI 1.0 makes the bug a no-op) and
        it healed itself the moment you pressed Apply, because rebuildFontAtlas
        does this correctly: bake at the current factor, FontGlobalScale = 1.
        That is exactly the reported "boot, hit Apply, the whole UI jumps".

        Baking at the true factor is also the better of the two options - a
        glyph rasterised at its display size instead of upscaled from a smaller
        one - and it makes the boot state identical to the post-Apply state,
        which is what stops the jump.
    ]]
    scaleM.recompute(Settings.uiScale[0])
    local okDpi, d = pcall(function() return imgui.GetDpiScale() end)
    scaleM.setDpi(okDpi and d or 1.0)
    fontBakedFactor = scaleM.get()
    -- Explicit, not inherited: mimgui's own init sets FontGlobalScale to the
    -- DPI scale under scaling modes 1 and 2 (lib/mimgui/init.lua:103). Leaving
    -- that in place is what made the double-apply possible in the first place.
    imgui.GetIO().FontGlobalScale = 1.0

    for _, path in ipairs(fontPaths) do
        if doesFileExist(path) then fontDefaultPath = path break end
    end
    if fontDefaultPath then
        fontData.x2large.size[0] = scaleM.font(fontData.x2large.base)
        fontData.x2large.ptr = imgui.GetIO().Fonts
            :AddFontFromFileTTF(fontDefaultPath, fontData.x2large.size[0])
        fontData.mapOverlay.size[0] = mapOverlayFontPx()
        fontData.mapOverlay.ptr = imgui.GetIO().Fonts
            :AddFontFromFileTTF(fontDefaultPath, fontData.mapOverlay.size[0])
        if fa then
            imgui_funcs.loadFontIcons(true, fontData.x2large.size[0], fa.min_range, fa.max_range, Files.fawesome5)
        end
    else
        print(("[%s] no usable font found; labels will not draw"):format(shortName:upper()))
    end

    -- The theme. Every metric in it is in scaled pixels, so it is re-applied
    -- from commitUIScale too rather than baked once at the startup factor.
    require('akacross.style').apply(ACCENT, ACCENT_DIM)

    -- base map + icons are always wanted (the MiniMap is on by default); mapHD
    -- is requested by fastmap when the HD toggle is on. The gate has already
    -- been opened for whatever is on disk (checkAssets ran at load), so these
    -- start reading immediately rather than sitting in the queue.
    texturesM.want("map")
    texturesM.want("mapIcons")
end)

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

windows = windowM.new{
    screenRes = screenRes,
    mousePos = mousePos,
    -- The registry's own bar, with the fill passed in - see TITLEBAR_FILL above.
    -- Overlays never reach this: the registry only calls the hook for windows
    -- whose `overlay` flag is false.
    onTitleBar = function(name, title)
        local e = windows and windows:get(name)
        if not e then return end
        local h = e.titlebarHeight and e.titlebarHeight[0]
        require('akacross.style').titleBar{
            title = title,
            color = TITLEBAR_FILL,
            -- the number the drag zone uses, so what you can see and what you
            -- can grab stay one rectangle
            scaledHeight = (h and h > 0) and h or nil,
            onClose = function() e.open[0] = false end,
        }
    end,
}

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
    return owns('map.render') and FastMap.Enable[0] and overlaysAllowed()
end

menu.FastMap.conditions = function() return mapVisible() end
menu.FastMap.sizer = function(size)
    local pad = FastMap.EdgePadding[0]
    size.x, size.y = screenRes.x - pad * 2, screenRes.y - pad * 2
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

-- MiniMap hides while the full map is open: two views of the same world at
-- once is noise, and the full map is the deliberate action.
-- Independent of the full map now, except that the full map covers it.
menu.MiniMap.conditions = function()
    return owns('map.render') and FastMap.MiniMapEnable[0] and overlaysAllowed()
        and not menu.FastMap.open[0]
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
menu.MiniMap.style = mapWindowStyle
menu.MiniMap.draw = function() fastmapM.renderMap("MiniMap") end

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
local styleM = require('akacross.style')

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
    local taken = claimsM and claimsM.deferring('map.render') or nil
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

local SETTINGS_DESIGN = {w = 760, h = 580}
local FOOTER_H = 34   -- design px reserved below the tab bodies

local KEYBIND_ROWS = {
    {key = 'FastMap', label = 'Open Fast Map', trigger = 'KeyPressed',
     desc = 'Defaults to M. Hold or toggle - see the mode below.'},
    {key = 'GpsWaypoint', label = 'Route To Waypoint', trigger = 'KeyPressed',
     desc = 'Routes to the map waypoint in one press. Defaults to ALT + N.'},
    {key = 'GpsClear', label = 'Clear Route', trigger = 'KeyPressed',
     desc = 'Drops the active route. Defaults to ALT + J.'},
}

local settingsBody = imgui.ImVec2(0, 0)

--[[
    Height for a tab's scrolling body: whatever is left after the footer.

    Measured, not computed from constants. The first version subtracted guessed
    title/tab/footer pixel offsets and the footer buttons ended up clipped off
    the bottom edge the moment the theme changed the padding. GetContentRegionAvail
    is already past the title bar and the tab bar when called inside a tab item,
    so the only thing to reserve is one row of buttons plus the window padding
    under it.
]]
local function bodySize()
    local avail = imgui.GetContentRegionAvail()
    local st = imgui.GetStyle()
    local footer = imgui.GetFrameHeightWithSpacing() + st.ItemSpacing.y + st.WindowPadding.y
    settingsBody.x = 0
    settingsBody.y = math.max(avail.y - footer, scaleM.i(120))
    return settingsBody
end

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
                    settingsM.renderKeybinds(Keybinds, KEYBIND_ROWS,
                        function() settingsM.renderMapKeyMode(FastMap) end)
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
                        imgui_funcs.CustomTooltip("Higher-resolution map image for both the full map and the mini map.\nSharper, and a larger texture in memory.")
                    end)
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
            formattedAddChatMessage("Settings saved.", clr_REALGREEN)
        end
        imgui.SameLine()
        if imgui.Button("Reset to defaults") then
            cfg:reset()
            -- cjc cannot reset the binds: the clear hook emptied them before it
            -- captured its defaults, so its "default" is no keys at all. Reset
            -- would therefore be a way to permanently unbind the map key.
            keybindsM.restoreDefaults(Keybinds, KEYBIND_DEFAULTS)
            keybindsM.cancel()   -- an armed rebind now points at a stale chord
            -- The reset rewrote Settings.uiScale underneath the Interface tab's
            -- pending value, which would otherwise offer to Apply the old scale
            -- straight back over the default.
            settingsM.resync()
            uiScaleDirty = true
            windows:buildSizes()
            formattedAddChatMessage("Settings reset to defaults.", clr_YELLOW)
        end
        imgui.SameLine()
        if imgui.Button("Close") then Windows.states.Settings[0] = false end
    end,
})

settingsM.setScaleCallback(function() uiScaleDirty = true end)
settingsM.setSizeCallback(function()
    windows:buildSizes()
    -- marker sizes are derived from the per-map size set x zoom x per-map
    -- scale, so a change has to re-derive them for both maps (the callback is
    -- shared - it does not know which map's slider moved)
    fastmapM.fastmapIconSizesUpdate("FastMap")
    fastmapM.fastmapIconSizesUpdate("MiniMap")
end)

windows:buildSizes()
scaleM.onRebuild(function() windows:buildSizes() end)

-- Starting zoom per map, from the saved settings. The wheel still moves it
-- freely afterwards; this is only what each map opens at.
customMapData.FastMap.zoom[0] = FastMap.Zoom[0]
customMapData.FastMap.targetZoom[0] = FastMap.Zoom[0]
customMapData.MiniMap.zoom[0] = FastMap.MiniMapZoom[0]
customMapData.MiniMap.targetZoom[0] = FastMap.MiniMapZoom[0]

fastmapM.fastmapIconSizesUpdate("FastMap")
fastmapM.fastmapIconSizesUpdate("MiniMap")

-- THREE arguments: (cond, beforeFrame, draw). The atlas rebuild belongs in the
-- before-frame hook, which runs before NewFrame; doing it in the draw callback
-- faults inside cimguidx9.dll.
local mainFrame = imgui.OnFrame(function() return not terminating end,
function()
    if uiScaleDirty then
        uiScaleDirty = false
        commitUIScale()
    end
end,
function(player)
    -- Do NOT set player.HideCursor here: attach() hands that field to
    -- akacross.cursor, which rewrites it every update from the live consumer
    -- set. Writing it here overrides that and the pointer never appears.
    mousePos.x, mousePos.y = getCursorPos()
    windows:render()
end)

cursorM.setup{guards = {spawned = false}}
cursorM.attach(mainFrame)
windows:attachCursor(cursorM, scriptName)

-- ---------------------------------------------------------------------------
-- Keybinds
-- ---------------------------------------------------------------------------
local KEYMODE_HOLD, KEYMODE_TOGGLE = 0, 1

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

local bindOrder = {}
for name in pairs(Keybinds) do bindOrder[#bindOrder + 1] = name end
table.sort(bindOrder, function(a, b) return #Keybinds[a].Keys > #Keybinds[b].Keys end)

local BIND_DEBOUNCE = 0.1
local lastFired = {}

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
    -- Escape closes the top menu instead of opening the game's pause screen.
    if windowM.escapeKey(msg, wparam, lparam) then return end

    -- WM_KEYDOWN / WM_SYSKEYDOWN only: KEYUP would bind on release and CHAR
    -- gives a character, not a key.
    if msg == 256 or msg == 260 then
        -- Do not steal keys destined for chat or a dialog, even mid-rebind:
        -- the capture consumes the message, so binding while a text field has
        -- focus would swallow the user's typing.
        if not checkChatDialogScoreboardConsolePause(true, true, false, true, false) then
            return
        end
        if settingsM.isCapturing() and settingsM.captureKey(wparam) then
            consumeWindowMessage(true, false)
        end
    end
end

local function pollKeybinds()
    -- A rebind in progress must not also fire the bind it is rebinding.
    if settingsM.isCapturing() then return end
    if not owns('keybind.map') then return end

    --[[
        Hold-mode release, checked BEFORE the chat guard on purpose.

        If this sat behind the guard, opening chat while the key was held would
        strand the map open: the release would arrive during a guarded frame and
        be dropped. Closing is never the unsafe direction, so it is unguarded.
        autobind placed its equivalent outside the guard for the same reason.
    ]]
    local mapBind = Keybinds.FastMap
    if FastMap.KeyMode[0] == KEYMODE_HOLD and mapBind and #mapBind.Keys > 0 then
        if wasKeyReleased(mapBind.Keys[#mapBind.Keys]) then
            menu.FastMap.open[0] = false
        end
    end

    --[[
        ALL FIVE guards, unlike the overlays above.

        A bind is a keypress, and every one of these states means the keypress
        belongs to something else: typing in chat, answering a dialog, the
        scoreboard, the SAMPFUNCS console, the pause menu. Without this,
        pressing M while writing a message opens the map and eats the M.

        This is the same predicate autobind's keybind loop used
        (keybinds.lua:295) - the overlays get the lenient set, the binds get
        the strict one, and the difference is deliberate.
    ]]
    if not checkChatDialogScoreboardConsolePause(true, true, true, true, true) then
        return
    end
    local now = os.clock()
    for _, name in ipairs(bindOrder) do
        local bind = Keybinds[name]
        if bind.Toggle[0] and #bind.Keys > 0 and #bind.Types > 0 and keycheck(bind) then
            if not lastFired[name] or (now - lastFired[name]) >= BIND_DEBOUNCE then
                local fn = keyFunctions[name]
                if fn then
                    local ok, err = pcall(fn)
                    if not ok then
                        print(("[%s] bind %s error: %s"):format(shortName:upper(), name, tostring(err)))
                    end
                end
                lastFired[name] = now
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- World-space route layer
-- ---------------------------------------------------------------------------
function onD3DPresent()
    if terminating then return end
    if not owns('gps.route') then return end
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
    while not isSampAvailable() do wait(100) end

    if claimsM then claimsM.refresh() end

    -- Open the gate for whatever is already on disk, then fetch the rest. Run
    -- here rather than at load: downloadUrlToFile wants the game up, and the
    -- progress lines are only useful once there is somewhere to print them.
    downloadAssets(checkAssets())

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
    local fmVerbs, fmOrder = {}, {"settings", "open", "close", "mini", "hd"}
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
    fmVerbs["hd"] = {desc = "toggle the high-resolution map texture", run = function()
        toggleSetting(FastMap.UseHD, "HD map texture")
        if FastMap.UseHD[0] then texturesM.want("mapHD") end
    end}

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
        dispatch(fmVerbs, fmOrder, cmd, params, fmFallback)
    end

    sampRegisterChatCommand("fgps",     function(p) gpsCommand("fgps", p) end)
    sampRegisterChatCommand("route",   function(p) gpsCommand("route", p) end)
    sampRegisterChatCommand("fastmap", function(p) fastmapCommand("fastmap", p) end)
    sampRegisterChatCommand("fm",      function(p) fastmapCommand("fm", p) end)

    print(("[%s] ready - /fgps and /fastmap (both take `help`)"):format(shortName:upper()))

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
            print(("[%s] could not read the radar trace: %s")
                :format(shortName:upper(), tostring(err)))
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

    local radarHidden = false
    while true do
        wait(0)

        pollKeybinds()

        if owns('map.render') then
            -- The full map replaces the game radar rather than covering it:
            -- displayRadar(false) stops CHud::DrawRadar. Only touched on an
            -- edge, so nothing else fighting for the radar gets stomped every
            -- tick.
            -- The minimap is what REPLACES the game radar, so it drives this;
            -- the full map covers the screen anyway. Either one showing means
            -- the radar stays off.
            local wantHidden = FastMap.MiniMapEnable[0]
                or (FastMap.Enable[0] and menu.FastMap.open[0])
            if wantHidden ~= radarHidden then
                displayRadar(not wantHidden)
                radarHidden = wantHidden
            end
        elseif radarHidden then
            displayRadar(true)   -- handing over: give the radar back
            radarHidden = false
        end

        texturesM.pump()

        if owns('gps.route') then
            local ok, err = pcall(gpsM.tick)
            if not ok then
                debugMessage(("gps tick error: %s"):format(tostring(err)), true, false)
            end
        end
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
        -- the radar is game state, not ours: never leave it hidden
        pcall(function() displayRadar(true) end)
        pcall(function() cfg:save() end)
        if claimsM then pcall(claimsM.shutdown) end
    end
end

function onScriptLoad() if claimsM then claimsM.refresh() end end
