--[[
    akacross.mimgui.gate - keep the mouse out of a context whose window is
    covered by another script's.

    WHY
    ---
    Every script has its own ImGui context and every context is fed the same
    window messages. When two mods' windows overlap, a click on the one drawn
    on top also lands on the one underneath: its button fires, its slider
    moves, its title bar starts a drag. The overlay host draws the windows,
    so only it knows which is really on top at a point. The gate asks it, and
    when the answer is "someone else", this context gets no mouse buttons, no
    wheel, and no mouse position for that frame. With no position, nothing
    under the top window even shows a hover.

    `filter(x, y)` is that question; nil means "never covered" and the gate
    passes everything through, which is exactly the old behaviour.

    A PRESS KEEPS ITS ROUTE UNTIL RELEASE
    -------------------------------------
    Decided once, on the button-down, and held until the button comes back up:

      - A press this context received keeps being delivered, position
        included, even as the cursor passes under another window. Otherwise
        dragging a menu across another mod's window would drop it halfway.
      - A press this context did NOT receive keeps being withheld, release
        included. Delivering the release alone would be a click that never
        started, and delivering the position mid-press would light up hover
        under the window the user is actually working in.

    A release can be missed (the button let go outside the game window), so
    `frame(isDown)` reconciles the held set against the real button state
    every frame instead of trusting the messages.

    Data only: no ImGui, no natives. The mimgui runtime feeds it messages and
    frames and does the ImGui side.
]]

local M = { _VERSION = '0.1.1' }

-- Win32 message ids. Double-clicks are presses: ImGui treats them as one.
local DOWN = { [0x201] = 1, [0x203] = 1, [0x204] = 2, [0x206] = 2, [0x207] = 3, [0x209] = 3 }
local UP   = { [0x202] = 1, [0x205] = 2, [0x208] = 3 }
local WHEEL = { [0x20A] = true, [0x20E] = true }
-- Virtual keys for the reconcile: left, right, middle.
M.VK = { 0x01, 0x02, 0x04 }

local function signed16(v)
    v = v % 65536
    return v >= 32768 and v - 65536 or v
end

--- Client coordinates from a button message's lParam. Wheel messages carry
--- screen coordinates instead, so they must not use this.
function M.pointOf(lparam)
    lparam = tonumber(lparam) or 0
    return signed16(lparam % 65536), signed16(math.floor(lparam / 65536))
end

function M.new(filter)
    local g = { filter = filter, delivered = {}, withheld = {}, hidden = false }

    local function any(t) return next(t) ~= nil end

    local function covered(x, y)
        if not g.filter or x == nil then return false end
        local ok, result = pcall(g.filter, x, y)
        return ok and result == true
    end

    --[[
        message(msg, lparam, cursorX, cursorY) -> deliver?

        Whether this context should see a mouse message. `lparam` gives a
        button's point; wheel and move messages use the cursor position the
        caller passes, which is in the same client coordinates.
    ]]
    function g:message(msg, lparam, cx, cy)
        local b = DOWN[msg]
        if b then
            if any(self.delivered) then self.delivered[b] = true; return true end
            if any(self.withheld) then self.withheld[b] = true; return false end
            local x, y = M.pointOf(lparam)
            if covered(x, y) then self.withheld[b] = true; return false end
            self.delivered[b] = true
            return true
        end
        b = UP[msg]
        if b then
            if self.withheld[b] then self.withheld[b] = nil; return false end
            self.delivered[b] = nil
            return true
        end
        if WHEEL[msg] then
            if any(self.delivered) then return true end
            if any(self.withheld) then return false end
            return not covered(cx, cy)
        end
        return true
    end

    --[[
        frame(isDown, cursorX, cursorY) -> hide, restore

        Called once per frame, before ImGui reads its input. `hide` means blank
        this context's mouse position for the frame. `restore` is true on the
        first frame after a hidden one: a backend that only reports position
        on mouse movement needs the real position handed back, or the context
        stays blind until the mouse moves.
    ]]
    function g:frame(isDown, cx, cy)
        if isDown then
            for b in pairs(self.delivered) do
                if not isDown(M.VK[b]) then self.delivered[b] = nil end
            end
            for b in pairs(self.withheld) do
                if not isDown(M.VK[b]) then self.withheld[b] = nil end
            end
        end
        local hide
        if any(self.delivered) then hide = false
        elseif any(self.withheld) then hide = true
        else hide = covered(cx, cy) end
        local restore = self.hidden and not hide
        self.hidden = hide
        return hide, restore
    end

    --- Forget every held button: focus lost, or the renderer was recreated.
    function g:reset()
        self.delivered, self.withheld, self.hidden = {}, {}, false
    end

    return g
end

local HIDDEN = -3.402823466e+38   -- -FLT_MAX: ImGui's "no mouse"

--[[
    install(mimgui, dx9, imguiModule, imguiVersion) -> gate

    Wire a gate into a loaded runtime WITHOUT editing it. The versioned
    runtimes (v1_72, v1_92_8) are vendored bundles the updater only installs
    when missing, so a change inside them would never reach an existing
    install. Both seams it needs are reachable from outside:

      - DX9:WindowMessage is how every mouse message enters the context. A
        withheld one returns without being passed on, and clears
        WantCaptureMouse so the runtime does not consume it either - the
        script whose window is on top still has to receive it.
      - The backend's NewFrame calls imgui.NewFrame through the module table
        after the Win32 backend has gathered input, which is the last point
        a frame's mouse position can be changed. 1.72 re-reads the cursor
        every frame, so only hiding is needed; 1.92 queues position events
        and may only send one when the mouse moves, so the real position is
        handed back on the first uncovered frame.

    Adds mimgui.SetMouseFilter(fn). Safe to call twice: the second is a no-op.
]]
function M.install(mimgui, dx9, imguiM, imguiVersion)
    -- rawget: mimgui falls through to the ImGui module for missing keys.
    if rawget(mimgui, '_mouseGate') then return rawget(mimgui, '_mouseGate') end
    local g = M.new()
    local function cursor()
        if type(getCursorPos) ~= 'function' then return nil end
        return getCursorPos()
    end
    local function isButtonDown(vk)
        return type(isKeyDown) == 'function' and isKeyDown(vk) or false
    end

    --[[
        The gate must never be why a script dies: it runs inside every
        script's present and message handler, and an error there kills the
        script. Anything it cannot do, it skips, and the input is delivered
        exactly as it would have been without it.
    ]]
    local function report(err)
        if not g.reported then
            g.reported = true
            print('[akacross.mimgui.gate] disabled after an error: ' .. tostring(err))
        end
    end

    -- 1.92.8's GetIO() is a Lua proxy for the 1.72 field names. Fields pass
    -- through it, but a METHOD called on it hands the proxy to C as `self`.
    -- Position events go to the raw ImGuiIO* instead.
    local queued = imguiVersion ~= '1.72'
    local function addMousePos(x, y)
        local raw = imguiM.GetIO_Nil and imguiM.GetIO_Nil() or imguiM.GetIO()
        imguiM.lib.ImGuiIO_AddMousePosEvent(raw, x, y)
    end

    local deliver = dx9.WindowMessage
    dx9.WindowMessage = function(self, msg, wparam, lparam)
        if not g.reported then
            local ok, pass = pcall(function()
                if msg == 0x0008 then g:reset() end   -- WM_KILLFOCUS
                if g:message(msg, lparam, cursor()) then return true end
                -- Withheld: also not consumed, so the script on top gets it.
                imguiM.GetIO().WantCaptureMouse = false
                return false
            end)
            if not ok then report(pass)
            elseif not pass then return 0 end
        end
        return deliver(self, msg, wparam, lparam)
    end

    local newFrame = imguiM.NewFrame
    imguiM.NewFrame = function(...)
        if not g.reported then
            local ok, err = pcall(function()
                local cx, cy = cursor()
                local hide, restore = g:frame(isButtonDown, cx, cy)
                if hide then
                    if queued then addMousePos(HIDDEN, HIDDEN)
                    else imguiM.GetIO().MousePos = imguiM.ImVec2(HIDDEN, HIDDEN) end
                elseif restore and queued and cx then
                    addMousePos(cx, cy)
                end
            end)
            if not ok then report(err) end
        end
        return newFrame(...)
    end

    --[[
        SetMouseFilter(fn): fn(x, y) answers "is another script's window on
        top at this client point?". While it says yes, this context gets no
        mouse buttons, wheel or position, so nothing under the covering window
        reacts. A press keeps the route it started with until release. nil
        removes the filter and every mouse message is delivered again.
    ]]
    function mimgui.SetMouseFilter(fn) g.filter = fn end
    mimgui._mouseGate = g
    return g
end

return M
