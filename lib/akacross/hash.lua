--[[
    akacross.hash - SHA-256 for the release manifests.

    WHY IT EXISTS

    A version only says what someone declared. A hash says what the bytes are,
    which is the difference between "the manifest asked for 0.8.0" and "the file
    on disk IS the 0.8.0 that was published". It catches a truncated download, a
    404 page that happens to parse, a stale CDN copy, and - the one that matters
    day to day - a file edited locally, which the installer must never silently
    overwrite.

    SHA-256 rather than MD5: the same work to add here, and no reason to ship a
    broken primitive. crypto_lua.dll (already in lib/, used by autologin)
    provides a native sha256 and is used when present; the pure-LuaJIT fallback
    below is there because that DLL is optional and an install without it must
    still verify its downloads.

    FILES ARE STREAMED in 64 KB chunks ON THE PURE-LUA BACKEND, so hashing a
    20 MB asset there never builds a 20 MB Lua string. The crypto_lua backend
    CANNOT: the DLL exports a one-shot `sha256(string)` with no
    init/update/final, so that path reads the file whole and hands it over in
    one piece. See M.file for the note on what that costs and what would fix
    it. This said "files are streamed" flatly, which was true of the fallback
    and never of the backend that ships.

        local hash = require('akacross.hash')
        hash.sha256('abc')          -> 'ba7816bf...'
        hash.file(path)             -> hex, size   (nil when unreadable)
        hash.backend()              -> 'crypto_lua' | 'lua'
]]

local M = { _VERSION = '0.1.1' }

local bit = require('bit')
local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local rshift, lshift, rol = bit.rshift, bit.lshift, bit.rol
local tobit = bit.tobit
local byte, char, format, rep, sub = string.byte, string.char, string.format, string.rep, string.sub
local concat = table.concat

local K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

--- A streaming state: new() -> st, then st:update(chunk) and st:final() -> hex.
local State = {}
State.__index = State

function M.new()
    return setmetatable({
        h = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
             0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19},
        buffer = '',
        length = 0,   -- total bytes fed, for the length suffix
        w = {},       -- the message schedule, reused per block
    }, State)
end

function State:_block(msg, offset)
    local w, h = self.w, self.h
    for i = 1, 16 do
        local j = offset + (i - 1) * 4
        local a, b, c, d = byte(msg, j + 1, j + 4)
        w[i] = bor(lshift(a, 24), lshift(b, 16), lshift(c, 8), d)
    end
    for i = 17, 64 do
        local v15, v2 = w[i - 15], w[i - 2]
        local s0 = bxor(rol(v15, 25), rol(v15, 14), rshift(v15, 3))
        local s1 = bxor(rol(v2, 15), rol(v2, 13), rshift(v2, 10))
        w[i] = tobit(w[i - 16] + s0 + w[i - 7] + s1)
    end

    local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
    for i = 1, 64 do
        local s1 = bxor(rol(e, 26), rol(e, 21), rol(e, 7))
        local ch = bxor(band(e, f), band(bnot(e), g))
        local t1 = tobit(hh + s1 + ch + K[i] + w[i])
        local s0 = bxor(rol(a, 30), rol(a, 19), rol(a, 10))
        local maj = bxor(band(a, b), band(a, c), band(b, c))
        local t2 = tobit(s0 + maj)
        hh, g, f, e, d, c, b, a = g, f, e, tobit(d + t1), c, b, a, tobit(t1 + t2)
    end

    h[1], h[2], h[3], h[4] = tobit(h[1] + a), tobit(h[2] + b), tobit(h[3] + c), tobit(h[4] + d)
    h[5], h[6], h[7], h[8] = tobit(h[5] + e), tobit(h[6] + f), tobit(h[7] + g), tobit(h[8] + hh)
end

function State:update(data)
    if not data or #data == 0 then return self end
    self.length = self.length + #data
    local msg = self.buffer .. data
    local n = #msg
    local offset = 0
    while n - offset >= 64 do
        self:_block(msg, offset)
        offset = offset + 64
    end
    self.buffer = sub(msg, offset + 1)
    return self
end

function State:final()
    local len = self.length
    local bits = len * 8
    -- 0x80, zero padding to 56 mod 64, then the length as a 64-bit big-endian
    local padLen = (len % 64 < 56) and (56 - len % 64) or (120 - len % 64)
    local tail = {char(0x80), rep('\0', padLen - 1)}
    local high = math.floor(bits / 4294967296)
    local low = bits % 4294967296
    for _, v in ipairs({high, low}) do
        tail[#tail + 1] = char(band(rshift(v, 24), 255), band(rshift(v, 16), 255),
                               band(rshift(v, 8), 255), band(v, 255))
    end
    local padded = self.buffer .. concat(tail)
    local offset = 0
    while offset < #padded do
        self:_block(padded, offset)
        offset = offset + 64
    end
    local out = {}
    for i = 1, 8 do
        -- bit ops yield a SIGNED 32-bit integer, and %08x on a negative one
        -- sign-extends to 16 digits ("ffffffffba7816bf")
        local v = self.h[i]
        if v < 0 then v = v + 4294967296 end
        out[i] = format('%08x', v)
    end
    return concat(out)
end

-- crypto_lua.dll, when the install has it. Its sha256 returns either raw bytes
-- or hex depending on the build, so normalise to lowercase hex either way.
local native
do
    local ok, crypto = pcall(require, 'crypto_lua')
    if ok and type(crypto) == 'table' and type(crypto.sha256) == 'function' then
        local okTest, result = pcall(crypto.sha256, 'abc')
        if okTest and type(result) == 'string' then
            if #result == 64 and result:lower():find('^%x+$') then
                if result:lower() == 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' then
                    native = function(data) return (crypto.sha256(data):lower()) end
                end
            elseif #result == 32 then
                local hex = result:gsub('.', function(c) return format('%02x', byte(c)) end)
                if hex == 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' then
                    native = function(data)
                        return (crypto.sha256(data):gsub('.', function(c) return format('%02x', byte(c)) end))
                    end
                end
            end
        end
    end
end

function M.backend() return native and 'crypto_lua' or 'lua' end

function M.sha256(data)
    if native then return native(data or '') end
    return M.new():update(data or ''):final()
end

--[[
    hex, size for a file, or nil when it cannot be read.

    TWO BACKENDS, AND ONLY ONE OF THEM STREAMS. The pure-Lua fallback hashes
    in 64 KB blocks and never holds more than one of them, because State is
    incremental. crypto_lua is not: the DLL exports `sha256(string)` and
    nothing else - no init/update/final - so the native path has to hand it
    the whole file in one string. Checked against the DLL's own Lua surface
    (aes_*, base64_*, hex_*, sha1, sha256), not assumed.

    ponytail: the native path's peak memory IS the file size - 22 MB for the
    skin atlas, inside a 32-bit game process. Accepted because the
    alternative is worse: routing big files through the Lua fallback to save
    the allocation trades one 22 MB string for a pure-LuaJIT hash of 22 MB,
    which is orders of magnitude slower on the thread that asked. The upgrade
    is an incremental sha256 exported from crypto_lua; then this branch feeds
    it the same 64 KB blocks the fallback already uses and the difference
    disappears.

    It previously read those blocks into a table and concatenated them, which
    cost the file size TWICE at peak - once in the chunks, once in the joined
    result - to reach the same single string. One read, one allocation.
]]
function M.file(path)
    local f = io.open(path, 'rb')
    if not f then f = io.open((tostring(path):gsub('\\', '/')), 'rb') end
    if not f then return nil end
    if native then
        local data = f:read('*a') or ''
        f:close()
        return native(data), #data
    end
    local st = M.new()
    local size = 0
    while true do
        local chunk = f:read(65536)
        if not chunk or #chunk == 0 then break end
        size = size + #chunk
        st:update(chunk)
    end
    f:close()
    return st:final(), size
end

return M
