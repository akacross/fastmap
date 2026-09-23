-- Resource ownership and replay. The host calls prepare BEFORE NewFrame;
-- paint runs inside its otherwise empty mimgui frame.
local M = {_VERSION = '0.2.0'}
function M.new(native, im, imgui)
    local backends = {native = native, imgui = im}
    local cache = {}
    local p = {}

    function p:prepare(commands)
        -- A native drawing call does not guarantee that its GPU work has
        -- committed before ImGui's next batch. Mixed frames use one compositor
        -- for ALL primitives. Native-only frames retain the native path.
        local composite = false
        for _, c in ipairs(commands) do
            if c.backend == 'imgui' then composite = true; break end
        end
        local used, prepared = {}, {}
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
            end
            if args then prepared[#prepared + 1] = {backend = target, op = c.op, args = args} end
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
        return prepared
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
    end
    return p
end
return M
