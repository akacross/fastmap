# fastmap

A full-screen world map, a mini map that replaces the game radar, and a
path-node GPS router. A MoonLoader script for GTA San Andreas / SA-MP.

Extracted from [autobind](https://github.com/akacross/autobind); it runs
standalone and requires nothing from it.

![The full-screen map, with a GPS route from the player to a destination](media/map.png)

## Install

Drop the archive's contents into your `moonloader` folder, keeping the tree:

```
moonloader/
  fastmap.lua
  lib/fastmap/...     this mod
  lib/akacross/...    shared runtime
  lib/...             mimgui, samp.events, vkeys, lanes
  resource/fonts/...
```

The 39 MB of map atlases are **not** in the archive - the mod downloads them
into `resource/fastmap/` on first run. Until they arrive the map draws its
vector layers (turfs, route, compass) over an empty background.

Sharper **detail tiles** for close zoom are optional: Interface tab > Detail
tiles downloads each pack (drawn map 512 px, satellite 512 px and 1024 px;
24 to 96 MB) only when you press Download, checks it, and gives each its own
switch.

Needs MoonLoader 026, or 027+ with an external `memory.lua`.

## Commands

Two commands, each dispatching on its first word. `help` on either prints the
verb list, generated from the same table that dispatches.

| Command | Verbs |
|---|---|
| `/fastmap` (`/fm`) | `settings`, `open`, `close`, `mini`, `hd`, `help` |
| `/gps` (`/route`) | `clear`, `3d`, `on`, `off`, `rebuild`, `diag`, `help` - anything else is a **destination** |

Destinations: a place name (fuzzy; an ambiguous name lists the ranked matches),
`x y` coordinates, `#playerid` or `#name`, `waypoint` (the default with no
argument), or `last`.

## Keybinds

Rebindable in the settings window. Click the chord button, then press the keys -
modifiers accumulate, the first non-modifier ends the chord, ESC cancels.

| Bind | Default | Does |
|---|---|---|
| FastMap | `M` | Opens the full map (hold or toggle - configurable) |
| Route To Waypoint | `ALT + N` | Routes to the map waypoint in one press |
| Clear Route | `ALT + J` | Drops the active route |

## Settings

`/fastmap` opens the window: **Full Map**, **Mini Map**, **GPS**, **Keybinds**
and **Interface** tabs.

![The settings window on the Routing tab](media/settings.png)

The two maps share no settings - icon scale, edge icons, border, padding, zoom,
colour and the per-marker sizes all exist twice, once per map, because a marker
readable on a 350px mini map is a blob on the full map. The one genuinely shared
thing is the map image itself, so the HD toggle lives in Interface.

## Docs

- [docs/FASTMAP.md](docs/FASTMAP.md) - commands, keybinds, config files, module map
- [docs/GPS.md](docs/GPS.md) - the router: path-node format, cost model, lane
  offsetting, the cache, and the measured performance
- [docs/RADAR_MEMORY.md](docs/RADAR_MEMORY.md) - the radar/checkpoint memory
  reads. Authoritative; read it before touching any blip or `ffi.cdef` code
- [docs/SHARED_RUNTIME.md](docs/SHARED_RUNTIME.md) - the `akacross.*` shared layer
- [docs/EXTRACTION.md](docs/EXTRACTION.md) - why this was split out of autobind

## Running alongside autobind

Coexistence is `akacross.claims`, not a flag: this declares
`supersedes = {'autobind'}` and claims `map.render`, `gps.route` and
`keybind.map`. Unloading it hands them straight back.

## Known gaps

- No update check - the version is static, so a new release is a manual install.

## Self-heal

A missing `lib/` file is repaired, not fatal. Before anything is required the
entry checks every file it ships, refetches whatever is absent from this repo,
validates it (non-empty, not a 404 page, parses as Lua) and reloads. Third-party
libraries are excluded - not ours to serve. A repair that fixes nothing does not
loop: the attempt is recorded and the mod reports and stays down instead.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).

Copyright (C) 2026 akacross
