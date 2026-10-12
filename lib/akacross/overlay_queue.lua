-- Data-only, frame-buffered ordering for the central overlay renderer.
local M = { _VERSION = '0.3.1' }  -- 0.3.1: lastMiss says why collect rebuilt; 0.3.0: keep() and a collect() that reuses an unchanged result
local MOD = 4294967296
local arity = {box = 6, boxBorder = 8, texture = 7, textureUV = 11, text = 5}
local function finite(n)
    return type(n) == 'number' and n == n and math.abs(n) < math.huge
end

function M.new()
    local q = {streams = {}, priorities = {}}

    function q:submit(owner, path, name, frame, priority, backend, commands)
        assert(finite(owner) and type(path) == 'string' and type(name) == 'string')
        assert(finite(frame) and frame >= 0 and frame < MOD and frame % 1 == 0)
        assert(finite(priority) and (backend == 'native' or backend == 'imgui'))
        assert(type(commands) == 'table' and #commands <= 4096)
        local copy = {}
        for i, c in ipairs(commands) do
            assert(type(c) == 'table' and arity[c.op], 'unknown overlay primitive')
            local args = {}
            for j = 1, arity[c.op] do
                local v = c.args[j]
                if j == 1 and c.op == 'text' then
                    assert(type(v) == 'table' and type(v[1]) == 'string'
                        and finite(v[2]) and v[2] > 0 and finite(v[3]))
                    args[j] = {v[1], v[2], v[3]}
                elseif (j == 1 and (c.op == 'texture' or c.op == 'textureUV'))
                    or (j == 2 and c.op == 'text') then
                    assert(type(v) == 'string')
                    args[j] = v
                else
                    assert(finite(v), 'non-finite overlay coordinate or colour')
                    args[j] = v
                end
            end
            assert(c.layer == nil or finite(c.layer))
            --[[
                Text only, both optional (0.2.0). `align` makes args[3] the
                ANCHOR and says where the text hangs from it (0 left, 0.5
                centre, 1 right): the host measures the string with the
                renderer that really draws it and aligns it there, because a
                producer's native measurement is not what an ImGui composite
                draws. `tag` asks the host to report that width back
                (EXPORTS.widths), keyed by the tag.
            ]]
            local align, tag
            if c.op == 'text' then
                assert(c.align == nil or (finite(c.align) and c.align >= 0 and c.align <= 1))
                assert(c.tag == nil or finite(c.tag))
                align, tag = c.align, c.tag
            end
            copy[i] = {op = c.op, args = args, layer = c.layer or 0, align = align, tag = tag}
        end
        local key = owner .. ':' .. name
        local s = self.streams[key]
        if not s or s.path ~= path then
            s = {owner = owner, path = path, name = name, frames = {}}
            self.streams[key] = s
        end
        -- Keep both sides of the frame boundary, even if the producer is
        -- called before the host. Never overwrite the previous frame early.
        for f in pairs(s.frames) do
            if f ~= frame and f ~= (frame - 1) % MOD then s.frames[f] = nil end
        end
        s.frames[frame] = {priority = priority, backend = backend, commands = copy}
        return true
    end

    --[[
        keep(owner, path, name, frame) -> true when the stream's last packet now
        also stands for `frame`. What a producer sends when it would submit the
        same commands again: no JSON, no decode, no validated copy - the HUD's
        usual frame, since its values change a few times a second at most.
        False (no packet to keep) tells it to submit in full.
    ]]
    function q:keep(owner, path, name, frame)
        local s = self.streams[owner .. ':' .. name]
        if not s or s.path ~= path then return false end
        local previous = (frame - 1) % MOD
        local packet = s.frames[frame] or s.frames[previous]
        if not packet then return false end
        s.frames[frame] = packet
        for f in pairs(s.frames) do
            if f ~= frame and f ~= previous then s.frames[f] = nil end
        end
        return true
    end

    --[[
        collect() returns the SAME result table while every stream's packet
        and layer are the ones it was built from - a kept packet is the same
        object - so the painter can tell an unchanged frame by identity.
    ]]
    local lastResult, lastPackets, lastLayers, lastCount = nil, {}, {}, -1

    function q:collect(frame, live)
        local previous = (frame - 1) % MOD
        local same, count = lastResult ~= nil, 0
        -- why the last collect() had to rebuild (q.lastMiss), for /perf rows
        local why = lastResult == nil and 'first' or nil
        for key, s in pairs(self.streams) do
            if not live(s.owner, s.path) then
                self.streams[key] = nil
                same = false
                why = why or ('stream gone ' .. tostring(s.name))
            else
                for f in pairs(s.frames) do
                    if f ~= frame and f ~= previous then s.frames[f] = nil end
                end
                local packet = s.frames[previous]
                if packet then
                    count = count + 1
                    local layer = self.priorities[s.name] or packet.priority
                    if lastPackets[count] ~= packet then
                        same = false
                        why = why or ('new packet ' .. tostring(s.name))
                    elseif lastLayers[count] ~= layer then
                        same = false
                        why = why or ('layer ' .. tostring(s.name))
                    end
                    lastPackets[count], lastLayers[count] = packet, layer
                end
            end
        end
        if same and count == lastCount then
            self.lastMiss = nil
            return lastResult
        end
        self.lastMiss = why or ('streams %d -> %d'):format(lastCount, count)
        lastCount = count
        for i = count + 1, #lastPackets do lastPackets[i], lastLayers[i] = nil, nil end

        local result = {}
        for _, s in pairs(self.streams) do
            do
                local packet = s.frames[previous]
                if packet then
                    for i, c in ipairs(packet.commands) do
                        result[#result + 1] = {op = c.op, args = c.args,
                            align = c.align, tag = c.tag,
                            backend = packet.backend, name = s.name, path = s.path,
                            owner = s.owner, index = i,
                            priority = (self.priorities[s.name] or packet.priority) + c.layer}
                    end
                end
            end
        end
        table.sort(result, function(a, b)
            if a.priority ~= b.priority then return a.priority < b.priority end
            if a.name ~= b.name then return a.name < b.name end
            if a.path ~= b.path then return a.path < b.path end
            if a.owner ~= b.owner then return a.owner < b.owner end
            return a.index < b.index
        end)
        lastResult = result
        return result
    end

    function q:remove(owner)
        for key, s in pairs(self.streams) do
            if s.owner == owner then self.streams[key] = nil end
        end
    end
    return q
end
return M
