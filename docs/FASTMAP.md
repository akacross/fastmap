# fastmap

A full-screen world map, a mini map that replaces the game radar, and a
path-node GPS router. A MoonLoader script for GTA San Andreas / SA-MP.

Extracted from `autobind`; it runs standalone and needs nothing from it. See
[EXTRACTION.md](EXTRACTION.md) for why the split happened and what it cost.

## Install

Unpack into your `moonloader` folder, keeping the tree:

```
moonloader/
  fastmap.lua
  lib/fastmap/...        this mod
  lib/akacross/...       shared runtime (see SHARED_RUNTIME.md)
  lib/...                mimgui, samp.events, vkeys, lanes, ...
  resource/fonts/...
```

**The map atlases are not in the archive.** They are 39 MB of DXT-compressed
tiles and the mod downloads them into `resource/fastmap/` on first run, through
`akacross.deps`' installer - the same validated path autobind uses, with the
404-page guard and the Wine-safe staged install. Until they arrive the map draws
its vector layers (turfs, route, compass) over an empty background.

An install upgrading from a build where autobind owned the atlases keeps working:
each asset resolves against `resource/fastmap/` first, then `resource/autobind/`.

## Commands

Two commands, each dispatching on its first word. `help` on either prints the
verb list, generated from the same table that dispatches, so the two cannot
drift.

| Command | Verbs |
|---|---|
| `/fastmap` (`/fm`) | `settings`, `open`, `close`, `mini`, `hd`, `help`. Bare `/fastmap` opens the settings window |
| `/gps` (`/route`) | `clear`, `3d`, `on`, `off`, `rebuild`, `diag`, `help`. Anything else is a **destination** |

Destinations: a place name (fuzzy, ambiguous names list the ranked matches),
`x y` coordinates, `#playerid` or `#name`, `waypoint` (the default with no
argument), or `last`.

`/gps off` saves immediately - with the router disabled at startup the graph is
never loaded at all, which is what makes it useful for ruling the subsystem in
or out when isolating a crash.

## Keybinds

Rebindable in the settings window's Keybinds tab: click the chord button, then
press the keys. Modifiers accumulate and the first non-modifier ends the chord;
ESC cancels.

| Bind | Default | Does |
|---|---|---|
| `FastMap` | `M` | Opens the full map. Hold or toggle - see Map key mode in the same tab |
| `GpsWaypoint` | `ALT + N` | Routes to the map waypoint in one press |
| `GpsClear` | `ALT + J` | Drops the active route |

`ALT + N` and not `ALT + M`: `keycheck` tests that the listed keys are down, not
that nothing else is, so an `ALT + M` bind would fire the bare-`M` map bind too
and open the map every time you asked for a route.

## Settings window

`/fastmap`, or the map key's settings verb. Five tabs:

- **Full Map** - enable, auto waypoint, edge icons, icon scale, start zoom, edge
  gap, border thickness, icon padding, border colour, marker sizes
- **Mini Map** - the same set plus size and its own scale; the mini map replaces
  the game radar and runs independently of the full map
- **GPS** - router enable, the A* cost weights, search limits, lane offsetting,
  route simplification, recalculation, and what to draw
- **Keybinds** - the three binds above, plus the map key's hold-vs-toggle mode
- **Interface** - UI scale (pending, behind Apply/Revert), mini map scale, the
  resulting factors, and the HD map texture toggle

**The two maps share no settings.** Icon scale, edge icons, border thickness,
icon padding, start zoom, border colour and the per-marker sizes all exist twice,
once per map, because a marker readable on a 350px mini map is a blob on the full
map. The only genuinely shared thing is the map image itself - one texture backs
both - which is why the HD toggle lives in Interface rather than in either map's
tab.

## Config

`config/fastmap/`:

| File | Holds |
|---|---|
| `fastmap.json` | Both maps' settings: enable, HD, fixed north, waypoint behaviour, per-map icon scale / edge icons / border / padding / zoom / marker sizes |
| `gps.json` | Router: enable, cost weights, search limits, lane offsets, draw options, and the last destination for `/gps last` |
| `gps_poi.json` | Place-name database, merged on first run |
| `gps_graph.bin` | Road-graph cache (~1.7 MB). Delete it or run `/gps rebuild` to reparse `NODES*.DAT` |
| `keybinds.json` | The three binds |
| `windows.json` | Window positions and open/closed state |
| `settings.json` | UI scale |

On first run the mod **copies** `fastmap.json`, `gps.json`, `gps_poi.json` and
`gps_graph.bin` out of `config/autobind/` if they are there. Copy, not move: a
user who removes this mod should still find their old settings. Copying the
graph cache also means the first launch is instant instead of a ~30 s cold build.

Keybinds and window positions are **not** migrated per key - those start from
this mod's defaults.

## Running alongside autobind

Coexistence is `akacross.claims`, not a flag. This mod declares
`supersedes = {'autobind'}` and claims `map.render`, `gps.route` and
`keybind.map`; autobind claims nothing any more, so this resolves to owned
whenever fastmap is loaded, and unloading it hands everything back with no
setting to remember to flip.

## Module map

| File | Lines | Does |
|---|---:|---|
| `fastmap.lua` | ~1,530 | Entry: deps, config, window descriptors, keybinds, commands, asset install, the main loop |
| `lib/fastmap/fastmap.lua` | ~1,860 | Map math and every render pass; the `CRadar::DrawBlips` sprite/priority port; aircraft chrome |
| `lib/fastmap/gps/` | ~4,600 | The router - see [GPS.md](GPS.md) |
| `lib/fastmap/settings.lua` | ~530 | The Full Map / Mini Map / GPS tabs |
| `lib/fastmap/textures.lua` | ~170 | Async atlas loader (lanes worker reads bytes, main thread creates the texture) |
| `lib/fastmap/capture.lua` | ~45 | The gangzone pool reader, for the turf overlay |

Memory offsets live in one marked place. [RADAR_MEMORY.md](RADAR_MEMORY.md) is
authoritative for the radar/checkpoint reads and [GPS.md](GPS.md) for the path
nodes - read those before touching any blip, checkpoint or `ffi.cdef` code.

## Known gaps

- **No update check.** The version is static; there is no `update.json` channel,
  so a new release has to be installed by hand.

## Self-heal

A missing `lib/` file is repaired rather than fatal. Before anything is
`require`d, the entry checks every file it ships against `OWN_FILES`, fetches
whatever is absent or empty from
`https://gitlab.com/akacross/fastmap/-/raw/main/lib/`, validates it (non-empty,
not a 404 page, parses as Lua) and reloads the script.

That covers the common install mistake: dropping in `fastmap.lua` without
`lib/akacross/`, which leaves every shared module missing. `akacross.config` and
`akacross.window` are the tell - autobind does not ship those, so an install
that has `colors`/`functions`/`cursor`/`imgui_funcs` but not those two got its
`lib/akacross` from autobind and never received this mod's.

Third-party libraries (mimgui, samp.events, lanes, vkeys) are deliberately
**not** covered: they are not ours to serve from this repo, and a missing one is
a broken install rather than a missing update.

A repair that does not fix anything will not loop. The attempted file list is
written to `config/fastmap/.selfheal`; if the same files are still missing on
the next pass the mod reports them and stays down, clearing the marker so a
later launch may try again once the network is back.
- **The GPS HUD was removed.** `Gps.Hud*` config keys have no reader.
