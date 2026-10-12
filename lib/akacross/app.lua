--[[
    akacross.app - the UI half of a mod's entry, once.

    WHY THIS EXISTS
    ---------------
    Every mod with a menu carried the same eighty-odd lines: a font atlas with
    the icon merge, an OnInitialize that sets IniFilename, the scale, the DPI,
    bakes the fonts and applies the theme, a commitUIScale, the window registry
    with the shared title bar, a three-argument OnFrame drawing toasts, windows
    and modals, and the five lines that hand it all to the cursor manager and
    the overlay host. Fifteen copies, and they had drifted the way copies do:
    two mods APPENDED their fonts at boot (so the menus drew in mimgui's face
    until the first Apply, then jumped), two never checked the exit gate, three
    never joined the cross-mod layers, one applied the theme before the DPI.

    Now an entry declares what is its own - its accent, its windows, its extra
    font faces, the hooks below - and this module does the rest in one order:

        OnInitialize   IniFilename = nil; scale.recompute(uiScale); setDpi;
                       atlas seed; FontGlobalScale = 1; pick the font; REBUILD
                       (so the menu face is Fonts[0] at boot, exactly as after
                       every Apply); theme; onInit; buildSizes
        commitScale    recompute -> rebuild -> theme -> onScale -> buildSizes,
                       only ever from the BEFORE-frame hook (a rebuild inside
                       the draw callback tears the font out from under the
                       frame ImGui is building: cimguidx9.dll faults)
        frame          cond = alive() and active() and needsFrame(); before: the pending scale
                       commit, beforeFrame; draw: mouse position, prepare
                       (false skips), toasts, windows, afterWindows, modals,
                       afterModals
        wiring         cursor.setup{guards}, attach the frame, attachCursor,
                       attachLayers (the overlay host's z-order and click
                       arbitration), notification.AttachCursor

    USAGE
    -----
        local app = appM.new{
            imgui = imgui, scale = scaleM, style = styleM, window = windowM,
            cursor = cursorM, notification = notification,
            fontAtlas = fontAtlasM, icons = uiM, imguiF = imguiF,
            name = scriptName, label = shortName:upper(), log = log,
            alive = function() return not terminating end,
            accent = ACCENT, accentDim = ACCENT_DIM,
            uiScale = Settings.uiScale,
        }
        local windows = app.windows
        windows:add('Settings', {...})
        app:start()
        -- on Apply: app:requestScale()

    OPTIONS (beyond the modules above; all optional)
        screenRes, mousePos   ImVec2s the mod already shares (else made here)
        titlebarFill          ImVec4 for the shared title bar (default #1A2029)
        titleBar              false = the registry's default bar, or a function
                              (name, title) replacing the shared one
        fonts                 {faces = {{name, size = px|fn, path = fn, icons =
                              bool}, ...}, paths = {...}} - the first face is
                              the menu face (Fonts[0]). Default: one `menu`
                              face at MENU_FONT_PX with icons. {build =
                              fn(fonts, app)} adds the faces itself (glyph
                              ranges, embedded fonts - radio); the order of the
                              boot and every re-bake stays this module's.
                              false: no atlas (the fonts are not this state's to
                              re-bake - hud)
        applyStyle            fn(app) replacing styleM.apply(accent, accentDim)
        uiScale               float[1], or fn -> float[1] when the config swaps it
        guards, cursorLog     for cursor.setup
        windowLog             the registry's log option
        deferCursor           wire the cursor at OnInitialize, not in start()
                              (hud: its host tests have no lua_thread)
        notificationActive    the condition handed to notification.AttachCursor
        active                fn: an extra frame condition
        alwaysFrame           true: build a frame every frame even with
                              nothing to draw (see IDLE FRAMES)
        onInit(app), onScale(app), beforeFrame(app), prepare(player) -> false
        skips the frame, afterWindows(...windows:render() results),
        afterModals(), onWire(app) - after the cursor wiring
]]

--[[
    IDLE FRAMES.

    A frame used to be built every frame the script was alive: mimgui's
    NewFrame, the windows pass, EndFrame and Render, with nothing on screen.
    /perf measured it in game (2026-10-09): 0.10-0.15 ms and 100-140 KB/s per
    idle mod, about 1.6-2 ms of every frame across the sixteen. Now the frame
    also needs something to draw or to finish - windows:needsFrame(): a
    visible window, one that has just closed and not yet had its close edge, a
    toast, or addContent content - or cursor.wanted(): akacross.cursor shows
    the pointer through this frame, so a request made with every window
    closed (badge's move mode) needs one. Until mimgui has initialized once it always
    runs, so startup (the font bake, OnInitialize) is exactly as before.
    mimgui feeds input only while a frame is active, so nothing queues up
    while idle.
]]
local M = { _VERSION = '0.3.4' }  -- 0.3.4: the registry knows the mod's name (layout edit tags); 0.3.3: fonts = false scales mimgui's own face to the UI scale from the first frame (it drew at 1.0 until an Apply); 0.3.2: an open menu holds at its idle rate once input has been still for a moment; 0.3.1: under somebody else's pointer, hold unless it is over a window; 0.3.0: CanHold/OnHold - passive overlays refresh at their own rate; 0.2.0: no frame while there is nothing to draw (alwaysFrame opts out)

M.MENU_FONT_PX = 14.0

--[[
    fonts = false: the menu draws in mimgui's OWN face (Fonts[0]) and scales it
    with FontGlobalScale. That face is baked at 14 px, times the DPI scale
    under mimgui's default scaling mode 3 (mode 4 scales every AddFont the same
    way; modes 0-2 bake at 14 and scale by FontGlobalScale themselves) - NOT at
    the UI scale. Recording the UI scale as "the factor baked at" made the
    first frame FontGlobalScale 1: the text drew at 1.0 whatever the slider
    said, inside widgets sized for the slider (hud at 0.85: combo labels cut
    off; at 0.5: tabs overflowing, columns overlapping, icons tiny beside full
    size text), until an Apply, and again after every restart.
]]
local function faceBake(imgui)
    local okMode, mode = pcall(function() return imgui.GetDpiScalingMode() end)
    if not okMode or type(mode) ~= 'number' then mode = 3 end
    local okDpi, dpi = pcall(function() return imgui.GetDpiScale() end)
    if not okDpi or type(dpi) ~= 'number' or dpi <= 0 then dpi = 1.0 end
    if mode == 3 or mode == 4 then
        return math.floor(dpi * M.MENU_FONT_PX) / M.MENU_FONT_PX, mode   -- mimgui floors the pixel size
    end
    return 1.0, mode
end

local function defaultFontPaths()
    local wd = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
    local fontsDir = type(getFolderPath) == 'function' and getFolderPath(0x14) or ''
    return {
        wd .. '\\resource\\fonts\\SamsungSans-Medium.ttf',
        fontsDir .. '\\trebucbd.ttf',   -- CSIDL_FONTS, autobind's fallback
    }
end

local App = {}
App.__index = App

-- uiScale is a float[1], or a function returning one (a config whose load
-- replaces the cdata - radio - hands a getter so the app never reads a stale one)
local function scaleOf(o)
    local v = o.uiScale
    if type(v) == 'function' then v = v() end
    return v and v[0] or 1.0
end

local function say(app, level, fmt, ...)
    local log = app.o.log
    if log and log[level] then log[level](fmt, ...) end
end

function M.new(o)
    assert(type(o) == 'table', 'akacross.app: options required')
    for _, key in ipairs({'imgui', 'scale', 'style', 'window', 'cursor', 'name', 'alive'}) do
        assert(o[key] ~= nil, 'akacross.app: ' .. key .. ' is required')
    end
    local imgui = o.imgui
    local app = setmetatable({o = o, imgui = imgui, scaleDirty = false}, App)

    app.mousePos = o.mousePos or imgui.ImVec2(0, 0)
    if o.screenRes then
        app.screenRes = o.screenRes
    else
        local w, h = getScreenResolution()
        app.screenRes = imgui.ImVec2(w, h)
    end
    app.titlebarFill = o.titlebarFill or imgui.ImVec4(0x1A / 255, 0x20 / 255, 0x29 / 255, 1.0)

    -- ------------------------------------------------------------------ fonts
    app.fonts = {}
    if o.fonts ~= false and o.fontAtlas then
        local spec = o.fonts or {}
        local faces = spec.faces or {{name = 'menu', icons = true}}
        app.faceOrder = {}
        for i, face in ipairs(faces) do
            local f = {name = face.name, size = imgui.new.float(0), ptr = nil,
                       px = face.size or M.MENU_FONT_PX, path = face.path, icons = face.icons}
            app.fonts[face.name] = f
            app.faceOrder[i] = f
        end
        app.fontPaths = spec.paths or defaultFontPaths()
        local function sizeOf(f)
            if type(f.px) == 'function' then return f.px() end
            return o.scale.font(f.px)
        end
        app.atlas = o.fontAtlas.new{
            imgui = imgui,
            scale = o.scale,
            label = o.label or o.name,
            build = function(fonts)
                if spec.build then return spec.build(fonts, app) end
                local icons = o.icons
                for _, f in ipairs(app.faceOrder) do
                    f.size[0] = sizeOf(f)
                    local path = (f.path and f.path()) or app.fontPath
                    f.ptr = path and fonts:AddFontFromFileTTF(path, f.size[0]) or fonts:AddFontDefault()
                    if f.icons and icons and icons.available and o.imguiF then
                        o.imguiF.loadFontIcons(true, f.size[0], icons.minRange, icons.maxRange, icons.iconFont)
                    end
                end
            end,
        }
    end

    -- --------------------------------------------------------------- registry
    local onTitleBar
    if type(o.titleBar) == 'function' then
        onTitleBar = o.titleBar
    elseif o.titleBar ~= false then
        onTitleBar = function(name, title)
            local e = app.windows and app.windows:get(name)
            if not e then return end
            local h = e.titlebarHeight and e.titlebarHeight[0]
            o.style.titleBar{
                title = title,
                color = app.titlebarFill,
                -- the number the drag zone uses, so what you can see and what
                -- you can grab stay one rectangle
                scaledHeight = (h and h > 0) and h or nil,
                onClose = function() e.open[0] = false end,
            }
        end
    end
    app.windows = o.window.new{screenRes = app.screenRes, mousePos = app.mousePos, onTitleBar = onTitleBar,
                               log = o.windowLog, owner = o.label or o.name}

    -- ----------------------------------------------------------- OnInitialize
    imgui.OnInitialize(function()
        app.initialized = true   -- from here an idle frame may be skipped
        imgui.GetIO().IniFilename = nil
        -- this IS the bake a load-time requestScale() (a config resync) asked
        -- for; a second one on the first frame would re-apply the theme after
        -- mimgui's init has floored it (ScaleAllSizes) and shift every layout
        app.scaleDirty = false
        -- Scale, then DPI, THEN bake: the bake reads the factor after the DPI
        -- fold, so recording it first would apply DPI twice.
        o.scale.recompute(scaleOf(o))
        local okDpi, d = pcall(function() return imgui.GetDpiScale() end)
        o.scale.setDpi(okDpi and d or 1.0)
        if app.atlas then
            app.atlas:seed()
            imgui.GetIO().FontGlobalScale = 1.0
            app.fontPath = o.fontAtlas.firstExisting(app.fontPaths)
            if not app.fontPath then say(app, 'warn', 'no usable font found; menus draw with the default face') end
            -- a full REBUILD, not an append: mimgui has already added its own
            -- face as Fonts[0], and appending would leave every menu in it
            app.atlas:rebuild()
            if o.icons and not o.icons.available then
                say(app, 'warn', 'icons unavailable - %s',
                    (o.icons.unavailableReason and o.icons.unavailableReason()) or 'unknown reason')
            end
        else
            -- no atlas of ours: scale mimgui's face from what it was baked at
            app.bakedFactor, app.faceMode = faceBake(imgui)
            imgui.GetIO().FontGlobalScale = app:faceScale()
        end
        app:applyStyle()
        if o.onInit then o.onInit(app) end
        -- setDpi already fired the sizes, but before the bake and the theme:
        -- measure again against what will draw, as commitScale does
        app.windows:buildSizes()
        if o.deferCursor then app:wire() end
    end)

    return app
end

function App:applyStyle()
    if self.o.applyStyle then
        local ok, err = pcall(self.o.applyStyle, self)
        if not ok then say(self, 'error', 'style: %s', tostring(err)) end
    else
        pcall(self.o.style.apply, self.o.accent, self.o.accentDim)
    end
end

--- Re-bake at the current factor. Render thread only: start()'s before-frame
--- hook calls it when requestScale() asked for it.
function App:commitScale()
    local o = self.o
    o.scale.recompute(scaleOf(o))
    if self.atlas then
        self.atlas:rebuild()
    else
        self.imgui.GetIO().FontGlobalScale = self:faceScale()
    end
    self:applyStyle()
    if o.onScale then o.onScale(self) end
    self.windows:buildSizes()
end

--- fonts = false: the FontGlobalScale that shows mimgui's face at the menu
--- size for the current factor (with scale.font's readability floor).
function App:faceScale()
    local px = self.o.scale.font(M.MENU_FONT_PX)
    return px / (M.MENU_FONT_PX * (self.bakedFactor or 1.0))
end

--- fonts = false: the pixel size to pass AddFont* so a face merged into
--- mimgui's own (hud's icons) is baked at that face's size, and scales with it.
function App:facePx(px)
    if self.faceMode == 4 then return px end   -- mode 4's AddFont hook applies the DPI itself
    return px * (self.bakedFactor or 1.0)
end

--- The Interface tab's Apply: commit on the next frame, before it is built.
function App:requestScale() self.scaleDirty = true end

--- The font a face baked (an ImFont*), for PushFont.
function App:font(name)
    local f = self.fonts[name]
    return f and f.ptr or nil
end

function App:wire()
    if self.wired then return end
    if not self.frame then self.wireOnStart = true; return end   -- start() not yet run
    self.wired = true
    local o = self.o
    o.cursor.setup{guards = o.guards or {spawned = false}, log = o.cursorLog}
    o.cursor.attach(self.frame)
    for _, extra in ipairs(self.extraFrames or {}) do o.cursor.attach(extra) end
    self.windows:attachCursor(o.cursor, o.name)
    self.windows:attachLayers(o.name)
    if o.notification then o.notification.AttachCursor(o.cursor, o.name, o.notificationActive) end
    if o.onWire then o.onWire(self) end
end

--- Another OnFrame of the mod's: the cursor manager folds HideCursor over
--- every subscription, so each one must be attached.
function App:attach(frame)
    if self.wired then
        self.o.cursor.attach(frame)
    else
        self.extraFrames = self.extraFrames or {}
        self.extraFrames[#self.extraFrames + 1] = frame
    end
    return frame
end

--- Size the windows, start the frame and wire it. Call once, after the
--- windows are added. `hooks` may supply any of the frame hooks (prepare,
--- beforeFrame, afterWindows, afterModals, active) that close over locals
--- defined after appM.new. -> the OnFrame subscription
function App:start(hooks)
    local o, imgui, windows = self.o, self.imgui, self.windows
    for k, v in pairs(hooks or {}) do o[k] = v end
    windows:buildSizes()
    o.scale.onRebuild(function() windows:buildSizes() end)
    local app = self
    self.frame = imgui.OnFrame(
        function()
            return o.alive() and (not o.active or o.active())
                -- a registry older than window 0.8.0 has no needsFrame: frame as before
                and (o.alwaysFrame or not app.initialized or not windows.needsFrame or windows:needsFrame()
                    -- the cursor manager shows the pointer through this frame
                    or (o.cursor and o.cursor.wanted and o.cursor.wanted()))
                and true or false
        end,
        function()
            if app.scaleDirty then
                app.scaleDirty = false
                app:commitScale()
            end
            if o.beforeFrame then o.beforeFrame(app) end
        end,
        function(player)
            -- Never touch player.HideCursor / LockPlayer here: the cursor
            -- manager owns both and re-derives them every update.
            app.mousePos.x, app.mousePos.y = getCursorPos()
            if o.prepare and o.prepare(player) == false then return end
            if o.notification then o.notification.RenderNotifications() end
            if o.afterWindows then
                o.afterWindows(windows:render())
            else
                windows:render()
            end
            if o.notification then o.notification.RenderModalNotifications() end
            if o.afterModals then o.afterModals() end
        end)
    --[[
        mimgui HOLD: while every visible window is a passive overlay with a
        refresh rate (window REFRESH) and nothing wants the cursor, the frame
        is not rendered between refreshes; the overlay host paints the last
        one again. A hold the host refused (it has no frame) forces a real
        frame next time.
    ]]
    --[[
        The pointer. Ours (or a lock): an open menu. It holds at its idle rate
        (window IDLE) only once no mouse or key message arrived for IDLE_AFTER
        seconds (cursor.lastInput) - a move, click, wheel or key renders at
        full rate again at once, and animations started by a click finish.
        Without lastInput (an older cursor): never hold. Somebody else's (chat, a dialog, SA-MP's cursor - cursor.wanted()
        without ownWanted()): hold, unless it is over one of our windows, so
        the one about to be clicked renders and the rest keep their rate. A
        pointer appearing or going away gets one fresh frame, for windows that
        change with it (radio's controls show their transport with chat open).
    ]]
    local lastWanted = false
    local IDLE_AFTER = 0.5
    local function pointerAt()
        if type(getCursorPos) ~= 'function' then return nil end
        local ok, x, y = pcall(getCursorPos)
        if ok and type(x) == 'number' and type(y) == 'number' then return x, y end
    end
    self.frame.CanHold = function()
        if app.forceFrame then app.forceFrame = false; return false end
        if o.alwaysFrame or not windows.canHold then return false end
        local c = o.cursor
        if c and c.wanted then
            local wanted = c.wanted() and true or false
            if wanted ~= lastWanted then lastWanted = wanted; return false end
            if wanted then
                if not c.ownWanted then return false end
                if c.ownWanted() then
                    if not c.lastInput or os.clock() - c.lastInput() < IDLE_AFTER then return false end
                else
                    if not windows.pointerOver then return false end
                    local x, y = pointerAt()
                    if not x or windows:pointerOver(x, y, 16) then return false end
                end
            end
        end
        return windows:canHold() and true or false
    end
    self.frame.OnHold = function()
        if not windows:hold() then app.forceFrame = true end
    end
    if not o.deferCursor or self.wireOnStart then self:wire() end
    return self.frame
end

return M
