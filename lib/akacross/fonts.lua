--[[
    akacross.fonts - a Windows font FAMILY NAME to a .ttf file on disk.

    WHY THIS IS NEEDED AT ALL

    `renderCreateFont('Arial', 9, BOLD)` hands a family name to GDI, which owns
    a font database, applies its own substitution rules and always returns
    something. ImGui has none of that: `AddFontFromFileTTF` wants a path, and a
    path that is not there is a font that does not exist.

    So every config in this family - which stores a family name, because that is
    what the native renderer takes - needs a translation before an ImDrawList
    backend can draw a word of it.

    THE CASE THAT PROVES IT

    hud.lua's default text config says `font = 'Aerial'`. There is no such
    family. GDI has been quietly substituting for it since the day it was
    written and nobody noticed, because GDI substituting is invisible and
    ImGui finding nothing is not. A resolver that only did exact matches would
    leave the default configuration with no text at all.

    WHY THE DIRECTORY AND NOT THE REGISTRY

    `HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts` is the
    authoritative family-to-filename map and reading it means RegOpenKeyEx and
    RegEnumValue through ffi - a pointer-out parameter and a caller-sized buffer
    per value, in a process that has already crashed once this week. The payoff
    would be exact names for fonts whose FILENAMES are unconventional.

    Microsoft's own filenames are not unconventional. They are a convention:

        arial   arialbd   ariali   arialbi
        verdana verdanab  verdanai verdanaz
        segoeui segoeuib  segoeuii segoeuiz
        cour    courbd    couri    courbi

    A stem plus a style suffix, and the stem is the family with its spaces
    taken out. So this reads the directory, which cannot fault, and matches
    against it. What it gives up is a font whose file is named nothing like its
    family; what it gains is no ffi at all.

    NOTHING HERE EVER RETURNS NIL FOR A REASONABLE ASK, AS LONG AS ONE FONT IN
    THE DIRECTORY CAN DRAW A LETTER. `resolve` falls through aliases, then a
    prefix match, then a chain of fonts that exist on every Windows install,
    then the first file in the directory. A HUD with the wrong face is a
    complaint; a HUD with no text is a bug report.

    THE EXCEPTION IS A SYMBOL FONT, and it is not a preference. Webdings,
    Symbol and an icon pack like fa-solid-900.ttf have no Latin in them at all;
    ImGui bakes such a file into a face with zero glyphs and then crashes
    dereferencing it. So none of them is ever offered as a SUBSTITUTE - see
    isSymbolStem - and a directory holding nothing else resolves to nil, which
    draws no text instead of taking the process with it.
]]

local M = { _VERSION = '0.1.3' }
-- Lines go to the script's logger (akacross.log: moonloader.log for warnings
-- and errors, logs\akacross.log for info and above); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('fonts') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[fonts] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


-- ---------------------------------------------------------------------------
-- Environment
-- ---------------------------------------------------------------------------
--[[
    The directory listing and the folder path are INJECTED, same as the natives
    in akacross.render and akacross.draw: `getFolderPath(0x14)` is CSIDL_FONTS
    and lfs is what walks it, and neither exists on a host running the tests.
]]
local env = {
    dir = nil,      -- the fonts directory, with its trailing separator
    list = nil,     -- function() -> array of filenames in it
    lfs = nil,      -- the lfs module, or something shaped like it
    read = nil,     -- function(path, bytes, from) -> `bytes` of a file from offset `from`
}

local function defaultDir()
    local ok, path = pcall(function() return _G['getFolderPath'](0x14) end)
    if ok and type(path) == 'string' and path ~= '' then
        if not path:find('[\\/]$') then path = path .. '\\' end
        return path
    end
    return nil
end

--[[
    BOTH RETURN VALUES. `lfs.dir(path)` hands back an iterator AND the directory
    handle it reads from, and the iterator is a plain C function that
    luaL_checkudata's that handle as its first argument. Keeping only the
    iterator and writing `for name in iter do` calls it with nothing, which
    raises - and raised INSIDE this function, which its caller pcalls, so the
    whole font index came back empty and every font resolved to nil and the HUD
    drew no text at all, without a line in the log.

    `for name in iter, state do` is the same thing `for name in lfs.dir(path) do`
    does; it is spelled out only because the call is pcall-wrapped.
]]
local function defaultList()
    local dir = env.dir
    if not dir then return {} end

    local lfs = env.lfs
    if lfs == nil then
        local okLfs, mod = pcall(require, 'lfs')
        lfs = okLfs and mod or false
        env.lfs = lfs
    end
    if type(lfs) ~= 'table' or type(lfs.dir) ~= 'function' then return {} end

    local okIter, iter, state = pcall(lfs.dir, dir)
    if not okIter or type(iter) ~= 'function' then return {} end

    local names = {}
    local okWalk = pcall(function()
        for name in iter, state do
            if type(name) == 'string' then names[#names + 1] = name end
        end
    end)
    if not okWalk then return {} end
    return names
end

--[[
    `bytes` of a file starting at byte offset `from` (0 when omitted), or nil.
    Binary mode, and a CAP rather than a whole-file read: a `name` table is a
    couple of kilobytes and a .ttc is thirty megabytes, so reading the file to
    find out how big it is would be the expensive way to ask a cheap question.
]]
local function defaultRead(path, bytes, from)
    local f = io.open(path, 'rb')
    if not f then return nil end
    if from and from > 0 then
        local okSeek, pos = pcall(f.seek, f, 'set', from)
        if not okSeek or pos ~= from then f:close(); return nil end
    end
    local ok, data = pcall(f.read, f, bytes)
    f:close()
    if not ok or type(data) ~= 'string' then return nil end
    return data
end

env.dir = defaultDir()
env.list = defaultList
env.read = defaultRead

--[[
    setup{dir =, list =, lfs =} - override any of them. The test seam.

    `list = false` restores the real directory walker, which is what lets a test
    exercise it against a fake `lfs` instead of replacing it - the distinction
    that matters, because the walker is where the bug was.
]]
function M.setup(opts)
    if opts then
        if opts.dir ~= nil then env.dir = opts.dir end
        if opts.list == false then env.list = defaultList
        elseif opts.list ~= nil then env.list = opts.list end
        if opts.lfs ~= nil then env.lfs = opts.lfs end
        if opts.read == false then env.read = defaultRead
        elseif opts.read ~= nil then env.read = opts.read end
    end
    M.rescan()
    return M
end

-- ---------------------------------------------------------------------------
-- The stem index
-- ---------------------------------------------------------------------------
--[[
    normalised stem -> filename. `Arial Bold.ttf` and `arialbd.TTF` both reduce
    to something a family name can be compared against: lower case, no spaces,
    no extension. Only font extensions are indexed, because the Fonts directory
    also holds .fon bitmaps and desktop.ini, and stb_truetype reads neither.
]]
local FONT_EXT = {ttf = true, otf = true, ttc = true}

local stems = nil     -- built lazily; nil means "not scanned yet"
local anyFile = nil   -- the first font file seen, for the last-resort fallback
-- The picker's list, derived from the index and dropped with it. Declared here
-- rather than beside the code that builds it because `rescan` clears it and
-- `rescan` comes first. See "The name INSIDE the file".
local families = nil
local familySkipped = 0

local function normalise(name)
    if type(name) ~= 'string' then return '' end
    return (name:lower():gsub('[%s_%-]', ''))
end

--[[
    A FONT WITH NO LETTERS IN IT.

    Webdings, Wingdings, Symbol and Marlett ship with every Windows install and
    contain no Latin and no Cyrillic at all. So does every icon font a
    MoonLoader mod drops into the directory next to them - fa-solid-900.ttf is
    the one that found this.

    GDI hands one of these back and draws blank boxes, which is why nobody has
    ever had to think about them. ImGui does not: `AddFontFromFileTTF` parses
    the file happily and bakes a face with ZERO glyphs in the ranges that were
    asked for, and `ImDrawList::AddText` then dereferences a null FallbackGlyph
    out of it. A SIGSEGV, from a font box in a settings menu.

    So one of these is never chosen AS A SUBSTITUTE. A family that names one
    EXACTLY is still honoured - refusing the font somebody typed is a worse bug
    than drawing it, and akacross.draw_imgui rejects a glyph-less bake on its
    own side and says so - but the prefix match, the fallback chain and the
    last-resort `anything` branch must not land on one, because nobody asked
    for it and the result cannot draw a character of what it was picked for.
]]
M.SYMBOL_STEMS = {
    webdings = true, wingdings = true, wingdings2 = true, wingdings3 = true,
    wingding = true, wingdng2 = true, wingdng3 = true,   -- the 8.3 names Windows ships
    symbol = true, marlett = true, mtextra = true, opensymbol = true,
    bookshelfsymbol7 = true, bssym7 = true, msoutlook = true,
    segoemdl2assets = true, segmdl2 = true, segoefluenticons = true,
    holomdl2assets = true, segoeuiemoji = true, segoeuisymbol = true,
    seguiemj = true, seguisym = true,
}

--[[
    Icon fonts have no fixed list; they have a naming habit. Matched against the
    NORMALISED stem, which has already had its spaces, hyphens and underscores
    taken out - `fa-solid-900.ttf` arrives here as `fasolid900`.
]]
M.SYMBOL_PATTERNS = {
    'fontawesome', '^fasolid', '^fabrands', '^faregular', '^falight',
    'materialicons', 'materialsymbols', 'icomoon', 'glyphicons', 'codicon',
    'nerdfont', 'fontello', 'iconfont', 'octicons', 'feathericons',
}

--- Is this normalised stem a face that cannot draw a word?
local function isSymbolStem(stem)
    if M.SYMBOL_STEMS[stem] then return true end
    for i = 1, #M.SYMBOL_PATTERNS do
        if stem:find(M.SYMBOL_PATTERNS[i]) then return true end
    end
    return false
end
M.isSymbolStem = isSymbolStem   -- exported for the test; nothing else needs it

local function rescan()
    stems, anyFile = {}, nil
    -- The family list is derived from the index, so it cannot outlive it.
    families, familySkipped = nil, 0
    if not env.dir or not env.list then return end
    local okList, names = pcall(env.list)
    if not okList or type(names) ~= 'table' then return end
    for i = 1, #names do
        local name = names[i]
        local stem, ext = name:match('^(.*)%.([^.]+)$')
        if stem and FONT_EXT[ext:lower()] then
            local key = normalise(stem)
            -- FIRST WINS, deliberately: a directory listing has no order worth
            -- relying on, and re-resolving the same family to a different file
            -- between sessions would move every glyph a fraction.
            if key ~= '' and not stems[key] then stems[key] = name end
            -- The last resort has to be able to draw a letter. A directory
            -- whose only fonts are Wingdings and an icon pack therefore has NO
            -- last resort, and saying so beats handing back a face that takes
            -- the renderer baking it down with a null dereference.
            if not anyFile and not isSymbolStem(key) then anyFile = name end
        end
    end
end

--- Re-read the directory. Called by setup(); a caller with a font installed
--- mid-session can call it too.
function M.rescan()
    rescan()
    --[[
        An empty index means every family resolves to nil and every consumer
        draws nothing, which is exactly the failure this module had and exactly
        the one that produced no diagnostic at all. Said once, with the path, so
        the next version of that bug takes a minute instead of a run.
    ]]
    if not next(stems) and not M._warnedEmpty then
        M._warnedEmpty = true
        L.warn(('no font files found in %s - text will not draw')
            :format(tostring(env.dir)))
    end
    --[[
        Indexed, but nothing in it has a letter. A different failure from an
        empty index and a much stranger one to stare at, because `fonts: 3 files
        indexed` in the report reads like success right up until every family
        resolves to nothing. See isSymbolStem for why none of them is offered.
    ]]
    if next(stems) and not anyFile and not M._warnedSymbolOnly then
        M._warnedSymbolOnly = true
        L.warn(('%s holds only symbol and icon fonts - none of '
               .. 'them can draw text, so no family will resolve')
            :format(tostring(env.dir)))
    end
    return M
end

local function index()
    if stems == nil then rescan() end
    return stems
end

local function pathOf(filename)
    if not filename then return nil end
    return (env.dir or '') .. filename
end

-- ---------------------------------------------------------------------------
-- Aliases
-- ---------------------------------------------------------------------------
--[[
    Families that are not families. This exists because hud.lua's own default
    config says 'Aerial', and it is not the only config in the wild that does -
    GDI substitutes silently, so a typo in a font box has never had a
    consequence before and has therefore never been corrected.

    Kept SHORT and literal on purpose. This is a list of known misspellings,
    not a fuzzy matcher: guessing that 'Ariel' means Arial is fine, guessing
    that 'Impact Label' means Impact is how someone ends up with a HUD in a
    face they did not choose and no way to tell why.
]]
M.ALIASES = {
    aerial      = 'arial',
    ariel       = 'arial',
    arail       = 'arial',
    tahome      = 'tahoma',
    verdanna    = 'verdana',
    couriernew  = 'cour',
    timesnewroman = 'times',
    segoe       = 'segoeui',
    trebuchetms = 'trebuc',
}

--[[
    The families every Windows install has, in the order they are worth trying.
    Arial first because it is what GDI substitutes toward and therefore what the
    HUD has actually been rendering in all along.
]]
M.FALLBACKS = {'arial', 'tahoma', 'verdana', 'segoeui', 'trebuc', 'times', 'cour'}

-- ---------------------------------------------------------------------------
-- Style suffixes
-- ---------------------------------------------------------------------------
--[[
    Microsoft uses several, and which one a family uses is not derivable - it is
    just history. Verdana Bold is `verdanab`, Arial Bold is `arialbd`; Verdana
    Bold Italic is `verdanaz`, Arial Bold Italic is `arialbi`. So each style is
    a LIST, tried in order, and the empty string is last for every one of them:
    a family with no italic file should render upright rather than not at all.
]]
local SUFFIXES = {
    regular    = {''},
    bold       = {'bd', 'b', 'bold', ''},
    italic     = {'i', 'it', 'italic', ''},
    bolditalic = {'bi', 'z', 'bdi', 'bolditalic', ''},
}

local function styleKey(bold, italic)
    if bold and italic then return 'bolditalic' end
    if bold then return 'bold' end
    if italic then return 'italic' end
    return 'regular'
end

--[[
    The base stem for a family.

    Exact first. Then the LONGEST indexed stem the family starts with, which is
    what turns `consolas` into `consola` - Microsoft dropped the s to fit the
    old eight-character limit and never renamed it. Bounded at four characters
    so that a three-letter family cannot match half the directory.
]]
local function baseStem(family)
    local map = index()
    local key = normalise(family)
    if key == '' then return nil end
    if map[key] then return key, 'exact' end

    local alias = M.ALIASES[key]
    if alias and map[alias] then return alias, 'alias' end

    --[[
        A prefix match is a GUESS, and a guess must not land on a face that
        cannot draw: `Wingdings Pro` starts with `wingdings`, and picking it
        would hand back a font with no letters in it for a family nobody can
        prove was meant to be one. An exact name is a choice and is left alone
        above; this is not.
    ]]
    local best
    for stem in pairs(map) do
        if #stem >= 4 and #stem <= #key and key:sub(1, #stem) == stem
           and not isSymbolStem(stem) then
            if not best or #stem > #best then best = stem end
        end
    end
    if best then return best, 'prefix' end
    return nil
end

-- ---------------------------------------------------------------------------
-- The name INSIDE the file
-- ---------------------------------------------------------------------------
--[[
    A FILENAME STEM IS NOT A FAMILY NAME, AND A PICKER NEEDS THE FAMILY NAME.

    Everything above this line answers "given a family, which file?" by matching
    against filename stems, and that is the right shape for it: a config stores
    a family and the question is always which file to bake.

    A font PICKER asks the opposite question, and the stem cannot answer it.
    `trebuc` is not a font name - it is six characters of a family name that
    Microsoft truncated to fit an eight-character limit in 1994. Offering it in
    a list would be bad enough; STORING it is worse, because the config it goes
    into is read by BOTH renderers, and the native one hands the string to GDI.
    GDI matches family names, not filenames, so `trebuc` is not a font to it and
    it substitutes - which is precisely the two-renderers-two-typefaces mismatch
    that the report's `(alias - the game renderer picks its OWN substitute)`
    note exists to warn about.

    So the name is read out of the FILE, where it is stated rather than guessed:
    the sfnt `name` table, nameID 1, which is the family name GDI itself
    selects on. Pure string arithmetic over a few kilobytes per file - no ffi,
    no registry, nothing that can fault.

    LAZY AND CACHED, because it is a few hundred file opens on a real Windows
    install and nothing needs it until somebody opens a font menu. `rescan`
    drops it.
]]
local MAX_DIR_BYTES = 64 * 1024      -- header + table directory; a huge overestimate
local MAX_NAME_BYTES = 128 * 1024    -- a `name` table with every language in it

local function u16(str, i)
    local a, b = str:byte(i), str:byte(i + 1)
    if not b then return nil end
    return a * 256 + b
end

local function u32(str, i)
    local a, b = u16(str, i), u16(str, i + 2)
    if not b then return nil end
    return a * 65536 + b
end

--[[
    UTF-16BE, as platform 3 (Windows) and platform 0 (Unicode) store it, down to
    the bytes a font name is actually made of. Family names are ASCII in every
    case this will meet; a character outside it becomes '?' rather than two
    bytes of noise, because a name with a mangled character in it is still a
    name somebody can recognise and a name with a stray NUL in it is not.
]]
local function fromUTF16BE(str)
    local out = {}
    for i = 1, #str - 1, 2 do
        local c = str:byte(i) * 256 + str:byte(i + 1)
        if c == 0 then break end
        out[#out + 1] = (c >= 32 and c < 127) and string.char(c) or '?'
    end
    return table.concat(out)
end

local function fromLatin1(str)
    local out = {}
    for i = 1, #str do
        local c = str:byte(i)
        if c == 0 then break end
        out[#out + 1] = (c >= 32 and c < 127) and string.char(c) or '?'
    end
    return table.concat(out)
end

--[[
    How much this record is wanted, or nil for one that is no use.

    Windows/UCS-2/en-US is what every font on the machine this runs on carries
    and what GDI reads, so it wins outright. The rest are what a font from
    somewhere else might have instead, in descending order of how likely the
    string is to be the Latin name a user would recognise.
]]
local function recordScore(platformID, encodingID, languageID)
    if platformID == 3 and encodingID == 1 and languageID == 0x0409 then return 100 end
    if platformID == 3 and encodingID == 1 then return 80 end
    if platformID == 3 and encodingID == 10 then return 70 end
    if platformID == 0 then return 60 end
    if platformID == 1 and languageID == 0 then return 40 end   -- Mac Roman, English
    if platformID == 1 then return 20 end
    return nil
end

--[[
    The `name` table's offset and length, out of the sfnt table directory.

    Handles the three containers that can hold one: a plain TrueType
    (0x00010000), an OpenType/CFF (`OTTO`), and a collection (`ttcf`), whose
    header is a list of offsets to real sfnt headers - font 0 is taken, because
    a .ttc in the Fonts directory is a family packed into one file and the
    picker wants one entry for it either way.
]]
local function nameTableRange(read, path)
    local head = read(path, MAX_DIR_BYTES)
    if type(head) ~= 'string' or #head < 12 then return nil end

    local base = 0
    if head:sub(1, 4) == 'ttcf' then
        -- tag(4) majorVersion(2) minorVersion(2) numFonts(4) offsets(4 each),
        -- so numFonts is at byte 8 and the first offset at byte 12 - which are
        -- Lua indices 9 and 13.
        local count = u32(head, 9)
        if not count or count < 1 then return nil end
        base = u32(head, 13)
        if not base or base + 12 > #head then return nil end
    end

    local tag = head:sub(base + 1, base + 4)
    local version = u32(head, base + 1)
    if not (tag == 'OTTO' or tag == 'true' or tag == 'typ1' or version == 0x00010000) then
        return nil
    end

    local numTables = u16(head, base + 5)
    if not numTables or numTables < 1 or numTables > 512 then return nil end

    for i = 0, numTables - 1 do
        local rec = base + 12 + i * 16
        if rec + 16 > #head then return nil end
        if head:sub(rec + 1, rec + 4) == 'name' then
            local offset, length = u32(head, rec + 9), u32(head, rec + 13)
            if offset and length and length >= 6 and length <= MAX_NAME_BYTES then
                return offset, length
            end
            return nil
        end
    end
    return nil
end

--[[
    familyOf(path) -> family, subfamily

    nameID 1 is the family GDI selects on and nameID 2 is the style within it,
    and BOTH are needed: `arial.ttf`, `arialbd.ttf`, `ariali.ttf` and
    `arialbi.ttf` all say `Arial` for nameID 1, so nameID 2 is the only thing
    that says which of the four is the regular face. The picker offers families
    and the style comes from the bold/italic flags, so the regular one is the
    file a family has to be judged by.
]]
local function familyOf(path)
    local read = env.read
    if type(read) ~= 'function' then return nil end

    local okRange, offset, length = pcall(nameTableRange, read, path)
    if not okRange or not offset then return nil end

    --[[
        The name table ALONE, seeked to. The first version read from byte 0 to
        the end of it, which is harmless for Arial and not for a CJK font:
        their name table sits after the glyphs, so that one read was most of
        the file - 115 MB in one string for Source Han Sans, 335 MB across
        one ordinary Fonts directory, all of it to throw away, in a 32-bit
        game, on the frame a font menu opens. One read still, because the
        alternative is a seek per record; it is just a read of the right
        bytes.
    ]]
    local okData, tbl = pcall(read, path, length, offset)
    if not okData or type(tbl) ~= 'string' or #tbl < 6 then return nil end

    local count, stringOffset = u16(tbl, 3), u16(tbl, 5)
    if not count or not stringOffset or count > 4096 then return nil end

    local best = {}
    for i = 0, count - 1 do
        local rec = 6 + i * 12
        if rec + 12 > #tbl then break end
        local platformID = u16(tbl, rec + 1)
        local encodingID = u16(tbl, rec + 3)
        local languageID = u16(tbl, rec + 5)
        local nameID     = u16(tbl, rec + 7)
        local len        = u16(tbl, rec + 9)
        local off        = u16(tbl, rec + 11)

        if (nameID == 1 or nameID == 2) and len and len > 0 then
            local score = recordScore(platformID, encodingID, languageID)
            local slot = best[nameID]
            if score and (not slot or score > slot.score) then
                local from = stringOffset + off + 1
                local raw = tbl:sub(from, from + len - 1)
                if #raw == len then
                    local text = (platformID == 1) and fromLatin1(raw) or fromUTF16BE(raw)
                    -- A name that decoded to nothing is not a better answer
                    -- than the one already held, whatever it scored.
                    if text ~= '' then best[nameID] = {score = score, text = text} end
                end
            end
        end
    end

    local family = best[1] and best[1].text
    if not family then return nil end
    return family, best[2] and best[2].text or nil
end

--[[
    Everything a picker can safely offer, sorted by name.

    THE ROUND TRIP IS THE WHOLE TEST. A family only goes in the list if
    `M.file(name)` comes back with the very file the name was read out of. That
    is not belt and braces - the resolver above is a stem matcher, and a stem
    matcher gets some of these wrong in a way that is invisible until it is on
    screen:

        Arial Black   lives in ariblk.ttf, and `arialblack` starts with the
                      indexed stem `arial`, so the prefix rule resolves it to
                      arial.ttf. Offering it would mean ImGui drawing Arial
                      while GDI drew Arial Black, in the same HUD.

        Lucida Console  lives in lucon.ttf, which no rule here reaches, so it
                      would resolve to the fallback chain and draw as Arial.

    Either way the answer is the same: if picking the name does not produce the
    file the name came from, the name does not belong in a picker. The text box
    beside it still accepts anything, so nothing is taken away - the list is
    just the subset that is guaranteed to render as its own label.
]]
local REGULAR = {regular = true, book = true, roman = true, normal = true,
                 standard = true, [''] = true}

local function buildFamilies()
    --[[
        THE INDEX FIRST, then the list. `index()` scans on first use, and a
        scan drops the family list - so asked in the other order, the very
        first build emptied its own `families` and raised on the first family
        it tried to add. hud never met it: its renderer resolves a font at
        startup, which scans. autobind's picker is the first thing there to
        touch this module, so its list was empty every session.
    ]]
    local map = index()
    families, familySkipped = {}, 0

    --[[
        SORTED, so the list does not depend on hash order.

        `pairs` over the stem index visits in whatever order the table's hash
        part happens to have, which can differ between runs and between
        machines. Everything below picks a representative file per family, and
        a representative that varies is a picker that offers a family one
        session and drops it the next - `first wins` elsewhere in this module
        is deliberate and documented precisely because a directory listing has
        no order worth relying on, and this is the same argument.
    ]]
    local ordered = {}
    for stem in pairs(map) do ordered[#ordered + 1] = stem end
    table.sort(ordered)

    -- Best candidate per family name: the REGULAR face if one turns up, and
    -- whatever came first otherwise.
    local byName = {}
    for i = 1, #ordered do
        local stem = ordered[i]
        local filename = map[stem]
        if not isSymbolStem(stem) then
            local family, subfamily = familyOf(pathOf(filename))
            --[[
                A family name that reads as a symbol face is refused on its own
                terms. This is NOT the same test as the stem check above, and
                not redundant with the round trip below either: the stem check
                reads a FILENAME, which is arbitrary, while this reads what the
                font calls itself. The gap between them is a file whose name
                says nothing - `font.ttf` - holding an icon face that the prefix
                rule then resolves to, so the round trip succeeds and the list
                offers `Font Awesome 5 Free`. Cheap, and the authoritative
                string is the one to ask.
            ]]
            if family and family ~= '' and not isSymbolStem(normalise(family)) then
                --[[
                    THE REGULAR FACE WINS, whatever order its family's files
                    arrive in. It matters because the round trip below compares
                    the representative against what `M.file(name)` resolves to,
                    and that resolves to the REGULAR file - so holding a bold
                    one here would fail the comparison and drop a family that
                    is perfectly pickable. A file named nothing like its family
                    (see baseStem) is exactly how a bold face ends up sorting
                    ahead of its own regular.
                ]]
                local regular = REGULAR[(subfamily or ''):lower()] or false
                local held = byName[family]
                if not held or (regular and not held.regular) then
                    byName[family] = {name = family, stem = stem,
                                      file = filename, regular = regular}
                end
            elseif not family then
                familySkipped = familySkipped + 1
            end
        end
    end

    --[[
        JUDGED AGAINST THE REPRESENTATIVE FACE, which the loop above has already
        made the regular one wherever a regular one exists. `rec.regular` is
        deliberately NOT a condition here: when it is false it means the family
        ships no regular face at all, and the bold file is then not a second
        choice, it is the only thing there is to resolve to. Requiring it would
        drop a family that picks and draws perfectly well.
    ]]
    for name, rec in pairs(byName) do
        local path, exact = M.file(name, false, false)
        if exact and path == pathOf(rec.file) then
            families[#families + 1] = rec
        else
            familySkipped = familySkipped + 1
        end
    end

    table.sort(families, function(a, b) return a.name < b.name end)
    return families
end

--[[
    An array of {name =, stem =, file =}, sorted by name. Safe to call every
    frame: the scan happens once and `rescan` is what drops it.
]]
function M.families()
    -- buildFamilies assigns the cache itself, so a raise part way through
    -- leaves a partial list behind; an empty one is the honest answer to
    -- "what can be offered safely".
    if families == nil then
        local okBuild, err = pcall(buildFamilies)
        if not okBuild then
            families = {}
            -- Cached until a rescan, so the one chance to say why is now. An
            -- empty picker with nothing in the log is how the read above hid.
            L.warn(('could not list font families: %s'):format(tostring(err)))
        end
    end
    return families
end

--- Just the names, for a combo that wants strings.
function M.familyNames()
    local out = {}
    local list = M.families()
    for i = 1, #list do out[i] = list[i].name end
    return out
end

--[[
    Is this string one of the names the picker offers? A config carrying
    something else is not wrong - the text box takes anything - but a combo has
    to know whether to show a selection or to show what is actually stored.
]]
function M.isListedFamily(family)
    local key = normalise(family)
    if key == '' then return false end
    local list = M.families()
    for i = 1, #list do
        if normalise(list[i].name) == key then return true end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Resolution
-- ---------------------------------------------------------------------------
--[[
    file(family, bold, italic) -> path, exact

    `exact` is false when the family itself could not be found and a fallback
    was used, so a caller can say which font it actually got. Returns nil only
    when the directory holds no font files at all.
]]
function M.file(family, bold, italic)
    local map = index()
    local suffixes = SUFFIXES[styleKey(bold, italic)]

    local base, how = baseStem(family)
    local exact = base ~= nil

    if not base then
        how = 'fallback'
        for i = 1, #M.FALLBACKS do
            if map[M.FALLBACKS[i]] then base = M.FALLBACKS[i]; break end
        end
    end

    if base then
        for i = 1, #suffixes do
            local name = map[base .. suffixes[i]]
            if name then return pathOf(name), exact, how end
        end
    end

    -- Nothing matched a name. Anything that is a font beats no text at all.
    if anyFile then return pathOf(anyFile), false, 'anything' end
    return nil, false, 'none'
end

--[[
    resolve(family, flags) -> path, exact

    `flags` is the summed bit field akacross.render uses, so a caller passes the
    same number it would have passed renderCreateFont. Only BOLD and ITALICS
    pick a file; border, shadow, underline and strikeout are drawn effects, not
    faces, and belong to whoever is drawing.
]]
local BOLD, ITALICS = 0x1, 0x2

--[[
    Every family this module has been asked for, and what it actually got.

    GDI substituting silently is why hud.lua's default has said 'Aerial' for
    years without anyone noticing. Substituting silently HERE would be the same
    mistake with the same shelf life, so a family that did not resolve to itself
    is recorded and said once. `resolved()` is what a diagnostic prints.
]]
local resolved = {}

--[[
    Keyed by family AND style, because one family resolves to four different
    files. Keying by family alone reported whichever style was asked for first -
    hud.lua's text defaults are bold+italics, so a report said `Aerial ->
    arialbi.ttf` and left a reader to wonder where the regular face went.
]]
local STYLE_NAME = {[0] = '', ' bold', ' italic', ' bold italic'}

function M.resolve(family, flags)
    flags = tonumber(flags) or 0
    -- No bit library needed for two bits, and this module stays dependency-free.
    local bold    = (flags % (BOLD * 2)) >= BOLD
    local italic  = (flags % (ITALICS * 2)) >= ITALICS
    local path, exact, how = M.file(family, bold, italic)

    local style = (bold and 1 or 0) + (italic and 2 or 0)
    local key = normalise(family) .. '\0' .. style
    if resolved[key] == nil then
        resolved[key] = {family = family, style = STYLE_NAME[style],
                         path = path, exact = exact, how = how}
        -- Said ONCE per family, not once per style: four lines telling someone
        -- the same thing about the same missing font is noise, not diagnosis.
        local warnKey = normalise(family)
        if not exact and path and not M._warnedFamily[warnKey] then
            M._warnedFamily[warnKey] = true
            L.info(('%q is not installed - using %s')
                :format(tostring(family), path:match('[^\\/]+$') or path))
        end
    end
    return path, exact
end
M._warnedFamily = {}

--- family+style key -> {family =, style =, path =, exact =}. For a diagnostic.
function M.resolved() return resolved end

--- Every indexed stem, sorted. For a diagnostic command, and for a test to say
--- what it thinks is installed.
function M.list()
    local map = index()
    local out = {}
    for stem in pairs(map) do out[#out + 1] = stem end
    table.sort(out)
    return out
end

--- The directory being read, for the same reason.
function M.directory() return env.dir end

--- An array of lines describing what this module knows. For a diagnostic
--- command; the caller decides where they go.
function M.report()
    local lines = {}
    local n = #M.list()
    lines[#lines + 1] = ('fonts: %d files indexed in %s')
        :format(n, tostring(env.dir))
    if n == 0 then
        lines[#lines + 1] = '  NOTHING INDEXED - no text can draw through ImGui'
    end
    --[[
        HOW it resolved, not just to what.

        `alias`, `prefix` and `fallback` all mean the family the config names is
        NOT installed under that name - which means the game's own renderer is
        substituting for it too, by its own rules, and picking something else.
        That is the difference nobody can see from a screenshot and everybody
        can see on screen: two renderers using two different typefaces because
        the config named a font that does not exist.
    ]]
    local NOTE = {
        exact    = '',
        alias    = '   (alias - the game renderer picks its OWN substitute, so they will differ)',
        prefix   = '   (prefix match - the game renderer substitutes separately, so they may differ)',
        fallback = '   (NOT INSTALLED - the game renderer substitutes separately, so they will differ)',
        anything = '   (NOT INSTALLED - last resort)',
    }
    local rows = {}
    for _, r in pairs(resolved) do
        rows[#rows + 1] = ('  %-22s -> %s%s'):format(
            r.family .. r.style,
            tostring(r.path and r.path:match('[^\\/]+$') or 'NOTHING'),
            NOTE[r.how or 'exact'] or '')
    end
    table.sort(rows)
    for i = 1, #rows do lines[#lines + 1] = rows[i] end
    return lines
end

return M
