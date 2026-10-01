--[[
    akacross.mimgui.compat72 - make code written for mimgui 1.7.1 / ImGui 1.72
    run on the 1.92.8 build.

    WHY THIS IS A SEPARATE FILE
    ---------------------------
    The version directories are bundles: imgui.lua and cdefs.lua are generated
    from the release asset and must stay replaceable wholesale when the bundle
    is updated. Everything we add on top lives here, so an upgrade is a
    directory swap and this file is the only thing to re-check.

    WHAT ACTUALLY DIFFERS
    ---------------------
    Most of it is naming, not behaviour. cimgui changed how it disambiguates
    C++ overloads: 1.72 glued the suffix on (`PushIDStr`), 1.92.8 separates it
    (`PushID_Str`). And the `_nonUDT2` variants are gone, because the newer
    binding returns those small structs by value already - which is what the
    `_nonUDT2` ones were for.

    Those names are aliases. Draw-list stroke signatures also changed: this
    module restores the 1.72 argument order explicitly, including nil corner
    flags and arbitrary stroke widths. The bundle's numeric heuristics cannot
    distinguish corner masks from thickness. Other adapters (PushFont, Combo,
    BeginChild and enum remaps) remain in the bundle.

    Applied by akacross.mimgui.loader, after the bundle loads and only for
    1.92.8. Every alias is skipped if the bundle already defines that name, so
    a future bundle that restores one wins over this file.
]]

local M = { _VERSION = '0.3.0' }

-- 1.72 name -> 1.92.8 name. Pure renames: same arguments, same returns.
local OVERLOADS = {
    BeginChildID                         = 'BeginChild_ID',
    CollapsingHeaderBoolPtr              = 'CollapsingHeader_BoolPtr',
    ComboFnPtr                           = 'Combo_FnStrPtr',
    ComboStr                             = 'Combo_Str',
    GetIDPtr                             = 'GetID_Ptr',
    GetIDRange                           = 'GetID_StrStr',
    GetIDStr                             = 'GetID_Str',
    IsRectVisibleVec2                    = 'IsRectVisible_Vec2',
    ListBoxFnPtr                         = 'ListBox_FnStrPtr',
    ListBoxStr_arr                       = 'ListBox_Str_arr',
    MenuItemBool                         = 'MenuItem_Bool',
    MenuItemBoolPtr                      = 'MenuItem_BoolPtr',
    PlotHistogramFloatPtr                = 'PlotHistogram_FloatPtr',
    PlotHistogramFnPtr                   = 'PlotHistogram_FnFloatPtr',
    PlotLinesFnPtr                       = 'PlotLines_FnFloatPtr',
    PushIDInt                            = 'PushID_Int',
    PushIDPtr                            = 'PushID_Ptr',
    PushIDRange                          = 'PushID_StrStr',
    PushIDStr                            = 'PushID_Str',
    RadioButtonBool                      = 'RadioButton_Bool',
    RadioButtonIntPtr                    = 'RadioButton_IntPtr',
    SelectableBoolPtr                    = 'Selectable_BoolPtr',
    SetWindowCollapsedBool               = 'SetWindowCollapsed_Bool',
    SetWindowCollapsedStr                = 'SetWindowCollapsed_Str',
    SetWindowFocusStr                    = 'SetWindowFocus_Str',
    SetWindowPosStr                      = 'SetWindowPos_Str',
    SetWindowPosVec2                     = 'SetWindowPos_Vec2',
    SetWindowSizeStr                     = 'SetWindowSize_Str',
    SetWindowSizeVec2                    = 'SetWindowSize_Vec2',
    TreeNodeExPtr                        = 'TreeNodeEx_Ptr',
    TreeNodeExStr                        = 'TreeNodeEx_Str',
    TreeNodeExStrStr                     = 'TreeNodeEx_StrStr',
    TreeNodeExVPtr                       = 'TreeNodeExV_Ptr',
    TreeNodeExVStr                       = 'TreeNodeExV_Str',
    TreeNodePtr                          = 'TreeNode_Ptr',
    TreeNodeStr                          = 'TreeNode_Str',
    TreeNodeStrStr                       = 'TreeNode_StrStr',
    TreeNodeVPtr                         = 'TreeNodeV_Ptr',
    TreeNodeVStr                         = 'TreeNodeV_Str',
    TreePushPtr                          = 'TreePush_Ptr',
    TreePushStr                          = 'TreePush_Str',
    ValueBool                            = 'Value_Bool',
    ValueFloat                           = 'Value_Float',
    ValueInt                             = 'Value_Int',
    ValueUint                            = 'Value_Uint',
}

-- `Foo_nonUDT2` returned the struct through an out-parameter. The newer
-- binding returns it by value, so the plain name already behaves the way the
-- old `_nonUDT2` one did and the alias is exact.
local NON_UDT = {
    CalcTextSize_nonUDT2                       = 'CalcTextSize',
    ColorConvertU32ToFloat4_nonUDT2            = 'ColorConvertU32ToFloat4',
    GetContentRegionAvail_nonUDT2              = 'GetContentRegionAvail',
    GetContentRegionMax_nonUDT2                = 'GetContentRegionMax',
    GetCursorPos_nonUDT2                       = 'GetCursorPos',
    GetCursorScreenPos_nonUDT2                 = 'GetCursorScreenPos',
    GetCursorStartPos_nonUDT2                  = 'GetCursorStartPos',
    GetFontTexUvWhitePixel_nonUDT2             = 'GetFontTexUvWhitePixel',
    GetItemRectMax_nonUDT2                     = 'GetItemRectMax',
    GetItemRectMin_nonUDT2                     = 'GetItemRectMin',
    GetItemRectSize_nonUDT2                    = 'GetItemRectSize',
    GetMouseDragDelta_nonUDT2                  = 'GetMouseDragDelta',
    GetMousePosOnOpeningCurrentPopup_nonUDT2   = 'GetMousePosOnOpeningCurrentPopup',
    GetMousePos_nonUDT2                        = 'GetMousePos',
    GetWindowContentRegionMax_nonUDT2          = 'GetWindowContentRegionMax',
    GetWindowContentRegionMin_nonUDT2          = 'GetWindowContentRegionMin',
    GetWindowPos_nonUDT2                       = 'GetWindowPos',
    GetWindowSize_nonUDT2                      = 'GetWindowSize',
}


-- Methods live on the FFI metatype, not on the published M.* name surface.
-- Bypass the bundle's ambiguous argument guessing and call the new C ABI.
-- This package exposes the 1.72 stroke contract; callers wanting the new ABI
-- can use lib.ImDrawList_* directly. No work or allocation is added per frame
-- beyond the argument conversion itself.
local function strokeMethods(imgui)
    if imgui.lib == nil or imgui.ImDrawList == nil then return end
    local ok, methods = pcall(function() return imgui.ImDrawList.__index end)
    if not ok or type(methods) ~= 'table' or methods._akacrossStroke72 then return end
    local hasRect, rect = pcall(function() return imgui.lib.ImDrawList_AddRect end)
    local hasLine, line = pcall(function() return imgui.lib.ImDrawList_AddPolyline end)
    local hasStroke, stroke = pcall(function() return imgui.lib.ImDrawList_PathStroke end)
    if not (hasRect and rect and hasLine and line and hasStroke and stroke) then return end
    local closedFlag = imgui.DrawFlags.Closed
    local noCorners = imgui.DrawCornerFlags.None
    local function corners(flags)
        if flags == nil then return 0 end -- new ABI default: all corners
        if flags == 0 then return noCorners end -- old explicit zero: none
        if flags < 16 then return flags * 16 end -- old numeric corner masks
        return flags -- version-remapped DrawCornerFlags.* values
    end
    function methods:AddRect(a, b, col, rounding, roundingCorners, thickness)
        return rect(self, a, b, col, rounding or 0, thickness or 1, corners(roundingCorners))
    end
    function methods:AddPolyline(points, count, col, closed, thickness)
        return line(self, points, count, col, thickness, closed and closed ~= 0 and closedFlag or 0)
    end
    function methods:PathStroke(col, closed, thickness)
        return stroke(self, col, thickness or 1, closed and closed ~= 0 and closedFlag or 0)
    end
    methods._akacrossStroke72 = true
end

-- The bundle probes tex[0] in pcall even for ordinary void*/uint64 handles.
-- On Image that throws twice per visible skin, every frame. Recognize the
-- supported reference shapes by type, and use one scratch value for raw IDs.
-- C receives ImTextureRef by value; neither it nor the draw command retains
-- this scratch address. Actual atlas references retain their _TexData pointer.
local function textureMethods(imgui)
    if imgui.lib == nil or imgui.ImDrawList == nil or imgui.ImTextureRef == nil then return end
    local ffi = require('ffi')
    local hasRef, refType = pcall(ffi.typeof, 'ImTextureRef')
    if not hasRef then return end
    local ok, methods = pcall(function() return imgui.ImDrawList.__index end)
    if not ok or type(methods) ~= 'table' or methods._akacrossTexture72 then return end
    local hasImage, image = pcall(function() return imgui.lib.ImDrawList_AddImage end)
    local hasQuad, quad = pcall(function() return imgui.lib.ImDrawList_AddImageQuad end)
    if not (hasImage and image and hasQuad and quad) then return end
    local refPtr, refArray = ffi.typeof('ImTextureRef*'), ffi.typeof('ImTextureRef[1]')
    local textureID, intptr = ffi.typeof('ImTextureID'), ffi.typeof('intptr_t')
    local scratch = ffi.new(refType)
    local lastID -- one raw handle, not an unbounded cache of released textures
    local function texture(value)
        if value == lastID then return scratch end
        -- LuaJIT's istype(struct, pointer) also returns true, so pointers
        -- must be unwrapped before the by-value struct check.
        if ffi.istype(refPtr, value) or ffi.istype(refArray, value) then return value[0] end
        if ffi.istype(refType, value) then return value end
        scratch._TexData = nil
        if value == nil then
            scratch._TexID = 0
        elseif type(value) == 'number' or ffi.istype(textureID, value) then
            scratch._TexID = value
        else
            scratch._TexID = ffi.cast(textureID, ffi.cast(intptr, value))
        end
        lastID = value
        return scratch
    end
    local uv00, uv10 = imgui.ImVec2(0, 0), imgui.ImVec2(1, 0)
    local uv11, uv01 = imgui.ImVec2(1, 1), imgui.ImVec2(0, 1)
    function methods:AddImage(id, a, b, uvA, uvB, col)
        return image(self, texture(id), a, b, uvA or uv00, uvB or uv11, col or 4294967295)
    end
    function methods:AddImageQuad(id, a, b, c, d, uvA, uvB, uvC, uvD, col)
        return quad(self, texture(id), a, b, c, d,
            uvA or uv00, uvB or uv10, uvC or uv11, uvD or uv01, col or 4294967295)
    end

    -- Image widgets previously still went through the bundle's _coerce_tex:
    -- two caught indexing errors, closures, casts and a new ref per Image.
    -- Call the by-value C ABI directly, just like the draw-list adapters.
    local hasWidget, imageWithBg = pcall(function() return imgui.lib.igImageWithBg end)
    if hasWidget and imageWithBg then
        local white, clear = imgui.ImVec4(1, 1, 1, 1), imgui.ImVec4(0, 0, 0, 0)
        local lib = imgui.lib
        function imgui.ImageWithBg(id, size, uvA, uvB, bg, tint)
            return imageWithBg(texture(id), size, uvA or uv00, uvB or uv11, bg or clear, tint or white)
        end
        function imgui.Image(id, size, uvA, uvB, tint, border)
            -- Preserve the 1.72 tint/border signature. The generated 1.92
            -- Image takes four arguments and silently discards both colors.
            -- Omitted border keeps the bundle's style-controlled border.
            -- Explicit legacy borders use Dear ImGui's obsolete overload.
            if border == nil then
                return imageWithBg(texture(id), size, uvA or uv00, uvB or uv11, clear, tint or white)
            end
            local borderSize = border.w > 0 and math.max(1, imgui.GetStyle().ImageBorderSize) or 0
            lib.igPushStyleVar_Float(lib.ImGuiStyleVar_ImageBorderSize, borderSize)
            lib.igPushStyleColor_Vec4(lib.ImGuiCol_Border, border)
            imageWithBg(texture(id), size, uvA or uv00, uvB or uv11, clear, tint or white)
            lib.igPopStyleColor(1)
            lib.igPopStyleVar(1)
        end
    end
    methods._akacrossTexture72 = true
end

--- Apply to a loaded 1.92.8 package. Returns it, plus how many names it added.
function M.apply(mimgui)
    assert(type(mimgui) == 'table', 'compat72: expected the mimgui package')
    local added, missing = 0, {}
    local function alias(from, to)
        if mimgui[from] ~= nil then return end      -- the bundle already has it
        local target = mimgui[to]
        if target == nil then
            missing[#missing + 1] = from .. ' -> ' .. to
            return
        end
        mimgui[from] = target
        added = added + 1
    end
    for from, to in pairs(OVERLOADS) do alias(from, to) end
    for from, to in pairs(NON_UDT) do alias(from, to) end

    -- Reported rather than thrown: a bundle missing one of these is a real
    -- problem, but taking the whole UI down at load time over a name nothing
    -- in this install calls would be worse.
    M.missing = missing
    strokeMethods(mimgui)
    textureMethods(mimgui)
    return mimgui, added
end

--- The names this file knows how to bridge, for the tests.
function M.names()
    local out = {}
    for from in pairs(OVERLOADS) do out[#out + 1] = from end
    for from in pairs(NON_UDT) do out[#out + 1] = from end
    table.sort(out)
    return out
end

return M
