--[[
    akacross.overlay_toasts - one toast stack for every mod, kept by the host.

    Every mod runs its own copy of akacross.notifications in its own Lua state,
    and every copy stacks its toasts from the same screen corner. Two mods
    toasting at once used to draw their cards on top of each other. Only the
    overlay host sees all the scripts, so it keeps the stack and each mod asks
    it where its toasts go.

    THE EXCHANGE, once a frame per mod that has toasts (strings only, because
    that is all that crosses MoonLoader's Lua states):

        report   "<id>:<room>,<id>:<room>,..."   this mod's toasts, any order
        answer   "<id>:<offset>,..."             distance from the corner

    `room` is the pixels a toast takes including the gap after it (less while
    it animates out). `offset` is the summed room of every NEWER toast in the
    same corner, from any mod. So the newest toast on screen sits at the
    corner, whoever raised it, and each mod still places, animates and draws
    its own cards.

    "Newer" is the order the host first saw each toast. Each mod's clock
    (imgui.GetTime) belongs to its own ImGui context and cannot be compared
    across mods; the host's counter can.

    A mod that stops reporting (its frame hidden, or unloaded between frames)
    stops taking room after STALE game frames, and the stack closes over it.
    The mod's toasts wait for its frame anyway (their timer starts on draw).
    Each report replaces that mod's whole set, and an empty one retires it.
]]
local M = {_VERSION = '0.1.0'}

local STALE = 2 -- game frames a report stays valid

local Stack = {}
Stack.__index = Stack

function M.new()
    return setmetatable({
        owners = {},  -- script id -> {path, frame, corner, items = {{id, room, seq}}}
        seqs = {},    -- script id -> {toast id -> seq}
        nextSeq = 0,
    }, Stack)
end

local function fresh(owner, frame, live, sid)
    return frame - owner.frame <= STALE and (not live or live(sid, owner.path))
end

--- Record a mod's toasts and answer where each goes. `frame` is the current
--- game frame; `live(id, path)` says whether a script is still running.
function Stack:report(sid, path, frame, corner, report, live)
    local known = self.seqs[sid] or {}
    local seqs, items = {}, {}
    for id, room in tostring(report or ''):gmatch('(%d+):([^,]+)') do
        id, room = tonumber(id), tonumber(room)
        if id and room and room == room and room >= 0 and room < 1e5 then
            local seq = known[id]
            if not seq then
                self.nextSeq = self.nextSeq + 1
                seq = self.nextSeq
            end
            seqs[id] = seq
            items[#items + 1] = {id = id, room = room, seq = seq}
        end
    end
    if #items == 0 then
        self:remove(sid)
        return ''
    end
    self.seqs[sid] = seqs
    self.owners[sid] = {path = path, frame = frame, corner = tostring(corner), items = items}

    -- everyone in this corner whose report is current, this mod included
    local all = {}
    for other, owner in pairs(self.owners) do
        if owner.corner == tostring(corner) and (other == sid or fresh(owner, frame, live, other)) then
            for _, item in ipairs(owner.items) do all[#all + 1] = item end
        end
    end

    local out = {}
    for i, item in ipairs(items) do
        local offset = 0
        for _, other in ipairs(all) do
            if other.seq > item.seq then offset = offset + other.room end
        end
        out[i] = ('%d:%.1f'):format(item.id, offset)
    end
    return table.concat(out, ',')
end

function Stack:remove(sid)
    self.owners[sid] = nil
    self.seqs[sid] = nil
end

return M
