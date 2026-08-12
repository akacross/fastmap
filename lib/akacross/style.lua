--[[
    akacross.style - the shared ImGui theme and layout helpers for the mods
    split out of autobind.

    Both extracted mods shipped with stock ImGui: default blue accents, no
    window padding, unlabelled sliders and controls jammed against the left
    edge. This is the theme and the small helpers that fix it, in one place so
    the mods look like one family rather than two strangers.

    Self-contained on purpose. autobind's ui/style.lua does the same job but
    drags in its colour tables, the font atlas and the icon set; this needs a
    palette and about forty style fields.

    Metrics go through akacross.scale so the whole panel grows with the UI
    factor. Fractions (alignment, alpha) are unitless and stay as-is.
]]

local M = { _VERSION = '0.1.0' }

local imgui = require('mimgui')
local scaleM = require('akacross.scale')

local ImVec2, ImVec4 = imgui.ImVec2, imgui.ImVec4

-- Accent is the same purple autobind used for its map borders, so the settings
-- window and the thing it configures read as one mod.
local ACCENT       = {0.62, 0.36, 0.86}
local ACCENT_DIM   = {0.44, 0.26, 0.62}

local function rgba(c, a) return ImVec4(c[1], c[2], c[3], a or 1.0) end
local function grey(v, a) return ImVec4(v, v, v, a or 1.0) end

M.ACCENT = ACCENT

--- Apply the theme. Cheap enough to re-run on a scale change, and it must be:
--- every metric below is in scaled pixels.
function M.apply()
    imgui.SwitchContext()
    local s = imgui.GetStyle()

    -- Metrics. Rounded frames and real padding are most of what separates this
    -- from the stock look.
    s.WindowRounding        = scaleM.f(6)
    s.WindowBorderSize      = scaleM.f(1)
    s.WindowPadding         = scaleM.v2(14, 12)
    s.WindowTitleAlign      = ImVec2(0.5, 0.5)
    s.ChildRounding         = scaleM.f(4)
    s.FrameRounding         = scaleM.f(4)
    s.FramePadding          = scaleM.v2(8, 4)
    s.ItemSpacing           = scaleM.v2(9, 7)
    s.ItemInnerSpacing      = scaleM.v2(7, 5)
    s.IndentSpacing         = scaleM.f(14)
    s.ScrollbarSize         = scaleM.f(12)
    s.ScrollbarRounding     = scaleM.f(6)
    s.GrabMinSize           = scaleM.f(11)
    s.GrabRounding          = scaleM.f(4)
    s.TabRounding           = scaleM.f(4)
    s.PopupRounding         = scaleM.f(4)
    s.ButtonTextAlign       = ImVec2(0.5, 0.5)
    s.AntiAliasedLines      = true
    s.AntiAliasedFill       = true
    s.Alpha                 = 1.0

    local c = s.Colors
    local C = imgui.Col

    c[C.Text]                  = grey(0.90)
    c[C.TextDisabled]          = grey(0.48)
    c[C.WindowBg]              = ImVec4(0.07, 0.07, 0.09, 0.97)
    c[C.ChildBg]               = ImVec4(0.00, 0.00, 0.00, 0.00)
    c[C.PopupBg]               = ImVec4(0.09, 0.09, 0.11, 0.98)
    c[C.Border]                = rgba(ACCENT_DIM, 0.55)
    c[C.BorderShadow]          = ImVec4(0, 0, 0, 0)

    c[C.FrameBg]               = ImVec4(0.16, 0.15, 0.19, 1.00)
    c[C.FrameBgHovered]        = rgba(ACCENT_DIM, 0.55)
    c[C.FrameBgActive]         = rgba(ACCENT_DIM, 0.80)

    c[C.TitleBg]               = ImVec4(0.10, 0.09, 0.12, 1.00)
    c[C.TitleBgActive]         = rgba(ACCENT_DIM, 0.85)
    c[C.TitleBgCollapsed]      = ImVec4(0.10, 0.09, 0.12, 0.75)
    c[C.MenuBarBg]             = ImVec4(0.12, 0.11, 0.14, 1.00)

    c[C.ScrollbarBg]           = ImVec4(0.06, 0.06, 0.08, 0.60)
    c[C.ScrollbarGrab]         = grey(0.28)
    c[C.ScrollbarGrabHovered]  = rgba(ACCENT_DIM, 0.80)
    c[C.ScrollbarGrabActive]   = rgba(ACCENT, 0.90)

    c[C.CheckMark]             = rgba(ACCENT, 1.00)
    c[C.SliderGrab]            = rgba(ACCENT, 0.85)
    c[C.SliderGrabActive]      = rgba(ACCENT, 1.00)

    c[C.Button]                = ImVec4(0.19, 0.18, 0.23, 1.00)
    c[C.ButtonHovered]         = rgba(ACCENT_DIM, 0.90)
    c[C.ButtonActive]          = rgba(ACCENT, 0.95)

    c[C.Header]                = rgba(ACCENT_DIM, 0.65)
    c[C.HeaderHovered]         = rgba(ACCENT_DIM, 0.85)
    c[C.HeaderActive]          = rgba(ACCENT, 0.90)

    c[C.Separator]             = rgba(ACCENT_DIM, 0.40)
    c[C.SeparatorHovered]      = rgba(ACCENT, 0.70)
    c[C.SeparatorActive]       = rgba(ACCENT, 0.95)

    c[C.ResizeGrip]            = ImVec4(0, 0, 0, 0)
    c[C.ResizeGripHovered]     = rgba(ACCENT_DIM, 0.60)
    c[C.ResizeGripActive]      = rgba(ACCENT, 0.80)

    -- Tabs exist in this ImGui build; guarded because the enum moved around
    -- across versions and a nil index here would take the whole theme down.
    pcall(function()
        c[C.Tab]                = ImVec4(0.14, 0.13, 0.17, 1.00)
        c[C.TabHovered]         = rgba(ACCENT_DIM, 0.85)
        c[C.TabActive]          = rgba(ACCENT_DIM, 1.00)
        c[C.TabUnfocused]       = ImVec4(0.12, 0.11, 0.14, 1.00)
        c[C.TabUnfocusedActive] = ImVec4(0.16, 0.15, 0.19, 1.00)
    end)

    c[C.PlotLines]             = rgba(ACCENT, 0.90)
    c[C.PlotLinesHovered]      = rgba(ACCENT, 1.00)
    c[C.PlotHistogram]         = rgba(ACCENT, 0.90)
    c[C.PlotHistogramHovered]  = rgba(ACCENT, 1.00)
    c[C.TextSelectedBg]        = rgba(ACCENT_DIM, 0.55)
end

-- ---------------------------------------------------------------------------
-- Layout helpers
-- ---------------------------------------------------------------------------

--[[
    section(title)

    A titled divider. The old panels used a bare imgui.Text for headings, which
    rendered identically to the controls under them - so "Fast Map", "Mini Map"
    and "Colors" read as just more label text and the panel had no visible
    structure.
]]
function M.section(title)
    imgui.Spacing()
    imgui.PushStyleColor(imgui.Col.Text, rgba(ACCENT, 0.95))
    imgui.Text(title:upper())
    imgui.PopStyleColor()
    imgui.Separator()
    imgui.Spacing()
end

--- Label in a fixed-width gutter, then the control. Keeps every slider and
--- combo starting at the same x instead of each one setting its own width.
local LABEL_W = 150
function M.labelled(text, tooltipFn)
    imgui.Text(text)
    if tooltipFn then tooltipFn() end
    imgui.SameLine(scaleM.f(LABEL_W))
    imgui.PushItemWidth(scaleM.f(210))
end

function M.endLabelled()
    imgui.PopItemWidth()
end

--- Checkbox whose caption carries its own state, laid out on a grid so a row
--- of them lines up. autobind's convention was "Enable On" / "Enable Off";
--- kept, because reading the state without hunting for the tick is useful.
function M.toggle(label, id, cdata, column)
    if column and column > 1 then imgui.SameLine(scaleM.f(20 + (column - 1) * 175)) end
    imgui.Checkbox(("%s %s##%s"):format(label, cdata[0] and "On" or "Off", id), cdata)
end

return M
