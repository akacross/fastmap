-- Resource ownership and replay. The host calls prepare BEFORE NewFrame;
-- paint runs inside its otherwise empty mimgui frame.
local M = {_VERSION = '0.3.1'}  -- 0.3.1: an unchanged frame reuses what was prepared
function M.new(native, im, imgui)
    local backends = {native = native, imgui = im}
    local cache = {}
    local p = {}

    --[[
        Widths of what is really drawn. A text command with `align` (0.3.0)
        carries its anchor, not its left edge: the producer measured with its
        own renderer, and in a mixed frame the text is drawn by ImGui, whose
        glyphs are not GDI's - brackets, spaces and underscores come out
        narrower, so right-aligned text stopped short of where it was put and
        its drag box was wider than the text. Measured here, by the backend
        that draws it, and memoised per font and string: the strings are HUD
        values that change a few times a second at most. The memo is dropped
        every couple of seconds as well, because an ImGui face can be re-baked
        at a corrected size under the same handle in its first frames.
    ]]
    local widthMemo, memoSize, memoFrames = {}, 0, 0
    local function drawnWidth(backend, key, handle, text)
        local k = key .. '\0' .. text
        local w = widthMemo[k]
        if w then return w end
        local plain = text:find('{', 1, true) and text:gsub('{%x%x%x%x%x%x}', '') or text
        local ok, measured = pcall(backend.measure, handle, plain)
        w = ok and tonumber(measured) or 0
        if memoSize > 512 then widthMemo, memoSize = {}, 0 end
        widthMemo[k], memoSize = w, memoSize + 1
        return w
    end

    --[[
        The same list as last frame - overlay_queue hands back the SAME table
        while no stream changed - is not prepared again: no argument copies,
        no key strings, no new entries. im.prepare() still runs every frame,
        and every 120th frame goes the long way with the width memo, so a face
        re-baked at a corrected size under the same handle is still measured.
    ]]
    local lastIn, lastPrepared, lastWidths

    function p:prepare(commands)
        if commands == lastIn and memoFrames + 1 < 120 then
            memoFrames = memoFrames + 1
            im.prepare()
            return lastPrepared, lastWidths
        end
        -- a resource that failed to load is retried next frame, so a frame
        -- that dropped a command is never reused
        local omitted = false
        -- A native drawing call does not guarantee that its GPU work has
        -- committed before ImGui's next batch. Mixed frames use one compositor
        -- for ALL primitives. Native-only frames retain the native path.
        local composite = false
        for _, c in ipairs(commands) do
            if c.backend == 'imgui' then composite = true; break end
        end
        local used, prepared, widths = {}, {}, {}
        memoFrames = memoFrames + 1
        if memoFrames >= 120 then widthMemo, memoSize, memoFrames = {}, 0, 0 end
        for _, c in ipairs(commands) do
            local target = composite and 'imgui' or c.backend
            local backend = backends[target]
            local args = {}
            for i, v in ipairs(c.args) do args[i] = v end
            -- Native geometry ignores rounding. Preserve that appearance.
            if composite and c.backend == 'native' then
                if c.op == 'box' then args[6] = 0
                elseif c.op == 'boxBorder' then args[8] = 0 end
            end
            local kind, key
            if c.op == 'text' then
                kind = 'font'
                key = target .. ':font:' .. table.concat(args[1], '\0')
            elseif c.op == 'texture' or c.op == 'textureUV' then
                kind = 'texture'
                key = target .. ':texture:' .. args[1]
            end
            if key then
                used[key] = true
                local resource = cache[key]
                if not resource or resource.handle == nil then
                    local handle
                    if kind == 'font' then handle = backend.acquireFont(unpack(args[1]))
                    else handle = backend.loadTexture(args[1]) end
                    resource = {handle = handle, backend = backend, kind = kind}
                    cache[key] = resource
                end
                args[1] = resource.handle
                if resource.handle == nil then args = nil end
                if args and kind == 'font' and (c.align or c.tag) and backend.measure then
                    local w = drawnWidth(backend, key, resource.handle, args[2])
                    if c.align then args[3] = args[3] - w * c.align end
                    if c.tag and c.owner and c.name then
                        local stream = c.owner .. ':' .. c.name
                        widths[stream] = widths[stream] or {}
                        widths[stream][c.tag] = w
                    end
                end
            end
            if args then prepared[#prepared + 1] = {backend = target, op = c.op, args = args}
            else omitted = true end
        end
        for key, r in pairs(cache) do
            if not used[key] then
                if r.handle ~= nil then
                    if r.kind == 'font' then r.backend.releaseFont(r.handle)
                    else r.backend.releaseTexture(r.handle) end
                end
                cache[key] = nil
            end
        end
        im.prepare()
        if omitted then lastIn = nil
        else lastIn, lastPrepared, lastWidths = commands, prepared, widths end
        return prepared, widths
    end

    function p:paint(commands)
        if #commands == 0 then return end
        if commands[1].backend == 'imgui' then
            im.withDrawList(imgui.GetBackgroundDrawList(), function()
                for _, c in ipairs(commands) do im[c.op](unpack(c.args)) end
            end)
        else
            for _, c in ipairs(commands) do native[c.op](unpack(c.args)) end
        end
        -- One NewFrame/EndFrame pair, owned entirely by mimgui.
    end

    function p:release()
        for key, r in pairs(cache) do
            if r.handle ~= nil then
                if r.kind == 'font' then r.backend.releaseFont(r.handle)
                else r.backend.releaseTexture(r.handle) end
            end
            cache[key] = nil
        end
        lastIn, lastPrepared, lastWidths = nil, nil, nil   -- its handles are gone
        widthMemo, memoSize = {}, 0
    end
    return p
end
return M
