--[[
    akacross.notifications - toasts and modal notices for one mod's ImGui frame.

    WHAT THE OLD VERSION COST, AND WHY THIS ONE IS SHAPED THE WAY IT IS

    1. Two ImGui WINDOWS per toast, each with a new name ("NotificationIcon_7",
       "NotificationText_7"). ImGui never frees a window it has seen, so every
       toast a session raised stayed in the context's window list for good,
       and several per-frame passes in NewFrame/EndFrame walk that list. A mod
       that toasts periodically (autobind's random messages) got a little
       slower with every toast. Toasts are now plain draw-list geometry:
       no windows, no IDs, nothing ImGui keeps.
    2. About fifteen ImVec2/ImVec4 allocations per toast per frame, plus a
       GetColorU32Vec4 call per colour. The render path now reuses four
       scratch vectors and packs colours as integers.
    3. Four PNG decodes on the frame of the first toast (84px PNGs still
       carrying an ICC profile and an XMP packet), and 67 KB of escaped string
       literals that every mod's Lua state parsed at load. The icons are one
       DXT5 atlas now (notifications.dds, next to this file), created on
       first use with no decode. See lib/akacross/test/build_notifications_atlas.py.
    4. Text was positioned and scaled every frame. Each toast now measures its
       text once, and again only when the font, its size or the badge changes.

    Behaviour that changed on purpose:
    - A toast's clock starts when it is first DRAWN (imgui.GetTime), not when
      it is raised. A toast raised while the mod's frame is hidden waits for
      the frame instead of expiring unseen, and the clock pauses with it.
    - Raising a toast identical to one on screen restarts that toast and shows
      a count ("x3") instead of stacking copies.
    - At most `maxVisible` toasts are shown; a new one pushes the oldest out.
    - Modals queue and show one at a time. They used to open at the same
      centred spot on top of each other. A modal with no duration stays until
      its button is pressed.
    - Text wraps to the card instead of running off its edge.

    This runtime deliberately owns no OnFrame subscription. Callers place
    RenderNotifications before their regular windows (passive toasts, drawn on
    the background list, so they never cover the mod's own menus) and
    RenderModalNotifications after them (focused modal content). That keeps
    one render pass per mod and lets the mod's cursor manager own modal input.
]]

local imgui = require("akacross.mimgui")
local bit = require("bit")

local M = {}

local bor, lshift = bit.bor, bit.lshift
local floor, min, max, exp = math.floor, math.min, math.max, math.exp

-- ---------------------------------------------------------------------------
-- The atlas. The layout is build_notifications_atlas.py's contract: 256x256,
-- a 2x2 grid of 128px cells (error, info / success, warn), white texels with
-- the glyph in alpha, so every icon is tinted at draw time.
-- ---------------------------------------------------------------------------
local ATLAS_FILE = "notifications.dds"
local ATLAS_CELL_UV = 0.5 -- 128 / 256

--[[
    Shipped next to this file, so it travels through the same manifest as the
    code that knows its layout (lib/akacross/test/manifest.lua picks it up
    from SHIPS). The manifest reads this table out of the file, so the path
    stays a literal.
]]
local SHIPS = { "akacross/notifications.dds" } -- luacheck: ignore

local atlasPath do
    local source = debug.getinfo(1, "S").source
    local dir = source:sub(1, 1) == "@" and source:sub(2):match("^(.*[/\\])")
    if dir then
        atlasPath = dir .. ATLAS_FILE
    elseif type(getWorkingDirectory) == "function" then
        atlasPath = getWorkingDirectory() .. "\\lib\\akacross\\" .. ATLAS_FILE
    end
end

-- ---------------------------------------------------------------------------
-- Colours, packed once as ImGui's ABGR u32 without the alpha byte. withAlpha
-- adds the alpha per draw, so fading costs two integer ops and no allocation.
-- ---------------------------------------------------------------------------
local function rgb(r, g, b)
    return bor(lshift(floor(b * 255 + 0.5), 16), lshift(floor(g * 255 + 0.5), 8), floor(r * 255 + 0.5))
end

local function withAlpha(rgb24, a)
    if a <= 0 then return 0 end
    local c = bor(lshift(floor((a > 1 and 1 or a) * 255 + 0.5), 24), rgb24)
    return c < 0 and c + 4294967296 or c -- bit ops are signed; ImU32 is not
end

local THEME = {
    card = rgb(0.10, 0.10, 0.11), cardAlpha = 0.96,
    shadow = rgb(0, 0, 0), shadowAlpha = 0.30,
    title = rgb(0.96, 0.96, 0.97),
    body = rgb(0.76, 0.77, 0.80),
    track = rgb(1, 1, 1), trackAlpha = 0.08,
    dim = rgb(0, 0, 0), dimAlpha = 0.55,
}

-- cell: the icon's index in the atlas
local STYLES = {}
local function defineStyle(name, cell, r, g, b)
    STYLES[name] = {name = name, cell = cell, accent = rgb(r, g, b), r = r, g = g, b = b}
end
defineStyle("error", 0, 1.00, 0.36, 0.36)
defineStyle("info", 1, 0.33, 0.70, 0.98)
defineStyle("success", 2, 0.30, 0.84, 0.42)
defineStyle("warn", 3, 1.00, 0.78, 0.26)

-- ---------------------------------------------------------------------------
-- Options. Lengths are in units of a 14px font: the card follows whatever
-- font the mod draws with, so a mod with a larger UI scale gets a larger card.
-- ---------------------------------------------------------------------------
local options = {
    position = "bottom-right", -- bottom-right | bottom-left | top-right | top-left
    width = 320,
    marginX = 16,
    marginY = 44,
    gap = 8,
    maxVisible = 5,
    defaultDuration = 5.0,
    modalWidth = 380,
}

local ENTER, LEAVE = 0.20, 0.18 -- animation lengths, seconds
local FLT_MAX = 3.402823466e+38

-- ---------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------
local toasts = {}  -- oldest first; the newest sits nearest the anchor
local modals = {}  -- FIFO; modals[1] is the one on screen
local nextId = 1
local lastTime = nil

local initialized = false
local atlas = nil  -- texture, or false when it could not be created
local v1, v2, uv0, uv1 -- scratch ImVec2s, reused by every draw call
local addText -- ImDrawList's text-with-font method; its name differs by build
-- Lines go to the script's logger (akacross.log: moonloader.log for warnings
-- and errors, logs\akacross.log for info and above); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('notifications') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[notifications] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


local function log(message)
    L.line(message)
end

local function loadAtlas()
    if not atlasPath then atlas = false; return end
    local file = io.open(atlasPath, "rb")
    if not file then
        atlas = false
        log("icon atlas missing, drawing plain markers: " .. atlasPath)
        return
    end
    file:close()
    local ok, texture = pcall(imgui.CreateTextureFromFile, atlasPath)
    atlas = ok and texture or false
    if not atlas then log("icon atlas could not be loaded: " .. tostring(texture)) end
end

--- Create the icon atlas and the scratch vectors. Needs the render device, so
--- call it from a frame; the render functions call it themselves. Returns true
--- the first time only.
local function Initialize()
    if initialized then return false end
    initialized = true
    v1, v2 = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
    uv0, uv1 = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
    loadAtlas()
    return true
end

-- ---------------------------------------------------------------------------
-- Raising and dismissing
-- ---------------------------------------------------------------------------
local function toText(value)
    if value == nil then return "" end
    return type(value) == "string" and value or tostring(value)
end

local function leave(toast)
    if not toast.leaving then toast.leaving = true; toast.leftAt = nil end
end

local function AddNotification(title, text, style, duration)
    title, text = toText(title), toText(text)
    style = STYLES[style] and style or "info"
    duration = tonumber(duration) or options.defaultDuration

    -- the same message again: restart the one on screen and count it
    for i = #toasts, 1, -1 do
        local t = toasts[i]
        if not t.leaving and t.style == style and t.title == title and t.text == text then
            t.count = t.count + 1
            t.duration = max(t.duration, duration)
            t.restart = true
            t.layoutKey = nil -- the count badge takes room from the title
            return t.id
        end
    end

    local id = nextId
    nextId = nextId + 1
    toasts[#toasts + 1] = {
        id = id, title = title, text = text, style = style, duration = duration,
        count = 1,
        shownAt = nil,   -- first frame drawn; drives the enter animation
        startedAt = nil, -- when the countdown (re)started
        y = nil,         -- animated position
    }

    -- keep the visible stack bounded: the oldest live toast makes way
    local live = 0
    for i = #toasts, 1, -1 do
        if not toasts[i].leaving then
            live = live + 1
            if live > options.maxVisible then leave(toasts[i]) end
        end
    end
    -- a burst between frames must not pile up leaving toasts without bound
    while #toasts > options.maxVisible * 2 + 4 do table.remove(toasts, 1) end
    return id
end

local function AddModalNotification(title, text, button, style, duration)
    local id = nextId
    nextId = nextId + 1
    modals[#modals + 1] = {
        id = id, title = toText(title), text = toText(text),
        button = toText(button ~= nil and button or "Close") .. "##akx_notify_modal",
        style = STYLES[style] and style or "info",
        duration = tonumber(duration), -- nil: stays until the button is pressed
        startedAt = nil,
    }
    return id
end

--- Dismiss a toast (it animates out) or a modal (it closes). Returns true when
--- the id was found.
local function Dismiss(id)
    for _, t in ipairs(toasts) do
        if t.id == id then leave(t); return true end
    end
    for i, m in ipairs(modals) do
        if m.id == id then table.remove(modals, i); return true end
    end
    return false
end

--- Dismiss every toast and modal.
local function Clear()
    for _, t in ipairs(toasts) do leave(t) end
    for i = #modals, 1, -1 do modals[i] = nil end
end

--- Change layout options (see `options` above); unknown keys and values of
--- the wrong type are ignored.
local function SetOptions(opts)
    if type(opts) ~= "table" then return end
    for k, v in pairs(opts) do
        if options[k] ~= nil and type(v) == type(options[k]) then options[k] = v end
    end
    for _, t in ipairs(toasts) do t.layoutKey = nil end
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------
local function easeOut(x)
    x = 1 - x
    return 1 - x * x * x
end

local function clamp01(x)
    return x < 0 and 0 or (x > 1 and 1 or x)
end

local function fillRect(dl, x1, y1, x2, y2, col, rounding, corners)
    v1.x, v1.y, v2.x, v2.y = x1, y1, x2, y2
    dl:AddRectFilled(v1, v2, col, rounding, corners)
end

local function drawText(dl, font, size, x, y, col, s, wrap)
    v1.x, v1.y = x, y
    addText(dl, font, size, v1, col, s, nil, wrap or 0)
end

-- One cell of the atlas, tinted; a plain disc when there is no atlas.
local function drawIcon(dl, style, x, y, size, col)
    if atlas then
        local cell = style.cell
        local u, v = (cell % 2) * ATLAS_CELL_UV, floor(cell / 2) * ATLAS_CELL_UV
        v1.x, v1.y, v2.x, v2.y = x, y, x + size, y + size
        uv0.x, uv0.y, uv1.x, uv1.y = u, v, u + ATLAS_CELL_UV, v + ATLAS_CELL_UV
        dl:AddImage(atlas, v1, v2, uv0, uv1, col)
    else
        v1.x, v1.y = x + size * 0.5, y + size * 0.5
        dl:AddCircleFilled(v1, size * 0.4, col, 24)
    end
end

--[[
    Layout, measured once per toast and again only when something it depends
    on changes: the font, its size, the card width, or the count badge. All
    lengths are pixels at the current font size.
]]
local function layout(t, font, fs, u)
    local key = fs * 1e6 + options.width * 10 + t.count
    if t.layoutKey == key and t.layoutFont == font then return end
    t.layoutKey, t.layoutFont = key, font

    local w = floor(options.width * u + 0.5)
    local pad = 12 * u
    local iconSize = 30 * u
    local textX = pad + iconSize + 10 * u
    local textW = w - textX - pad

    t.badge = t.count > 1 and ("x" .. t.count) or nil
    t.badgeW = t.badge and font:CalcTextSizeA(fs, FLT_MAX, 0, t.badge).x + 8 * u or 0
    local titleH = t.title ~= "" and font:CalcTextSizeA(fs, FLT_MAX, textW - t.badgeW, t.title).y or 0
    local bodyH = t.text ~= "" and font:CalcTextSizeA(fs, FLT_MAX, textW, t.text).y or 0
    local gap = (titleH > 0 and bodyH > 0) and 3 * u or 0
    local textH = titleH + gap + bodyH

    t.w, t.h = w, max(iconSize, textH) + pad * 2 + 4 * u -- 4u: the progress line
    t.pad, t.iconSize, t.textX, t.textW = pad, iconSize, textX, textW
    t.titleH, t.bodyY = titleH, titleH + gap
    -- short text centres on the icon; a tall body centres the icon instead
    t.textY = pad + max(0, (iconSize - textH) * 0.5)
    t.iconY = pad + max(0, (textH - iconSize) * 0.5)
end

local function drawToast(dl, font, fs, t, x, y, alpha, remaining, u)
    local style = STYLES[t.style]
    local w, h = t.w, t.h
    local r = 7 * u

    -- shadow, card, a hairline of the accent round the edge
    fillRect(dl, x - 1, y + u, x + w + 1, y + h + 3 * u,
        withAlpha(THEME.shadow, THEME.shadowAlpha * alpha), r + 1, 15)
    fillRect(dl, x, y, x + w, y + h, withAlpha(THEME.card, THEME.cardAlpha * alpha), r, 15)
    v1.x, v1.y, v2.x, v2.y = x + 0.5, y + 0.5, x + w - 0.5, y + h - 0.5
    dl:AddRect(v1, v2, withAlpha(style.accent, 0.30 * alpha), r, 15, 1)

    drawIcon(dl, style, x + t.pad, y + t.iconY, t.iconSize, withAlpha(style.accent, alpha))

    local tx, ty = x + t.textX, y + t.textY
    if t.titleH > 0 then
        drawText(dl, font, fs, tx, ty, withAlpha(THEME.title, alpha), t.title, t.textW - t.badgeW)
    end
    if t.badge then
        drawText(dl, font, fs, x + w - t.pad - t.badgeW + 8 * u, ty, withAlpha(style.accent, alpha), t.badge)
    end
    if t.text ~= "" then
        drawText(dl, font, fs, tx, ty + t.bodyY, withAlpha(THEME.body, alpha), t.text, t.textW)
    end

    -- time left, as a thin line along the bottom, inside the rounded corners
    local px1, px2 = x + r, x + w - r
    local py = y + h - 5 * u
    local ph = max(1, floor(2 * u + 0.5))
    fillRect(dl, px1, py, px2, py + ph, withAlpha(THEME.track, THEME.trackAlpha * alpha), 0, 0)
    if remaining > 0 then
        fillRect(dl, px1, py, px1 + (px2 - px1) * remaining, py + ph, withAlpha(style.accent, 0.9 * alpha), 0, 0)
    end
end

--[[
    THE SHARED STACK. Every mod stacks from the same corner, so two mods
    toasting at once used to draw over each other. When the overlay host is
    running, each mod reports its toasts' heights to it once a frame and gets
    back each toast's distance from the corner, counting every newer toast of
    every mod (akacross.overlay_toasts). Placing, animating and drawing stay
    here. Without a host (or with an older one) the stack is this mod's own,
    as before.
]]
local stackClient -- nil: not built yet; false: no overlay runtime here
local reportParts, offsets = {}, {}
local reported = false -- whether the host holds a report from us to retire

local function sharedStack()
    if stackClient == nil then
        stackClient = false
        if type(import) == "function" and type(script) == "table" then
            local ok, mod = pcall(require, "akacross.overlay_client")
            if ok and type(mod) == "table" and mod.new then
                local built, client = pcall(mod.new, "notifications", 0, {log = function() end})
                if built and client and client.toasts then stackClient = client end
            end
        end
    end
    return stackClient or nil
end

--- Send this frame's report; true when `offsets` now holds the host's answer.
local function exchange(corner, count)
    local client = sharedStack()
    if not client or (count == 0 and not reported) then return false end
    for k = count + 1, #reportParts do reportParts[k] = nil end
    local answer = client:toasts(corner, table.concat(reportParts, ",", 1, count))
    reported = answer ~= nil and count > 0
    if not answer or count == 0 then return false end
    for k in pairs(offsets) do offsets[k] = nil end
    for id, offset in answer:gmatch("(%d+):([^,]+)") do
        offsets[tonumber(id)] = tonumber(offset)
    end
    return true
end

local function RenderNotifications()
    local n = #toasts
    if n == 0 then
        if reported then exchange(options.position, 0) end
        return
    end
    Initialize()

    local now = imgui.GetTime()
    local dt = lastTime and min(max(now - lastTime, 0), 0.1) or 0
    lastTime = now

    local dl = imgui.GetBackgroundDrawList()
    if not addText then
        addText = dl.AddTextFontPtr or dl.AddText_FontPtr
        if not addText then return end
    end
    local font = imgui.GetFont()
    local fs = imgui.GetFontSize()
    local u = max(0.75, fs / 14)
    local display = imgui.GetIO().DisplaySize
    local sw, sh = display.x, display.y

    local pos = options.position
    local fromTop = pos == "top-right" or pos == "top-left"
    local fromLeft = pos == "bottom-left" or pos == "top-left"
    local gap = options.gap * u
    local follow = 1 - exp(-dt * 14)

    -- pass 1, newest first: timers, animation state, and the room each takes
    local count = 0
    for i = n, 1, -1 do
        local t = toasts[i]
        layout(t, font, fs, u)

        if not t.shownAt then t.shownAt, t.startedAt = now, now end
        if t.restart then t.startedAt, t.restart = now, nil end
        local remaining = t.duration > 0 and 1 - (now - t.startedAt) / t.duration or 1
        if remaining <= 0 then leave(t); remaining = 0 end

        local vanish = 1
        if t.leaving then
            t.leftAt = t.leftAt or now
            vanish = 1 - clamp01((now - t.leftAt) / LEAVE)
        end

        if vanish <= 0 then
            table.remove(toasts, i)
        else
            t.remaining = remaining
            t.alpha = easeOut(clamp01((now - t.shownAt) / ENTER)) * vanish
            -- a leaving toast gives its room back as it fades, so the stack
            -- closes smoothly instead of jumping
            t.room = (t.h + gap) * (t.leaving and easeOut(vanish) or 1)
            count = count + 1
            reportParts[count] = ("%d:%.1f"):format(t.id, t.room)
        end
    end

    local shared = exchange(pos, count)

    -- pass 2, newest first: place against the corner and draw
    local anchor = fromTop and options.marginY * u or sh - options.marginY * u
    local cursor = 0
    for i = #toasts, 1, -1 do
        local t = toasts[i]
        local offset = shared and offsets[t.id] or cursor
        cursor = cursor + t.room
        local target = fromTop and anchor + offset or anchor - offset - t.h
        t.y = t.y and t.y + (target - t.y) * follow or target

        local alpha = t.alpha
        local slide = (1 - alpha) * t.w * 0.25
        local x = fromLeft and (options.marginX * u - slide) or (sw - options.marginX * u - t.w + slide)
        drawToast(dl, font, fs, t, floor(x + 0.5), floor(t.y + 0.5), alpha, t.remaining, u)
    end
    if toasts[1] == nil then lastTime = nil end
end

-- ---------------------------------------------------------------------------
-- Modals: one real window (it has a button), reused, so ImGui holds exactly
-- one window for them however many are raised.
-- ---------------------------------------------------------------------------
local MODAL_FLAGS
local modalColors = {} -- ImVec4s per style, built once

local function modalPalette(style)
    local c = modalColors[style.name]
    if c then return c end
    local r, g, b = style.r, style.g, style.b
    c = {
        bg = imgui.ImVec4(0.10, 0.10, 0.11, 0.98),
        border = imgui.ImVec4(r, g, b, 0.45),
        title = imgui.ImVec4(0.96, 0.96, 0.97, 1),
        body = imgui.ImVec4(0.80, 0.81, 0.84, 1),
        button = imgui.ImVec4(r * 0.75, g * 0.75, b * 0.75, 0.90),
        hover = imgui.ImVec4(r * 0.88, g * 0.88, b * 0.88, 1),
        active = imgui.ImVec4(r * 0.62, g * 0.62, b * 0.62, 1),
        buttonText = imgui.ImVec4(1, 1, 1, 1),
    }
    modalColors[style.name] = c
    return c
end

local function RenderModalNotifications()
    local m = modals[1]
    if not m then return end
    Initialize()

    local now = imgui.GetTime()
    if not m.startedAt then m.startedAt, m.focus = now, true end
    if m.duration and m.duration > 0 and now - m.startedAt >= m.duration then
        table.remove(modals, 1)
        return
    end

    if not MODAL_FLAGS then
        local f = imgui.WindowFlags
        MODAL_FLAGS = f.NoTitleBar + f.NoResize + f.NoMove + f.NoCollapse
            + f.NoSavedSettings + f.NoScrollbar + f.AlwaysAutoResize
    end
    local style = STYLES[m.style]
    local c = modalPalette(style)

    local fs = imgui.GetFontSize()
    local u = max(0.75, fs / 14)
    local display = imgui.GetIO().DisplaySize
    local sw, sh = display.x, display.y
    local alpha = max(0.05, easeOut(clamp01((now - m.startedAt) / ENTER)))
    local pad = 18 * u
    local contentW = floor(options.modalWidth * u + 0.5) - pad * 2

    -- dim the game behind every window; the mod's own menus stay readable
    fillRect(imgui.GetBackgroundDrawList(), 0, 0, sw, sh, withAlpha(THEME.dim, THEME.dimAlpha * alpha), 0, 0)

    v1.x, v1.y, v2.x, v2.y = sw * 0.5, sh * 0.5, 0.5, 0.5
    imgui.SetNextWindowPos(v1, imgui.Cond.Always, v2)
    if m.focus then imgui.SetNextWindowFocus(); m.focus = nil end

    imgui.PushStyleVarFloat(imgui.StyleVar.Alpha, alpha)
    imgui.PushStyleVarFloat(imgui.StyleVar.WindowRounding, 8 * u)
    imgui.PushStyleVarFloat(imgui.StyleVar.FrameRounding, 6 * u)
    v1.x, v1.y = pad, 16 * u
    imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, v1)
    imgui.PushStyleColor(imgui.Col.WindowBg, c.bg)
    imgui.PushStyleColor(imgui.Col.Border, c.border)

    local closed = false
    if imgui.Begin("##akx_notify_modal", nil, MODAL_FLAGS) then
        local wdl = imgui.GetWindowDrawList()
        local p = imgui.GetCursorScreenPos()
        local px, py = p.x, p.y
        local iconSize = 30 * u
        local titleX = iconSize + 10 * u
        local wrapAt = pad + contentW -- wrap positions are window-local

        -- the icon beside the title, the two centred on each other
        drawIcon(wdl, style, px, py, iconSize, withAlpha(style.accent, alpha))
        local titleH = m.title ~= "" and imgui.CalcTextSize(m.title, nil, false, contentW - titleX).y or 0
        v1.x, v1.y = px + titleX, py + max(0, (iconSize - titleH) * 0.5)
        imgui.SetCursorScreenPos(v1)
        imgui.PushStyleColor(imgui.Col.Text, c.title)
        imgui.PushTextWrapPos(wrapAt)
        imgui.TextUnformatted(m.title)
        imgui.PopTextWrapPos()
        imgui.PopStyleColor()

        v1.x, v1.y = px, py + max(iconSize, titleH) + 10 * u
        imgui.SetCursorScreenPos(v1)
        v1.x, v1.y = contentW, 0
        imgui.Dummy(v1) -- pins the content width for AlwaysAutoResize

        if m.text ~= "" then
            imgui.PushStyleColor(imgui.Col.Text, c.body)
            imgui.PushTextWrapPos(wrapAt)
            imgui.TextUnformatted(m.text)
            imgui.PopTextWrapPos()
            imgui.PopStyleColor()
            v1.x, v1.y = 0, 6 * u
            imgui.Dummy(v1)
        end

        -- the countdown, when there is one
        if m.duration and m.duration > 0 then
            local q = imgui.GetCursorScreenPos()
            local left = 1 - (now - m.startedAt) / m.duration
            local ph = max(1, floor(2 * u + 0.5))
            fillRect(wdl, q.x, q.y, q.x + contentW, q.y + ph, withAlpha(THEME.track, 0.10 * alpha), 0, 0)
            fillRect(wdl, q.x, q.y, q.x + contentW * left, q.y + ph, withAlpha(style.accent, 0.9 * alpha), 0, 0)
            v1.x, v1.y = 0, 8 * u
            imgui.Dummy(v1)
        end

        imgui.PushStyleColor(imgui.Col.Button, c.button)
        imgui.PushStyleColor(imgui.Col.ButtonHovered, c.hover)
        imgui.PushStyleColor(imgui.Col.ButtonActive, c.active)
        imgui.PushStyleColor(imgui.Col.Text, c.buttonText)
        v1.x, v1.y = contentW, 28 * u
        if imgui.Button(m.button, v1) then closed = true end
        imgui.PopStyleColor(4)
    end
    -- End() must ALWAYS be called, even when Begin() returns false
    imgui.End()
    imgui.PopStyleColor(2)
    imgui.PopStyleVar(4)

    if closed and modals[1] == m then table.remove(modals, 1) end
end

-- ---------------------------------------------------------------------------
-- Queries, cursor, public surface
-- ---------------------------------------------------------------------------
local function HasActiveModals()
    return modals[1] ~= nil
end

local function HasActiveNotifications()
    return toasts[1] ~= nil or modals[1] ~= nil
end

local function Render()
    RenderNotifications()
    RenderModalNotifications()
end

local function AttachCursor(cursorM, tag, available)
    assert(type(cursorM) == "table" and type(cursorM.register) == "function",
        "notifications.AttachCursor: expected akacross.cursor")
    tag = tostring(tag or "window") .. ":notifications"
    return cursorM.register(tag, {
        condition = function()
            if available and not available() then return false end
            return HasActiveModals()
        end,
        cursor = true,
        input = true,
        lock = false,
    })
end

local function Notification(title, text, style, duration)
    return AddNotification(title, text, style, duration)
end

local function ModalNotification(title, text, button, style, duration)
    return AddModalNotification(title, text, button, style, duration)
end

M._VERSION = "2.1.0"
M.Initialize = Initialize
M.Notification = Notification
M.ModalNotification = ModalNotification
M.RenderNotifications = RenderNotifications
M.RenderModalNotifications = RenderModalNotifications
M.Render = Render
M.HasActiveModals = HasActiveModals
M.HasActiveNotifications = HasActiveNotifications
M.AttachCursor = AttachCursor
M.Dismiss = Dismiss
M.Clear = Clear
M.SetOptions = SetOptions

-- Lower-case aliases match the other akacross runtimes while the original
-- capitalized API remains source-compatible with existing consumers.
M.initialize = Initialize
M.notification = Notification
M.modalNotification = ModalNotification
M.renderNotifications = RenderNotifications
M.renderModalNotifications = RenderModalNotifications
M.render = Render
M.hasActiveModals = HasActiveModals
M.hasActiveNotifications = HasActiveNotifications
M.attachCursor = AttachCursor
M.dismiss = Dismiss
M.clear = Clear
M.setOptions = SetOptions

return M
