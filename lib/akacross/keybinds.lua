--[[
    akacross.keybinds - the click-then-press keybind editor, shared by the mods
    split out of autobind.

    Promoted out of fastmap.settings when `driving` needed the same thing for
    its shift keys. It was already generic - it takes a binds table and a row
    list and knows nothing about maps - so the alternative was a second copy of
    115 lines that would drift the first time either mod fixed a chord bug.

    A bind is autobind's shape, which every mod here uses:

        Keybinds.GearUp = {Toggle = new.bool(true),
                           Keys = {VK_MENU, VK_G},
                           Types = {'KeyDown', 'KeyPressed'}}

    Keys is the chord in press order; Types is per key, 'KeyDown' for the
    modifiers that must be held and the trigger type for the last one.

    WIRING: through akacross.hotkeys' set (0.4.0), never by hand -

        bindSet:render()                                  -- the tab
        if bindSet:message(msg, wparam) then return end   -- onWindowMessage

    The message hook is not optional: a settings window cannot see raw key
    messages, and polling isKeyDown in a render pass catches the click that
    armed the rebind. onWindowMessage is the only place a press arrives once,
    with its virtual-key code, before the game acts on it.

    STATE IS PER LUA STATE, which is what makes this safe to share: every
    MoonLoader script gets its own copy of the module, so two mods with a
    settings window open cannot capture each other's keys.
]]

local M = { _VERSION = '0.4.1' }  -- 0.4.1: a chord just bound settles until its keys are released (isSettling); 0.4.0: an armed rebind lapses once its editor is not drawn

local imgui = require('akacross.mimgui')
local scaleM = require('akacross.scale')
local imgui_funcs = require('akacross.imgui_funcs')
local style = require('akacross.style')
local vk = require('vkeys')
local hotkeys = require('akacross.hotkeys')

--[[
    Abbreviations, so a chord reads as "ALT + M" rather than spilling the row.

    KEYED ON WHAT vkeys ACTUALLY RETURNS. Eight of the eleven entries this
    table shipped with were keyed on names vkeys does not produce - 'Left
    Menu', 'Left Control', 'Spacebar', 'Escape' - so they never matched and
    every mod on this runtime has been drawing "Left Alt" and "Left Ctrl" at
    full width. Only the two shift entries were ever live.

    The names below were read out of lib/vkeys.lua rather than assumed, and
    keybinds_test walks the whole table against it, so an entry that stops
    matching is a failing test instead of a silently long label.
]]
local KEY_SHORT = {
    ['Left Ctrl']  = 'LCTRL',  ['Right Ctrl']  = 'RCTRL',
    ['Left Shift'] = 'LSHIFT', ['Right Shift'] = 'RSHIFT',
    ['Left Alt']   = 'LALT',   ['Right Alt']   = 'RALT',
    ['Alt'] = 'ALT', ['Ctrl'] = 'CTRL', ['Shift'] = 'SHIFT',
    ['Space'] = 'SPACE', ['Esc'] = 'ESC',
    -- Named the way the game's own controls menu names them, so a mod bind and
    -- a game bind read the same in two tabs of one settings panel.
    ['Left Button'] = 'MOUSE1', ['Right Button'] = 'MOUSE2',
    ['Middle Button'] = 'MOUSE3',
    ['X Button 1'] = 'MOUSE4', ['X Button 2'] = 'MOUSE5',
}
M.KEY_SHORT = KEY_SHORT

local function keyName(id)
    local ok, name = pcall(vk.id_to_name, id)
    if not ok or not name then return ('#%d'):format(tonumber(id) or 0) end
    return KEY_SHORT[name] or name
end

--- "ALT + M", or "unbound".
local function bindLabel(bind)
    if not bind or #bind.Keys == 0 then return "unbound" end
    local parts = {}
    for _, id in ipairs(bind.Keys) do parts[#parts + 1] = keyName(id) end
    return table.concat(parts, " + ")
end

M.keyName = keyName
M.bindLabel = bindLabel

--[[
    DEFAULT CHORDS - why these three exist rather than cjc's reset

    akacross.config configs implement "reset to defaults" through cjc, which
    snapshots the table during its first load. A keybinds config always has a
    `clear` hook, because bind lists must REPLACE on load and not merge, and
    that hook runs BEFORE the snapshot. So by the time cjc looks, every bind the
    saved file mentions has already had its Keys and Types emptied, and cjc
    records "no keys" as the default. Reset then unbinds instead of restoring.

    The fix is to capture the chords in the entry, straight after the Keybinds
    table is written and before any config machinery has touched it.

        local DEFAULTS = keybindsM.captureDefaults(Keybinds)   -- before cfg:load()
        ...
        cfg:load()
        if keybindsM.noneBound(Keybinds) then                  -- legacy repair
            keybindsM.restoreDefaults(Keybinds, DEFAULTS)
            cfg:save('keybinds')
        end

    A plain Lua copy is enough - Keys are numbers, Types are strings. Toggle is
    cdata and is deliberately NOT captured or restored: giving a bind its keys
    back should not also re-enable one the user switched off.
]]

--- Snapshot the chords as they ship. Call BEFORE the config set loads.
M.captureDefaults = hotkeys.captureDefaults
M.restoreDefaults = hotkeys.restoreDefaults
M.noneBound = hotkeys.noneBound
M.clearSaved = hotkeys.clearSaved
M.poller = hotkeys.poller

-- Which bind is currently capturing, or nil.
local capturing = nil
local capturePressed = {}

--[[
    AN ARMED REBIND LAPSES WHEN ITS EDITOR IS NOT DRAWN (0.4.0).

    Every mod used to cancel by hand - on a tab change, on close, on reset, on
    terminate - and the one it forgot left the editor eating the next key the
    player pressed in game. render() stamps the clock; a capture whose editor
    has not been drawn for LAPSE seconds is dropped the next time anything asks.
]]
local LAPSE = 0.5
local lastDrawn = -math.huge
local clock = os.clock
local function lapse()
    if capturing and clock() - lastDrawn > LAPSE then
        capturing, capturePressed = nil, {}
    end
end
--- Test seam: the clock lapse() reads.
function M._setClock(fn) clock = fn or os.clock end

local MODIFIERS = {[16]=true,[17]=true,[18]=true,[160]=true,[161]=true,
                   [162]=true,[163]=true,[164]=true,[165]=true}

-- Declared here rather than beside pollMouseCapture, which is its other
-- caller: a local defined after captureKey would resolve inside it as a nil
-- global, and both capture paths have to end a chord the same way.
--[[
    THE PRESS THAT BINDS IS NOT A PRESS OF THE BIND (0.4.1).

    The chord is complete on its last key's WM_KEYDOWN - and that key is
    still down. The hotkey poller, free again now nothing is capturing, saw
    the new chord pressed on that same frame and fired it: binding radio's
    Menu key closed the menu the editor was in. The keys just bound settle
    until every one of them is released (or SETTLE_MAX seconds pass, should a
    release never be seen), and akacross.hotkeys fires nothing meanwhile.
]]
local SETTLE_MAX = 2
local settling, settleUntil = nil, 0

local function finishChord()
    local bind = capturing.bind
    bind.Keys, bind.Types = {}, {}
    settling = {}
    for i, id in ipairs(capturePressed) do
        bind.Keys[i] = id
        bind.Types[i] = (i < #capturePressed) and 'KeyDown' or capturing.trigger
        settling[i] = id
    end
    settleUntil = clock() + SETTLE_MAX
    capturing, capturePressed = nil, {}
end

--- isSettling() -> true from the moment a chord is bound until its keys are
--- all released: hotkeys fire nothing then (see above).
function M.isSettling()
    if not settling then return false end
    local isDown = _G.isKeyDown
    local held = clock() < settleUntil and type(isDown) == 'function'
    if held then
        held = false
        for _, id in ipairs(settling) do
            local ok, down = pcall(isDown, id)
            if ok and down then held = true; break end
        end
    end
    if not held then settling = nil end
    return held
end


--- captureKey(vkey) -> consumed
--- Called from the entry's onWindowMessage while a rebind is armed. Returns
--- true when the key was taken, so the caller can swallow the message and stop
--- it reaching the game.
function M.captureKey(vkey)
    lapse()
    if not capturing then return false end

    -- ESC abandons rather than binding: a bind that fired on ESC would be
    -- nearly impossible to undo from inside the game.
    if vkey == 27 then
        capturing, capturePressed = nil, {}
        return true
    end

    -- Modifiers accumulate; the first non-modifier ends the chord. That is what
    -- makes ALT+G expressible without a separate "add key" button.
    for _, id in ipairs(capturePressed) do
        if id == vkey then return true end -- already in the chord
    end
    capturePressed[#capturePressed + 1] = vkey

    -- every key but the last is a hold; the last is the trigger
    if not MODIFIERS[vkey] then finishChord() end
    return true
end

-- Feed a Windows message into the active rebind. The caller decides whether
-- chat/dialog focus permits capture and consumes the message when true.
function M.captureMessage(msg, wparam)
    if msg ~= 256 and msg ~= 260 then return false end -- WM_KEYDOWN / WM_SYSKEYDOWN
    return capturing ~= nil and M.captureKey(wparam)
end

--[[
    MOUSE BUTTONS IN A MOD CHORD

    None of the mods on this runtime could bind one, and the reason was
    structural rather than deliberate: capture lives in onWindowMessage, which
    sees WM_KEYDOWN and never sees a click. So every settings window here
    offered a keyboard-only editor while the game itself has had mouse
    bindings since 2004.

    The five buttons Windows gives a virtual key are bindable:

        VK_LBUTTON 1   VK_RBUTTON 2   VK_MBUTTON 4
        VK_XBUTTON1 5  VK_XBUTTON2 6

    THE WHEEL IS NOT, and cannot be. A bind is polled - isKeyDown, or
    keycheck() over the chord - and the wheel has no virtual key to poll,
    because it has no held state to report. The game can bind it because
    CControllerConfigManager consumes wheel EVENTS; a chord that has to answer
    "is it down right now" has nothing to answer with. akacross.controls_ui
    does offer the wheel, for the game's own bindings, and that difference is
    real rather than an oversight.

    A mouse button is never a modifier, so it always ends the chord: ALT+MOUSE1
    is expressible, MOUSE1+ALT is not, which matches how the keyboard capture
    treats any non-modifier.
]]
local IMGUI_MOUSE_VK = {[0] = 1, [1] = 2, [2] = 4, [3] = 5, [4] = 6}

-- Held from the frame a click is captured until the mouse is released again.
-- ImGui buttons activate on release, so without this the release of the very
-- click just bound would immediately re-arm whichever row is under the cursor.
local swallowClicks = false

--- Poll ImGui for a mouse press while a rebind is armed. Called at the top of
--- render(), before any widget, so the press is claimed by the armed row
--- rather than by whatever is under the cursor.
local function pollMouseCapture()
    if swallowClicks and imgui_funcs.mouseAllUp() then swallowClicks = false end
    if not capturing then return end

    local button = imgui_funcs.mouseCapture(false)
    if not button then return end
    local id = IMGUI_MOUSE_VK[button]
    if not id then return end

    for _, held in ipairs(capturePressed) do
        if held == id then return end
    end
    capturePressed[#capturePressed + 1] = id
    finishChord()
    swallowClicks = true
end

function M.isCapturing() lapse(); return capturing ~= nil end

--- Abandon an armed rebind. For a window that is being closed out from under
--- the editor, which would otherwise leave it eating keys.
function M.cancel() capturing, capturePressed, settling = nil, {}, nil end

--[[
    render(binds, rows, extras)

    binds: the mod's Keybinds table
    rows:  { {key = 'GearUp', label = 'Shift Up', desc = '...',
              trigger = 'KeyPressed'}, ... }
           `trigger` is the Type given to the LAST key of the chord and is the
           whole hold-vs-tap decision: 'KeyPressed' fires once per press,
           'KeyDown' re-fires every frame the key is held (the clutch).
    extras: optional function drawn under the rows, for per-bind options that
            are not themselves keys. Keeps those widgets out of the entry.

    A row whose key is missing from `binds` is skipped rather than erroring, so
    a shared row list can name a bind a given mod does not have.
]]
function M.render(binds, rows, extras)
    lastDrawn = clock()
    pollMouseCapture()
    style.section("Keybinds")

    for _, row in ipairs(rows) do
        local bind = binds[row.key]
        if bind then
            imgui.Checkbox(("##%s_on"):format(row.key), bind.Toggle)
            imgui_funcs.CustomTooltip("Enable or disable this bind without clearing it.")
            imgui.SameLine()
            imgui.Text(row.label)
            imgui.SameLine(scaleM.f(180))

            local armed = capturing and capturing.bind == bind
            local caption = armed and "press a key..." or bindLabel(bind)
            if imgui.Button(("%s##%s_key"):format(caption, row.key), imgui.ImVec2(scaleM.f(170), 0))
               and not swallowClicks then
                if armed then
                    capturing, capturePressed = nil, {}
                else
                    capturing = {bind = bind, trigger = row.trigger or 'KeyPressed'}
                    capturePressed = {}
                    imgui_funcs.mouseCaptureReset()
                end
            end
            imgui_funcs.CustomTooltip(armed
                and "Press the key, chord or mouse button to bind. ESC cancels."
                or "Click, then press a key, chord or mouse button.\nHold modifiers first (ALT, CTRL, SHIFT). The wheel cannot be bound.")

            imgui.SameLine()
            if imgui.Button(("Clear##%s_clr"):format(row.key)) and not swallowClicks then
                bind.Keys, bind.Types = {}, {}
                if armed then capturing, capturePressed = nil, {} end
            end

            if row.desc then
                imgui.TextDisabled(row.desc)
            end
            imgui.Spacing()
        end
    end

    if extras then
        style.section("Options")
        local ok, err = pcall(extras)
        if not ok then imgui.TextDisabled("options failed: " .. tostring(err)) end
    end
end

return M
