-- Shared failure handling for rebuilding an mimgui font atlas on the render thread.
local M = { _VERSION = '0.2.1' }
-- The default for this library's `log` option: the script's logger
-- (akacross.log, level read from each line's words), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('fonts').line or print
end
local Atlas = {}
Atlas.__index = Atlas

function M.new(opts)
    assert(type(opts) == 'table', 'akacross.font_atlas: options required')
    assert(type(opts.imgui) == 'table', 'akacross.font_atlas: imgui required')
    assert(type(opts.scale) == 'table', 'akacross.font_atlas: scale required')
    assert(type(opts.build) == 'function', 'akacross.font_atlas: build(fonts) required')
    return setmetatable({
        imgui = opts.imgui,
        scale = opts.scale,
        build = opts.build,
        ready = opts.ready or function() return true end,
        log = opts.log or DEFAULT_LOG,
        label = opts.label or 'UI',
        baked = nil,
        disabled = false,
    }, Atlas)
end

function M.firstExisting(paths, exists)
    exists = exists or doesFileExist
    for _, path in ipairs(paths or {}) do
        if exists(path) then return path end
    end
    return nil
end

-- Add a named face set in deterministic order. Callers retain policy over
-- sizes and icon merging through measure/after callbacks.
function M.buildFaces(fonts, order, faces, opts)
    opts = opts or {}
    if opts.measure then opts.measure() end
    for _, key in ipairs(order) do
        local face = assert(faces[key], 'akacross.font_atlas: unknown face ' .. tostring(key))
        local size = face.size[0]
        if opts.path then
            face.ptr = fonts:AddFontFromFileTTF(opts.path, size)
        else
            face.ptr = fonts:AddFontDefault()
        end
        if opts.after then opts.after(key, face, size) end
    end
    return faces
end

-- Declare a dynamic ordered face set once and receive its atlas build callback.
-- `sizes[key]` may be a number or a function evaluated on every rebuild.
function M.faceSet(opts)
    assert(opts and opts.newFloat and opts.order and opts.sizes,
        'akacross.font_atlas.faceSet: newFloat, order and sizes are required')
    local faces = {}
    local function sizeOf(key)
        local value = assert(opts.sizes[key], 'akacross.font_atlas: missing size for ' .. tostring(key))
        return type(value) == 'function' and value() or value
    end
    for _, key in ipairs(opts.order) do
        faces[key] = {size = opts.newFloat(sizeOf(key)), ptr = nil}
    end
    local function build(fonts)
        return M.buildFaces(fonts, opts.order, faces, {
            path = opts.path and opts.path() or nil,
            measure = function()
                for _, key in ipairs(opts.order) do faces[key].size[0] = sizeOf(key) end
            end,
            after = opts.after,
        })
    end
    return faces, build
end

function Atlas:seed(factor)
    self.baked = factor or self.scale.get()
    return self.baked
end

function Atlas:fallback()
    if self.baked then
        self.imgui.GetIO().FontGlobalScale = self.scale.get() / self.baked
    end
end

function Atlas:rebuild()
    if self.disabled or not self.ready() then self:fallback(); return false end
    local ok, err = pcall(function()
        self.imgui.InvalidateFontsTexture()
        local fonts = self.imgui.GetIO().Fonts
        fonts:Clear()
        self.build(fonts)
        self.imgui.CreateFontsTexture()
    end)
    if ok then
        self.baked = self.scale.get()
        self.imgui.GetIO().FontGlobalScale = 1.0
        return true
    end
    self.disabled = true
    self:fallback()
    self.log(('[%s] font atlas rebuild failed, fell back to FontGlobalScale: %s')
        :format(self.label, tostring(err)))
    return false, err
end

function Atlas:isDisabled() return self.disabled end

return M
