--[[
    akacross.overlay_windows - cross-script layering for WINDOWS.

    WHY THIS IS SEPARATE FROM overlay_queue
    ---------------------------------------
    The queue solves ordering by owning the drawing: producers hand over
    primitives and one script paints them in priority order. That works because
    text is data. A window is not - it is widgets plus input, focus, hover and
    text entry, all of which live in the producing script's own ImGui context,
    and MoonLoader gives every script its OWN renderer. Two renderers present to
    the same device and the one that draws last wins, which is script load
    order, which nothing inside a script can change.

    So windows cannot be composited the way primitives are. What CAN be done is
    make the loser stand down: a producer publishes where its window is and what
    layer it claims, asks whether anything higher from ANOTHER script overlaps
    it, and yields if so. That is what this module arbitrates. It is data only -
    no ImGui, no drawing, no natives - so the whole of it is testable on the
    host.

    THE ONE INVARIANT
    -----------------
    Two windows must never occlude each other, or both vanish and the screen
    goes empty. Occlusion is therefore STRICT: only a strictly higher effective
    layer occludes, equal layers never do, and a window is never occluded by its
    own script (a mod orders its own windows through akacross.window's layer
    sort, which is a real sort and does not need anyone to hide).

    LAYERS
    ------
    One number space shared with the text queue, so `/overlaylayer` reaches
    both. Higher is nearer the viewer. The defaults akacross.window assigns:

        overlay  100    passive HUD-ish things: minimap, speedometer
        window   500    interactive menus
        top      900    claims the screen while it is up: the full map

    An override in `priorities` wins over whatever the script declared, and is
    what the command and the JSON config write to.
]]

local M = { _VERSION = '0.1.2' }  -- 0.1.2: touch(owner, frame) renews a held script's declarations

local MOD = 4294967296
-- A producer that stops declaring - closed window, paused script, a frame that
-- threw - drops out after this many frames rather than occluding forever.
local STALE_FRAMES = 3
M.STALE_FRAMES = STALE_FRAMES

M.LAYER_OVERLAY, M.LAYER_WINDOW, M.LAYER_TOP = 100, 500, 900

local function finite(n)
    return type(n) == 'number' and n == n and math.abs(n) < math.huge
end

-- Age in frames, wrap included. The counter is the game's and does wrap.
local function age(now, then_)
    return (now - then_) % MOD
end

local function overlaps(a, b)
    if not a or not b then return false end
    if a.w <= 0 or a.h <= 0 or b.w <= 0 or b.h <= 0 then return false end
    return a.x < b.x + b.w and b.x < a.x + a.w
       and a.y < b.y + b.h and b.y < a.y + a.h
end
M._overlaps = overlaps

function M.new()
    local w = {entries = {}, priorities = {}}

    --[[
        declare(owner, path, stream, frame, layer, rect, visible)

        `rect` is {x, y, w, h} in screen pixels, or nil when the window is not
        showing. A declaration with visible = false is still worth sending: it
        is what retires a window the same frame it closes, instead of leaving
        it to expire and occlude for three more frames.

        `visible` means INTENT - the window wants this space - not that it
        drew. A producer standing down because something covers it keeps
        declaring true, and must: drop the claim and nothing covers it, so it
        draws, so it is covered again, so it flickers. Only actually closing
        the window retires the claim.
    ]]
    function w:declare(owner, path, stream, frame, layer, rect, visible)
        assert(finite(owner) and type(path) == 'string' and type(stream) == 'string')
        assert(finite(frame) and frame >= 0 and frame < MOD and frame % 1 == 0)
        assert(finite(layer), 'window layer must be a finite number')
        local box
        if visible and rect ~= nil then
            assert(type(rect) == 'table' and finite(rect.x) and finite(rect.y)
                and finite(rect.w) and finite(rect.h), 'window rect must be finite')
            box = {x = rect.x, y = rect.y, w = rect.w, h = rect.h}
        end
        local key = owner .. ':' .. stream
        self.entries[key] = {owner = owner, path = path, stream = stream,
            frame = frame, layer = layer, rect = box,
            visible = (visible and box ~= nil) and true or false}
        return true
    end

    --- The effective layer of an entry: an override beats what was declared.
    function w:layerOf(entry)
        return self.priorities[entry.stream] or entry.layer
    end

    --[[
        touch(owner, frame): a held script (mimgui HOLD) rendered no frame and
        so declared nothing, but the host painted its last frame again - its
        windows are still on screen. Their declarations are renewed with the
        paint, or after STALE_FRAMES they stopped counting for clicks and
        cover while still drawn (a 15 Hz panel at 280 fps holds ~18 frames).
    ]]
    function w:touch(owner, frame)
        for _, e in pairs(self.entries) do
            if e.owner == owner then e.frame = frame end
        end
    end

    --- Drop everything a script owns. Called when it unloads.
    function w:remove(owner)
        for key, e in pairs(self.entries) do
            if e.owner == owner then self.entries[key] = nil end
        end
    end

    --- Live, non-stale entries. `live(owner, path)` says whether that script is
    --- still running; a dead one is dropped here rather than lingering.
    function w:active(frame, live)
        local out = {}
        for key, e in pairs(self.entries) do
            if live and not live(e.owner, e.path) then
                self.entries[key] = nil
            elseif age(frame, e.frame) <= STALE_FRAMES then
                out[#out + 1] = e
            end
        end
        return out
    end

    --[[
        pointOwner(frame, live, x, y, order, scriptLayer) -> owner, stream

        Which window is on top at a screen point. This exists because FOCUS IS
        PER-CONTEXT: every script has its own ImGui, so when two mods' menus
        overlap and you click the overlap, BOTH of them see a click on their
        own window and neither can see the other. Only the host knows the real
        stacking, so only the host can say who was actually clicked.

        `order(owner)` supplies the script's current sequence number, the same
        tiebreak the compositor paints with, so this answers by what is really
        on screen rather than by layer alone.

        `scriptLayer(owner)`, when given, is the layer the compositor painted
        that script's WHOLE frame at. A script is painted as one piece, at the
        highest layer any of its visible windows claims, so fastmap's minimap
        is over another mod's menu while the full map is open even though the
        minimap itself claims less. Ranking scripts by that, and windows within
        one script by their own layer, answers with what is actually visible.
    ]]
    function w:pointOwner(frame, live, x, y, order, scriptLayer)
        local best
        for _, e in ipairs(self:active(frame, live)) do
            if e.visible and e.rect
               and x >= e.rect.x and x < e.rect.x + e.rect.w
               and y >= e.rect.y and y < e.rect.y + e.rect.h then
                local layer = self:layerOf(e)
                local rank = scriptLayer and scriptLayer(e.owner) or layer
                local seq = order and order(e.owner) or 0
                if not best or rank > best.rank
                   or (rank == best.rank and seq > best.seq)
                   or (rank == best.rank and seq == best.seq and layer > best.layer)
                   or (rank == best.rank and seq == best.seq and layer == best.layer
                       and e.owner > best.owner) then
                    best = {owner = e.owner, stream = e.stream, rank = rank,
                            layer = layer, seq = seq}
                end
            end
        end
        if not best then return nil end
        return best.owner, best.stream
    end

    --[[
        occluders(owner, stream, frame, live) -> list, highest first

        What is covering this window right now, from other scripts. Empty means
        it is free to draw. The caller yields when this is non-empty; what
        "yield" means is the producer's business (hide, dim, move), because only
        it knows whether its window is worth interrupting.
    ]]
    function w:occluders(owner, stream, frame, live)
        local key = owner .. ':' .. stream
        local me = self.entries[key]
        local out = {}
        if not me or not me.visible then return out end
        local mine = self:layerOf(me)
        for _, e in ipairs(self:active(frame, live)) do
            -- Never yourself, never a sibling in your own script, never an
            -- equal layer: all three are how two windows would hide each other.
            if e.owner ~= owner and e.visible and self:layerOf(e) > mine
               and overlaps(me.rect, e.rect) then
                out[#out + 1] = {stream = e.stream, layer = self:layerOf(e),
                    owner = e.owner, path = e.path}
            end
        end
        table.sort(out, function(a, b)
            if a.layer ~= b.layer then return a.layer > b.layer end
            if a.stream ~= b.stream then return a.stream < b.stream end
            return a.owner < b.owner
        end)
        return out
    end

    --- Everything visible, lowest layer first. What `/overlaylayer` lists, and
    --- the order a real compositor would paint in if one ever owns this.
    function w:resolve(frame, live)
        local out = {}
        for _, e in ipairs(self:active(frame, live)) do
            if e.visible then
                out[#out + 1] = {stream = e.stream, layer = self:layerOf(e),
                    owner = e.owner, path = e.path, rect = e.rect}
            end
        end
        table.sort(out, function(a, b)
            if a.layer ~= b.layer then return a.layer < b.layer end
            if a.stream ~= b.stream then return a.stream < b.stream end
            return a.owner < b.owner
        end)
        return out
    end

    return w
end

return M
