--[[
    akacross.window - a registry of mimgui overlay/menu windows.

    WHY THIS EXISTS
    ---------------
    autobind's window system is spread across five places in the entry script:
    a `menu` table of descriptors, `buildWindowSizes`, `clampWindowPositions`,
    a `cursorM.register` loop, and a ~95-line render loop whose per-window style
    is a chain of `if name == "VehicleStorage" then ... elseif name == "Wanted"`.
    A mod split out of autobind needs all five, and copying them is how the
    dragging fork happened.

    WHAT CHANGES vs THE ORIGINAL
    ----------------------------
    Only one thing, and it removes a bug class. The original pushes ImGui style
    in a name-keyed chain and pops with hand-counted literals - `PopStyleVar(5)`,
    `PopStyleVar(4) -- base WindowPadding + BorderSize/Rounding/WindowPadding`.
    Every edit to a push has to be mirrored in a count somewhere else in the
    file, and a mismatch corrupts the ImGui stack for every window drawn after
    it. Here a window's `style` hook receives a pusher that counts what it
    pushed, and the module pops exactly that. The counts cannot drift because
    nobody writes them.

    Everything else is preserved: same drag call, same clamp math, same
    condition predicate feeding both render and cursor ownership.

    USAGE
    -----
        local windowM = require('akacross.window')
        local windows = windowM.new{
            screenRes = screenRes,   -- live vector, updated on resolution change
            mousePos  = mousePos,    -- live vector, updated per frame
        }

        windows:add('Speedometer', {
            role       = windowM.ROLE_OVERLAY,
            open       = new.bool(true),
            conditions = function() return speedo.shouldRender() end,
            pos        = Windows.positions.Speedometer,
            pivot      = Speedo.Pivot,
            borderSize = Speedo.BorderSize,
            sizer      = function(size) size.x, size.y = speedo.windowSize() end,
            style      = function(p)
                p:color(imgui.Col.WindowBg, Speedo.BackgroundColor)
                p:varFloat(imgui.StyleVar.WindowRounding, Speedo.Rounding[0])
            end,
            draw       = function() speedo.render() end,
        })

        windows:buildSizes()             -- sizers + clamp; on load and on rebuild
        scaleM.onRebuild(function() windows:buildSizes() end)
        windows:attachCursor(cursorM, 'driving')
        -- inside your OnFrame:
        windows:render()

        -- Escape closes the focused menu instead of opening the game's pause
        -- screen. render() resolves the close after refreshing ImGui focus;
        -- the one line the script owes is
        -- the message hook, because MoonLoader only gives it to the script:
        function onWindowMessage(msg, wparam, lparam)
            if windowM.escapeKey(msg, wparam, lparam) then return end
            ...
        end

    PER-STATE, LIKE EVERYTHING ELSE
    -------------------------------
    MoonLoader gives each script its own Lua state, so each mod holds its own
    registry. Two mods drawing the same logical overlay is a coordination
    problem between scripts, not something this module can see; that is what
    akacross.claims is for.
]]

local window = {}
window._VERSION = '0.10.4'  -- 0.10.4: every window is hidden while open.mp's in-game server browser is up (window.foreignScreen, akacross.omp_browser), and nothing is handed to the host; 0.10.3: a dragOverWindows overlay is blocked only by another mod's window under the cursor, not by one overlapping its box anywhere; 0.10.2: spec.idle may be a function (Hz, or false); 0.10.1: displayHz() - the monitor's refresh rate, for a refresh that follows it; 0.10.0: layout edit - movable windows move and resize only while editing, locally (this mod) or globally (every mod); 0.9.2: a window is drawn on screen however its saved position reads (an onOpen that restores one opened autofps half off-screen at 2.0); the saved position itself is left alone; 0.9.1: menus have an idle rate (spec.idle, 15 Hz; false: every frame); 0.9.0: refresh, canHold(), hold(); 0.8.0: needsFrame(), onClose no longer runs when a window without onOpen opens; 0.7.1: per-window rows for akacross.perf
window.IDLE_HZ = 15   -- an open menu's redraw rate while nobody touches it (spec.idle overrides)
-- The default for this library's `log` option: the script's logger
-- (akacross.log, level read from each line's words), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('ui').line or print
end

local imgui = require('akacross.mimgui')
local bit = require('bit')
local imgui_funcs = require('akacross.imgui_funcs')
--[[
    akacross.style, for the default title bar only (0.3.0).

    Soft-required: a mod that ships window.lua without style.lua still loads,
    and simply gets no default bar - the same shape every other optional
    dependency in this runtime uses. No cycle: style requires mimgui, scale and
    imgui_funcs, none of which reach back here.
]]
local styleM
do
    local ok, mod = pcall(require, 'akacross.style')
    if ok and type(mod) == 'table' and mod.titleBar then styleM = mod end
end

--[[
    akacross.scale, for the one design-px metric the registry owns itself
    (0.4.0). Soft-required the same way, for the same reason: a mod that ships
    window.lua without scale.lua still loads, and simply gets what it got
    before - an unscaled title bar.
]]
local scaleM
do
    local ok, mod = pcall(require, 'akacross.scale')
    if ok and type(mod) == 'table' and mod.i then scaleM = mod end
end

-- Default flags for a chromeless overlay. Callers override per window.
window.OVERLAY_FLAGS = imgui.WindowFlags.NoTitleBar
    + imgui.WindowFlags.NoResize
    + imgui.WindowFlags.NoScrollbar
    + imgui.WindowFlags.NoCollapse
    + imgui.WindowFlags.NoSavedSettings

-- `overlay` on existing specs is a visual setting: false paints title chrome,
-- true does not. It cannot also describe interaction (FastMap is visually an
-- overlay but is a full interactive window), so focus policy has its own,
-- deliberately static role.
window.ROLE_WINDOW = 'window'
window.ROLE_OVERLAY = 'overlay'

--[[
    Layers. One number space shared with the central overlay renderer's text
    streams, so `/overlaylayer` retunes a window and a HUD element the same
    way. Higher draws nearer the viewer.

    The two defaults reproduce exactly what the old two-pass render did -
    passive overlays under interactive windows - so a caller that sets no
    layer sees no change. LAYER_TOP is for a window that claims the screen
    while it is up, such as fastmap's full map.

    Equal layers never displace each other, which is what keeps every menu
    coexisting: they all sit on LAYER_WINDOW unless someone says otherwise.
]]
-- Under everything, for a passive backdrop that should never come forward:
-- fastmap's minimap, and anything else that is scenery rather than a thing you
-- interact with.
window.LAYER_BOTTOM = 0
window.LAYER_OVERLAY = 100
window.LAYER_WINDOW = 500
window.LAYER_TOP = 900

local OVERLAY_FOCUS_FLAGS = imgui.WindowFlags.NoFocusOnAppearing
    + imgui.WindowFlags.NoBringToFrontOnFocus
    + imgui.WindowFlags.NoNavFocus
    + imgui.WindowFlags.NoMouseInputs

-- ---------------------------------------------------------------------------
-- Escape closes the menu
--
-- GTA reads Escape as "open the pause menu", and it does that happily while one
-- of our windows has the cursor - so the menu you were trying to leave ends up
-- behind the game's. autofps solved it for itself; this is the same fix, in the
-- one place every mod already goes through.
--
-- It has to be two halves. The message hook swallows the key so the game never
-- sees it, and the close runs on the next frame, because onWindowMessage fires
-- outside the ImGui frame: dropping a window mid-build would leave both ImGui
-- and the cursor manager a frame behind what the script thinks is open.
--
-- Per Lua state, like everything else in MoonLoader, so `closers` is this
-- script's list and nothing else's.
-- ---------------------------------------------------------------------------

local WM_KEYDOWN, WM_KEYUP, WM_SYSKEYDOWN = 256, 257, 260
local VK_ESC = 0x1B

local closers = {}
-- When the key was pressed, not whether. A script whose OnFrame only runs while
-- its menu is open can go a long time without calling escapeTick - if the menu
-- closed some other way in the meantime, the press must not still be waiting to
-- shut the next one that opens.
local escapeAt = 0
local ESCAPE_STALE_AFTER = 0.5

-- Escape belongs to chat, a dialog, the SAMPFUNCS console and the pause menu
-- before it belongs to us: taking it there would trap the user in a box they
-- cannot cancel out of. Every call is guarded, because this module is also used
-- by scripts that never load samp.
local function gameOwnsEscape()
    if sampIsChatInputActive and sampIsChatInputActive() then return true end
    if sampIsDialogActive and sampIsDialogActive() then return true end
    if isSampfuncsConsoleActive and isSampfuncsConsoleActive() then return true end
    if isPauseMenuActive and isPauseMenuActive() then return true end
    return false
end

--[[
    addEscape(armed, close)

    armed() -> is there something for Escape to close right now?
    close() -> close it. Runs from escapeTick, on the frame after the key.

    A registry adds itself, so a mod that uses one needs nothing here. A script
    with a menu of its own adds a closer by hand:

        windowM.addEscape(function() return menu.settings.window[0] end,
                          function() menu.settings.window[0] = false end)

    Later registrations are asked first. A manual closer should therefore make
    `armed` include its own focus test, as the CarbCrosshair window does.
]]
function window.addEscape(armed, close)
    closers[#closers + 1] = {armed = armed, close = close}
end

local editEscape   -- the layout edit's closer, set in LAYOUT EDIT below
local function escapeTarget()
    if gameOwnsEscape() then return nil end
    -- an edit in progress is what Escape ends first, before any menu
    if editEscape then
        local ok, armed = pcall(editEscape.armed)
        if ok and armed then return editEscape end
    end
    for i = #closers, 1, -1 do
        local c = closers[i]
        local ok, armed = pcall(c.armed)
        if ok and armed then return c end
    end
    return nil
end

-- Bits 16-23 of lParam hold the scan code, and Escape's is 1. Checked only when
-- the caller passes lParam: without it a key someone has remapped to VK_ESCAPE
-- still closes the menu, which is what every mod that never read lParam has
-- always done.
local function isEscapeScanCode(lparam)
    if type(lparam) ~= 'number' then return true end
    local l = lparam % 4294967296        -- KEYUP sets bit 31; normalise first
    return math.floor(l / 65536) % 256 == 1
end

--[[
    escapeKey(msg, wparam, lparam) -> handled

    Call first thing in the script's onWindowMessage. Returns true when it took
    the key, so a handler that also captures keybinds can stop there. Passing
    lParam is optional and only tightens which key counts.

        function onWindowMessage(msg, wparam, lparam)
            if windowM.escapeKey(msg, wparam, lparam) then return end
            ...
        end
]]
function window.escapeKey(msg, wparam, lparam)
    if wparam ~= VK_ESC then return false end
    if msg ~= WM_KEYDOWN and msg ~= WM_KEYUP and msg ~= WM_SYSKEYDOWN then
        return false
    end
    if not isEscapeScanCode(lparam) then return false end
    if not escapeTarget() then return false end
    if msg == WM_KEYUP then
        -- Act on the release, not the press. Holding Escape is the reason: the
        -- menu is still open for every auto-repeat, so every repeat is still
        -- swallowed. Closing on the press would leave the repeats with nothing
        -- to close, and they would go on to the game and open its menu anyway.
        escapeAt = os.clock()
    elseif consumeWindowMessage then
        -- Swallow the press. This is the message the pause menu listens for.
        consumeWindowMessage(true, false)
    end
    return true
end

--[[
    escapeTick() -> closed something

    Once per frame, after the script has asked ImGui which root window is
    focused. Registry:render() does that ordering itself, so a mod that renders
    through the registry needs nothing here either. Its second return value is
    the same close result, useful for immediately refreshing akacross.cursor.
]]
function window.escapeTick()
    if escapeAt == 0 then return false end
    local age = os.clock() - escapeAt
    escapeAt = 0
    if age > ESCAPE_STALE_AFTER then return false end
    local c = escapeTarget()
    if not c then return false end
    local ok = pcall(c.close)
    return ok
end

--[[
    The pusher handed to a window's `style` hook. Counts every push so the
    module can pop precisely, instead of the caller maintaining a literal.
]]
local Pusher = {}
Pusher.__index = Pusher

local function newPusher()
    return setmetatable({vars = 0, colors = 0, fonts = 0}, Pusher)
end

function Pusher:color(col, value)
    imgui.PushStyleColor(col, value)
    self.colors = self.colors + 1
    return self
end

function Pusher:varFloat(var, value)
    imgui.PushStyleVarFloat(var, value)
    self.vars = self.vars + 1
    return self
end

function Pusher:varVec2(var, value)
    imgui.PushStyleVarVec2(var, value)
    self.vars = self.vars + 1
    return self
end

function Pusher:font(ptr)
    imgui.PushFont(ptr)
    self.fonts = self.fonts + 1
    return self
end

function Pusher:_unwind()
    if self.vars > 0 then imgui.PopStyleVar(self.vars) end
    if self.colors > 0 then imgui.PopStyleColor(self.colors) end
    for _ = 1, self.fonts do imgui.PopFont() end
    self.vars, self.colors, self.fonts = 0, 0, 0
end

local Registry = {}
Registry.__index = Registry

--[[
    The rect to hit-test drags and clamps against.

    For a normal window that is `size`. For an AlwaysAutoResize window `size`
    stays (0,0) forever - ImGui owns the size - so the drag box would have zero
    area and the window could never be picked up at all. `measured` is last
    frame's actual size, captured after Begin, and stands in for exactly those.

    Defined here, above every method that calls it: as a local it is only
    visible to functions declared after it, and a later definition would leave
    the earlier callers resolving it as a nil global.
]]
local function dragRect(e)
    if e.size.x > 0 or e.size.y > 0 then return e.size end
    return e.measured or e.size
end

--[[
    new(cfg) -> registry

    cfg.screenRes  live vector read for clamping; required
    cfg.mousePos   live vector read for dragging; required
    cfg.log        defaults to print
    cfg.onError    (name, err) -> nil. Called when a window's draw throws.
                   Defaults to logging. A throwing window never takes the frame
                   down: imgui.End() still runs and the style stack still
                   unwinds, or every window after it would be corrupted too.
    cfg.onTitleBar (name, titleText) -> nil. Drawn inside Begin for windows
                   that are not overlays. Optional.
]]
function window.new(cfg)
    cfg = cfg or {}
    assert(cfg.screenRes, 'akacross.window: screenRes required')
    assert(cfg.mousePos, 'akacross.window: mousePos required')
    local self = setmetatable({
        screenRes = cfg.screenRes,
        mousePos = cfg.mousePos,
        log = cfg.log or DEFAULT_LOG,
        onError = cfg.onError,
        onTitleBar = cfg.onTitleBar,
        owner = cfg.owner,   -- the mod's name, on its elements' tags in a global edit
        order = {},
        overlays = {},
        windows = {},
        drawOrder = {},   -- `order` sorted by layer; see _rebuildDrawOrder
        entries = {},
        pusher = newPusher(),
        errorSeen = {},   -- dedup for per-frame draw errors
        focused = nil,    -- interactive window focused on the last frame
    }, Registry)
    -- Escape closes the focused menu of this registry. Added here rather than
    -- asked for, because every window a mod registers already declares whether
    -- it is a menu (see escapeTarget) - there is nothing left for the caller
    -- to decide.
    window.addEscape(function() return self:escapeTarget() ~= nil end,
                     function() self:closeEscapeTarget() end)

    --[[
        Default title bar, so every mod gets the same one.

        autobind wrote this bar and was the only mod with it; the other six wore
        ImGui's stock grey strip, so the same author's windows did not look like
        the same author's. A registry default means a mod adopts it by adding
        NoTitleBar to its flags and nothing else - the title text, the height and
        the close action all come from the window spec the registry already
        holds. A mod passing its own onTitleBar still wins.

        Installed here rather than in the constructor table because the closure
        needs `self`, and inside `local self = setmetatable{...}` the name is not
        yet in scope - it would capture nil.
    ]]
    if not self.onTitleBar and styleM then
        self.onTitleBar = function(name, title)
            local e = self.entries[name]
            if not e then return end
            local h = e.titlebarHeight and e.titlebarHeight[0]
            styleM.titleBar{
                title = title,
                -- the same number the drag zone uses, so what you can see and
                -- what you can grab are one rectangle
                scaledHeight = (h and h > 0) and h or nil,
                onClose = function() e.open[0] = false end,
            }
        end
    end
    return self
end

--[[
    add(name, spec) -> registry (chainable)

    Required: open (bool cdata), pos (vector), pivot (vector)
    Optional: conditions, size, sizer, draw, style, title, flags, dragging,
              titlebarHeight, borderSize, overlay, allowCursor, allowInput,
              lockPlayer, onOpen, onClose, escape, onEscape, role

    role = 'window' participates in focus, comes forward when opened/dragged,
    and can be closed by Escape. role = 'overlay' is passive display chrome:
    it does not take mouse/nav focus, rise above real windows, or take Escape.
    Custom registry dragging still works because it hit-tests the global mouse,
    outside ImGui's window input dispatch. `role` is separate from the older
    `overlay` bool, which only selects title chrome.

    onOpen/onClose fire on the EDGE of visible() - once when the window becomes
    visible, once when it stops. Windows routinely need per-open setup and
    per-close teardown (re-measuring something, resetting a one-shot flag), and
    without an edge the caller has to keep its own previous-state table, which
    is exactly the bookkeeping this registry exists to absorb.

    `open` is the persisted user toggle; `conditions` is everything else that
    decides visibility. Both must pass. They are kept separate because the
    cursor predicate needs exactly the same answer as the render predicate -
    a window must never hold the cursor while invisible.
]]
function Registry:add(name, spec)
    assert(type(name) == 'string' and #name > 0, 'akacross.window: name required')
    assert(not self.entries[name], 'akacross.window: ' .. name .. ' already added')
    assert(spec and spec.open, 'akacross.window: ' .. name .. ' needs open')
    assert(spec.pos and spec.pivot, 'akacross.window: ' .. name .. ' needs pos and pivot')

    spec.size = spec.size or imgui.ImVec2(0, 0)
    spec.flags = spec.flags or window.OVERLAY_FLAGS
    spec.conditions = spec.conditions or function() return true end
    -- Backward-compatible inference for callers not converted yet. Cursor or
    -- an explicit Escape policy means interaction; otherwise it is display.
    local cursorEnabled = spec.allowCursor
        and (type(spec.allowCursor) == 'boolean' and spec.allowCursor or spec.allowCursor[0])
    spec.role = spec.role or ((cursorEnabled or spec.escape ~= nil)
        and window.ROLE_WINDOW or window.ROLE_OVERLAY)
    assert(spec.role == window.ROLE_WINDOW or spec.role == window.ROLE_OVERLAY,
        'akacross.window: ' .. name .. ' role must be window or overlay')
    if spec.role == window.ROLE_OVERLAY then
        spec.flags = bit.bor(spec.flags, OVERLAY_FOCUS_FLAGS)
    end

    spec.layer = spec.layer or (spec.role == window.ROLE_OVERLAY
        and window.LAYER_OVERLAY or window.LAYER_WINDOW)
    --[[
        A FUNCTION is allowed, and is asked every frame. fastmap's minimap is
        why: it is scenery while it is the only thing up, but has to come over
        the full map once that opens, or it is buried under a screen-sized
        window and there is nothing left to see or grab. A fixed number cannot
        say that - and a permanently high one would drag the whole script above
        every other mod whenever the minimap alone is showing.
    ]]
    assert(type(spec.layer) == 'function' or
        (type(spec.layer) == 'number' and spec.layer == spec.layer
         and math.abs(spec.layer) < math.huge),
        'akacross.window: ' .. name .. ' layer must be a finite number or a function')

    if spec.movable then
        assert(spec.dragging == nil, 'akacross.window: ' .. name .. ' is movable: the layout edit decides when it drags')
        window._editables = (window._editables or 0) + 1
    end
    self.order[#self.order + 1] = name
    local layer = spec.role == window.ROLE_OVERLAY and self.overlays or self.windows
    layer[#layer + 1] = name
    self.entries[name] = spec
    spec._added = #self.order
    self:_rebuildDrawOrder()
    return self
end

--[[
    Draw order within THIS script: by layer, then by registration, so two
    windows on one layer keep the order they were added in and nothing moves
    under the user unpredictably. Rebuilt on add rather than sorted per frame -
    render() runs every frame and layers only change when a window is
    registered.
]]
--- A window's layer right now. Resolves the function form; a throwing or
--- non-numeric one falls back to its role default rather than corrupting the
--- sort with a nil.
function Registry:layerOf(e)
    local l = e.layer
    if type(l) == 'function' then
        local ok, value = pcall(l)
        l = (ok and type(value) == 'number' and value == value) and value or nil
        if not l then
            l = e.role == window.ROLE_OVERLAY and window.LAYER_OVERLAY or window.LAYER_WINDOW
        end
    end
    return l
end

function Registry:_rebuildDrawOrder()
    local out, dynamic = {}, false
    for i, n in ipairs(self.order) do
        out[i] = n
        if type(self.entries[n].layer) == 'function' then dynamic = true end
    end
    local entries = self.entries
    table.sort(out, function(a, b)
        local ea, eb = entries[a], entries[b]
        local la, lb = self:layerOf(ea), self:layerOf(eb)
        if la ~= lb then return la < lb end
        return ea._added < eb._added
    end)
    self.drawOrder = out
    -- Only re-sorted per frame when something can actually move. Every other
    -- registry keeps the order it was built with.
    self._dynamicLayers = dynamic
end

--[[
    attachLayers(client, prefix) -> self

    Opt in to CROSS-SCRIPT layering. `client` is an akacross.overlay_client;
    each window publishes its rect and layer as `prefix:name` and stands down
    while a higher layer from ANOTHER script covers it. Without this the
    registry behaves exactly as before - layers still order this script's own
    windows, they just do not reach past it.

    Yielding is the only lever there is: MoonLoader gives every script its own
    renderer, so which one draws on top is load order and no script can change
    it. See the header of akacross.overlay_windows.
]]
function Registry:attachLayers(client, prefix)
    -- attachLayers('fastmap') is the ordinary call: the registry builds the
    -- client itself. Passing one in is for the tests and for a mod that
    -- already has a client for its text streams.
    if type(client) == 'string' then
        prefix, client = client, nil
        local ok, mod = pcall(require, 'akacross.overlay_client')
        -- A stripped install without lib/akacross keeps working, unlayered.
        -- Same posture as everything else that reaches for the shared runtime.
        if not ok or type(mod) ~= 'table' then return self end
        local built, err = pcall(function() return mod.new(prefix, 0) end)
        if not built then
            self.log('akacross.window: layering unavailable: ' .. tostring(err))
            return self
        end
        client = err
    end
    assert(client and client.declare and client.occluder,
        'akacross.window: attachLayers needs an overlay_client')
    self.layerClient, self.layerPrefix = client, prefix or 'windows'
    return self
end

--- The screen box of a window, same math as clamp(). Last frame's measured
--- size for an auto-sized one, which is the model the whole system uses.
function Registry:_screenRect(e)
    local size = dragRect(e)
    return {x = e.pos.x - size.x * e.pivot.x, y = e.pos.y - size.y * e.pivot.y,
            w = size.x, h = size.y}
end

--[[
    COMPOSITING.

    A script draws ALL its windows into one ImGui frame, so it hands the host
    one frame and one layer: the highest any of its currently-visible windows
    claims. fastmap is the case that shapes this - its minimap claims the
    bottom and its full map the top, and which of them is open decides where
    the whole script sits that frame.

    `seq` breaks ties between scripts on the same layer: it is bumped whenever
    one of this script's windows takes focus, so among equal layers the one you
    last grabbed draws last. That is what brings another mod's menu forward.
]]
--[[
    CONTENT THAT IS NOT A REGISTERED WINDOW.

    The compositor hands the host nothing when no registered window is
    visible, and a frame that is not handed over is not drawn at all. That
    was right while windows were all a script drew - but a toast raised with
    every menu closed, or autobind's on-screen text editor, is drawn into the
    same ImGui frame and was thrown away with it.

    So the frame also counts:
    - akacross.notifications, when this Lua state has loaded it. Read from
      package.loaded rather than required: a registry must not pull the
      notifications runtime into a mod that does not use it.
    - anything added with addContent(fn): fn() returns the layer its content
      needs this frame, or nil when there is none.

    Per Lua state, like `closers`.
]]
local contents = {}
function window.addContent(fn)
    assert(type(fn) == 'function', 'akacross.window.addContent: expected a function')
    contents[#contents + 1] = fn
end

local function extraLayer()
    local top
    local toasts = package.loaded['akacross.notifications']
    if type(toasts) == 'table' and type(toasts.HasActiveNotifications) == 'function' then
        local ok, active = pcall(toasts.HasActiveNotifications)
        if ok and active then
            local okModal, modal = pcall(toasts.HasActiveModals)
            top = (okModal and modal) and window.LAYER_WINDOW or window.LAYER_OVERLAY
        end
    end
    for i = 1, #contents do
        local ok, l = pcall(contents[i])
        if ok and type(l) == 'number' and (top == nil or l > top) then top = l end
    end
    return top
end

function Registry:_presentLayer()
    -- Under another program's screen nothing is handed over: windows are
    -- hidden already (visible), and toasts and addContent go with them.
    if window.foreignScreen() then return nil, false end
    local top, any = nil, false
    for _, name in ipairs(self.drawOrder) do
        if self:visible(name) then
            any = true
            local l = self:layerOf(self.entries[name])
            if top == nil or l > top then top = l end
        end
    end
    local extra = extraLayer()
    if extra then
        any = true
        if top == nil or extra > top then top = extra end
    end
    return top, any
end

--[[
    Record that this script won a raise. `assigned` is the host's number when
    there is a host, and that is the only one worth comparing: a counter kept
    here counts this script's own raises, and two scripts each counting from
    zero produce the same numbers, so the comparison quietly degrades into
    script id. Without a host the number only orders this script's own
    windows, where a local counter is exactly right.
]]
function Registry:_bumpFocus(assigned)
    if assigned then self._seq = assigned; return end
    Registry._focusSeq = (Registry._focusSeq or 0) + 1
    self._seq = Registry._focusSeq
end

--[[
    Hand each finished frame to the host. Wired once, lazily: the renderer does
    not exist until the first present, and the host is imported on first use.

    If the host is unreachable the deferral is never installed and mimgui draws
    normally, so a missing or dead host degrades to the old load-order
    behaviour instead of to a black screen.
]]
function Registry:_wireCompositor()
    if self._composited or not self.layerClient then return end
    local imguiM = self.imgui or imgui
    if type(imguiM.DeferPresent) ~= 'function' then return end   -- older mimgui
    local client = self.layerClient
    if not client.connected or not client:connected() then return end
    local ffiM = self.ffi or require('ffi')
    local ok = imguiM.DeferPresent(function(drawData)
        local layer, any = self:_presentLayer()
        -- Nothing visible: nothing to hand over, and nothing to draw either.
        if not any then return end
        local ptr = tonumber(ffiM.cast('uintptr_t', drawData))
        if not client:present(layer, ptr, imguiM._IMGUI_VERSION or '1.72') then
            -- The host went away mid-frame. Draw it ourselves rather than
            -- dropping the frame entirely.
            imguiM.RenderForeign(drawData)
        end
    end)
    self._composited = ok and true or false
    --[[
        Keep clicks out of windows another mod's window covers. Every context
        is fed the same mouse, so without this a click on the top menu also
        presses whatever is under it in the menu below. The host paints the
        windows and so knows which one is visible at a point; mimgui's gate
        asks it before letting a button, the wheel or the position in. Only
        installed alongside the compositor: without it, load order decides
        what is visible and the host's answer would not match the screen.
    ]]
    if self._composited and type(imguiM.SetMouseFilter) == 'function' then
        imguiM.SetMouseFilter(function(x, y) return client:coveredAt(x, y) end)
    end
end

--- Who is covering `name`, or nil. Always nil without attachLayers.
function Registry:occludedBy(name)
    local client = self.layerClient
    if not client then return nil end
    local ok, result = pcall(client.occluder, client, self.layerPrefix .. ':' .. name)
    return ok and result or nil
end

--- Is another mod's window on top at screen point (x, y)? Always false
--- without attachLayers, or with a host too old to answer.
function Registry:coveredAt(x, y)
    local client = self.layerClient
    if not client or type(client.coveredAt) ~= 'function' then return false end
    local ok, result = pcall(client.coveredAt, client, x, y)
    return ok and result == true
end

function Registry:get(name) return self.entries[name] end
function Registry:names()
    local out = {}
    for i, n in ipairs(self.order) do out[i] = n end
    return out
end

--- needsFrame() -> true while there is something to draw or to finish: a
--- visible window, one that closed and has not had its close edge yet (render
--- runs onClose and retires its layer declaration), a toast, or addContent
--- content. akacross.app skips the whole ImGui frame when it is false.
function Registry:needsFrame()
    if window.editBarVisible and window.editBarVisible() then return true end
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        if e._wasVisible or self:visible(name) then return true end
    end
    return extraLayer() ~= nil
end

--[[
    REFRESH (0.9.0). A window may say how often its content needs redrawing
    while nobody interacts with it: spec.refresh = 20 (Hz), or a function
    returning that (nil: every frame) - window.displayHz to follow the
    monitor. canHold() is true while every visible
    window has a refresh, nothing is opening or closing, there is no other content
    (toasts, addContent), the frame is composited by the overlay host - which
    paints the last one again (hold) - and the soonest refresh is not due.
    akacross.app answers mimgui's CanHold with it, so a script whose screen
    is a stats panel or a gauge renders 20 or 60 times a second, not 200+.
]]
local holdClock = os.clock

--[[
    DISPLAY HZ (0.10.1). The monitor's refresh rate, for a window whose content
    moves with the game (fastmap's mini map): `refresh = window.displayHz`
    redraws it once for every frame the screen can show, so no shown frame is
    stale, and a game running faster than the screen does not redraw it for
    frames nobody sees. EnumDisplaySettingsA(ENUM_CURRENT_SETTINGS) on the
    primary display (user32, which LuaJIT's ffi.C carries on Windows), read
    again at most every 5 s so a mode change is picked up; 60 where it cannot
    be read (moondev on Linux) or reads 0/1 (the driver's default).
]]
local DISPLAY_FALLBACK_HZ, DISPLAY_REREAD_S = 60, 5
local displayHzValue, displayHzAt, devmode = nil, -math.huge, nil

function window.displayHz()
    local now = holdClock()
    if displayHzValue and now - displayHzAt < DISPLAY_REREAD_S then return displayHzValue end
    displayHzAt = now
    local hz
    local okFfi, ffi = pcall(require, 'ffi')
    if okFfi and ffi.os == 'Windows' then
        pcall(ffi.cdef, 'int __stdcall EnumDisplaySettingsA(const char *device, unsigned long mode, void *devmode);')
        local ok, v = pcall(function()
            -- DEVMODEA is 156 bytes: dmSize (WORD) at 36, dmDisplayFrequency
            -- (DWORD) at 120. A larger buffer, zeroed, with dmSize set.
            devmode = devmode or ffi.new('uint8_t[256]')
            ffi.fill(devmode, 256)
            ffi.cast('uint16_t *', devmode + 36)[0] = 156
            if ffi.C.EnumDisplaySettingsA(nil, 0xFFFFFFFF, devmode) == 0 then return nil end
            return tonumber(ffi.cast('uint32_t *', devmode + 120)[0])
        end)
        if ok and type(v) == 'number' and v > 1 then hz = v end
    end
    displayHzValue = hz or DISPLAY_FALLBACK_HZ
    return displayHzValue
end

function Registry:canHold(now)
    if not self._composited or not self.layerClient or not self._renderedAt then return false end
    -- editing: outlines, drags and wheel resizes follow the pointer every frame
    if window.editing and window.editing() then return false end
    local interval, any = math.huge, false
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        local visible = self:visible(name)
        if visible ~= (e._wasVisible or false) then return false end   -- an edge to run
        if visible then
            -- any role: nothing can be clicked or typed into while the cursor
            -- is not wanted, which akacross.app checks before asking
            if e._focusRequested then return false end
            local hz = e.refresh
            if type(hz) == 'function' then
                local ok, v = pcall(hz)
                hz = ok and v or nil
            end
            -- IDLE (0.9.1): a window that asks for the pointer - a menu - has
            -- an idle rate even without a refresh: spec.idle (Hz), 15 when not
            -- given, false for every frame; or a function returning one of
            -- those (0.10.2 - window.displayHz behind a setting). akacross.app
            -- holds it only while no mouse or key input arrived for a moment,
            -- so it is drawn at full rate while used and at this rate while it
            -- just sits open.
            local ac = e.allowCursor
            local idle = e.idle
            if type(idle) == 'function' then
                local ok, v = pcall(idle)
                -- not `ok and v or nil`: that turns an answer of false
                -- (every frame) into nil (the default rate)
                if ok then idle = v else idle = nil end
            end
            if hz == nil and idle ~= false and (ac == true or ((type(ac) == 'cdata' or type(ac) == 'table') and ac[0])) then
                hz = tonumber(idle) or window.IDLE_HZ
            end
            if type(hz) ~= 'number' or hz <= 0 then return false end
            if 1 / hz < interval then interval = 1 / hz end
            any = true
        end
    end
    if not any or extraLayer() ~= nil then return false end
    return ((now or holdClock()) - self._renderedAt) < interval
end

--- pointerOver(x, y, margin) -> true when a screen point is over (or within
--- `margin` pixels of) one of this registry's visible windows, as last placed.
--- akacross.app asks it before holding under somebody else's pointer: the
--- window about to be clicked renders, the rest keep their rate.
function Registry:pointerOver(x, y, margin)
    margin = margin or 0
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        if self:visible(name) then
            local r = self:_screenRect(e)
            if x >= r.x - margin and x < r.x + r.w + margin
               and y >= r.y - margin and y < r.y + r.h + margin then
                return true
            end
        end
    end
    return false
end

--- hold() -> true when the overlay host paints the last frame again.
function Registry:hold()
    local client = self.layerClient
    if not (client and client.hold) then return false end
    local ok, held = pcall(client.hold, client)
    return ok and held == true
end

-- visible(name) -> bool. The single predicate behind both render and cursor.
--[[
    Another program's screen over the game: open.mp's server browser
    (akacross.omp_browser). omp-client draws it before MoonLoader, so anything
    of ours would land on top of it, and it takes the input while it is up.
    Every window counts as hidden then, so none draws, takes a click, holds
    the cursor or locks the player; their `open` is untouched and they come
    back when it closes. Resolved on first use; false = not installed.
]]
local ompBrowser
function window.foreignScreen()
    if ompBrowser == nil then
        local ok, mod = pcall(require, 'akacross.omp_browser')
        ompBrowser = ok and type(mod) == 'table' and type(mod.open) == 'function' and mod or false
    end
    if not ompBrowser then return false end
    local ok, open = pcall(ompBrowser.open)
    return ok and open == true
end

function Registry:visible(name)
    local e = self.entries[name]
    if not e or not e.open[0] then return false end
    if window.foreignScreen() then return false end
    local ok, result = pcall(e.conditions)
    if not ok then
        self.log(('akacross.window: %s conditions error: %s'):format(name, tostring(result)))
        return false
    end
    -- whileEditing: shown while editing even when it would be hidden (a feed
    -- with nothing in it, a gauge while on foot), so it can still be placed
    if not result and e.movable and e.whileEditing and window.editing() then
        local w = e.whileEditing
        if type(w) == 'function' then
            local okW, v = pcall(w)
            w = okW and v
        end
        if w then return true end
    end
    return result and true or false
end

--[[
    Which window Escape acts on: the interactive window ImGui reported focused
    on the last rendered frame. Registration order is intentionally irrelevant:
    clicking or dragging an older sibling brings it forward and makes it the
    only target.

    A window takes Escape when `escape` says so, and otherwise when it holds the
    cursor. `role = 'overlay'` never takes Escape. For a role window, `escape`
    overrides the cursor default - false to opt out, true to opt in, or a
    function asked each time (sensitivity uses this while temporarily releasing
    its cursor for test-look).
]]
function Registry:_takesEscape(name)
    local e = self.entries[name]
    if e.role ~= window.ROLE_WINDOW then return false end
    local esc = e.escape
    if esc == nil then
        return (e.allowCursor and e.allowCursor[0]) and true or false
    end
    if type(esc) == 'function' then
        local ok, want = pcall(esc, name)
        if not ok then
            self.log(('akacross.window: %s escape error: %s'):format(name, tostring(want)))
            return false
        end
        return want and true or false
    end
    return esc and true or false
end

function Registry:escapeTarget()
    local name = self.focused
    if name and self:visible(name) and self:_takesEscape(name) then return name end
    return nil
end

-- Programmatic focus uses the same deferred path as opening and dragging, so
-- it is safe to call outside an ImGui frame. The next render brings the window
-- to the front through SetNextWindowFocus.
function Registry:focus(name)
    local e = self.entries[name]
    if not e or e.role ~= window.ROLE_WINDOW then return false end
    e._focusRequested = true
    return true
end

--[[
    Close whatever Escape is pointing at. `onEscape`, if the window has one,
    runs instead of clearing `open`: return true to say the key was spent
    (an armed overlay disarming rather than vanishing), anything else to close
    as well.
]]
function Registry:closeEscapeTarget()
    local name = self:escapeTarget()
    if not name then return end
    local e = self.entries[name]
    if e.onEscape then
        local ok, handled = pcall(e.onEscape, name)
        if not ok then
            self.log(('akacross.window: %s onEscape error: %s'):format(name, tostring(handled)))
        elseif handled then
            return
        end
    end
    e.open[0] = false
end

--[[
    buildSizes() -> registry

    Runs every window's sizer, then reclamps. Call on load and from
    scaleM.onRebuild, so a UI-scale or resolution change recomputes both.
]]
function Registry:buildSizes()
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        --[[
            SCALE titlebarHeight (0.4.0). It was the one number on a window spec
            that nothing scaled.

            Every mod writes `titlebarHeight = new.int(30)` once and hands that
            value straight to style.titleBar as `scaledHeight`, which is
            documented as an ALREADY-scaled height and uses it verbatim. The
            same number is also the drag zone. So above 1080p the window grew
            and its bar did not, in three visible ways at once: a 30px strip
            across the top of a frame twice that scale, a close button sized to
            the bar and therefore half the height of everything beside it, and
            a title centred with (h - GetTextLineHeight()) * 0.5 - which goes
            NEGATIVE once the scaled font is taller than 30px, drawing the title
            above the bar it belongs to.

            autobind was the only mod that got this right, with exactly this
            clause written inline before its own add(). Hoisting it here fixes
            every window in every mod at once, keeps the drag zone and the
            painted bar as one rectangle by construction, and means a new mod
            cannot get it wrong by forgetting. autobind's copy still runs and is
            harmless: the entry IS the spec table, so both see the same
            _baseTitlebar and compute the same answer.

            The base is remembered rather than scaled in place, because
            buildSizes() re-runs on every scale change and scaling the scaled
            value would compound. Overlays pass -1 and are skipped.
        ]]
        if scaleM and e.titlebarHeight and e.titlebarHeight[0] > 0 then
            e._baseTitlebar = e._baseTitlebar or e.titlebarHeight[0]
            e.titlebarHeight[0] = scaleM.i(e._baseTitlebar)
        end
        if e.sizer then
            local ok, err = pcall(e.sizer, e.size)
            if not ok then
                self.log(('akacross.window: %s sizer error: %s'):format(name, tostring(err)))
            end
        end
    end
    return self:clamp()
end

--[[
    clamp() -> registry

    Keep saved anchors on-screen. Positions are absolute px persisted across
    sessions, so one saved at a larger resolution - or a window that has since
    grown - can strand a window off-screen with its titlebar unreachable. Uses
    the same box math as the drag clamp so the two agree.
]]
-- Clamps `out` (default: the entry's own pos) so the window's box is on screen.
local function clampEntry(sr, e, out)
    -- same rect the drag uses, so the two agree on an auto-resize window
    local pos, size, pivot = e.pos, dragRect(e), e.pivot
    if not (sr and pos and size and pivot) then return end
    out = out or pos
    local border = (e.borderSize and e.borderSize[0]) or 0
    local w = size.x > 0 and size.x or 0
    local h = size.y > 0 and size.y or 0
    local boxX = pos.x - w * pivot.x
    local boxY = pos.y - h * pivot.y
    local maxX = math.max(border / 2, sr.x - w - border / 2)
    local maxY = math.max(border / 2, sr.y - h - border / 2)
    if boxX < border / 2 then boxX = border / 2 elseif boxX > maxX then boxX = maxX end
    if boxY < border / 2 then boxY = border / 2 elseif boxY > maxY then boxY = maxY end
    out.x = boxX + w * pivot.x
    out.y = boxY + h * pivot.y
end

function Registry:clamp()
    for _, name in ipairs(self.order) do clampEntry(self.screenRes, self.entries[name]) end
    return self
end

-- Drag + place one window. Mirrors autobind's setupWindowDraggingAndSize.
function Registry:_placeWindow(name, e)
    local dragging = self:_draggable(e)
    local border = (e.borderSize and e.borderSize[0]) or 0
    local titlebar = (e.titlebarHeight and e.titlebarHeight[0]) or -1
    -- Drawn on screen every frame, not only after buildSizes: an onOpen that
    -- restores a saved position (autofps) lands after that clamp, and a window
    -- grown with the UI scale opened with its close button off-screen. Only
    -- what is DRAWN is clamped, and dragged from: an auto-resize window that
    -- grows for a moment near an edge (radio's volume row) would otherwise be
    -- pushed for good. A drag writes the position it ends at.
    local shown = e._shownPos or imgui.ImVec2(0, 0)
    e._shownPos = shown   -- kept: _startDrag tests the box where it is drawn
    shown.x, shown.y = e.pos.x, e.pos.y
    clampEntry(self.screenRes, e, shown)
    local moved, posX, posY = imgui_funcs.handleWindowDragging(
        name, shown, dragRect(e), e.pivot, border,
        self.mousePos, self.screenRes, dragging, titlebar, false)
    if moved then
        e.pos.x, e.pos.y = posX, posY
        shown.x, shown.y = posX, posY
    end
    imgui.SetNextWindowPos(shown, imgui.Cond.Always, e.pivot)
    -- A still-zero size means nobody has measured this window: either its
    -- sizer has not run, or it is an AlwaysAutoResize window whose size ImGui
    -- owns. Forcing Always in that case fights the auto-fit, so leave it.
    if e.size.x > 0 or e.size.y > 0 then
        imgui.SetNextWindowSize(e.size, imgui.Cond.Always)
    end
end

--[[
    Is this window draggable right now?

    `dragging` is normally a cdata bool, but a FUNCTION is allowed and is asked
    every frame, the same way `layer` is. That is how a window gates dragging
    on something else being true - fastmap's minimap is only movable while its
    settings menu is open, the edit-mode pattern autobind's HUD elements
    already use, so it cannot be shoved around by a stray click during play.

    A throwing gate reads as "not draggable": refusing to move something is the
    safe answer, and moving it on an error is not.
]]
function Registry:_draggable(e)
    if e.movable then return window.editing() end
    local d = e.dragging
    if d == nil then return false end
    if type(d) == 'function' then
        local ok, value = pcall(d)
        return ok and value and true or false
    end
    return d[0] and true or false
end

--- Is the cursor on this overlay's own box, with nothing above it there?
--- Only consulted for windows that asked with `dragOverWindows`.
function Registry:_overlayGrabbable(name, e)
    local mp = self.mousePos
    if not mp then return false end
    local function covers(rect)
        return mp.x >= rect.x and mp.x < rect.x + rect.w
           and mp.y >= rect.y and mp.y < rect.y + rect.h
    end
    if not covers(self:_screenRect(e)) then return false end
    local mine = self:layerOf(e)
    for _, other in ipairs(self.drawOrder) do
        if other ~= name and self:visible(other) then
            local oe = self.entries[other]
            if self:layerOf(oe) > mine and covers(self:_screenRect(oe)) then
                return false
            end
        end
    end
    --[[
        Another mod's window on top at the cursor, when the host is there to
        say so. The point, not the box: occludedBy() answers "does anything
        higher overlap this window anywhere", and the minimap sits on the
        bottom layer, so one HUD element over a corner of it (hitinformer's
        damage boxes, 2026-10-13) made the whole map ungrabbable - in /layout
        and in fastmap's own edit alike - with nothing on top where the user
        clicked. coveredAt is the host's answer for the point itself, the same
        one mimgui's mouse filter asks before letting the click in.
    ]]
    return not self:coveredAt(mp.x, mp.y)
end

-- Called inside Begin/End after widgets have claimed their clicks. Rectangle
-- tests alone accept covered title bars; ImGui's hover test respects z-order,
-- child windows, popups and active items. Never allow overlapped windows here.
function Registry:_startDrag(name, e)
    if not e.open[0] or not self:_draggable(e)
        or not imgui.IsMouseClicked(0) then return end
    local canStart
    if e.role == window.ROLE_OVERLAY and e.dragOverWindows then
        --[[
            Grabbable on its own box even with a window under the cursor.

            The default rule below asks ImGui "is ANY window hovered", which is
            the right question for an overlay that must never steal a click -
            but it also means an overlay can never be moved while a window is
            open anywhere under the pointer. fastmap's minimap needs to be: the
            full map is screen-sized, so the answer is always yes and the
            minimap became unmovable the moment the map opened.

            The registry knows what it is drawing, so it can ask the narrower
            question instead: is the cursor on MY box, with nothing of mine
            drawn above me there, and nothing from another mod on top either.
            Widget and active-item clicks are still protected - the drag helper
            refuses to start on IsAnyItemHovered/IsAnyItemActive.
        ]]
        canStart = self:_overlayGrabbable(name, e)
    elseif e.role == window.ROLE_OVERLAY then
        -- NoMouseInputs overlays are manually draggable only on bare space.
        canStart = not imgui.IsWindowHovered(imgui.HoveredFlags.AnyWindow)
    else
        canStart = imgui.IsWindowHovered(imgui.HoveredFlags.RootAndChildWindows)
    end
    if not canStart then return end
    local _, _, _, started = imgui_funcs.handleWindowDragging(
        name, e._shownPos or e.pos, dragRect(e), e.pivot, (e.borderSize and e.borderSize[0]) or 0,
        self.mousePos, self.screenRes, true,
        (e.titlebarHeight and e.titlebarHeight[0]) or -1, true)
    if started and e.role == window.ROLE_WINDOW then imgui.SetWindowFocus() end
end

--[[
    _reportDrawError(name, err)

    A draw error is almost never a one-off: the window keeps rendering, so the
    same failure repeats every frame. Logging it raw produced ~70 identical
    lines per second in moonloader.log (observed 2026-08-09, a speedometer
    reaching for a font its entry had not built). Report the first occurrence
    immediately, then suppress the identical message and summarise how many
    times it repeated.
]]
function Registry:_reportDrawError(name, err)
    local key = name .. '\0' .. tostring(err)
    local record = self.errorSeen[key]
    if not record then
        self.errorSeen[key] = {count = 1, reported = 1}
        self.log(('akacross.window: %s draw error: %s'):format(name, tostring(err)))
        return
    end

    record.count = record.count + 1
    -- 1, 10, 100, 1000, ... : enough to show it is still happening without
    -- burying everything else in the log
    if record.count >= record.reported * 10 then
        record.reported = record.count
        self.log(('akacross.window: %s draw error (x%d): %s')
            :format(name, record.count, tostring(err)))
    end
end

-- Forget suppressed errors, so a fixed-then-broken-again window reports afresh.
function Registry:clearErrors()
    self.errorSeen = {}
    return self
end

--[[
    render() -> drawnCount, escapeClosed

    Call from inside a mimgui OnFrame. Every window that is open and whose
    conditions pass gets styled, placed, begun, drawn, ended and unwound.

    The unwind is unconditional: a draw that throws still gets its End() and
    its style pops, because ImGui state is global to the frame and leaking it
    would corrupt every window drawn after this one.
]]
-- akacross.perf, resolved on the first draw (require, not package.loaded:
-- moondev keeps each script's modules apart from it). false = not installed.
local perfModule

function Registry:render()
    self._renderedAt = holdClock()
    local drawn = 0
    local focusedThisFrame, clickedThisFrame, requestedThisFrame
    -- Any button, so a right-click on a menu raises it like a left-click does.
    local pressed = imgui.IsMouseClicked(0) or imgui.IsMouseClicked(1)
                 or imgui.IsMouseClicked(2)
    -- Submitted in layer order, lowest first. This establishes the correct
    -- initial display order; ImGui then preserves and updates the interactive
    -- windows' z-order among themselves as they gain focus. With the default
    -- layers this is exactly the old overlays-then-windows pass.
    -- A dynamic layer can change the order between frames; a static registry
    -- keeps the order it was built with and sorts nothing here.
    if self._dynamicLayers then self:_rebuildDrawOrder() end
    do
        local names = self.drawOrder
        for _, name in ipairs(names) do
            local e = self.entries[name]
            local isVisible = self:visible(name)

            -- Cross-script layering, when attachLayers said to.
            --
            -- This PUBLISHES and does not hide. An earlier version stood a
            -- window down while a higher layer covered it, which is the only
            -- lever yielding offers and the wrong one: two menus from two mods
            -- should both stay on screen and swap which is on top as you use
            -- them, and yielding can only ever remove one of them. Real
            -- mutual z-order needs the host to DRAW the windows; until it
            -- does, load order decides what overlaps what and this is the map
            -- the host will need.
            --
            -- What is published is INTENT - "this window wants this space" -
            -- so a window keeps its claim for as long as it is open.
            if self.layerClient then
                pcall(self.layerClient.declare, self.layerClient,
                      self.layerPrefix .. ':' .. name, self:layerOf(e),
                      isVisible and self:_screenRect(e) or nil, isVisible)
            end

            -- Edge detection before anything draws, so onOpen can size or
            -- reset state that this very frame will read.
            if isVisible ~= (e._wasVisible or false) then
                e._wasVisible = isVisible
                if isVisible and e.role == window.ROLE_WINDOW then
                    -- A newly-opened menu is the user's current task. Focus
                    -- also puts it above older menus while passive overlays
                    -- stay below.
                    e._focusRequested = true
                end
                -- not `isVisible and e.onOpen or e.onClose`: with no onOpen
                -- that ran onClose when the window OPENED
                local hook
                if isVisible then hook = e.onOpen else hook = e.onClose end
                if hook then
                    local ok, err = pcall(hook, name)
                    if not ok then
                        self.log(('akacross.window: %s %s hook error: %s')
                            :format(name, isVisible and 'onOpen' or 'onClose', tostring(err)))
                    end
                end
            end

            if isVisible then
                local pusher = self.pusher
                pusher.vars, pusher.colors, pusher.fonts = 0, 0, 0

                if e.style then
                    local ok, err = pcall(e.style, pusher)
                    if not ok then
                        self.log(('akacross.window: %s style error: %s'):format(name, tostring(err)))
                    end
                end

                self:_placeWindow(name, e)

                if e._focusRequested then
                    imgui.SetNextWindowFocus()
                    e._focusRequested = false
                    -- Opened or focused by code, not by a click: there is no
                    -- point for the host to arbitrate, it simply comes forward.
                    if e.role == window.ROLE_WINDOW then requestedThisFrame = name end
                end

                local flags = e.flags
                local editingThis = e.movable and window.editing()
                if editingThis and e.role == window.ROLE_WINDOW then
                    -- a window that ignores the mouse in play takes it while
                    -- editing, or it could not be grabbed
                    flags = bit.band(flags, bit.bnot(imgui.WindowFlags.NoMouseInputs or 0))
                end
                local opened = imgui.Begin(name, e.open, flags)

                -- Record what ImGui actually made this window, so an
                -- auto-resize window has a drag box next frame. Valid between
                -- Begin and End whether or not the window is collapsed.
                local actual = imgui.GetWindowSize()
                if not e.measured then
                    e.measured = imgui.ImVec2(actual.x, actual.y)
                else
                    e.measured.x, e.measured.y = actual.x, actual.y
                end

                if opened then
                    if e.overlay and not e.overlay[0] and self.onTitleBar then
                        local title = e.title and e.title() or name
                        pcall(self.onTitleBar, name, title)
                    end
                    if e.draw then
                        -- akacross.perf, when this state loaded it and /perf is on:
                        -- one row per window, nested under the frame's event
                        if perfModule == nil then
                            local ok, p = pcall(require, 'akacross.perf')
                            perfModule = ok and type(p) == 'table' and p or false
                        end
                        local perf, pt, pm = perfModule, nil, nil
                        if perf and perf.on then pt, pm = perf.begin() end
                        local ok, err = pcall(e.draw)
                        if pt then
                            e._perfKey = e._perfKey or ('ui:' .. name)
                            perf.finish(e._perfKey, pt, pm, true)
                        end
                        if not ok then
                            if self.onError then
                                pcall(self.onError, name, err)
                            else
                                self:_reportDrawError(name, err)
                            end
                        end
                    end
                    drawn = drawn + 1
                end
                if editingThis then self:_drawEditFrame(name, e) end
                self:_startDrag(name, e)
                if e.role == window.ROLE_WINDOW
                    and imgui.IsWindowFocused(imgui.FocusedFlags.RootAndChildWindows) then
                    focusedThisFrame = name
                end
                if e.role == window.ROLE_WINDOW and pressed
                    and imgui.IsWindowHovered(imgui.HoveredFlags.RootAndChildWindows) then
                    clickedThisFrame = name
                end
                imgui.End()
                pusher:_unwind()
            else
                imgui_funcs.resetCurrentWindowDragging(name)
            end
        end
    end
    --[[
        A click on one of this script's windows raises the script above others
        on its layer - but ONLY if the host agrees this script really was the
        one clicked. When two mods' menus overlap, both see the click on their
        own window; without the host arbitrating, both would raise and the
        tiebreak would be meaningless.

        It is asked on every CLICK, not when ImGui focus changes. Focus is
        per-context: clicking mod B's menu does not unfocus mod A's in A's
        context unless the click also missed A's windows, and A's menu stays
        focused in A for as long as you only click A. So "focus changed" fires
        once, when the menu first opens, and then never again until you click
        empty space and make EVERY context drop focus - which is exactly the
        bug this replaces: two menus open, the first one pinned on top until
        you click nothing.

        Programmatic focus (opening, :focus()) has no point to arbitrate and
        simply raises. Unattached, or with no host, focus is this script's
        business alone and the old change-of-focus rule stands.
    ]]
    local client = self.layerClient
    if client and client.focusAt and client.connected and client:connected() then
        if requestedThisFrame and client.raise then
            local assigned = client:raise(self.layerPrefix .. ':' .. requestedThisFrame)
            if assigned then self:_bumpFocus(assigned) end
        elseif clickedThisFrame then
            local mp = self.mousePos
            local assigned = client:focusAt(self.layerPrefix .. ':' .. clickedThisFrame,
                                            mp and mp.x or 0, mp and mp.y or 0)
            -- nil means another script's window was really on top at that
            -- point; it raises instead of this one.
            if assigned then self:_bumpFocus(assigned) end
        end
    elseif focusedThisFrame and focusedThisFrame ~= self.focused then
        self:_bumpFocus()
    end
    self.focused = focusedThisFrame
    self:_editWheel()
    self:_drawEditBar()
    self:_wireCompositor()
    -- Resolve Escape only after this frame has replaced the cached focus. This
    -- removes the one-frame click/drag race where the previously focused menu
    -- could otherwise close. The window was already submitted this frame; its
    -- open bool takes effect immediately for ownership and on the next draw.
    local escapeClosed = window.escapeTick()
    window.publishTextInput()
    return drawn, escapeClosed
end

--[[
    Is an ImGui text field focused in ANY script?

    A hotkey on a letter must stand down while someone is typing, and the
    field may belong to another mod: every script has its own ImGui context,
    so io.WantTextInput here only ever sees this script's. mimgui does swallow
    the keystroke for the field's owner, but whether a script loaded BEFORE it
    sees the key first depends on load order, so that is not a guarantee.

    So every script drawing through this registry publishes "a field of mine
    was focused at tick T" into a process-wide environment variable, once per
    frame while it is true, and a hotkey asks whether any script published
    within the last few frames. The environment block is shared by every Lua
    state in the process, needs no host script, and a crashed publisher simply
    ages out. Where kernel32 is not there (moondev on Linux) it degrades to
    this script's own context.
]]
local TEXT_INPUT_VAR = 'AKACROSS_TEXT_INPUT_TICK'
local TEXT_INPUT_MAX_AGE_MS = 250
local k32   -- ffi.C with the three calls declared, or false when unavailable
local tickBuf

local function kernel32()
    if k32 == nil then
        k32 = false
        local okFfi, ffi = pcall(require, 'ffi')
        if okFfi and ffi.os == 'Windows' then
            -- One pcall per declaration: another module of this script may
            -- have declared any of them already, which is fine.
            pcall(ffi.cdef, 'int __stdcall SetEnvironmentVariableA(const char *name, const char *value);')
            pcall(ffi.cdef, 'unsigned long __stdcall GetEnvironmentVariableA(const char *name, char *buf, unsigned long size);')
            pcall(ffi.cdef, 'unsigned long __stdcall GetTickCount(void);')
            local ok = pcall(function()
                return ffi.C.SetEnvironmentVariableA and ffi.C.GetEnvironmentVariableA and ffi.C.GetTickCount
            end)
            if ok then
                k32 = ffi.C
                tickBuf = ffi.new('char[16]')
            end
        end
    end
    return k32 or nil
end

local function ownTextInput()
    local ok, io = pcall(imgui.GetIO)
    return ok and io ~= nil and io.WantTextInput == true
end

--- Called by render() once per frame. Writes only while a field is focused.
function window.publishTextInput()
    if not ownTextInput() then return end
    local c = kernel32()
    if c then c.SetEnvironmentVariableA(TEXT_INPUT_VAR, tostring(tonumber(c.GetTickCount()))) end
end

--- True while any script's ImGui text field has focus (see above). Cheap
--- enough for a keypress; do not poll it every frame for no reason.
function window.textInputActive()
    local ok, active = pcall(function()
        local c = kernel32()
        if not c then
            return ownTextInput()
        end
        local n = tonumber(c.GetEnvironmentVariableA(TEXT_INPUT_VAR, tickBuf, 16))
        if n == 0 or n >= 16 then return false end
        local t = tonumber(require('ffi').string(tickBuf, n))
        if not t then return false end
        -- GetTickCount wraps at 2^32 ms (49.7 days); age modulo that.
        local age = (tonumber(c.GetTickCount()) - t) % 4294967296
        return age < TEXT_INPUT_MAX_AGE_MS
    end)
    return not ok or active == true
end

--[[
    LAYOUT EDIT (0.10.0)

    On-screen elements - the windows a mod adds with `movable = true`, and any
    editor of its own it declares with addEditable - are moved and resized only
    while the layout is being edited, never by a stray click in play. Two ways:

        local   this mod's elements, from its Interface tab (Edit layout)
        global  every mod's at once, from any mod's Interface tab (Edit all)
                or the overlay host's /layout

    The global switch is a process environment variable, the way the text-input
    tick above is shared: every Lua state reads the same block, no host needed,
    and the game's exit ends it. Without kernel32 (moondev) it is this state's.

    While editing, a movable window takes the pointer and holds the player
    still, shows an outline and its name, drags from anywhere that is not a
    control, and resizes with the wheel when it has `resize`:

        resize = {get = function() return cdata end | cdata,   -- a float[1]
                  min = 0.5, max = 2.5, step = 0.05,
                  onChange = fn,     -- every notch (geometry)
                  onCommit = fn}     -- once the wheel rests (a font re-bake)

    `whileEditing = true` (or a function) shows it while editing even when its
    conditions say no (a gauge while on foot), so it can still be placed. Escape ends an
    edit before it closes any menu; the mod that started it draws a Done bar.
]]
window.EDIT_VAR = 'AKACROSS_LAYOUT_EDIT'
local editLocal, editStarter, editFallback = false, false, false
local editPolledAt, editPolled, editBuf = -1, false, nil
local EDIT_POLL = 0.1

local function readGlobalEdit()
    local c = kernel32()
    if not c then return editFallback end
    editBuf = editBuf or require('ffi').new('char[4]')
    local n = tonumber(c.GetEnvironmentVariableA(window.EDIT_VAR, editBuf, 4))
    return n == 1 and editBuf[0] == 49   -- "1"
end

--- Every mod's layout is being edited (polled at most ten times a second).
function window.globalEditing()
    local now = os.clock()
    if now - editPolledAt >= EDIT_POLL or now < editPolledAt then
        editPolledAt = now
        local ok, v = pcall(readGlobalEdit)
        editPolled = ok and v == true
    end
    return editPolled
end
function window.localEditing() return editLocal end
--- This mod's on-screen elements move and resize right now.
function window.editing() return editLocal or window.globalEditing() end
--- 'global', 'local' or nil.
function window.editScope()
    if window.globalEditing() then return 'global' end
    return editLocal and 'local' or nil
end

--- setEditing('local' | 'global', on). setEditing(nil, false) ends both.
function window.setEditing(scope, on)
    on = on and true or false
    if scope == nil or scope == 'local' then editLocal = scope == 'local' and on end
    if scope == nil or scope == 'global' then
        if scope == 'global' or window.globalEditing() then
            local c = kernel32()
            if c then pcall(c.SetEnvironmentVariableA, window.EDIT_VAR, on and '1' or '0') end
            editFallback = scope == 'global' and on
            editPolled, editPolledAt = scope == 'global' and on, os.clock()
            editStarter = scope == 'global' and on
        end
    end
end

--- An on-screen editor of the mod's own that follows the layout edit (hud's
--- text elements, autobind's boxes, the badge): counts as editable, so the
--- Interface tab offers the buttons, and keeps the pointer up while editing.
function window.addEditable()
    window._editables = (window._editables or 0) + 1
    window._customEditors = (window._customEditors or 0) + 1
end
function window.hasEditables() return (window._editables or 0) > 0 end

--- The Done bar shows in the mod that is editing alone, or that started a
--- global edit (the overlay host's banner names /layout for the rest).
function window.editBarVisible()
    if editLocal then return true end
    return editStarter and window.globalEditing()
end

editEscape = {
    armed = function() return window.editing() end,
    close = function() window.setEditing(nil, false) end,
}

-- The edit colours: one amber for every mod, so a global edit reads as one tool.
local EDIT_LINE, EDIT_FILL, EDIT_TAG, EDIT_INK = 0xFF2EB8F2, 0x182EB8F2, 0xE6141820, 0xFFFFFFFF
local ea, eb = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local function editRect(dl, x1, y1, x2, y2, col)
    ea.x, ea.y, eb.x, eb.y = x1, y1, x2, y2
    dl:AddRectFilled(ea, eb, col)
end

local function resizeVar(e)
    local r = e.resize
    if not r then return nil end
    local v = r.get
    if type(v) == 'function' then
        local ok, got = pcall(v)
        v = ok and got or nil
    end
    return v
end

--- Inside the window, after its content: the outline and the name tag.
function Registry:_drawEditFrame(name, e)
    local okDl, dl = pcall(imgui.GetForegroundDrawList)
    if not okDl or dl == nil then return end
    local p, sz = imgui.GetWindowPos(), imgui.GetWindowSize()
    local x1, y1, x2, y2 = p.x, p.y, p.x + sz.x, p.y + sz.y
    local t = math.max(1, math.floor((scaleM and scaleM.f(2) or 2) + 0.5))
    editRect(dl, x1, y1, x2, y2, EDIT_FILL)
    editRect(dl, x1, y1, x2, y1 + t, EDIT_LINE)
    editRect(dl, x1, y2 - t, x2, y2, EDIT_LINE)
    editRect(dl, x1, y1, x1 + t, y2, EDIT_LINE)
    editRect(dl, x2 - t, y1, x2, y2, EDIT_LINE)
    local label = e.label or name
    if window.globalEditing() and self.owner then label = self.owner .. '  ' .. label end
    local v = resizeVar(e)
    if v then label = ('%s  %d%%'):format(label, math.floor(v[0] * 100 + 0.5)) end
    local ts = imgui.CalcTextSize(label)
    local pad = t * 2
    -- above the box when there is room, inside its top edge when not
    local ty = y1 - ts.y - pad * 2
    if ty < 0 then ty = y1 + t end
    editRect(dl, x1, ty, x1 + ts.x + pad * 2, ty + ts.y + pad * 2, EDIT_TAG)
    ea.x, ea.y = x1 + pad, ty + pad
    dl:AddText(ea, EDIT_INK, label)
end

--- The wheel over a resizable element while editing: the topmost one under
--- the pointer, on this mod's side of anything another mod draws above it.
function Registry:_editWheel()
    local now = os.clock()
    -- a resize commits once the wheel has rested
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        if e._resizeAt and now - e._resizeAt > 0.35 then
            e._resizeAt = nil
            if e.resize.onCommit then pcall(e.resize.onCommit) end
        end
    end
    if not window.editing() then return end
    local okIo, io = pcall(imgui.GetIO)
    local wheel = okIo and io ~= nil and io.MouseWheel or 0
    if wheel == 0 then return end
    local mp = self.mousePos
    if not mp then return end
    local client = self.layerClient
    if client and client.coveredAt then
        local ok, covered = pcall(client.coveredAt, client, mp.x, mp.y)
        if ok and covered then return end
    end
    for i = #self.drawOrder, 1, -1 do
        local name = self.drawOrder[i]
        local e = self.entries[name]
        if e._wasVisible then
            local shown = e._shownPos or e.pos
            local size = dragRect(e)
            local x0, y0 = shown.x - size.x * e.pivot.x, shown.y - size.y * e.pivot.y
            if mp.x >= x0 and mp.x < x0 + size.x and mp.y >= y0 and mp.y < y0 + size.y then
                -- a menu of ours over it takes its own wheel (a list scrolls)
                if not e.movable then return end
                local v = resizeVar(e)
                if not v then return end
                local r = e.resize
                local step = r.step or 0.05
                local value = math.max(r.min or 0.5, math.min(r.max or 2.5, v[0] + (wheel > 0 and step or -step)))
                value = math.floor(value / step + 0.5) * step
                if value ~= v[0] then
                    v[0] = value
                    if r.onChange then pcall(r.onChange) end
                    e._resizeAt = now
                end
                return
            end
        end
    end
end

local barFlags
--- The Done bar, top centre, in the mod that is editing alone or started it.
function Registry:_drawEditBar()
    if not window.editBarVisible() then return end
    local sr = self.screenRes
    local f = imgui.WindowFlags
    barFlags = barFlags or (f.NoTitleBar + f.NoResize + f.NoMove + f.NoCollapse + f.NoSavedSettings
        + f.AlwaysAutoResize + f.NoFocusOnAppearing + (f.NoNav or 0))
    ea.x, ea.y = sr.x / 2, (scaleM and scaleM.f(46) or 46)
    eb.x, eb.y = 0.5, 0
    imgui.SetNextWindowPos(ea, imgui.Cond.Always, eb)
    if imgui.Begin('##akacrossLayoutEdit', nil, barFlags) then
        local scope = window.globalEditing() and 'every mod' or (self.owner or 'this mod')
        imgui.Text(('Editing the layout of %s'):format(scope))
        imgui.TextDisabled('Drag an outlined element to move it, scroll over it to resize. Escape also finishes.')
        if imgui.Button('Done##akacrossLayoutEdit') then window.setEditing(nil, false) end
    end
    imgui.End()
end

--[[
    attachCursor(cursorM, prefix) -> registry

    Register every window as a cursor/input consumer. The condition is exactly
    the render predicate, so a window can never hold the cursor while invisible.

    `input` defaults to true because even a pure overlay needs ImGui to keep
    receiving mouse events - that is what dragging reads. A window that wants
    to give look back to the game while staying open (sens's test-look bind)
    sets `allowInput` to the same bool it uses for `allowCursor`: releasing
    the pointer then also stops ImGui eating the mouse delta.
]]
function Registry:attachCursor(cursorM, prefix)
    if not cursorM then return self end
    prefix = prefix or 'window'
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        local input = true
        if e.allowInput then
            input = function() return e.allowInput[0] and true or false end
        end
        cursorM.register(prefix .. ':' .. name, {
            condition = function() return self:visible(name) end,
            -- a movable window wants the pointer, and holds the player still
            -- (the wheel resizes instead of switching weapons), while editing
            cursor = function()
                if e.movable and window.editing() then return true end
                return e.allowCursor and e.allowCursor[0] or false
            end,
            input = input,
            lock = function()
                if e.movable and window.editing() then return true end
                return e.lockPlayer and e.lockPlayer[0] or false
            end,
        })
    end
    -- the Done bar, and editing with nothing of ours on screen (hud's editor)
    cursorM.register(prefix .. ':layoutEdit', {
        condition = function() return window.editBarVisible() or (window.editing() and (window._customEditors or 0) > 0) end,
        cursor = true, input = true, lock = true,
    })
    return self
end

return window
