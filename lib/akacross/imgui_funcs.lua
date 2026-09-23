local imgui_funcs = {}
imgui_funcs._VERSION = '0.2.5'  -- 0.2.4: segment text is an argument, never a printf format
imgui_funcs.__index = imgui_funcs

local imgui = require("akacross.mimgui")

local tempOffset = imgui.ImVec2(0, 0)
local currentlyDragging = nil

local offset = imgui.ImVec2(0, 0)
local boxPos = imgui.ImVec2(0, 0)
local newBoxPos = imgui.ImVec2(0, 0)

-- canStart is supplied by the registry after ImGui resolves window occlusion.
-- Omitted for older callers; existing captures still move when it is false.
-- Fourth result is true only on the capture edge, for one focus request.
function imgui_funcs.handleWindowDragging(menuId, pos, size, pivot, borderSize, mousePos, screenRes, dragging, titlebarHeight, canStart)
    if not imgui.IsMouseDown(0) then
        imgui_funcs.resetCurrentWindowDragging()
    end
    if not dragging then
        imgui_funcs.resetCurrentWindowDragging(menuId)
        return false, pos.x, pos.y
    end

    offset.x = size.x * pivot.x
    offset.y = size.y * pivot.y
    boxPos.x = pos.x - offset.x
    boxPos.y = pos.y - offset.y

    local inDragZone = mousePos.x >= boxPos.x and mousePos.x <= boxPos.x + size.x and
                       mousePos.y >= boxPos.y and mousePos.y <= boxPos.y + (titlebarHeight == -1 and size.y or titlebarHeight)

    local started = false
    if inDragZone and canStart ~= false and currentlyDragging == nil then
        if imgui.IsMouseClicked(0) and not imgui.IsAnyItemHovered() and not imgui.IsAnyItemActive() then
            currentlyDragging = menuId
            started = true
            tempOffset.x = mousePos.x - boxPos.x
            tempOffset.y = mousePos.y - boxPos.y
        end
    end

    if currentlyDragging == menuId then
        if imgui.IsMouseReleased(0) then
            tempOffset.x = 0
            tempOffset.y = 0
            currentlyDragging = nil
        else
            newBoxPos.x = mousePos.x - tempOffset.x
            newBoxPos.y = mousePos.y - tempOffset.y

            newBoxPos.x = math.max(borderSize / 2, math.min(newBoxPos.x, screenRes.x - size.x - borderSize / 2 + 0.5))
            newBoxPos.y = math.max(borderSize / 2, math.min(newBoxPos.y, screenRes.y - size.y - borderSize / 2 + 0.5))

            return true, newBoxPos.x + offset.x, newBoxPos.y + offset.y, started
        end
    end

    return false, pos.x, pos.y
end

function imgui_funcs.resetCurrentWindowDragging(menuId)
    if menuId ~= nil and currentlyDragging ~= menuId then return end
    currentlyDragging = nil
    tempOffset.x = 0
    tempOffset.y = 0
end

--[[
    What is left of a string once the colour tokens are gone.

    CHANGED - calcTextSize used to strip `{%x+}` while the draw path stripped
    `{........}` after folding 6-digit tokens to 8. Those two rules agree on
    {FF0000} and {FF0000FF} and disagree on {STANDART}: not all-hex, so the
    measure left its ten characters in the string while the draw removed them.

    Anything that measured a string in order to place it, then drew it, came out
    wrong by that much - autobind's ATM centres its Cash/Bank lines exactly this
    way and sat ~30px off, and calculateWindowSize below sized every window it
    measured too wide. One rule now, used by both.
]]
local function stripColorTokens(text)
    if not text:find('{', 1, true) then return text end
    return (text:gsub('{(%x%x%x%x%x%x)}', '{%1FF}'):gsub('{........}', ''))
end

function imgui_funcs.calcTextSize(text)
    return imgui.CalcTextSize(stripColorTokens(text))
end

function imgui_funcs.calculateWindowSize(lines, padding)
    local totalHeight = 0
    local maxWidth = 0
    local lineSpacing = imgui.GetTextLineHeightWithSpacing() - imgui.GetTextLineHeight()

    for _, text in ipairs(lines) do
        local textSize = imgui_funcs.calcTextSize(text)
        totalHeight = totalHeight + textSize.y + lineSpacing
        if textSize.x > maxWidth then
            maxWidth = textSize.x
        end
    end
    totalHeight = totalHeight - lineSpacing

    return maxWidth + padding.x * 2, totalHeight + padding.y * 2
end

-- ---- colored-text pipeline (hot path) -----------------------------------
-- TextColoredRGB runs for every colored label and every tooltip, almost
-- always with the SAME string as last frame. Parsing ({RRGGBB[AA]} tokens)
-- is therefore cached per unique string (segment colors as ready ImVec4s;
-- `false` = "use the style text color at draw time"), and plain strings
-- take a token-free fast path.

local BLACK_OUTLINE = imgui.ImVec4(0, 0, 0, 1)
local outlinePos = imgui.ImVec2(0, 0)

--[[
    The black 1px outline, drawn unconditionally.

    This used to be gated on SA-MP's chat display mode (SFAPI's ChatDisplayMode:
    0 OFF, 1 LIGHT = text with no background box, 2 FULL = with the box) and
    tested `== 2`, so the outline appeared in FULL and vanished in LIGHT - two
    modes that are both "chat is on". Cycling chat with F7 restyled every menu
    label and tooltip in the mod, for a reason no player could connect to the
    key they had just pressed.

    The gate is gone rather than corrected, because it was never load-bearing:
    every caller draws inside one of OUR ImGui windows - menu labels, locker
    lists, CustomTooltip - and never over the raw game world, so the player's
    chat setting has no bearing on whether this text is legible. It read as
    something carried forward rather than decided.

    The per-frame chat-mode cache went with it; it existed only to keep this
    branch off sampGetChatDisplayMode on a hot path.

    Cost: 5 text draws per segment instead of 1, now on every segment rather
    than only in FULL mode. That is what it already did for anyone whose chat
    sat in the default mode, so this is not a new worst case - just a consistent
    one. If it ever needs to be optional it should be a style setting, not a
    reading of an unrelated game option.
]]
--[[
    THE SEGMENT IS AN ARGUMENT, NEVER THE FORMAT STRING.

    mimgui binds TextColored straight through to the C variadic
    `igTextColored(const ImVec4 col, const char* fmt, ...)` (lib/mimgui/
    imgui.lua: `M.TextColored = lib.igTextColored`), so the second parameter
    IS a printf format. Passing `str` there hands arbitrary text to a
    conversion parser: every one of these five draws would read a `%s` in the
    string as a directive and go looking for an argument nobody pushed.

    Everything this function draws is user- or server-supplied. TextColoredRGB
    is what CustomTooltip renders with, and the tooltips carry vehicle names,
    place names and player names straight off the server; autobind's locker
    panel formats free text into it at lockers.lua:651 and :777. A player
    called `100%s` was all it took.

    The rest of this runtime already had the rule - vstorage.panel's cell()
    and scriptHelper's row text both pass "%s" and say why - and this is the
    shared function the rule was missing from.
]]
local function drawTextSegment(str, color)
    local pos = imgui.GetCursorPos()
    outlinePos.x, outlinePos.y = pos.x + 1, pos.y
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    outlinePos.x = pos.x - 1
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    outlinePos.x, outlinePos.y = pos.x, pos.y + 1
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    outlinePos.y = pos.y - 1
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    imgui.SetCursorPos(pos)
    imgui.TextColored(color, '%s', str)
end

-- cache entry: { segments = {str1, color1, str2, color2, ...} (flat pairs),
--               tail = string|nil, tailColor = ImVec4|false, visible = str }
local textSegmentCache = {}
local textSegmentCount = 0

local function parseColoredText(text)
    local cached = textSegmentCache[text]
    if cached then return cached end

    local norm = text:gsub('{(%x%x%x%x%x%x)}', '{%1FF}')
    local segments = {}
    local color = false
    local start = 1
    local a, b = norm:find('{........}', 1)
    while a do
        local chunk = norm:sub(start, a - 1)
        if #chunk > 0 then
            segments[#segments + 1] = chunk
            segments[#segments + 1] = color
        end
        local token = norm:sub(a + 1, b - 1)
        if token:upper() == 'STANDART' then
            color = false
        else
            local value = tonumber(token, 16)
            if value then
                color = imgui.ImVec4(
                    bit.band(bit.rshift(value, 24), 0xFF) / 255,
                    bit.band(bit.rshift(value, 16), 0xFF) / 255,
                    bit.band(bit.rshift(value, 8), 0xFF) / 255,
                    bit.band(value, 0xFF) / 255
                )
            end
        end
        start = b + 1
        a, b = norm:find('{........}', start)
    end

    cached = {
        segments = segments,
        tail = (#norm >= start) and norm:sub(start) or nil,
        tailColor = color,
        visible = norm:gsub('{........}', '')   -- same rule as stripColorTokens
    }

    -- bounded: high-cardinality dynamic strings (countdowns in labels)
    -- must not grow the cache forever
    if textSegmentCount >= 512 then
        textSegmentCache = {}
        textSegmentCount = 0
    end
    textSegmentCache[text] = cached
    textSegmentCount = textSegmentCount + 1
    return cached
end

local function applyAlignment(align, visibleText)
    if align and align ~= "left" then
        local textWidth = imgui.CalcTextSize(visibleText).x
        local availWidth = imgui.GetContentRegionAvail().x
        if align == "center" then
            imgui.SetCursorPosX(imgui.GetCursorPosX() + math.max((availWidth - textWidth) * 0.5, 0))
        elseif align == "right" then
            imgui.SetCursorPosX(imgui.GetCursorPosX() + math.max(availWidth - textWidth, 0))
        end
    end
end

function imgui_funcs.TextColoredRGB(text, align)
    -- fast path: no color tokens at all
    if not text:find('{', 1, true) then
        applyAlignment(align, text)
        drawTextSegment(text, imgui.GetStyle().Colors[imgui.Col.Text])
        return
    end

    local parsed = parseColoredText(text)
    applyAlignment(align, parsed.visible)

    local styleColor = imgui.GetStyle().Colors[imgui.Col.Text]
    local segments = parsed.segments
    for i = 1, #segments, 2 do
        drawTextSegment(segments[i], segments[i + 1] or styleColor)
        imgui.SameLine(nil, 0)
    end
    if parsed.tail then
        drawTextSegment(parsed.tail, parsed.tailColor or styleColor)
    else
        imgui.NewLine()
    end
end

-- CHANGED - was a bare global. This is a shared library required by six mods,
-- so every one of them was getting `customSizeButton` in its _G for a value
-- only this function reads.
local customSizeButton = imgui.ImVec2(0, 0)
function imgui_funcs.CustomButton(name, color, colorHovered, colorActive, textColor, size)
    local clr = imgui.Col
    imgui.PushStyleColor(clr.Button, color)
    imgui.PushStyleColor(clr.ButtonHovered, colorHovered)
    imgui.PushStyleColor(clr.ButtonActive, colorActive)
    imgui.PushStyleColor(clr.Text, textColor)
    if not size then 
        size = customSizeButton 
    end
    local result = imgui.Button(name, size)
    imgui.PopStyleColor(4)
    return result
end

local tooltipPadding = imgui.ImVec2(8, 8)   -- CHANGED - was a bare global
function imgui_funcs.CustomTooltip(tooltip)
    if imgui.IsItemHovered() and tooltip then
        imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, tooltipPadding)
        imgui.BeginTooltip()
        imgui_funcs.TextColoredRGB(tooltip)
        imgui.EndTooltip()
        imgui.PopStyleVar()
    end
end

--[[
    MOUSE CAPTURE, shared by the two rebind editors.

    Both akacross.keybinds (a mod's own chords) and akacross.controls_ui (the
    game's bindings) need "which mouse button was just pressed", and neither
    can get it the way it gets keys. Keyboard capture reads WM_KEYDOWN in
    onWindowMessage and consumes it, which keeps the press away from the game.
    Mouse presses do not arrive that way - and while a settings window is open
    the cursor module has already taken the mouse off the game - so the state
    ImGui has already collected is both sufficient and cheaper than a second
    window hook.

    EDGES, NOT LEVELS. io.MouseDown is a level, and a bind must fire once per
    press. Previous state is held here rather than in each caller so two
    editors in one window cannot both claim the same click.

    THE ARMING CLICK. ImGui buttons activate on RELEASE, so the click that arms
    a cell has already had its press consumed by the time capture starts, and
    the next press is a genuine bind. What still needs handling is the press
    this function reports: its release is still to come, and it will activate
    whatever widget sits under the cursor. Callers guard that with
    mouseAllUp() - see the swallow-until-release flag in controls_ui.

    THE WHEEL is a delta rather than a button, and ImGui will also scroll the
    window with it. Passing consumeWheel zeroes io.MouseWheel after reading, so
    a wheel binding does not also scroll the list out from under the row being
    bound. That only works if this is called BEFORE the scrolling region is
    drawn.
]]
local mousePrev = {false, false, false, false, false}

--- What the mouse did this frame, as an edge.
---@param consumeWheel boolean|nil zero io.MouseWheel after reading it
---@return number|nil button ImGui button index 0..4, on the press edge only
---@return number|nil wheel  io.MouseWheel when it moved and no button fired
function imgui_funcs.mouseCapture(consumeWheel)
    local io = imgui.GetIO()
    local pressed = nil
    for i = 0, 4 do
        local down = io.MouseDown[i] and true or false
        if down and not mousePrev[i + 1] then pressed = pressed or i end
        mousePrev[i + 1] = down
    end
    if pressed then return pressed, nil end

    local wheel = io.MouseWheel
    if wheel ~= 0 then
        if consumeWheel then io.MouseWheel = 0 end
        return nil, wheel
    end
    return nil, nil
end

--- True when no mouse button is held. The release edge a caller waits for
--- before it lets clicks reach widgets again.
---@return boolean
function imgui_funcs.mouseAllUp()
    local io = imgui.GetIO()
    for i = 0, 4 do
        if io.MouseDown[i] then return false end
    end
    return true
end

--- Forget the held state, so a freshly armed capture cannot inherit an edge
--- from before it was armed.
function imgui_funcs.mouseCaptureReset()
    local io = imgui.GetIO()
    for i = 0, 4 do mousePrev[i + 1] = io.MouseDown[i] and true or false end
end

function imgui_funcs.loadFontIcons(fileOrMemory, fontSize, min, max, fontdata)
    local config = imgui.ImFontConfig()
    config.MergeMode = true
    config.PixelSnapH = true
    local iconRanges = imgui.new.ImWchar[3](min, max, 0)
	if fileOrMemory then
		imgui.GetIO().Fonts:AddFontFromFileTTF(fontdata, fontSize, config, iconRanges)
	else
		imgui.GetIO().Fonts:AddFontFromMemoryCompressedBase85TTF(fontdata, fontSize, config, iconRanges)
	end
end

-- CHANGED - was the bare global IMGUI_ANIM_PROGRESS_BAR, created lazily on
-- every call. File-local now; behaviour unchanged.
local animProgressState = {}
function imgui_funcs.AnimProgressBar(label, int, int2, duration, size, color, color2)
	-- (rewritten without `then;` empty statements - those are Lua 5.2-only
	-- syntax that happened to parse under MoonLoader's 5.2-compat LuaJIT)
	local function bringFloatTo(from, to, start_time, duration)
		local timer = os.clock() - start_time
		if timer >= 0.00 and timer <= duration then
			local count = timer / (duration / int2)
			return from + (count * (to - from) / int2), timer, false
		end
		return (timer > duration) and to or from, timer, true
	end
    if int > int2 then imgui.TextColored(imgui.ImVec4(1,0,0,0.7),'error func imgui_funcs.AnimProgressBar(*),int > 100') return end
    if animProgressState[label] == nil then
        animProgressState[label] = {int = (int or 0), clock = 0}
    end
    local mf = math.floor
    local p = animProgressState[label];
    if (p['int']) ~= (int) then
        if p.clock == 0 then p.clock = os.clock() end
        local d = {bringFloatTo(p.int,int,p.clock,(duration or 2.25))}
        if d[1] > int  then
            if ((d[1])-0.01) < (int) then p.clock = 0; p.int = mf(d[1]-0.01) end
        elseif d[1] < int then
            if ((d[1])+0.01) > (int) then p.clock = 0; p.int = mf(d[1]+0.01) end
        end
        p.int = d[1];
    end
	local clr = imgui.Col
    imgui.PushStyleColor(clr.Text, imgui.ImVec4(0,0,0,0))
    imgui.PushStyleColor(clr.FrameBg, color) -- background color progress bar
    imgui.PushStyleColor(clr.PlotHistogram, color2) -- fill color progress bar
    imgui.ProgressBar(p.int / int2,size or imgui.ImVec2(-1,15))
    imgui.PopStyleColor(3)
end

return imgui_funcs
