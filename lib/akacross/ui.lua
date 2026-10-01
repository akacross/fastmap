--[[
    akacross.ui - the small UI helpers a mod with a settings panel needs:
    the Font Awesome icon lookup, the nine overlay pivots, and the colour
    editor that bridges an ImVec4 config field to ImGui's float[3]/[4].

    PROMOTED FROM wanted.ui, unchanged. It was written there to give that mod a
    seam of exactly zero against autobind (EXTRACTION.md step 5, the same call
    driving's settings module made), and nothing in it was ever about wanted
    lists - it is a colour picker, a pivot combo and an icon lookup. The moment
    vstorage needed the same three, the choice was one copy here or two copies
    drifting apart, and the copy that drifts is the copy that stops working.
    lib/wanted/ui.lua is now a re-export, so that mod's call sites are
    untouched.

    ICONS ARE TWO SEPARATE THINGS, AND THE FIRST BUILD GOT BOTH WRONG.

    1. The CODEPOINT TABLE (fAwesome) maps a name to a UTF-8 codepoint.
    2. The GLYPHS themselves live in fa-solid-900.ttf, which must be MERGED
       into the ImGui font atlas next to the text face.

    Miss either and every icon renders as ImGui's fallback character - which is
    literally '?'. That is what put rows of question marks in the wanted list
    on the first in-game run.

    It must be fAwesome5, not fAwesome6. autobind ships fa-solid-900.ttf, which
    is Font Awesome 5, and the two tables do not even use the same key naming:
    fAwesome5 has ICON_FA_STAR, while fAwesome6 keys are bare (TROPHY_STAR,
    PODIUM_STAR, ...) with no ICON_FA_ prefix, so ICON_FA_STAR is nil there.
    Their ranges disagree too - 0xF000..0xF83E against 0x22..0xF8FF.

    Both halves are soft: a missing table or a missing TTF leaves `available`
    false, and callers fall back to text rather than drawing junk. The ENTRY
    merges the TTF into its own atlas; this module only reports what is needed
    and whether it is there.
]]
local M = { _VERSION = '0.3.2' }

local imgui = require('akacross.mimgui')
local ffi = require('ffi')
local new, str = imgui.new, ffi.string

-- ------------------------------------------------------------------- icons
local fa
do
    local ok, mod = pcall(require, 'fAwesome5')
    if ok and type(mod) == 'table' and mod.ICON_FA_STAR then fa = mod end
end

--[[
    The glyph file the codepoints above actually index into.

    `getWorkingDirectory` is a MoonLoader native and this is a LIBRARY, loaded
    at require time by whatever pulls it in - including a host test, where the
    native does not exist and a bare call is an error in the main chunk that
    takes the requiring module down with it. Asked the same way every other
    native in this family is asked: through a pcall, with a state rather than a
    crash for an answer. No path means no icon font, which `available` already
    knows how to be false about.
]]
M.iconFont = nil
do
    local ok, dir = pcall(function() return _G['getWorkingDirectory']() end)
    if ok and type(dir) == 'string' and dir ~= '' then
        M.iconFont = dir .. '\\resource\\fonts\\fa-solid-900.ttf'
    end
end

local haveFont = false
if M.iconFont then
    local f = io.open(M.iconFont, 'rb')
    if f then haveFont = true; f:close() end
end

--- True only when BOTH halves are present. Callers must degrade to text when
--- this is false - drawing a codepoint with no glyph behind it is what
--- produces '?'.
M.available = (fa ~= nil) and haveFont
M.fa = fa
M.minRange = fa and fa.min_range or 0xF000
M.maxRange = fa and fa.max_range or 0xF83E

--- Why icons are unavailable, for a one-line startup warning. nil when they are
--- fine. Keyed on `available` first so it stays consistent with it, rather than
--- re-deriving from the probes and disagreeing.
function M.unavailableReason()
    if M.available then return nil end
    if not fa then return 'fAwesome5 (lib/fAwesome5.lua) is missing' end
    if not M.iconFont then return 'the working directory could not be read' end
    if not haveFont then return ('the glyph file is missing (%s)'):format(M.iconFont) end
    return 'icons are disabled'
end

local iconCache = {}

--- "STAR" -> the glyph, or "" when icons are unavailable. Empty rather than
--- "?": an absent icon should leave a gap, not print punctuation that looks
--- like corrupted data. Memoized - the overlay asks for the star once per
--- charge per entry per frame.
function M.icon(name)
    local cached = iconCache[name]
    if cached then return cached end
    cached = (M.available and fa and fa['ICON_FA_' .. name]) or ''
    iconCache[name] = cached
    return cached
end

--- Test seam: force availability and drop the memoized glyphs.
--- Production never calls this - `available` is decided once, at load, and the
--- cache is only valid for as long as that answer holds.
function M._setAvailableForTest(v)
    M.available = v and (fa ~= nil)
    iconCache = {}
end

-- ------------------------------------------------------------------ pivots
-- The nine anchor points a draggable overlay can be pinned to. The pivot is
-- what makes an auto-sized window grow in a sensible direction: the wanted
-- list defaults to Bottom-Center, so new entries push the list upward from a
-- fixed bottom edge instead of walking the whole window down the screen.
M.pivotTypes = {
    {name = 'Top-Left',      value = imgui.ImVec2(0.0, 0.0), icon = M.icon('ARROW_LEFT')},
    {name = 'Top-Center',    value = imgui.ImVec2(0.5, 0.0), icon = M.icon('ARROW_UP')},
    {name = 'Top-Right',     value = imgui.ImVec2(1.0, 0.0), icon = M.icon('ARROW_RIGHT')},
    {name = 'Center-Left',   value = imgui.ImVec2(0.0, 0.5), icon = M.icon('ARROW_LEFT')},
    {name = 'Center',        value = imgui.ImVec2(0.5, 0.5), icon = M.icon('SQUARE')},
    {name = 'Center-Right',  value = imgui.ImVec2(1.0, 0.5), icon = M.icon('ARROW_RIGHT')},
    {name = 'Bottom-Left',   value = imgui.ImVec2(0.0, 1.0), icon = M.icon('ARROW_LEFT')},
    {name = 'Bottom-Center', value = imgui.ImVec2(0.5, 1.0), icon = M.icon('ARROW_DOWN')},
    {name = 'Bottom-Right',  value = imgui.ImVec2(1.0, 1.0), icon = M.icon('ARROW_RIGHT')}
}

function M.comparePivots(a, b)
    return a.x == b.x and a.y == b.y
end

function M.findPivotIndex(pivot)
    for _, p in ipairs(M.pivotTypes) do
        if M.comparePivots(p.value, pivot) then
            return p.name .. ' ' .. p.icon
        end
    end
    return 'Unknown'
end

-- ------------------------------------------------------------------ colors
--[[
    editColor(label, buf, colorVec, displayLabel, useAlpha)

    ImGui's colour editors want a float[3]/[4]; the config stores an ImVec4
    because that is what the style pusher and cjc both take. This copies in,
    draws, and copies back only on a change, so the buffer is scratch and the
    ImVec4 stays the single source of truth.

    Returns true when the user actually moved something, so the caller can
    resync a dependent widget (the alpha sliders) on the same frame.
]]
function M.editColor(label, buf, colorVec, displayLabel, useAlpha)
    buf[0], buf[1], buf[2] = colorVec.x, colorVec.y, colorVec.z
    if useAlpha then buf[3] = colorVec.w end

    local flags = imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel
        + (useAlpha and imgui.ColorEditFlags.AlphaBar or 0)
    -- The FUNCTION is picked, then called once. `useAlpha and f(...) or g(...)`
    -- reads like a ternary and is not one: a colour editor returns whether the
    -- user CHANGED it, so on every frame they are not dragging it the first
    -- call returns false and the `or` arm runs the second editor as well -
    -- two swatches, the second wrapping onto its own line. hud shipped exactly
    -- that bug (1.4.42); this form cannot have it, because a function value is
    -- never false.
    local editor = useAlpha and 'ColorEdit4' or 'ColorEdit3'

    local changed = false
    if imgui[editor](label .. displayLabel, buf, flags) then
        colorVec.x, colorVec.y, colorVec.z = buf[0], buf[1], buf[2]
        if useAlpha then colorVec.w = buf[3] end
        changed = true
    end
    imgui.SameLine()
    imgui.Text(displayLabel)
    return changed
end


-- ------------------------------------------------------------------- fonts
--[[
    fontCombo(id, current, width) -> the name the user chose, or nil

    A FONT PICKER, shared because both settings menus had the same text box and
    the same problem with it: a font name is free text, and free text in that
    field has exactly two outcomes that are not the one the user wanted. Type a
    name that is not installed and the two renderers substitute SEPARATELY, by
    different rules, and draw different typefaces in the same HUD. Type the name
    of a symbol font - `Webdings` is on every machine this runs on - and ImGui
    bakes a face with no glyphs in it and ImDrawList::AddText dereferences a
    null. That one was a SIGSEGV, and akacross.draw_imgui now refuses the bake,
    but refusing it is a consolation prize: the point of a list is that the
    question never gets asked.

    THE TEXT BOX DOES NOT GO AWAY, it moves inside. A combo that only offers
    what akacross.fonts can vouch for would strand every config already naming
    something else - the name would be visible and not retypeable. So the popup
    is a filter box over a list: typing narrows the list, Enter commits whatever
    was typed verbatim, and clicking a row commits that row.

    The list is `fonts.families()`, which is every family whose name was read
    out of its own file and which resolves back to that same file - see the
    round-trip note there. Everything in it is therefore guaranteed to render as
    its own label under both renderers, which is the entire promise a picker
    makes.
]]
local fonts = require('akacross.fonts')

local FILTER_LEN = 48
local filterBufs = {}

local function filterBuf(id)
    local buf = filterBufs[id]
    if not buf then
        buf = new.char[FILTER_LEN]()
        filterBufs[id] = buf
    end
    return buf
end

--[[
    Case-insensitive `contains`, with the needle's magic characters defanged.

    `string.find(hay, needle, 1, true)` is the plain-text search and it is what
    this needs - a font name has `+` and `(` in it often enough (`Segoe UI
    Symbol`, `Noto Sans CJK JP`, anything with a `-`) that a pattern search
    would either raise or quietly match the wrong thing.
]]
local function matches(name, needle)
    if needle == '' then return true end
    return name:lower():find(needle:lower(), 1, true) ~= nil
end

function M.fontCombo(id, current, width)
    current = tostring(current or '')
    local picked = nil

    if width then imgui.PushItemWidth(width) end
    --[[
        The PREVIEW is what is stored, not what is listed. A config naming a
        font that is not in the list still reads back as itself rather than as
        a blank or as the first row - the user has to be able to see what they
        have before deciding to change it.
    ]]
    if imgui.BeginCombo(id, current ~= '' and current or '<none>') then
        local buf = filterBuf(id)
        --[[
            -1 IS "FILL WHAT IS LEFT", AND IT IS THE ONLY WIDTH THAT HOLDS STILL.

            The combo popup sizes itself to its contents, so a child whose
            width is derived from the popup's own width is a feedback loop.
            `GetWindowWidth() - 16` subtracted the padding and forgot the
            scrollbar: once the list is long enough to scroll, the box came
            out a scrollbar wider than the space it had, the popup grew to
            fit it, and the next frame asked for more - 6px a frame until it
            hit the edge of the screen. -1 is measured against the content
            region, which already excludes both, so it fills the popup and
            never pushes on it.
        ]]
        imgui.PushItemWidth(-1)
        if imgui.InputText(id .. 'flt', buf, FILTER_LEN,
                           imgui.InputTextFlags.EnterReturnsTrue) then
            -- Enter commits the typed text AS TYPED. This is the escape hatch
            -- for a font the list cannot vouch for, and it must not be
            -- second-guessed - the old text box accepted anything and so does
            -- this.
            local typed = str(buf)
            if typed ~= '' then picked = typed end
        end
        imgui.PopItemWidth()
        if imgui.IsWindowAppearing() then imgui.SetKeyboardFocusHere(-1) end

        imgui.Separator()

        --[[
            ONE ID PER ROW, and the first version got this wrong in a way that
            looked like it worked.

            `name .. '##' .. id` reads like "this row, in this combo" and is
            not: ImGui takes everything after the FIRST `##` as the id, so
            every row in the list resolved to the same id - the combo's. Rows
            highlighted on hover, because hovering is a rectangle test, and
            then nothing could be clicked, because fifty-two widgets sharing
            one id is one widget. The row index is what makes them distinct;
            the popup is its own window and therefore its own id scope, so it
            does not need the combo's id as well.
        ]]
        local needle = str(buf)
        local list = fonts.families()
        local shown = 0
        for i = 1, #list do
            local name = list[i].name
            if matches(name, needle) then
                shown = shown + 1
                if imgui.Selectable(name .. '##row' .. i, name == current) then
                    picked = name
                end
            end
        end

        --[[
            An empty list is a REAL state and a confusing one to meet in
            silence: akacross.fonts offers only families it can round-trip, so
            a machine whose Fonts directory it cannot read, or a filter that
            matches nothing, both arrive here. Saying which is which is the
            difference between "the menu is broken" and "type the name".
        ]]
        if shown == 0 then
            imgui.TextDisabled(#list == 0
                and 'No fonts could be listed - type a name above'
                or 'No match - press Enter to use it anyway')
        end

        imgui.EndCombo()
    end
    if width then imgui.PopItemWidth() end

    -- Nothing is reported for a pick that changes nothing, so a caller can
    -- rebuild its font on the truth of the return value alone.
    if picked == nil or picked == current then return nil end
    return picked
end

return M
