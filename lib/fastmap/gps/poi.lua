--[[
    autobind.gps.poi - the named-destination table and the fuzzy resolver.

    Three sources feed one list:

    1. The 169 zone boxes from data/info.zon, reduced to their centroids. Those
       coordinates are exact - they come out of the game's own zone file rather
       than being typed from memory - but info.zon stores GXT keys, not names.
    2. The display name for each of those keys, resolved at runtime by asking
       the game (getSubZoneName / getZoneName at the centroid). That is what
       makes this work on a non-English client without shipping a translation:
       the names come back in whatever language the installed GXT is in, and
       they are the same strings the server and the HUD use.
    3. A curated alias table for the shorthand players actually type, plus a
       handful of landmarks that are not zones.

    The merged list is written to config/autobind/gps_poi.json on first run, so
    it is editable, and re-read on later launches. Deleting the file rebuilds
    it from the built-ins.

    Matching is case- and diacritic-insensitive: fold() strips both Latin-1 and
    the Latin Extended-A letters used across central/southern Europe (c-caron,
    c-acute, s-caron, z-caron, d-stroke and friends), in UTF-8 and in the
    single-byte Windows codepages, before anything is compared.
]]

local M = { _VERSION = '0.1.0' }

local floor, max, min = math.floor, math.max, math.min

-- ---------------------------------------------------------------------------
-- Built-in data
-- ---------------------------------------------------------------------------

--[[
    Zone GXT key, then the centroid of every box that carries that key, taken
    straight from data/info.zon. Flat triples to keep the table small; z is not
    stored because destinations snap to the nearest road node in 2D anyway (a
    zone centroid can sit 100 units above or below the road that serves it).
]]
local ZONES = {
    'ALDEA',-1325,2557, 'ANGPI',-2145,-2398, 'ARCO',-747,2397, 'BACKO',-744,-2249,
    'BARRA',-823,1517, 'BATTP',-2637,1379, 'BAYV',-2868,899, 'BEACO',-359,-1027,
    'BFC',1409,703, 'BFLD',1081,1434, 'BIGE',-274,1542, 'BINT',1305,990, 'BLUAC',-108,37,
    'BLUEB',206,-173, 'BLUF',1241,-2061, 'BONE',194,1795, 'BRUJA',-287,2170,
    'BYTUN',-2120,2636, 'CALI',2275,1683, 'CALT',-2128,1052, 'CAM',2364,1293,
    'CARSO',-126,1023, 'CHC',2358,-1032, 'CHINA',-2176,661, 'CITYS',-2731,368,
    'CIVI',-2637,626, 'COM',1548,-1595, 'CONF',1192,-1793, 'CRANB',-1965,141,
    'CREE',2836,2304, 'CREEK',-1725,-2090, 'CUNTC',-2508,-326, 'DAM',-725,2042,
    'DILLI',721,-540, 'DOH',-2008,-126, 'DRAG',1922,973, 'EASB',-1583,257,
    'EBAY',-1045,-725, 'EBE',2798,-1546, 'ELCA',-161,2347, 'ELCO',1822,-2013,
    'ELQUE',-1509,2638, 'ELS',2407,-1408, 'ESPE',-1520,1101, 'ESPN',-1926,1407,
    'ETUNN',-1578,-782, 'FALLO',519,461, 'FARM',-1059,-1052, 'FERN',907,-10,
    'FINA',-1787,960, 'FISH',2024,-110, 'FLINTC',-585,-1830, 'FLINTI',-85,-1437,
    'FLINTR',-391,-1463, 'FLINW',-210,-608, 'FRED',2767,446, 'GAN',2428,-1732,
    'GANTB',-2679,1746, 'GARC',-2333,-96, 'GARV',-1283,939, 'GGC',1073,1056,
    'GLN',1914,-1221, 'HANKY',2668,224, 'HASH',-2502,-84, 'HAUL',-622,-539,
    'HBARNS',683,315, 'HGP',1797,1603, 'HIGH',1922,1376, 'HILLP',-2587,-621,
    'ISLE',2125,2355, 'IWD',2009,-1681, 'JEF',2151,-1321, 'JTE',2668,1914,
    'JTN',1998,2528, 'JTS',2187,843, 'JTW',1242,1948, 'JUNIHI',-2404,773,
    'JUNIHO',-2404,1164, 'KACC',2624,2744, 'KINC',-1151,823, 'LA',1521,-1830,
    'LAIR',1874,-2432, 'LDM',1910,710, 'LDOC',2446,-2314, 'LDS',2837,1071,
    'LDT',1550,-1218, 'LEAFY',-991,-1729, 'LFL',2636,-1344, 'LIND',2332,-1992,
    'LINDEN',2836,1319, 'LMEX',1772,-1716, 'LOT',2355,1073, 'LSINL',-139,-1974,
    'LST',2837,1374, 'LVA',1393,1092, 'MAKO',1725,484, 'MAR',782,-1562,
    'MARKST',827,-1361, 'MART',-172,385, 'MEAD',237,2508, 'MKT',1078,-1339,
    'MONINT',1635,326, 'MONT',1401,345, 'MTCHI',-2334,-1547, 'MUL',1162,-750,
    'MULINT',1638,-959, 'NROCK',2528,-519, 'OCEAF',-2879,23, 'OCTAN',501,1442,
    'OVS',2424,2107, 'PALMS',258,1413, 'PALO',2369,40, 'PANOP',-634,11,
    'PARA',-2637,1031, 'PAYAS',-244,2699, 'PER1',1512,-1650, 'PILL',2593,1583,
    'PINK',1922,1183, 'PINT',1238,2375, 'PIRA',1922,1586, 'PLS',2831,-1990,
    'PROBE',32,1420, 'PRP',1735,2697, 'QUARY',599,871, 'RED',892,-86, 'REDE',1936,2264,
    'REDW',1582,2209, 'REST',165,1889, 'RIE',1691,710, 'RIH',438,-1061, 'RING',2300,1833,
    'ROBAD',-1293,1727, 'ROBINT',-991,1265, 'ROCE',2484,2348, 'ROD',383,-1496,
    'ROY',2262,1463, 'RSE',2720,810, 'RSW',2322,701, 'SANB',-2307,1749, 'SASO',2605,474,
    'SF',-2106,272, 'SFAIR',-1295,-111, 'SFDWT',-1756,861, 'SHACA',-1617,-2248,
    'SHERR',-695,1795, 'SILLY',-2046,-720, 'SMB',351,-1929, 'SPIN',2310,2762,
    'SRY',2837,1743, 'STAR',2442,1920, 'STRIP',2092,1721, 'SUN',1219,-1009,
    'SUNMA',-2253,2376, 'SUNNN',-2547,2449, 'THEA',-2162,418, 'TOM',-341,1803,
    'TOPFA',1072,-334, 'UNITY',1753,-1952, 'VAIR',1551,1478, 'VALLE',-826,2730,
    'VE',1933,1795, 'VERO',1017,-1777, 'VIN',794,-1189, 'VISA',1942,1860,
    'WESTP',-2422,397, 'WHET',-2106,-2004, 'WWE',1069,2051, 'YBELL',1392,2793,
    'YELLOW',1435,2644
}

--[[
    Shorthand players type, keyed by the zone key above. These are ALIASES, not
    names: the display name always comes from the game's GXT, so a Spanish or
    Russian client shows its own names and these still match.

    Only keys whose English name is unambiguous are listed. Everything else
    relies on the harvested name, which is the authoritative one anyway.
]]
local ZONE_ALIASES = {
    LAIR   = { 'los santos international', 'ls airport', 'lsia', 'lsairport' },
    SFAIR  = { 'easter bay airport', 'sf airport', 'sfairport' },
    VAIR   = { 'las venturas airport', 'lv airport', 'lvairport' },
    ABAND  = { 'abandoned airstrip' },
    -- Deliberately NOT 'grove street' / 'grove': those belong to the Grove
    -- Street landmark below. An alias shared between a zone and a landmark
    -- makes both score 1.0 on an exact match, which makes the query
    -- permanently ambiguous and unresolvable.
    GAN    = { 'ganton' },
    UNITY  = { 'unity station', 'unity' },
    PER1   = { 'pershing square', 'pershing', 'city hall', 'lspd' },
    MTCHI  = { 'mount chiliad', 'chiliad', 'mt chiliad' },
    LDOC   = { 'ocean docks', 'docks' },
    SMB    = { 'santa maria beach', 'santa maria', 'beach' },
    VIN    = { 'vinewood' },
    MUL    = { 'mulholland' },
    IWD    = { 'idlewood' },
    JEF    = { 'jefferson' },
    GLN    = { 'glen park' },
    ELS    = { 'east los santos', 'els' },
    LMEX   = { 'little mexico' },
    MKT    = { 'market' },
    ROD    = { 'rodeo' },
    MAR    = { 'marina' },
    VERO   = { 'verona beach' },
    COM    = { 'commerce', 'downtown los santos', 'downtown ls' },
    CHC    = { 'las colinas' },
    DOH    = { 'doherty', 'wang cars' },
    HASH   = { 'hashbury' },
    GARC   = { 'garcia' },
    CHINA  = { 'chinatown' },
    FINA   = { 'financial', 'sf financial' },
    SFDWT  = { 'downtown san fierro', 'downtown sf' },
    ESPN   = { 'esplanade north', 'pier 69' },
    BATTP  = { 'battery point' },
    OCEAF  = { 'ocean flats' },
    PARA   = { 'paradiso' },
    CALT   = { 'calton heights' },
    JUNIHO = { 'juniper hollow' },
    JUNIHI = { 'juniper hill' },
    QUEENS = { 'queens' },
    DRAG   = { 'the four dragons casino', 'four dragons', '4 dragons' },
    CALI   = { "caligula's palace", 'caligulas', 'caligula' },
    CAM    = { "the camel's toe", 'camels toe' },
    OVS    = { 'old venturas strip' },
    STRIP  = { 'the strip', 'las venturas strip' },
    ROCE   = { 'roca escalante' },
    REDE   = { 'redsands east' },
    PILL   = { 'pilgrim' },
    WWE    = { 'whitewood estates' },
    PRP    = { 'prickle pine' },
    BFLD   = { 'blackfield' },
    ANGPI  = { 'angel pine' },
    PALO   = { 'palomino creek' },
    BLUEB  = { 'blueberry' },
    DILLI  = { 'dillimore' },
    MONT   = { 'montgomery' },
    CARSO  = { 'fort carson' },
    BARRA  = { 'las barrancas' },
    SANB   = { 'bayside' },
    PAYAS  = { 'las payasadas' },
    ELQUE  = { 'el quebrados' },
    DAM    = { 'sherman dam', 'dam' },
    BIGE   = { 'the big ear', 'big ear' },
    REST   = { 'restricted area', 'area 69', 'area69' },
    TOM    = { 'regular tom' },
    ARCO   = { 'arco del oeste' },
    VALLE  = { 'valle ocultado' },
    OCTAN  = { 'octane springs' },
    LSINL  = { 'los santos inlet' },
    WHET   = { 'whetstone' },
    BONE   = { 'bone county' },
    FLINTC = { 'flint county' },
    RED    = { 'red county' },
    TIERRA = { 'tierra robada' },
    ROBAD  = { 'tierra robada' },
    LA     = { 'los santos', 'ls' },
    SF     = { 'san fierro', 'sf' },
    LVA    = { 'las venturas', 'lv' }
}

--[[
    Landmarks that are not zones. These coordinates are hand-entered and are
    approximate - they are landmark centres, not surveyed points. That is fine
    for a destination: the router snaps whatever it is given to the nearest
    road node inside Gps.SnapRadius, so being 50 units out changes nothing.
    Edit gps_poi.json to correct any of them.
]]
local LANDMARKS = {
    { name = 'Grove Street', x = 2495, y = -1687, category = 'landmark',
      aliases = { 'grove', 'cj house', 'johnson house' } },
    { name = 'Ganton Gym', x = 2229, y = -1721, category = 'landmark',
      aliases = { 'gym', 'ls gym' } },
    { name = 'Los Santos Stadium', x = 2770, y = -1620, category = 'landmark',
      aliases = { 'stadium', 'ls stadium' } },
    { name = 'Verdant Bluffs', x = 1241, y = -2061, category = 'zone' },
    { name = 'Los Santos Pier', x = 380, y = -2080, category = 'landmark',
      aliases = { 'pier', 'santa maria pier' } },
    { name = 'Mount Chiliad Summit', x = -2333, y = -1650, category = 'landmark',
      aliases = { 'chiliad summit', 'summit' } },
    { name = 'Verdant Meadows Airstrip', x = 400, y = 2500, category = 'landmark',
      aliases = { 'verdant meadows', 'airstrip', 'abandoned airstrip' } },
    { name = 'Bayside Marina', x = -2250, y = 2350, category = 'landmark',
      aliases = { 'bayside marina' } },
    { name = 'Easter Basin Naval Station', x = -1650, y = 200, category = 'landmark',
      aliases = { 'naval station', 'easter basin' } },
    { name = 'San Fierro Garage', x = -1980, y = 290, category = 'landmark',
      aliases = { 'garage', 'sf garage' } },
    { name = 'Las Venturas Police Department', x = 2288, y = 2432, category = 'landmark',
      aliases = { 'lvpd', 'lv police' } },
    { name = 'San Fierro Police Department', x = -1605, y = 720, category = 'landmark',
      aliases = { 'sfpd', 'sf police' } }
}

-- ---------------------------------------------------------------------------
-- Folding
-- ---------------------------------------------------------------------------

-- UTF-8 two-byte sequences, Latin-1 Supplement and Latin Extended-A. Covers
-- the letters that actually appear in place names across Europe; anything not
-- listed falls through to the single-byte table below and then to a space.
local UTF8_FOLD = {
    ['\195\128']='a',['\195\129']='a',['\195\130']='a',['\195\131']='a',['\195\132']='a',['\195\133']='a',
    ['\195\135']='c',['\195\136']='e',['\195\137']='e',['\195\138']='e',['\195\139']='e',
    ['\195\140']='i',['\195\141']='i',['\195\142']='i',['\195\143']='i',['\195\145']='n',
    ['\195\146']='o',['\195\147']='o',['\195\148']='o',['\195\149']='o',['\195\150']='o',['\195\152']='o',
    ['\195\153']='u',['\195\154']='u',['\195\155']='u',['\195\156']='u',['\195\157']='y',
    ['\195\160']='a',['\195\161']='a',['\195\162']='a',['\195\163']='a',['\195\164']='a',['\195\165']='a',
    ['\195\167']='c',['\195\168']='e',['\195\169']='e',['\195\170']='e',['\195\171']='e',
    ['\195\172']='i',['\195\173']='i',['\195\174']='i',['\195\175']='i',['\195\177']='n',
    ['\195\178']='o',['\195\179']='o',['\195\180']='o',['\195\181']='o',['\195\182']='o',['\195\184']='o',
    ['\195\185']='u',['\195\186']='u',['\195\187']='u',['\195\188']='u',['\195\189']='y',
    -- Latin Extended-A: the central/south-slavic set the spec calls out
    ['\196\134']='c',['\196\135']='c',   -- C-acute
    ['\196\140']='c',['\196\141']='c',   -- C-caron
    ['\196\144']='d',['\196\145']='d',   -- D-stroke
    ['\197\160']='s',['\197\161']='s',   -- S-caron
    ['\197\189']='z',['\197\190']='z',   -- Z-caron
    ['\196\140']='c',['\196\142']='d',['\196\143']='d',
    ['\196\154']='e',['\196\155']='e',['\197\135']='n',['\197\136']='n',
    ['\197\152']='r',['\197\153']='r',['\197\164']='t',['\197\165']='t',
    ['\197\174']='u',['\197\175']='u',['\196\132']='a',['\196\133']='a',
    ['\196\152']='e',['\196\153']='e',['\197\129']='l',['\197\130']='l',
    ['\197\131']='n',['\197\132']='n',['\197\154']='s',['\197\155']='s',
    ['\197\185']='z',['\197\186']='z',['\197\187']='z',['\197\188']='z'
}

-- Single-byte fallback, for strings that came out of the game in a Windows
-- codepage rather than UTF-8. Windows-1252 and 1250 disagree above 0x7F, so
-- this maps the bytes the two share plus the 1250 slavic letters.
local BYTE_FOLD = {}
do
    local function put(list, to)
        for _, b in ipairs(list) do BYTE_FOLD[b] = to end
    end
    put({192,193,194,195,196,197,224,225,226,227,228,229,133,165,185}, 'a')
    put({199,231,200,232,140,156}, 'c')
    put({208,240,207,239}, 'd')
    put({200,201,202,203,232,233,234,235,204,236}, 'e')
    put({204,205,206,207,236,237,238,239}, 'i')
    put({209,241,210,242}, 'n')
    put({210,211,212,213,214,216,242,243,244,245,246,248}, 'o')
    put({217,218,219,220,249,250,251,252}, 'u')
    put({221,253,255}, 'y')
    put({138,154,166,182}, 's')
    put({142,158,143,159,175,191}, 'z')
end

--[[
    Fold a string to its comparison form: lowercase ASCII letters and digits,
    single-spaced, no punctuation, no diacritics.
]]
function M.fold(s)
    if type(s) ~= 'string' then return '' end
    -- UTF-8 sequences first: they are two bytes and must not be split.
    s = s:gsub('[\194-\244][\128-\191]*', function(seq)
        return UTF8_FOLD[seq] or ' '
    end)
    local out = {}
    for i = 1, #s do
        local b = s:byte(i)
        if b >= 65 and b <= 90 then
            out[#out + 1] = string.char(b + 32)
        elseif (b >= 97 and b <= 122) or (b >= 48 and b <= 57) then
            out[#out + 1] = string.char(b)
        elseif b > 127 and BYTE_FOLD[b] then
            out[#out + 1] = BYTE_FOLD[b]
        else
            out[#out + 1] = ' '
        end
    end
    return (table.concat(out):gsub('%s+', ' '):gsub('^ ', ''):gsub(' $', ''))
end

-- ---------------------------------------------------------------------------
-- Scoring
-- ---------------------------------------------------------------------------

-- Levenshtein with a rolling row. Both inputs are folded names, so a couple of
-- dozen characters at most.
local function levenshtein(a, b)
    local la, lb = #a, #b
    if la == 0 then return lb end
    if lb == 0 then return la end
    local prev, cur = {}, {}
    for j = 0, lb do prev[j] = j end
    for i = 1, la do
        cur[0] = i
        local ca = a:byte(i)
        for j = 1, lb do
            local cost = (ca == b:byte(j)) and 0 or 1
            local d = prev[j] + 1
            local e = cur[j - 1] + 1
            local f = prev[j - 1] + cost
            if e < d then d = e end
            if f < d then d = f end
            cur[j] = d
        end
        prev, cur = cur, prev
    end
    return prev[lb]
end

local function acronym(folded)
    local out = {}
    for word in folded:gmatch('%S+') do out[#out + 1] = word:sub(1, 1) end
    return table.concat(out)
end

--[[
    Similarity of a folded query against a folded candidate, 0..1.

    The bands are deliberately separated so a prefix always beats a substring,
    and a substring always beats a typo-corrected match. That is what makes
    "los" resolve to Los Santos rather than to Ocean Flats via edit distance.
]]
function M.score(q, cand)
    if q == '' or cand == '' then return 0 end
    if q == cand then return 1.0 end

    local lq, lc = #q, #cand
    if lc >= lq and cand:sub(1, lq) == q then
        return 0.90 + 0.09 * (lq / lc)
    end
    -- word-initial match anywhere ("venturas" -> "las venturas")
    if cand:find('%f[%w]' .. q:gsub('%W', '%%%0')) then
        return 0.80 + 0.09 * (lq / lc)
    end
    if cand:find(q, 1, true) then
        return 0.66 + 0.12 * (lq / lc)
    end
    local ac = acronym(cand)
    if ac == q then return 0.86 end
    if #ac > 1 and #q > 1 and ac:sub(1, #q) == q then return 0.74 end

    local d = levenshtein(q, cand)
    local sim = 1 - d / max(lq, lc)
    if sim >= 0.62 then return sim * 0.62 end
    return 0
end

-- ---------------------------------------------------------------------------
-- The list
-- ---------------------------------------------------------------------------

-- entries[i] = { name, key, x, y, category, aliases = {raw...}, folded = {...} }
local entries = {}
local byKey = {}

local function refold(e)
    local f = { M.fold(e.name) }
    if e.aliases then
        for _, a in ipairs(e.aliases) do
            local fa = M.fold(a)
            if fa ~= '' then f[#f + 1] = fa end
        end
    end
    if e.key then
        local fk = M.fold(e.key)
        if fk ~= '' then f[#f + 1] = fk end
    end
    e.folded = f
end

function M.clear()
    entries = {}
    byKey = {}
end

function M.add(e)
    if not e or not e.name or not e.x or not e.y then return nil end
    refold(e)
    entries[#entries + 1] = e
    if e.key then byKey[e.key] = e end
    return e
end

function M.count() return #entries end
function M.all() return entries end
function M.byKey(k) return byKey[k] end

--[[
    Seed from the built-ins. Display names start as the GXT key; call
    M.applyZoneNames once the game can resolve them.
]]
function M.seedBuiltins()
    M.clear()
    for i = 1, #ZONES, 3 do
        local key, x, y = ZONES[i], ZONES[i + 1], ZONES[i + 2]
        M.add({
            name = key,
            key = key,
            x = x, y = y,
            category = 'zone',
            aliases = ZONE_ALIASES[key],
            resolved = false
        })
    end
    for _, l in ipairs(LANDMARKS) do
        M.add({
            name = l.name, x = l.x, y = l.y,
            category = l.category or 'landmark',
            aliases = l.aliases,
            resolved = true
        })
    end
    return #entries
end

--[[
    Ask the game for the display name of every zone key and adopt it, keeping
    the key as an alias. `nameFn(x, y)` must return a string or nil - init
    passes a wrapper around getSubZoneName / getZoneName.

    Returns how many names it managed to resolve.
]]
function M.applyZoneNames(nameFn)
    local n = 0
    for _, e in ipairs(entries) do
        if e.key and not e.resolved then
            local ok, name = pcall(nameFn, e.x, e.y)
            if ok and type(name) == 'string' and #name > 0 and name ~= 'SAN ANDREAS' then
                e.name = name
                e.resolved = true
                n = n + 1
                refold(e)
            end
        end
    end
    return n
end

--[[
    resolve(query, opts) -> best, matches

    `best` is the single entry to use when the match is decisive, else nil.
    `matches` is the ranked shortlist (always returned, so the caller can show
    a disambiguation list). opts = { threshold, margin, maxResults }.
]]
function M.resolve(query, opts)
    opts = opts or {}
    local threshold = opts.threshold or 0.42
    local margin = opts.margin or 0.12
    local maxResults = opts.maxResults or 6

    local q = M.fold(query)
    if q == '' then return nil, {} end

    local scored = {}
    for _, e in ipairs(entries) do
        local best = 0
        for _, f in ipairs(e.folded) do
            local s = M.score(q, f)
            if s > best then best = s end
        end
        if best >= threshold then
            scored[#scored + 1] = { entry = e, score = best }
        end
    end

    table.sort(scored, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.entry.name < b.entry.name
    end)

    local out = {}
    for i = 1, min(#scored, maxResults) do out[i] = scored[i] end
    if #out == 0 then return nil, out end
    if #out == 1 then return out[1].entry, out end
    if out[1].score - out[2].score >= margin then return out[1].entry, out end
    -- An exact fold match is decisive even against an equal-scoring neighbour.
    if out[1].score >= 0.999 and out[2].score < 0.999 then return out[1].entry, out end
    return nil, out
end

-- ---------------------------------------------------------------------------
-- Persistence
-- ---------------------------------------------------------------------------

function M.save(path)
    local data = { version = 1, entries = {} }
    for _, e in ipairs(entries) do
        data.entries[#data.entries + 1] = {
            name = e.name,
            key = e.key,
            x = e.x, y = e.y,
            category = e.category,
            aliases = e.aliases,
            resolved = e.resolved and true or false
        }
    end
    local ok, json = pcall(encodeJson, data)
    if not ok or not json then return false, 'encodeJson failed' end
    local f, err = io.open(path, 'w')
    if not f then return false, err or ('cannot write ' .. path) end
    f:write(json)
    f:close()
    return true
end

function M.load(path)
    local f = io.open(path, 'r')
    if not f then return false, 'no poi file' end
    local text = f:read('*a')
    f:close()
    if not text or #text == 0 then return false, 'empty poi file' end
    local ok, data = pcall(decodeJson, text)
    if not ok or type(data) ~= 'table' or type(data.entries) ~= 'table' then
        return false, 'poi file is not valid json'
    end
    M.clear()
    for _, e in ipairs(data.entries) do
        if type(e) == 'table' and e.name and e.x and e.y then
            M.add({
                name = e.name, key = e.key,
                x = tonumber(e.x), y = tonumber(e.y),
                category = e.category or 'zone',
                aliases = type(e.aliases) == 'table' and e.aliases or nil,
                resolved = e.resolved and true or false
            })
        end
    end
    return #entries > 0, #entries
end

return M
