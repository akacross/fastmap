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

local M = { _VERSION = '0.10.2' }

local imgui = require('akacross.mimgui')
local scaleM = require('akacross.scale')
-- for TextColoredRGB: window titles carry {RRGGBB} tokens. imgui_funcs requires
-- only mimgui, so this adds no cycle.
local imgui_funcs = require('akacross.imgui_funcs')

local ImVec2, ImVec4 = imgui.ImVec2, imgui.ImVec4

-- Some mimgui releases bind BeginTabItem but do not publish TabItemFlags on
-- the Lua module. The C enum value is stable in the bundled Dear ImGui API;
-- prefer the named export when present and retain compatibility when it is
-- absent.
local TAB_SET_SELECTED = imgui.TabItemFlags
    and imgui.TabItemFlags.SetSelected or 2

-- Accent is the same purple autobind used for its map borders, so the settings
-- window and the thing it configures read as one mod.
local ACCENT       = {0.62, 0.36, 0.86}
local ACCENT_DIM   = {0.44, 0.26, 0.62}

local function rgba(c, a) return ImVec4(c[1], c[2], c[3], a or 1.0) end
local function grey(v, a) return ImVec4(v, v, v, a or 1.0) end

M.ACCENT = ACCENT

--[[
    THE ACCENT IS A PARAMETER NOW (0.3.0).

    autobind kept a full copy of this theme - the same ~40 metrics and the same
    ~50 colours - for one reason: its accent is a user setting, and this file
    hard-coded the purple. So the mod that the shared runtime was extracted FROM
    was the one mod not using it, and the two copies had already drifted
    (SliderGrab and TextSelectedBg were still a leftover red in autobind's).

    apply() now takes an optional accent, so there is one implementation and the
    colour picker still works. Called with no argument - which is every other
    mod - the palette is bit-for-bit what it was.
]]

-- Accepts {r,g,b} or anything with .x/.y/.z (an ImVec4 out of a colour picker).
local function toAccent(c)
    if type(c) ~= 'table' and type(c) ~= 'cdata' then return nil end
    local ok, r, g, b = pcall(function() return c.x, c.y, c.z end)
    if ok and r then return {r, g, b} end
    if type(c) == 'table' and c[1] then return {c[1], c[2], c[3]} end
    return nil
end

--[[
    Colours derived from whichever accent is active: the section heading and the
    card's edge and title.

    They used to be load-time constants built from the module's own ACCENT, so a
    mod that themed its windows in the user's colour still got headings and
    cards in the shared purple. That is most of what "two theme sources" looked
    like on screen in autobind - one accent on the frame, another on every
    heading inside it. apply() rebuilds them, so there is one accent per mod and
    it reaches everything.

    Draw-list colours are packed 0xAABBGGRR, not the 0xAARRGGBB every other
    colour in this file uses.
]]
local function abgr(c, a)
    return math.floor((a or 1.0) * 255) * 0x1000000
         + math.floor(c[3] * 255) * 0x10000
         + math.floor(c[2] * 255) * 0x100
         + math.floor(c[1] * 255)
end

--[[
    An ImVec4 packed for the draw list (0xAABBGGRR). `abgr` above takes an
    {r,g,b} palette entry; this takes a live colour off the style or a caller,
    which is what the title bar is handed.
]]
local function packABGR(c)
    return math.floor(c.w * 255) * 0x1000000
         + math.floor(c.z * 255) * 0x10000
         + math.floor(c.y * 255) * 0x100
         + math.floor(c.x * 255)
end

-- Title-bar close button: transparent at rest so the glyph sits ON the bar, and
-- lit only on hover. The old one painted its own rectangle in the bar colour,
-- which never quite matched and read as a seam.
local TRANSPARENT  = ImVec4(0, 0, 0, 0)
local CLOSE_HOVER  = ImVec4(0.85, 0.25, 0.25, 0.85)
local CLOSE_ACTIVE = ImVec4(0.70, 0.18, 0.18, 1.00)
local ACTION_REST  = ImVec4(1, 1, 1, 0.00)
local ACTION_HOVER = ImVec4(1, 1, 1, 0.16)
local ACTION_ACTIVE= ImVec4(1, 1, 1, 0.28)
local ACTION_LIT   = ImVec4(1, 1, 1, 0.22)
local WHITE        = ImVec4(1, 1, 1, 1)

--[[
    The close glyph is a plain X, and stays one.

    The first version asked akacross.ui for the WINDOW_CLOSE codepoint, on the
    reasoning that it answers honestly when the icon FONT is missing. That check
    is necessary and not sufficient: it tells you the TTF is on disk, not that
    the CALLING mod merged those glyphs into its own font atlas. Each mod builds
    its own. Shot side by side, wanted drew the icon and driving drew a literal
    '?' from the identical call - driving does not merge the icon range.

    A shared widget cannot see the caller's atlas, so it must not assume one. X
    renders in every font. A mod that knows it has the glyph passes
    opts.closeIcon (autobind does).
]]
local CLOSE_ICON = 'X'

local SECTION_TEXT, CARD_EDGE, CARD_TEXT
local function deriveAccentColors(A)
    SECTION_TEXT = rgba(A, 0.95)
    CARD_EDGE    = abgr(A)
    CARD_TEXT    = rgba(A, 1.0)
end
deriveAccentColors(ACCENT)

--- Apply the theme. Cheap enough to re-run on a scale change, and it must be:
--- every metric below is in scaled pixels.
---
--- accent     the LIVE colour: check marks, slider grabs, the active tab
---            underline, section headings, the card edge. Small marks.
--- accentDim  optional, the RESTING FILL: tabs, headers, hovers, borders,
---            separators, selection. Large areas.
function M.apply(accent, accentDim)
    --[[
        TWO ROLES, AND WHY THEY ARE NOW TWO ARGUMENTS (0.5.0).

        This used to say that deriving a second, dimmer colour from the accent
        would be "inventing one the user did not pick", and fed the same value
        to both A and D. That reasoning holds for a DERIVED colour; it does not
        hold for a second one the caller chose deliberately.

        What it cost: D is the fill for the big areas - Tab, TabActive, Header,
        the hover states - and at a caller accent it painted them at full
        strength. A selected tab came out as a solid bar of pure accent with the
        body text sitting on top of it, which is loud at any hue and was loud
        enough at cyan to be the first thing anyone said about it.

        The two-colour palette is what the look being matched actually does:
        one bright colour for what is live, one dark desaturated one for what is
        merely filled. Splitting the roles is the whole trick.

        Both stay OPTIONAL and both fall back the way they always did. With one
        argument the behaviour is exactly 0.4.0's (D follows the accent); with
        none, the shared purple pair is unchanged. So no existing caller moves.
    ]]
    local A = toAccent(accent) or ACCENT
    local D = toAccent(accentDim) or toAccent(accent) or ACCENT_DIM
    deriveAccentColors(A)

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
    s.ColumnsMinSpacing     = scaleM.f(6)     -- 0.3.0: autobind's element rows use Columns(7)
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
    c[C.Border]                = rgba(D, 0.55)
    c[C.BorderShadow]          = ImVec4(0, 0, 0, 0)

    c[C.FrameBg]               = ImVec4(0.16, 0.15, 0.19, 1.00)
    c[C.FrameBgHovered]        = rgba(D, 0.55)
    c[C.FrameBgActive]         = rgba(D, 0.80)

    c[C.TitleBg]               = ImVec4(0.10, 0.09, 0.12, 1.00)
    c[C.TitleBgActive]         = rgba(D, 0.85)
    c[C.TitleBgCollapsed]      = ImVec4(0.10, 0.09, 0.12, 0.75)
    c[C.MenuBarBg]             = ImVec4(0.12, 0.11, 0.14, 1.00)

    c[C.ScrollbarBg]           = ImVec4(0.06, 0.06, 0.08, 0.60)
    c[C.ScrollbarGrab]         = grey(0.28)
    c[C.ScrollbarGrabHovered]  = rgba(D, 0.80)
    c[C.ScrollbarGrabActive]   = rgba(A, 0.90)

    c[C.CheckMark]             = rgba(A, 1.00)
    c[C.SliderGrab]            = rgba(A, 0.85)
    c[C.SliderGrabActive]      = rgba(A, 1.00)

    c[C.Button]                = ImVec4(0.19, 0.18, 0.23, 1.00)
    c[C.ButtonHovered]         = rgba(D, 0.90)
    c[C.ButtonActive]          = rgba(A, 0.95)

    c[C.Header]                = rgba(D, 0.65)
    c[C.HeaderHovered]         = rgba(D, 0.85)
    c[C.HeaderActive]          = rgba(A, 0.90)

    c[C.Separator]             = rgba(D, 0.40)
    c[C.SeparatorHovered]      = rgba(A, 0.70)
    c[C.SeparatorActive]       = rgba(A, 0.95)

    c[C.ResizeGrip]            = ImVec4(0, 0, 0, 0)
    c[C.ResizeGripHovered]     = rgba(D, 0.60)
    c[C.ResizeGripActive]      = rgba(A, 0.80)

    -- Tabs exist in this ImGui build; guarded because the enum moved around
    -- across versions and a nil index here would take the whole theme down.
    pcall(function()
        c[C.Tab]                = ImVec4(0.14, 0.13, 0.17, 1.00)
        c[C.TabHovered]         = rgba(D, 0.85)
        c[C.TabActive]          = rgba(D, 1.00)
        c[C.TabUnfocused]       = ImVec4(0.12, 0.11, 0.14, 1.00)
        c[C.TabUnfocusedActive] = ImVec4(0.16, 0.15, 0.19, 1.00)
    end)

    c[C.PlotLines]             = rgba(A, 0.90)
    c[C.PlotLinesHovered]      = rgba(A, 1.00)
    c[C.PlotHistogram]         = rgba(A, 0.90)
    c[C.PlotHistogramHovered]  = rgba(A, 1.00)
    c[C.TextSelectedBg]        = rgba(D, 0.55)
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
-- SECTION_TEXT is built once per apply(), not per call: `rgba(...)` on every
-- heading allocated a fresh ImVec4, and a panel draws several per frame for as
-- long as it is open. See deriveAccentColors above.

--[[
    The uppercased captions, interned.

    `title:upper()` allocates a string per heading per frame for text that is
    a literal at every call site in every mod. Keyed on the original, so a
    caller passing a computed title still works - it just pays once per
    distinct string rather than once per frame.
]]
local sectionTitles = setmetatable({}, {__mode = 'k'})

function M.section(title)
    local caption = sectionTitles[title]
    if not caption then
        caption = title:upper()
        sectionTitles[title] = caption
    end
    imgui.Spacing()
    imgui.PushStyleColor(imgui.Col.Text, SECTION_TEXT)
    imgui.Text('%s', caption)
    imgui.PopStyleColor()
    imgui.Separator()
    imgui.Spacing()
end

--[[
    card(opts) - the status card that sits at the top of a settings window.

    WHY IT IS HERE AND NOT IN EACH MOD

    autofps grew this first, and it earned its place there: a settings window
    configures something that is running RIGHT NOW, and the facts that decide
    whether any of it is doing anything - is the feature on, what mode is it
    in, what is stopping it - were otherwise scattered across the controls that
    set them, or not shown at all.

    Every mod in this set has that same problem, so this is the one
    implementation rather than seven. It was copied by hand into two of them
    before this existed, which is precisely how the two versions of the
    Interface tab happened (see akacross.interface).

    opts.title    REQUIRED function -> string. The headline, in the accent
                  colour. Usually the master on/off state.
    opts.onClick  optional. Makes the headline clickable - the card becomes the
                  master toggle, which is what lets a mod drop a separate one.
    opts.tooltip  optional string, shown when the headline is hovered.
    opts.right    optional function -> string. Right-aligned, dim. A secondary
                  fact: which config, which server, which profile.
    opts.status   optional function -> string. Second line, dim. The one thing
                  worth saying about why the feature is or is not working.
    opts.height   optional design px, default CARD_H.

    EVERY CALLBACK RUNS ONCE PER FRAME, so they must return an already-built
    string. Formatting inside them allocates on every frame the window is open,
    which is the whole class of waste the widget layers here exist to avoid -
    cache on the value that decides the text and return the cached string.

    Painted onto the window draw list rather than with PushStyleColor, so there
    is nothing left on ImGui's global style stack if the body below it throws.
]]
local CARD_H, CARD_PAD = 54, 12

local pA, pB = ImVec2(0, 0), ImVec2(0, 0)
local clickSize = ImVec2(0, 0)

local function fillRect(dl, x1, y1, x2, y2, col, rounding)
    pA.x, pA.y = x1, y1
    pB.x, pB.y = x2, y2
    dl:AddRectFilled(pA, pB, col, rounding or 0, 15)
end

-- The card's fill is not accent-derived; its edge and title are, and both are
-- rebuilt by deriveAccentColors above.
local CARD_BG = abgr({0.11, 0.10, 0.14})

function M.card(opts)
    local dl    = imgui.GetWindowDrawList()
    local org   = imgui.GetCursorScreenPos()
    local x0    = imgui.GetCursorPosX()
    local avail = imgui.GetContentRegionAvail().x
    local pad   = scaleM.f(CARD_PAD)
    local h     = scaleM.f(opts.height or CARD_H)

    fillRect(dl, org.x, org.y, org.x + avail, org.y + h, CARD_BG, scaleM.f(6))
    -- The accent bar down the left edge. Inset top and bottom so it reads as a
    -- marker rather than as a border the card is missing three sides of.
    fillRect(dl, org.x, org.y + scaleM.f(7), org.x + scaleM.f(3),
             org.y + h - scaleM.f(7), CARD_EDGE, scaleM.f(1.5))

    imgui.SetCursorPosY(imgui.GetCursorPosY() + scaleM.f(8))

    local title = opts.title()
    imgui.SetCursorPosX(x0 + pad)
    imgui.PushStyleColor(imgui.Col.Text, CARD_TEXT)
    if opts.onClick then
        -- Sized to the text: a full-width Selectable would make the whole card
        -- a click target, including the right-hand fact, which is not a button.
        clickSize.x, clickSize.y = imgui.CalcTextSize(title).x, 0
        if imgui.Selectable(title, false, 0, clickSize) then opts.onClick() end
    else
        imgui.Text('%s', title)
    end
    imgui.PopStyleColor()
    if opts.tooltip and imgui.IsItemHovered() then imgui.SetTooltip('%s', opts.tooltip) end

    if opts.right then
        local text = opts.right()
        imgui.SameLine()
        imgui.SetCursorPosX(x0 + avail - imgui.CalcTextSize(text).x - pad)
        imgui.TextDisabled('%s', text)
    end

    if opts.status then
        imgui.SetCursorPosX(x0 + pad)
        imgui.TextDisabled('%s', opts.status())
    end

    imgui.SetCursorPosY(imgui.GetCursorPosY() + scaleM.f(10))
end

--[[
    titleBar(opts) - a full-bleed title bar across the top of the current window.

    WHY IT IS HERE

    autobind grew this; the other six mods use ImGui's native title bar, so the
    same window in two of this author's mods looked like two different programs
    - one with a coloured bar carrying the mod's mark and a close button, one
    with the stock grey strip. This is autobind's bar, made portable.

    WHY IT DRAWS ON THE DRAW LIST INSTEAD OF WITH THE CURSOR

    The version this replaces positioned itself with SetCursorPos(0, 0) and
    sized itself to `Menu.size.x`, i.e. it assumed the cursor origin was the
    window's corner and the window's width was the drawable width. Both are only
    true when WindowPadding is zero, which is what autobind used to force. Give
    the window real padding and the bar inset itself by the padding at each end
    and left a dead strip of window background either side of it (measured: 6px
    at 1280x800, and it scales with the padding, so it is worse the larger the
    UI scale).

    Screen coordinates off GetWindowPos/GetWindowSize have no such assumption
    baked in: the bar spans the window whatever the padding, the scroll or the
    ImGui version. Same approach as card() above.

    opts.title      REQUIRED string. May carry {RRGGBB} colour tokens.
    opts.align      'left' (default), 'center' or 'right'. Where the title sits
                    along the bar. Anything else reads as 'left', which is the
                    same tolerance akacross.imgui_funcs' own align argument has.
                    autofps's bar centred its title before it moved onto this
                    one, and the option is here so that is a choice rather than
                    a reason to keep a private bar. See the note at the call
                    site about why the family does not use it.
    opts.height     design px, default TITLEBAR_H.
    opts.scaledHeight  an ALREADY-scaled height, used as-is. Callers that also
                    feed the same number to akacross.window as `titlebarHeight`
                    pass it here: the drag zone and the bar have to be the same
                    height, and scaling one of them twice is how they drift.
    opts.color      ImVec4 bar fill. Defaults to the active accent.
    opts.textColor  ImVec4 for the close glyph. Default white.
    opts.onClose    function or nil. With one, a close button is drawn at the
                    right and called when clicked. Without, no button.
    opts.closeIcon  the glyph for that button; the caller owns the icon set.
    opts.closeTip   tooltip for it, default "Close (ESC)".
    opts.actions    optional list of extra square buttons, drawn immediately
                    left of the close button (or at the right edge if there
                    is no close). Each:
                      id       string, used in the ImGui id
                      icon     glyph; defaults to '?'
                      tip      tooltip
                      onClick  function
                      lit      if true, the button stays highlighted at rest
                               so a latched mode (cursor released, etc.) is
                               visible on the bar

    Returns the height it consumed. The cursor is left just below the bar, so
    the caller draws its content straight after without measuring anything.
]]
local TITLEBAR_H = 30
local TITLE_INSET_X, TITLE_INSET_Y = 10, 6

local tbA, tbB = ImVec2(0, 0), ImVec2(0, 0)
local tbBtn = ImVec2(0, 0)
local tbCursor = ImVec2(0, 0)

function M.titleBar(opts)
    local dl   = imgui.GetWindowDrawList()
    local wpos = imgui.GetWindowPos()
    local wsz  = imgui.GetWindowSize()
    local h    = opts.scaledHeight or scaleM.f(opts.height or TITLEBAR_H)

    -- Only the TOP corners are rounded: the bar sits in the window's top
    -- corners and has to follow WindowRounding there, while its bottom edge is
    -- a straight join with the body below it.
    --[[
        ESCAPE THE CONTENT CLIP RECT.

        Inside Begin, both the draw list and the widget layer are clipped to the
        window's INNER rect - the one inset by WindowPadding. A bar drawn at the
        window's true corners is therefore trimmed by the padding at every edge,
        which is what the measurements off the old bar showed: 6px of window
        background either side of it at 1280x800, scaling with the padding.

        imgui.PushClipRect (the window-level one, not the draw list's) widens
        BOTH, so the fill reaches the corners and the close button at the right
        edge is not culled with it.
    ]]
    local fill = opts.color or CARD_TEXT
    tbA.x, tbA.y = wpos.x, wpos.y
    tbB.x, tbB.y = wpos.x + wsz.x, wpos.y + h
    imgui.PushClipRect(tbA, tbB, false)
    dl:AddRectFilled(tbA, tbB, packABGR(fill),
        imgui.GetStyle().WindowRounding, imgui.DrawCornerFlags.Top)

    --[[
        Title text, vertically centred in the bar. Screen coords, so the
        window's padding does not shift it.

        Horizontal placement is opts.align, and it is computed HERE rather than
        by handing the align through to TextColoredRGB, which also takes one.
        That helper aligns within GetContentRegionAvail - the window's PADDED
        content box, measured from wherever the cursor already is. The bar is
        neither of those things: it spans the window's true width, and the
        cursor has just been parked outside the content box to draw it. Its
        answer would be off by the padding plus the inset, and it would drift
        again the moment WindowPadding changed.
    ]]
    local actions = type(opts.actions) == 'table' and opts.actions or nil
    local nAct = actions and #actions or 0
    local nRight = nAct + (opts.onClose and 1 or 0)

    local inset  = scaleM.f(TITLE_INSET_X)
    local titleX = inset
    if opts.align == 'center' or opts.align == 'right' then
        -- strips the {RRGGBB} tokens before measuring, which a bare
        -- CalcTextSize does not: an autobind-style title would measure several
        -- glyphs too wide and push itself left of where it belongs.
        local textW = imgui_funcs.calcTextSize(opts.title).x
        -- The furthest right the title may START: inset from the right edge and
        -- clear of every square on the right (actions + close). A title too
        -- long to centre slides left rather than running under a glyph.
        local maxX = wsz.x - inset - nRight * h - textW
        local want = opts.align == 'center' and (wsz.x - textW) * 0.5 or maxX
        titleX = math.max(math.min(want, maxX), inset)
    end
    tbCursor.x = wpos.x + titleX
    tbCursor.y = wpos.y + (h - imgui.GetTextLineHeight()) * 0.5
    imgui.SetCursorScreenPos(tbCursor)
    imgui_funcs.TextColoredRGB(opts.title)

    local btn = h                     -- square, flush with the bar
    tbBtn.x, tbBtn.y = btn, btn

    -- Actions sit immediately left of close, same square, same "glyph on the
    -- bar" treatment. Drawn left-to-right in list order.
    if nAct > 0 then
        local closeSlots = opts.onClose and 1 or 0
        for i = 1, nAct do
            local act = actions[i]
            local fromRight = closeSlots + (nAct - i + 1)
            tbCursor.x = wpos.x + wsz.x - fromRight * btn
            tbCursor.y = wpos.y
            imgui.SetCursorScreenPos(tbCursor)
            imgui.PushStyleColor(imgui.Col.Button, act.lit and ACTION_LIT or ACTION_REST)
            imgui.PushStyleColor(imgui.Col.ButtonHovered, ACTION_HOVER)
            imgui.PushStyleColor(imgui.Col.ButtonActive, ACTION_ACTIVE)
            imgui.PushStyleColor(imgui.Col.Text, opts.textColor or WHITE)
            local id = '##akaTitleAct' .. tostring(act.id or i)
            if imgui.Button((act.icon or '?') .. id, tbBtn) then
                if act.onClick then act.onClick() end
            end
            imgui.PopStyleColor(4)
            if act.tip and imgui.IsItemHovered() then
                imgui.SetTooltip('%s', act.tip)
            end
        end
    end

    if opts.onClose then
        tbCursor.x = wpos.x + wsz.x - btn
        tbCursor.y = wpos.y
        imgui.SetCursorScreenPos(tbCursor)
        -- transparent button: the bar is already painted underneath, so the
        -- glyph sits ON the bar instead of on a second rectangle that never
        -- quite matched it
        imgui.PushStyleColor(imgui.Col.Button, TRANSPARENT)
        imgui.PushStyleColor(imgui.Col.ButtonHovered, CLOSE_HOVER)
        imgui.PushStyleColor(imgui.Col.ButtonActive, CLOSE_ACTIVE)
        imgui.PushStyleColor(imgui.Col.Text, opts.textColor or WHITE)
        if imgui.Button((opts.closeIcon or CLOSE_ICON) .. '##akaTitleClose', tbBtn) then
            opts.onClose()
        end
        imgui.PopStyleColor(4)
        if imgui.IsItemHovered() then
            imgui.SetTooltip('%s', opts.closeTip or 'Close (ESC)')
        end
    end

    imgui.PopClipRect()

    -- Leave the cursor below the bar, back at the window's padded left edge.
    tbCursor.x = wpos.x + imgui.GetStyle().WindowPadding.x
    tbCursor.y = wpos.y + h + imgui.GetStyle().ItemSpacing.y
    imgui.SetCursorScreenPos(tbCursor)
    return h
end

--[[
    tabs(list, activeIndex) -> newIndex

    A small adapter around ImGui's native tab bar. Several mods grew private
    rows of Button calls before the shared theme had tab colours; those rows
    look like toolbars and each has its own selected-colour workaround. Native
    tabs already consume the Tab palette installed by apply(), so this helper
    supplies the one missing piece: an index in and an index out for callers
    whose body is rendered after the strip.

    Each entry may be a string or a table with `label` or `title`. PushIDInt is
    deliberately used instead of appending an id to the caption: a visible
    caption is allowed to contain '#'. The list must be stable across frames.
]]
local tabState = setmetatable({}, {__mode = 'k'})
local nextTabId = 0

local function tabLabel(tab)
    if type(tab) == 'table' then return tab.label or tab.title or '?' end
    return tostring(tab)
end

function M.tabs(list, activeIndex)
    if type(list) ~= 'table' or #list == 0 then return activeIndex end

    local requested = math.floor(tonumber(activeIndex) or 1)
    if requested < 1 then requested = 1 end
    if requested > #list then requested = #list end

    local state = tabState[list]
    if not state then
        nextTabId = nextTabId + 1
        state = {active = nil, id = nextTabId}
        tabState[list] = state
    end

    local selected = requested
    local force = state.active ~= requested
    imgui.PushIDInt(state.id)
    if imgui.BeginTabBar('##akaTabs') then
        for i = 1, #list do
            imgui.PushIDInt(i)
            local flags = force and i == requested
                and TAB_SET_SELECTED or 0
            if imgui.BeginTabItem(tabLabel(list[i]), nil, flags) then
                selected = i
                imgui.EndTabItem()
            end
            imgui.PopID()
        end
        imgui.EndTabBar()
    end
    imgui.PopID()
    state.active = selected
    return selected
end

--[[
    tabBodySize([minDesign]) -> ImVec2 for a tab's child body.

    Height MEASURED, never guessed. Inside a tab item GetContentRegionAvail is
    already past the title bar and the tab strip, so the only thing left to
    reserve is one footer row - a button, the spacing above it and the window
    padding under it - and whatever remains is the body.

    BOTH WAYS OF GUESSING IT HAVE ALREADY BEEN TRIED HERE, and the notes the
    copies left behind are worth keeping in the one place that still does the
    work. fastmap subtracted guessed title/tab/footer offsets and its footer
    buttons were clipped off the bottom edge the moment the theme changed a
    padding value. autobind reserved nothing at all and hard-coded a 278px
    body, which left dead space under the page at one UI scale and clipped it
    at another. Every number this needs is available from ImGui at the moment
    it is needed, so none of them are written down.

    THIS WAS TEN COPIES. Every settings panel in the family needs the same
    number and each one grew its own private version of these six lines:
    autobind, hud, wanted, vstorage, driving, fastmap, sensitivity,
    snipertoys, gamesettings and scriptHelper. Nine were identical to the
    character; snipertoys' had drifted, mutating the vector GetContentRegionAvail
    returned instead of a reused one and leaving x at the available width
    rather than 0 (BeginChild reads both as "full width", so it looked the
    same and was not the same code). Ten copies of a layout rule is how a
    family of panels stops lining up.

    The 120px floor is a design-px minimum, scaled like every other metric
    here: a window dragged short enough that the footer would eat the body
    gets a scrolling body instead of a negative one.

    THE ARGUMENT IS GUARDED because this is meant to be handed straight to
    tabBodies, which calls `bodySize(tab)` - the tab table would otherwise
    land in minDesign and fault inside scaleM.i. Anything that is not a
    number means "the default".

    One reused vector, like the copies it replaces: every caller feeds the
    result to BeginChild on the spot and none of them hold it.
]]
local tabBody = ImVec2(0, 0)
local TAB_BODY_MIN = 120

function M.tabBodySize(minDesign)
    if type(minDesign) ~= 'number' then minDesign = TAB_BODY_MIN end
    local avail = imgui.GetContentRegionAvail()
    local st = imgui.GetStyle()
    local footer = imgui.GetFrameHeightWithSpacing() + st.ItemSpacing.y + st.WindowPadding.y
    tabBody.x = 0
    tabBody.y = math.max(avail.y - footer, scaleM.i(minDesign))
    return tabBody
end

-- Native tab bar whose entries own child bodies. `bodySize` may be an ImVec2
-- or a function evaluated only for the visible tab. Optional tab.flags pass
-- through to BeginTabItem, including one-frame SetSelected requests.
function M.tabBodies(id, childPrefix, list, bodySize)
    if not imgui.BeginTabBar(id) then return end
    for _, tab in ipairs(list) do
        if imgui.BeginTabItem(tab.label or tab.title or '?', nil, tab.flags or 0) then
            local size = type(bodySize) == 'function' and bodySize(tab) or bodySize
            if imgui.BeginChild(childPrefix .. tostring(tab.id or tab.label), size, false) then
                tab.draw()
            end
            imgui.EndChild()
            imgui.EndTabItem()
        end
    end
    imgui.EndTabBar()
end

--[[
    badge(text, tooltip, muted)

    A compact inline status word for dense rows. It intentionally uses the
    theme's existing accent or disabled-text colour instead of introducing a
    second status palette. The raw Text and SetTooltip bindings are variadic,
    so both caller strings are data arguments, never format strings.
]]
function M.badge(text, tooltip, muted)
    if muted then
        imgui.TextDisabled('%s', text)
    else
        imgui.PushStyleColor(imgui.Col.Text, CARD_TEXT)
        imgui.Text('%s', text)
        imgui.PopStyleColor()
    end
    if tooltip and imgui.IsItemHovered() then imgui.SetTooltip('%s', tooltip) end
end

--[[
    Label in a fixed-width gutter, then the control. Keeps every slider and
    combo starting at the same x instead of each one setting its own width.

    LABEL_W IS EXPORTED (0.6.0), in DESIGN px.

    Not every row that belongs in this gutter can go through labelled(): the
    thing on the left is sometimes a checkbox or a heading rather than a label,
    so the caller needs the column but not the Text-then-SameLine that comes
    with it. snipertoys' slot list is that case, and with the constant private
    it mirrored the literal 150 with a comment asking for exactly this export.

    Two copies of a layout constant is how a gutter drifts: change it here and
    the panel that mirrored it silently stops lining up with the rest of the
    family. Scale it at the call site, the way every other design-px number in
    this runtime is used.
]]
local LABEL_W = 150
M.LABEL_W = LABEL_W
function M.labelled(text, tooltipFn)
    imgui.Text('%s', text)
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
