--[[
    fastmap.settings - the Full Map, Mini Map and GPS settings tabs.

    Carried over from autobind's ui/menus.lua renderFastMapSettings /
    renderGpsSettings with the same controls and tooltips. The map half is two
    renderers now, one per map, since the two share no settings.

    Like driving.settings, this does not pull in autobind/ui/{style,widgets};
    the small shared akacross.ui module supplies the colour editor.

    FastMap and Gps are read as globals at call time, as they were under
    autobind; the entry owns them.
]]

local M = { _VERSION = '0.3.2', _COMPAT = '0.3.1' }  -- 0.3.2: Match Refresh Rate (both map tabs); 0.3.1: the keybind re-exports went to the entry's bind set

local ffi = require('ffi')
local imgui = require('akacross.mimgui')
local scaleM = require('akacross.scale')
local imgui_funcs = require('akacross.imgui_funcs')
local style = require('akacross.style')
local ifaceM = require('akacross.interface')  -- the Interface tab, shared with driving
local uiM = require('akacross.ui')
local fontsM = require('akacross.fonts')

local new = imgui.new

-- Allocated once, not per frame.
local fastmapBorderClr  = new.float[4](0, 0, 0, 0)
local minimapBorderClr  = new.float[4](0, 0, 0, 0)
local gpsRouteClr       = new.float[4](0, 0, 0, 0)
local gpsOutlineClr     = new.float[4](0, 0, 0, 0)

-- Set by the entry: a size/zoom change has to re-derive the window rects.
local onSizeChanged = function() end
function M.setSizeCallback(fn) onSizeChanged = fn or function() end end

-- Raised when something needs the font atlas re-baked. D3D work, so the entry
-- defers it to the render thread rather than doing it inside a slider.
local onScaleChanged = function() end
function M.setScaleCallback(fn) onScaleChanged = fn or function() end end

-- Lazy, exactly as autobind's menus.lua did it: this module loads before
-- fastmap.gps finishes wiring itself up, and the settings tab is not drawn
-- until long after everything is loaded.
local gpsM
local function gps()
    gpsM = gpsM or require('fastmap.gps')
    return gpsM
end

-- ---------------------------------------------------------------------------
-- Keybinds
-- ---------------------------------------------------------------------------
-- The editor and its capture are the entry's bind set (akacross.hotkeys) now;
-- only the map key's mode, drawn under its rows, lives here.

--- The map key's hold-vs-toggle mode. Lives here so the entry stays free of
--- imgui calls; the entry passes its FastMap config table in.
function M.renderMapKeyMode(cfg)
    imgui.PushItemWidth(scaleM.f(200))
    imgui.ComboStr("##MapKeyMode", cfg.KeyMode, "Hold to view\0Toggle open/closed\0\0")
    imgui.PopItemWidth()
    imgui_funcs.CustomTooltip(
        "Hold: the map is open while the key is held and closes when you let go.\nToggle: press once to open, press again to close.")
    imgui.SameLine()
    imgui.Text("Map key mode")
end

--- Applies a zoom change to the live map as well as the setting, so the slider
--- moves the map under you instead of only taking effect on the next open.
--- Marker sizes are derived as IconSizes x zoom x per-map scale, so changing
--- the zoom has to re-derive them as well as move the map.
local function applyZoom(mapName, value)
    local d = customMapData and customMapData[mapName]
    if d then
        d.zoom[0], d.targetZoom[0] = value, value
        onSizeChanged()
    end
end

--- The per-marker-type size sliders for ONE map. Both maps carry their own set
--- (FastMap.IconSizes / FastMap.MiniMapIconSizes), so this is called twice with
--- different tables and different widget ids.
---
--- Collapsed by default: six sliders is more than either section wants open
--- while you are adjusting the two knobs above them that people actually reach
--- for (icon scale and zoom).
local function markerSizes(id, sizes)
    if not sizes then return end   -- config predates the split
    if not imgui.CollapsingHeader(("Marker sizes##%sIconSizes"):format(id)) then return end
    imgui.Indent()
    for _, k in ipairs(ICON_SIZE_KEYS) do
        local cfg = sizes[k]
        if cfg then
            style.labelled(k == "MainPlayer" and "You" or k)
            if imgui.SliderFloat(("##%sIconSize%s"):format(id, k), cfg, 0.5, 10.0, "%.2f") then
                onSizeChanged()   -- marker sizes are DERIVED; nothing recomputes them
            end
            style.endLabelled()
        end
    end
    imgui.TextDisabled("Size per marker type on this map only.")
    imgui.Unindent()
end

--[[
    The mini map's zoom presets, which replace its old "Start zoom".

    Its scale is the radar's now: the radius is the radar range, 180 on foot and
    out to 350 with speed or altitude, and each preset multiplies that - 1.0 is
    the game's own radar. The zoom key (Keybinds tab) and /fastmap zoom step
    through the three in order. Values apply live; Save, or quitting, keeps
    them, the same as every other slider here.
]]
local ZOOM_PRESET_MIN, ZOOM_PRESET_MAX = 0.25, 4.0

local function miniMapZoomPresets()
    local presets, active = FastMap.MiniMapZoomPresets, FastMap.MiniMapZoomPreset
    if not (presets and active) then return end
    for i = 0, 2 do
        local isActive = active[0] == i
        style.labelled(("%sZoom %d"):format(isActive and "> " or "", i + 1))
        -- presets + i is a float* into the array: the slider edits the config
        -- cell in place, so there is nothing to copy back.
        imgui.SliderFloat(("##MiniMapZoomPreset%d"):format(i), presets + i,
            ZOOM_PRESET_MIN, ZOOM_PRESET_MAX, "%.2fx range")
        style.endLabelled()
        imgui_funcs.CustomTooltip(i == 1
            and "Multiplier on the radar range. 1.00x is the game's own radar.\nHigher shows more of the map, lower zooms in."
            or "Multiplier on the radar range. Higher shows more of the map, lower zooms in.")
        if not isActive then
            imgui.SameLine()
            if imgui.SmallButton(("Use##MiniMapZoomUse%d"):format(i)) then active[0] = i end
        end
    end
    imgui.TextDisabled("The zoom key steps through these; the mini map eases between them.")
end

--[[
    One tab per map.

    These were one "Fast Map" tab holding both sections, which was fine while
    the maps shared most of their settings. They now share nothing - every knob
    below exists twice, once per map - so a single tab was just two independent
    forms stacked in one scroll, where the minimap's half was permanently below
    the fold and the two "Icon scale" / "Border thickness" / "Icon padding" rows
    read as duplicates rather than as different maps.
]]
-- One switch for both maps, offered on both tabs: the mini map's redraw
-- rate (60) and the full map's while it sits open (30) follow the monitor.
local function matchRefreshToggle(id)
    style.toggle('Match Refresh Rate', id, FastMap.MatchRefresh, 1)
    imgui_funcs.CustomTooltip("Redraw the mini map, and the full map while it sits open, at your monitor's refresh rate\n"
        .. "instead of 60 and 30 times a second. Smoother on a 120 or 144 Hz screen, for a little frame time\n"
        .. "(about 0.15 ms a frame at 144 Hz for the mini map). No difference on a 60 Hz screen.\nThe same switch as on the other map tab.")
end

local function renderFullMapSettings()
    style.section("Full Map")
    style.toggle('Enable', 'FastMap', FastMap.Enable, 1)
    imgui_funcs.CustomTooltip("The full-screen map: zoom, drag and click-to-waypoint. Opened with the map key.")
    style.toggle('Auto Waypoint', 'FastMapAutoWaypoint', FastMap.AutoWaypoint, 2)
    imgui_funcs.CustomTooltip("Restore your last placed waypoint automatically when you load into the server.")
    style.toggle('Icons On Edge', 'FastMapEdgeIcons', FastMap.IconsOnEdge, 3)
    imgui_funcs.CustomTooltip("Pin markers that fall outside the view to the edge instead of letting them disappear.")
    style.toggle('Circle', 'FastMapCircle', FastMap.Circle, 4)
    imgui_funcs.CustomTooltip("Round the map all the way: the frame becomes the largest circle that fits, centred, with the leftover margin down the long side. Overrides Rounding.")
    matchRefreshToggle('FastMapMatchRefresh')

    style.labelled("Icon scale")
    if imgui.SliderFloat("##FastMapIconScale", FastMap.IconScale, 0.25, 6.0, "%.2fx") then
        onSizeChanged()   -- marker sizes are DERIVED; nothing else recomputes them
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Overall marker size on the full map. The mini map has its own, in its own tab.")

    style.labelled("Start zoom")
    -- up to the wheel's own limit, read rather than repeated so the two cannot drift
    local fullMap = customMapData and customMapData.FastMap
    local maxZoom = fullMap and fullMap.maxZoom[0] or 4.0
    if imgui.SliderFloat("##FastMapZoom", FastMap.Zoom, 0.55, maxZoom, "%.2fx") then
        applyZoom("FastMap", FastMap.Zoom[0])
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Zoom the full map opens at. The wheel still moves it freely afterwards.")

    style.labelled("Edge gap")
    if imgui.SliderFloat("##FastMapEdgePadding", FastMap.EdgePadding, 0, 200, "%.0f px") then
        onSizeChanged()   -- the sizer keeps the map centred; see fastmap.lua
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Gap between the full map and the screen edges. Never less than half the border,\nso the frame stays on screen. The map is always centred.")

    style.labelled("Border thickness")
    if imgui.SliderFloat("##FastMapBorderSize", FastMap.BorderSize, 0.0, 30.0, "%.0f px") then
        onSizeChanged()   -- the edge gap is never less than half the frame
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Thickness of the window frame only. It no longer changes icon size.")

    style.labelled("Rounding")
    imgui.SliderFloat("##FastMapRounding", FastMap.Rounding, 0.0, 48.0, "%.0f px")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Corner radius of the full map. 0 is a square frame; Circle overrides it entirely.")

    style.labelled("Icon padding")
    imgui.SliderFloat("##FastMapIconPadding", FastMap.IconPadding, 0.0, 30.0, "%.0f px")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Extra pixels added to each map icon.\nThis used to be the same number as the border thickness, so thickening the frame grew every icon with it.")

    uiM.editColor('##FastMap Border Color Editor', fastmapBorderClr, FastMap.BorderColor, "Border colour", true)

    markerSizes("FastMap", FastMap.IconSizes)
end

local function renderMiniMapSettings()
    style.section("Mini Map")
    style.toggle('Enable', 'MiniMapEnable', FastMap.MiniMapEnable, 1)
    imgui_funcs.CustomTooltip("The corner map that replaces the game radar. Independent of the full map.")
    style.toggle('Fixed North', 'FastMapFixedNorth', FastMap.FixedNorth, 2)
    imgui_funcs.CustomTooltip("Keep north up instead of rotating the map with your camera.")
    style.toggle('Icons On Edge', 'MiniMapEdgeIcons', FastMap.MiniMapIconsOnEdge, 3)
    imgui_funcs.CustomTooltip("Pin off-view markers to the edge of the mini map.")
    style.toggle('Circle', 'MiniMapCircle', FastMap.MiniMapCircle, 4)
    imgui_funcs.CustomTooltip("Round the mini map all the way: the largest circle that fits, which at the default square size is the whole widget. Overrides Rounding.")
    matchRefreshToggle('MiniMapMatchRefresh')

    style.labelled("Icon scale")
    if imgui.SliderFloat("##MiniMapIconScale", FastMap.MiniMapIconScale, 0.25, 6.0, "%.2fx") then
        onSizeChanged()
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Overall marker size on the mini map. The full map has its own, in its own tab.")

    miniMapZoomPresets()

    style.labelled("Size")
    if imgui.SliderFloat2("##MiniMapSize", FastMap.MiniMapSize, 100, 1000, "%.0f") then
        onSizeChanged()   -- the entry's sizer owns the formula; do not duplicate it
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Mini map width and height in design pixels (scaled by your UI scale).")

    style.labelled("Scale")
    if imgui.SliderFloat("##MiniMapScale", FastMap.MiniMapScale, 0.4, 3.0, "%.2fx") then
        onSizeChanged()
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Mini map size on top of the automatic resolution scaling.\nIndependent of the UI scale in the Interface tab - that one only moves menus.")

    style.labelled("Border thickness")
    imgui.SliderFloat("##MiniMapBorderSize", FastMap.MiniMapBorderSize, 0.0, 30.0, "%.0f px")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Thickness of the window frame only.")

    style.labelled("Rounding")
    imgui.SliderFloat("##MiniMapRounding", FastMap.MiniMapRounding, 0.0, 48.0, "%.0f px")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Corner radius of the mini map. 0 is a square frame; Circle overrides it entirely.")

    style.labelled("Icon padding")
    imgui.SliderFloat("##MiniMapIconPadding", FastMap.MiniMapIconPadding, 0.0, 30.0, "%.0f px")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Extra pixels added to each mini map icon.")

    uiM.editColor('##MiniMap Border Color Editor', minimapBorderClr, FastMap.MiniMapBorderColor, "Border colour", true)

    markerSizes("MiniMap", FastMap.MiniMapIconSizes)
end

--[[
    The Compass and Style tabs (0.3.0): how the maps look.

    Two tabs of their own rather than more rows in each map's tab, which are
    sized not to scroll. One switch at the top of both picks the map they edit
    - every value exists twice, once per map, like every other setting the two
    maps share - and it is the same switch in both tabs, so moving between them
    keeps the map you were on. Values live in the entry's Style table and are
    saved with the rest (style.json).
]]
local styleMap = new.int(0)   -- 0 the full map, 1 the mini map
local styleClrBufs = {}       -- colour-editor scratch, one per swatch

local function clrBuf(key)
    local buf = styleClrBufs[key]
    if not buf then
        buf = new.float[4](0, 0, 0, 0)
        styleClrBufs[key] = buf
    end
    return buf
end

-- Set by the entry: a fresh map style, the defaults the Reset buttons copy.
local newMapStyle = nil
function M.setStyleDefaults(fn) newMapStyle = fn end

-- Every value of `src` copied into `dst` IN PLACE: the config and the renderer
-- hold these cdata, so swapping in new ones would cut both of them loose.
local function copyInto(dst, src)
    for k, v in pairs(src) do
        local d = dst[k]
        if type(v) == 'table' and type(d) == 'table' then
            copyInto(d, v)
        elseif type(v) == 'cdata' and d ~= nil then
            ffi.copy(d, v, ffi.sizeof(v))
        end
    end
end

local function styleSwitch()
    imgui.RadioButtonIntPtr("Full Map##StyleMapFull", styleMap, 0)
    imgui.SameLine()
    imgui.RadioButtonIntPtr("Mini Map##StyleMapMini", styleMap, 1)
    imgui_funcs.CustomTooltip("Which map this tab edits. Each has its own look.")
    local name = styleMap[0] == 0 and 'FastMap' or 'MiniMap'
    return name, Style[name]
end

local function slider(label, id, cdata, lo, hi, fmt, tip)
    style.labelled(label)
    local changed = imgui.SliderFloat(id, cdata, lo, hi, fmt)
    style.endLabelled()
    if tip then imgui_funcs.CustomTooltip(tip) end
    return changed
end

local function renderCompassSettings()
    local name, look = styleSwitch()
    local c = look.Compass

    style.section("Compass")
    style.toggle('Show', 'CompassShow' .. name, c.Show, 1)
    imgui_funcs.CustomTooltip("The N, E, S and W markers pinned to the edge of this map.")
    style.toggle('North Only', 'CompassNorth' .. name, c.NorthOnly, 2)
    imgui_funcs.CustomTooltip("Just the N, the way the game's own radar draws it.")

    local sizes = name == 'FastMap' and FastMap.IconSizes or FastMap.MiniMapIconSizes
    if sizes and sizes.Compass then
        if slider("Size", "##CompassSize" .. name, sizes.Compass, 0.5, 10.0, "%.2f",
                "The same setting as Compass under this map's Marker sizes.") then
            onSizeChanged()   -- marker sizes are DERIVED; nothing else recomputes them
        end
    end
    slider("Letter size", "##CompassLetters" .. name, c.LetterScale, 0.5, 2.5, "%.2fx",
        "The letters against their usual size. The box grows to hold them.")
    slider("Border width", "##CompassBorder" .. name, c.BorderWidth, 0.0, 6.0, "%.1f px", "0 draws no border.")
    slider("Rounding", "##CompassRound" .. name, c.Rounding, 0.0, 0.5, "%.2f",
        "Corner radius as a share of the box: 0 is square, 0.50 round.")
    slider("From the edge", "##CompassInset" .. name, c.Inset, 0.0, 80.0, "%.0f px",
        "How far in from the edge of the map the markers sit.")
    slider("Opacity", "##CompassOpacity" .. name, c.Opacity, 0.0, 1.0, "%.2f",
        "The whole marker: box, border and letters. The colours below keep their own alpha on top.")

    uiM.editColor('##CompassBox' .. name, clrBuf('box'), c.Box, "Box", true)
    imgui.SameLine()
    uiM.editColor('##CompassLine' .. name, clrBuf('line'), c.Border, "Border", true)
    imgui.SameLine()
    uiM.editColor('##CompassLetter' .. name, clrBuf('letter'), c.Letter, "Letters", true)

    --[[
        One face for both maps: it is baked into the font atlas, and a second
        face for the second map would be a second bake for one letter. Only a
        family the font list vouches for is baked (see compassFontPath in the
        entry), so a name typed past the list says so here rather than
        silently drawing the default.
    ]]
    style.labelled("Font")
    local picked = uiM.fontCombo('##CompassFont',
        Style.CompassFont ~= '' and Style.CompassFont or 'Default')
    style.endLabelled()
    imgui_funcs.CustomTooltip("The letters' typeface, on both maps.")
    if picked and picked ~= Style.CompassFont and picked ~= 'Default' then
        Style.CompassFont = picked
        onScaleChanged()   -- baked into the atlas: re-bake on the render thread
    end
    if Style.CompassFont ~= '' then
        imgui.SameLine()
        if imgui.SmallButton("Default##CompassFontDefault") then
            Style.CompassFont = ''
            onScaleChanged()
        end
        if not fontsM.isListedFamily(Style.CompassFont) then
            imgui.TextDisabled("That font is not installed - the default face is drawn instead.")
        end
    end

    imgui.Spacing()
    if newMapStyle and imgui.Button(("Reset %s compass##CompassReset"):format(
            name == 'FastMap' and "full map" or "mini map")) then
        copyInto(c, newMapStyle().Compass)
    end
end

local function renderStyleSettings()
    local name, look = styleSwitch()
    local m = look.Markers

    style.section("Markers")
    slider("Outline width", "##MarkerOutline" .. name, m.OutlineWidth, 0.0, 3.0, "%.2fx",
        "Checkpoints, vehicles, players and your arrow, against each one's usual outline. 0 draws none.")
    uiM.editColor('##MarkerOutlineClr' .. name, clrBuf('outline'), m.Outline, "Outline", true)
    imgui.SameLine()
    uiM.editColor('##MarkerYouClr' .. name, clrBuf('you'), m.You, "You", true)
    imgui.SameLine()
    uiM.editColor('##MarkerVehicleClr' .. name, clrBuf('vehicle'), m.Vehicle, "Vehicles", true)
    imgui_funcs.CustomTooltip("Empty vehicles. Players keep the colour the server gives them.")

    style.section("Gang Zones")
    slider("Opacity", "##ZoneOpacity" .. name, look.GangZoneOpacity, 0.0, 1.0, "%.2f",
        "Times the opacity the server gave each zone. Lower lets the map show through; 0 hides them.")

    style.section("Map Image")
    slider("Brightness", "##MapBright" .. name, look.MapBrightness, 0.2, 1.0, "%.2f",
        "Darken the map picture so markers and turfs stand out. Nothing drawn on it is dimmed.")
    slider("Opacity", "##MapOpacity" .. name, look.MapOpacity, 0.1, 1.0, "%.2f",
        "See through the map picture to the game behind it. Nothing drawn on it fades.")

    imgui.Spacing()
    if newMapStyle and imgui.Button(("Reset %s style##StyleReset"):format(
            name == 'FastMap' and "full map" or "mini map")) then
        local d = newMapStyle()
        d.Compass = nil   -- its own tab, its own reset
        copyInto(look, d)
    end
end

--[[
    The GPS tab. Everything in Gps.* that a player would reasonably want to
    reach is here; the cost weights and the search limits are exposed too,
    because a server with a modded path mesh may well need them.
]]
local function renderGpsSettings()
    local g = gps()

    -- Status line first: with no road graph nothing else in this tab matters,
    -- and the reason it is missing is the single most useful thing to show.
    local err = g.failure()
    if err then
        imgui.TextColored(imgui.ImVec4(1.0, 0.45, 0.35, 1.0), "GPS disabled: " .. err)
        if imgui.Button("Retry##GpsRetry") then g.rebuild() end
        imgui.SameLine()
        imgui.TextDisabled("or /gpsdiag")
    elseif g.isBuilding() then
        imgui.TextColored(imgui.ImVec4(1.0, 0.85, 0.35, 1.0), "Building the road graph...")
    elseif g.isReady() then
        local s = g.graphStats()
        imgui.TextDisabled(string.format("Road graph: %d nodes, %d links, %d KB%s",
            s.vehNodes, s.vehLinks, s.memKB, s.fromCache and " (cached)" or ""))
    else
        imgui.TextDisabled("Road graph: not loaded")
        imgui.SameLine()
        if imgui.Button("Load now##GpsLoad") then g.start() end
    end

    imgui.Separator()
    style.section("Routing")
    imgui.Checkbox(string.format("Enable %s##GpsEnable", Gps.Enable[0] and "On" or "Off"), Gps.Enable)
    imgui_funcs.CustomTooltip(string.format(
        "Master switch. Route with /%s, or with the GPS Waypoint bind in the Keybinds tab.",
        "gps"))
    imgui.SameLine()
    imgui.Checkbox(string.format("Warm At Start %s##GpsWarm", Gps.WarmOnStart[0] and "On" or "Off"), Gps.WarmOnStart)
    imgui_funcs.CustomTooltip("Load the road graph when the script starts, so the first route is instant.\nWith this off the first request pays for the load.")
    imgui.SameLine()
    imgui.Checkbox(string.format("Cache %s##GpsCache", Gps.UseCache[0] and "On" or "Off"), Gps.UseCache)
    imgui_funcs.CustomTooltip("Keep the parsed graph in a binary file next to the config.\nTurn this off if you are actively editing path meshes.")

    imgui.Checkbox(string.format("One-Way Streets %s##GpsOneWay", Gps.RespectOneWay[0] and "On" or "Off"), Gps.RespectOneWay)
    imgui_funcs.CustomTooltip("Avoid driving the wrong way up a one-way street.\nAbout a fifth of the road segments in San Andreas are one-way somewhere.")
    imgui.SameLine()
    imgui.Checkbox(string.format("Retail Cost Model %s##GpsRawLen", Gps.UseGameLinkLengths[0] and "On" or "Off"), Gps.UseGameLinkLengths)
    imgui_funcs.CustomTooltip("Cost links with the game's own stored length byte instead of the true distance.\nReproduces CPathFind::DoPathSearch ordering exactly, but it is coarser.")
    imgui.SameLine()
    imgui.Checkbox(string.format("On-Foot Graph %s##GpsPedGraph", Gps.PedGraph[0] and "On" or "Off"), Gps.PedGraph)
    imgui_funcs.CustomTooltip("Also build the pedestrian node graph. Costs about 1.8 MB more.\nTakes effect after a rebuild.")

    imgui.Checkbox(string.format("Use Facing %s##GpsHeading", Gps.HeadingBias[0] and "On" or "Off"), Gps.HeadingBias)
    imgui_funcs.CustomTooltip("Take the way you are pointing into account, so a route does not open by telling you to turn round.\nIt is a preference, not a rule: it will still turn you round when carrying on costs more than the handicap below.")
    imgui.SameLine()
    imgui.Checkbox(string.format("Match Vehicle %s##GpsTravelMode", Gps.AutoTravelMode[0] and "On" or "Off"), Gps.AutoTravelMode)
    imgui_funcs.CustomTooltip("Route by what you are travelling in.\nA boat routes on the water instead of the roads. A bicycle or being on foot ignores one-way streets, because neither is held to the direction of traffic. Motorbikes and everything else keep normal road rules.")

    style.labelled("Highway preference")
    imgui.SliderFloat("##GpsHighway", Gps.CostHighway, 0.25, 1.0, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Below 1.00 pulls long routes onto motorways. 1.00 treats them like any other road.\nStronger costs nothing: it is applied as a penalty on ordinary roads rather than a discount on motorways, so the search keeps full strength whatever this is set to.")
    style.labelled("Only beyond")
    imgui.SliderFloat("##GpsHighwayFrom", Gps.HighwayBiasDistance, 0.0, 2000.0, "%.0f units")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How far you must still have to go before the highway preference applies, so short hops are not dragged onto a freeway and straight back off.")
    style.labelled("Water penalty")
    imgui.SliderFloat("##GpsWater", Gps.CostWater, 1.0, 40.0, "%.1fx")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How strongly to avoid boat lanes. This is a penalty, not a ban - a route that can only be made by water still resolves.")
    style.labelled("Dead-end penalty")
    imgui.SliderFloat("##GpsDeadEnd", Gps.CostDeadEnd, 1.0, 20.0, "%.1fx")
    style.endLabelled()
    style.labelled("Wrong-way penalty")
    imgui.SliderFloat("##GpsWrongWay", Gps.CostWrongWay, 1.0, 100.0, "%.0fx")
    style.endLabelled()
    style.labelled("Facing handicap")
    imgui.SliderFloat("##GpsHeadingW", Gps.HeadingWeight, 0.0, 120.0, "%.0f units")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How much a route is penalised for starting behind you, in world units. A move directly backwards costs twice this.\n20 is the game's own constant for the same decision (CPathFind::FindNodeClosestToCoorsFavourDirection).")

    --[[
        The three actions the rest of this tab is configuring. They used to sit
        at the very bottom of one thirty-one-row GPS panel, which is to say
        below the fold of a scroll: "Rebuild Graph" is the fix for the failure
        the status line at the top of this same tab reports, and it could not be
        seen at the same time as the message telling you to use it.
    ]]
    imgui.Separator()
    if imgui.Button("Clear Route##GpsClearBtn") then g.clear() end
    imgui.SameLine()
    if imgui.Button("Route To Waypoint##GpsWpBtn") then
        local ok, werr = g.routeToWaypoint()
        if not ok then formattedAddChatMessage("GPS: " .. tostring(werr)) end
    end
    imgui.SameLine()
    if imgui.Button("Rebuild Graph##GpsRebuildBtn") then g.rebuild() end
    imgui_funcs.CustomTooltip("Drop the cached graph and reparse the path nodes. Do this after swapping a path mesh.")
end

--[[
    Following the route, and noticing you have left it or arrived (0.2.0).

    Split out of renderGpsSettings, which carried Routing, Recalculation and
    Route Line in one tab - thirty-one control rows behind a scrollbar, when the
    whole point of the tab bar above it is that no panel has to scroll. These
    four sliders and three switches are one job: they decide when the route is
    recomputed and when the trip is over. Nothing here changes how a route is
    CHOSEN (that is Routing) or how it is DRAWN (that is Route Line).
]]
local function renderGpsTracking()
    --[[
        Snapping came over from the Routing tab with the split. It belongs
        beside "Track every" rather than beside the cost model: all four are the
        same question asked at different moments - which piece of road is this
        point on? Routing decides what a road COSTS; nothing here does.
    ]]
    style.section("Snapping")
    style.labelled("Destination choices")
    imgui.SliderInt("##GpsCands", Gps.SnapCandidates, 1, 12, "%d")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How many nearby roads the destination may be matched to.\nA divided road is two separate chains about 19 units apart, so picking only the nearest is a coin toss between carriageways - and the wrong one means driving past and looping back. 1 restores that behaviour.")
    style.labelled("Snap radius")
    imgui.SliderFloat("##GpsSnap", Gps.SnapRadius, 20.0, 500.0, "%.0f units")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How far from a road you or your destination may be before the request is refused.")
    style.labelled("Same-level within")
    imgui.SliderFloat("##GpsSnapZ", Gps.SnapZTolerance, 2.0, 40.0, "%.0f units")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How much height difference still counts as the same road.\nRoads stack: the elevated freeway past Idlewood sits ~14 units over the street. Without this the route would start on whichever deck happened to be nearest, ramp or no ramp.\nRaise it if you route from rooftops or multi-storey car parks.")

    style.section("Recalculation")
    style.labelled("Off-route at")
    imgui.SliderFloat("##GpsCorridor", Gps.CorridorWidth, 5.0, 120.0, "%.0f units")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How far off the drawn line you have to be to count as having left the route.")
    style.labelled("Settle for")
    imgui.SliderFloat("##GpsDebounce", Gps.RecalcDebounce, 0.5, 15.0, "%.1f s")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How long you must stay off the route before it recalculates, and the shortest gap between two recalculations.\nThis is what stops a lane change or a bridge underpass from thrashing the search.")
    style.labelled("Arrived within")
    imgui.SliderFloat("##GpsArrival", Gps.ArrivalRadius, 5.0, 100.0, "%.0f units")
    style.endLabelled()
    style.labelled("Track every")
    imgui.SliderInt("##GpsResnap", Gps.ResnapFrames, 1, 60, "%d frames")
    style.endLabelled()
    imgui.Checkbox(string.format("Announce Arrival %s##GpsNotify", Gps.NotifyArrival[0] and "On" or "Off"), Gps.NotifyArrival)
    imgui.SameLine()
    imgui.Checkbox(string.format("Clear On Arrival %s##GpsClearArr", Gps.ClearOnArrival[0] and "On" or "Off"), Gps.ClearOnArrival)
    imgui.SameLine()
    imgui.Checkbox(string.format("Drop Waypoint %s##GpsClearWp", Gps.ClearWaypointOnArrival[0] and "On" or "Off"), Gps.ClearWaypointOnArrival)
    imgui_funcs.CustomTooltip("Remove the map waypoint when you arrive, if the route came from one.\nOtherwise a stale marker sits on the map after you have already got there.")
end

--[[
    How the route is PAINTED: which surfaces it draws on, the line itself, and
    what is thrown away to keep it cheap. Also split out of renderGpsSettings -
    see renderGpsTracking above.
]]
local function renderGpsRouteLine()
    style.section("Route Line")
    imgui.Checkbox(string.format("Mini Map %s##GpsDrawMini", Gps.DrawMiniMap[0] and "On" or "Off"), Gps.DrawMiniMap)
    imgui.SameLine()
    imgui.Checkbox(string.format("Fast Map %s##GpsDrawFast", Gps.DrawFastMap[0] and "On" or "Off"), Gps.DrawFastMap)
    imgui_funcs.CustomTooltip("The route draws on autobind's own map windows. Both need Fast Map itself to be on.")
    imgui.SameLine()
    imgui.Checkbox(string.format("3D Route %s##GpsDraw3D", Gps.Draw3D[0] and "On" or "Off"), Gps.Draw3D)
    imgui_funcs.CustomTooltip(string.format("Paint the next few segments on the road in front of you (/%s).", "gps3d"))

    imgui.Checkbox(string.format("Destination Marker %s##GpsDestMark", Gps.DrawDestMarker[0] and "On" or "Off"), Gps.DrawDestMarker)
    imgui.SameLine()
    imgui.Checkbox(string.format("Lane Offset %s##GpsLaneOffset", Gps.LaneOffset[0] and "On" or "Off"), Gps.LaneOffset)
    imgui_funcs.CustomTooltip("Shift the line onto the correct side of the road, using the lane counts the game stores per road segment.")
    imgui.SameLine()
    imgui.Checkbox(string.format("Trail %s##GpsDim", Gps.DimTravelled[0] and "On" or "Off"), Gps.DimTravelled)
    imgui_funcs.CustomTooltip("Leave a faint line along the part you have already driven.\nThe live route is always cut off at the car either way.")

    style.labelled("Mini map line")
    imgui.SliderFloat("##GpsMiniThick", Gps.MiniMapThickness, 0.5, 8.0, "%.1f px")
    style.endLabelled()
    style.labelled("Fast map line")
    imgui.SliderFloat("##GpsFastThick", Gps.FastMapThickness, 0.5, 8.0, "%.1f px")
    style.endLabelled()
    style.labelled("Outline")
    imgui.SliderFloat("##GpsOutline", Gps.OutlineWidth, 0.0, 5.0, "%.1f px")
    style.endLabelled()
    imgui_funcs.CustomTooltip("0 turns the outline pass off entirely.")
    style.labelled("Simplify below")
    imgui.SliderFloat("##GpsPrune", Gps.PruneAngleDeg, 0.0, 30.0, "%.0f deg")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Drop route points whose turn is gentler than this. 0 keeps every node.")
    style.labelled("Keep height within")
    imgui.SliderFloat("##GpsPruneZ", Gps.PruneZTolerance, 0.0, 6.0, "%.1f units")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Keep a route point when dropping it would move the line vertically off the real road.\nA ramp is straight in plan view, so the angle test alone deletes all of it and leaves one chord through the embankment - which is what makes a route out of the aqueduct look like it goes up a wall.\n0 disables the height test.")
    style.labelled("3D segments")
    imgui.SliderInt("##Gps3DSegs", Gps.Draw3DSegments, 2, 60, "%d")
    style.endLabelled()
    style.labelled("3D reach")
    imgui.SliderFloat("##Gps3DDist", Gps.Draw3DMaxDist, 50.0, 600.0, "%.0f units")
    style.endLabelled()

    uiM.editColor('##Gps Route Color Editor', gpsRouteClr, Gps.RouteColor, "Route", true)
    imgui.SameLine()
    uiM.editColor('##Gps Outline Color Editor', gpsOutlineClr, Gps.RouteOutlineColor, "Outline", true)
    imgui.ComboStr("##GpsUnits", Gps.Units, "Metric\0Imperial\0\0")
    imgui_funcs.CustomTooltip("Display units for distance. Everything internal stays in world units.")
end

--[[
    The Interface tab. Body is akacross.interface, shared with driving so the
    two mods cannot drift apart again; everything here is the fastmap-specific
    data it renders.

    The mini map slider is deliberately the same cdata the Mini Map tab edits -
    two views of one setting, not two settings. This tab reports the factors, so
    it needs the control that moves them; reporting a number you could not
    change from where you were reading it was the confusing half.

    `extras` carries the HD map texture toggle: one texture backs both maps, so
    it is a whole-mod setting rather than either map's.
]]
function M.renderInterface(extras)
    ifaceM.render{
        uiScale = Settings.uiScale,
        onApply = onScaleChanged,
        scaleTooltip =
            "Size of this mod's windows, on top of the automatic resolution scaling.\n" ..
            "1.00 is auto only - already larger than design size on a display above 1080p.\n" ..
            "The mini map has its own scale below and does not follow this.",
        overlays = {
            {
                label = "Mini map scale", id = "MiniScale", cdata = FastMap.MiniMapScale,
                min = 0.4, max = 3.0,
                -- Geometry only: the mini map draws no baked font of its own, so
                -- there is nothing to re-bake at drag-end.
                onChange = function() onSizeChanged() end,
                tooltip = "Size of the mini map only. Independent of the UI scale above, because a readable menu and a readable map are rarely the same size.",
            },
        },
        factors = {
            {label = "Menus",    value = function() return scaleM.get() end},
            {label = "Mini map", value = function() return FastMap.MiniMapScale[0] * scaleM.auto() end},
        },
        notes = {
            "The UI scale moves this mod's windows only. The mini map follows",
            "the display size and its own scale.",
        },
        extras = extras,
    }
end

--- Re-read the pending UI scale from the config, after a reset rewrote it.
function M.resync()
    ifaceM.resync(Settings.uiScale)
end

M.renderFullMapSettings = renderFullMapSettings
M.renderMiniMapSettings = renderMiniMapSettings
M.renderCompassSettings = renderCompassSettings
M.renderStyleSettings = renderStyleSettings
M.renderGpsSettings = renderGpsSettings
M.renderGpsTracking = renderGpsTracking
M.renderGpsRouteLine = renderGpsRouteLine

return M
