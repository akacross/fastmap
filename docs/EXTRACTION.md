# Extraction: FastMap/GPS and the driving overlays

> **A record, not a reference.** This describes an extraction that has since
> happened, so the counts are the "before" figures it was planned against and
> several paths it links to no longer exist - `lib/autobind/speedo.lua` moved to
> `lib/driving/`, `lib/autobind/fastmap.lua` became the `fastmap` mod. That is
> the point of the document. For the tree as it stands see
> [MODS.md](MODS.md).


Splitting three subsystems out of autobind into standalone mods. Seam analysis,
ordering, and progress. Companions: [MANIFEST.md](MANIFEST.md) for what autobind
owns, [SHARED_RUNTIME.md](SHARED_RUNTIME.md) for `akacross.deps` and the
coordination design.

## Targets

| Mod | Moves | Lines |
|---|---|---:|
| **fastmap** | `autobind/fastmap.lua` + `autobind/gps/*` (8 files) | 6586 |
| **driving** | `autobind/gearbox.lua` + `autobind/speedo.lua` | 1115 |

`gearbox` and `speedo` are **one mod, not two**. `speedo` top-requires
`gearbox` for its drivetrain telemetry ([speedo.lua:29](../lib/autobind/speedo.lua#L29))
and calls `gearboxM.getState()`, `gearLabel()`, `GEAR_REVERSE`, `KMH_PER_MPH`.
A speedo that needs gearbox loaded is not a standalone mod; per the split plan's
own rule, that makes it either one mod or a shared library, and one mod is right
here - they are the same feature seen twice.

## Seam measurements

Globals each subsystem reads from the entry script at call time. These are the
cut points; every one is state autobind owns today.

| Subsystem | Reads |
|---|---|
| `fastmap` | `FastMap` (25), `menu` (8), `colors` (5), `imgui_funcs`, `placeWaypoint`, `displayRadar` |
| `gps/*` | `Gps` (100), `FastMap` (11), `Paths` (9), `Windows` (5), `menu` (2), `displayRadar` (2), `debugMessage` (2) |
| `gearbox` | `Gearbox` (25) - and nothing else; its `FastMap`/`autobind` hits are comments |
| `speedo` | `Speedo` (45), `menu` (2), `scaleM` (2) |

**The driving pair is a far cleaner seam than FastMap.** `gearbox` is a true
leaf - ffi, memory, game.keys - reading exactly one config table. `speedo` adds
one more table plus the window registry. FastMap/GPS reads seven distinct pieces
of entry state across 150+ sites, and `fastmap` <-> `gps.render_map` require each
other lazily to break a cycle.

## What a standalone mod needs that autobind currently provides

This is the actual blocker, and it applies to both targets. None of it lives in
the files being moved.

| Need | Today | Disposition |
|---|---|---|
| UI scaling | `autobind/ui/scale.lua` | **promoted** -> `akacross.scale` |
| Window drag | `akacross.imgui_funcs` | already shared |
| Cursor/input/lock | `akacross.cursor` | already shared |
| Dependency load/heal | inline in autobind | `akacross.deps` tiers 0+1 |
| Config load/save | `autobind/core.lua` (~100 of 488 lines) | needs promoting |
| Window/menu registry | `akacross.window` | **promoted, and autobind now consumes it** (SPLIT_RP.md A1) |
| Keybind registration | `autobind/keybinds.lua` | entangled with autobind's settings UI |
| Settings UI widgets | `autobind/ui/{style,widgets}.lua` | entangled |

So the order is forced: **promote shared infrastructure, then extract.** Moving
6,586 lines of FastMap first would produce a mod with no config system, no window
registry and no keybinds - unrunnable, and therefore unverifiable, which breaks
the rule that the old implementation is never deleted until the new one is
verified running.

## Order

1. **`akacross.scale`** - DONE. Implementation moved out of
   `autobind/ui/scale.lua`, which is now a re-export so autobind's ~290
   `scaleM.*` call sites are untouched. Added to autobind's dependency manifest
   as **required**: the shim dies without it. 23 assertions, including that both
   require paths return one shared instance.
2. **`akacross.config`** - DONE. Per-mod namespaced config sets over
   `carbJsonConfig`. `config.open('driving')` gives `config/driving/`, then
   `register(name, table)` once per config and load/save/reset are derived from
   the registry.

   This replaces four hand-maintained parallel lists in `autobind/core.lua` -
   `loadAllConfigs`, `saveAllConfigs`, `resetAllConfigs` and `clearConfigs`, each
   naming the same 18 configs. Adding a config today means editing four places
   and forgetting one is silent; the entry's own b49 note records exactly that
   failure, where `gearbox.json` and `speedo.json` "would silently never
   persist" on an install one core version behind.

   cjc still owns the file format, because it is what handles the cdata the
   config tables are actually made of (`new.bool`, `new.float[1]`) and it
   supplies the `__call` metamethod behind `Gearbox()` / `Gearbox("reset")`.
   33 assertions against the real cjc on real files, covering cdata round-trip,
   reset-to-captured-defaults, the clear hook, and a corrupt config not taking
   the rest of the set down.

   **Ordering constraint:** `register()` must see the table holding its
   defaults. cjc snapshots them on first load to implement reset, so a table
   mutated before `load()` bakes the mutation in as its default permanently.
3. **`akacross.window`** - DONE. The window registry: descriptors, sizers,
   on-screen clamping, dragging, the render loop and cursor registration.

   Replaces five separate pieces of `autobind.lua`: the `menu` descriptor
   table, `buildWindowSizes`, `clampWindowPositions`, the `cursorM.register`
   loop, and the ~95-line render loop.

   **One deliberate behaviour change, and it removes a bug class.** The
   original pushes ImGui style in a name-keyed chain
   (`if name == "VehicleStorage" then ... elseif name == "Wanted"`) and pops
   with hand-counted literals - `PopStyleVar(5)`, and
   `PopStyleVar(4) -- base WindowPadding + BorderSize/Rounding/WindowPadding`
   at [autobind.lua:4090](../autobind.lua#L4090). Every edit to a push must be
   mirrored in a count elsewhere in the file, and a mismatch silently corrupts
   the ImGui stack for every window drawn *after* it. Here a window's `style`
   hook receives a pusher that counts what it pushed and the module pops
   exactly that, so the counts cannot drift because nobody writes them. Style
   also stops being a chain keyed on window name and becomes data owned by the
   window.

   The unwind is unconditional: a draw that throws still gets its `End()` and
   its pops, since ImGui state is global to the frame and leaking it would
   corrupt everything drawn afterwards. 50 assertions, including push/pop
   balance across colors, vars and fonts, a throwing draw, a collapsed
   `Begin`, pivot-aware clamping, and that the cursor predicate tracks the
   render predicate exactly.
4. **`akacross.claims`** - DONE. Deterministic ownership of a contested
   resource across separate Lua states.

   Ownership is derived, never negotiated: each participant publishes what it
   claims to `config/akacross/claims.json`, and every state computes the same
   total order from the same inputs - drop anything a live claimant supersedes,
   then highest priority, then name ascending. No handshake, so nothing can
   deadlock waiting for a reply.

   Liveness comes from `script.find`, which is synchronous and always current,
   so a crashed script's registry entry stops counting the moment the script
   stops existing. There is no lease, heartbeat or timeout, because the failure
   those exist to handle cannot arise.

   The extraction case it exists for:

       -- driving
       claims.setup{script = 'driving', supersedes = {'autobind'}}
       claims.claim('gearbox.control')
       -- autobind
       claims.setup{script = 'autobind'}
       claims.claim('gearbox.control')
       if claims.owns('gearbox.control') then gearbox.tick() end

   autobind's copy goes quiet with no code deleted and no flag to remember to
   flip back, and unloading `driving` hands ownership straight back.

   **Degradation is deliberately toward owning.** With no registry - read-only
   disk, missing JSON codec - every claim resolves to owned, because a mod that
   cannot coordinate must still work alone. Defaulting the other way would
   silently disable the only running copy.

   30 assertions across two simulated states sharing one registry file:
   supersede, stand-down, stale entry after unload, priority, name tie-break
   with both states agreeing, release/shutdown handing ownership back, and a
   corrupt registry.

   **Prerequisite for step 5:** autobind has to become claims-aware for the
   stand-down to work. A mod cannot silence a copy that is not asking. That
   edit to autobind lands with the driving extraction, not before.
4a. **`akacross.ui`** - DONE (2026-08-21, with vstorage/B5). The Font Awesome
   icon lookup, the nine overlay pivots, and the colour editor that bridges an
   ImVec4 config field to ImGui's `float[3]`/`[4]`.

   Promoted out of `wanted.ui`, where it was written to give that mod a seam of
   exactly zero against autobind (step 5 below made the same call for driving's
   settings module). Nothing in it was ever about wanted lists, and the moment
   `vstorage` needed the same three the choice was one copy here or two copies
   drifting apart. `lib/wanted/ui.lua` is a re-export, so that mod's ~30 call
   sites, its DEPENDENCIES entry and its self-heal manifest are untouched -
   the same shape `autobind/ui/scale.lua` took in step 1.

   **It exposed a gap in the export audit.** A shim's whole body is
   `return require('other')`, so `exports.lua` read it as a module exporting
   nothing and reported thirteen false failures for one correct refactor. It
   follows the redirect now, with a cycle guard.

5. **Extract driving** - IN PROGRESS. The mod runs; the settings UI does not
   exist yet.

   Done:
   - `lib/driving/gearbox.lua`, `lib/driving/speedo.lua`. Moved essentially
     untouched: they read `Gearbox`/`Speedo` as globals at call time, and the
     new entry owns those globals in its own state, so only the two `require`
     lines in speedo changed (`driving.gearbox`, `akacross.scale`).
   - `driving.lua` - deps (with the optional-deps fallback), config set,
     Speedometer window, keybinds, main loop, teardown.
   - Config migration: `config/autobind/{gearbox,speedo}.json` are **copied**
     to `config/driving/` on first run. Copy not move - autobind still reads
     its own until step 7, and a user who unloads this mod must find their
     settings intact. Idempotent because it only writes a file that is absent.
   - autobind is claims-aware: `claimsOwns()` gates `gearboxM.enforce()`
     ([features.lua:562](../lib/autobind/features.lua#L562)) and the
     Speedometer window condition. It returns **true** when claims is missing
     or throwing, so a missing module can never silently disable a feature.

   - `lib/driving/settings.lua` + a `Driving Settings` window, opened with
     `/driving`. Carries over autobind's Driving tab with the same controls,
     ranges and tooltips, so the knobs are where a user expects them.

     It deliberately does **not** depend on `autobind/ui/{style,widgets}`:
     those drag in the font atlas, the icon set and autobind's colour tables
     for what amounts to checkboxes, sliders and a colour picker. `editColor`
     is the one helper worth keeping and it is twenty lines, so it lives in
     the settings module. That means `ui/style` and `ui/widgets` do **not**
     need promoting for this extraction after all.

   **Chat commands deliberately NOT registered.** `/manual` and `/speedo` stay
   autobind's for now. `sampRegisterChatCommand` does not arbitrate - a second
   registration silently shadows the first, so whichever script loaded last
   would win and the user would have no way to tell which copy they were
   toggling. Only `/driving` is registered, which is ours alone. The other two
   come back in step 7, once autobind no longer registers them; until then the
   settings window and the ManualGearbox / Speedometer keybinds cover it.

   Note this asymmetry: keybinds arbitrate cleanly through claims because they
   are polled (each script checks ownership per tick), but chat commands
   register once at load and cannot. Claims solves the first and not the
   second.
6. **Extract fastmap** - BUILT, awaiting in-game verification. 7,940 lines
   across the entry, the map modules, the 8 gps modules, settings, the texture
   loader and a capture shim.

   The modules moved essentially untouched again: they read `FastMap`, `Gps`,
   `menu`, `customMapData`, `baseSize`, `imguiTextures` as globals at call
   time, and the entry owns those in its own state.

   Three things were specific to this one:

   - **The `menu` shape.** akacross.window calls a window's visibility flag
     `open`; fastmap.lua reads `menu.X.window`. Each descriptor carries BOTH
     names pointing at the same cdata bool rather than editing 6,586 lines.
   - **`capture`.** fastmap needs exactly one function out of
     `autobind.capture` (the gangzone pool pointer, for the turf overlay), so
     `fastmap.capture` carries that one function instead of the other 180
     lines of turf-capture feature.
   - **The atlases are split, not moved wholesale.** `resource/autobind/` held
     both the map set and the skins atlas, and autobind's skins/names menus
     still sample the latter. So the six map files (39 MB) went to
     `resource/fastmap/` and `sa_skins.*` (30 MB) stayed. autobind's `Files`,
     `Urls`, `imageSets` and `downloadImageFiles` were trimmed to skins only -
     without that it would have re-downloaded 39 MB of atlases it no longer
     draws on the next launch. fastmap keeps a dormant fallback to the old
     folder for installs upgrading from a build where autobind owned them.

   **The static global scan is the method that paid off here.** Disassembling
   every moved module, collecting each `GGET`, and diffing against what the
   entry defines found **21 unresolved globals** before a single launch -
   `customMapData`, `mapOuterMarginSizeInTiles`, `ignoreMapIcons`,
   `safeToCreateTextures`, `fastmapOceanOffsets`, `getVisiblePlayers`,
   `getTextureRect` and more. It also caught a real bug: `imgui` is a local in
   the entry, so a bare `imgui = ...` assigned the local and left the global
   nil - which fastmap.lua reads in 192 places. The driving split cost two
   launches to a missing `fontData`; this cost none.

       for f in <moved modules>; do luajit -bl "$f" | grep GGET; done
       # diff against GSET in the entry + Lua builtins + MoonLoader natives

   **The bug that shipped, and why it was invisible.** On the first build the
   map drew turfs and the compass over an empty background. `safeToCreateTextures`
   is the gate `pumpTextureLoader` checks before reading an atlas, and the
   loader does not set it - `core.checkImageFiles` did, and that stayed with
   autobind. So every flag was false forever, the loader skipped every texture,
   and nothing errored: "not ready yet" and "never going to be ready" look
   identical to the pump. The vector layers kept drawing, which is exactly what
   made it look like a rendering problem rather than a loading one.

   `checkAssets()` now opens the gate for whatever is on disk and returns what
   is missing; `downloadAssets()` fetches the rest through `deps.newInstaller`,
   reusing the 404-page validator, the settle-and-retry around MoonLoader
   firing status 6 before the flush, and the Wine-safe staged install. DDS
   only: a rejected DDS leaves the PNG for the next launch rather than doubling
   a 39 MB download up front. 18 assertions, including that a 404 page leaves
   the gate shut rather than half-opening it.

   autobind is gated for side-by-side running: it claims `map.render`,
   `gps.route` and `keybind.map`, and stands down on the three window
   conditions, `displayRadar`, the `onD3DPresent` route layer, the gps tick
   loop and the three map/gps keybinds.
7. **Remove from autobind** - DONE for driving, after in-game verification.

   Deleted: `lib/autobind/gearbox.lua`, `lib/autobind/speedo.lua`, and every
   touchpoint across seven files - the `Gearbox`/`Speedo` config tables and
   their `Default*` copies, the five keybinds, the `Speedometer` window
   descriptor and its `buildWindowSizes` entry, the render-loop style branch,
   the six `editColor` colour buffers, the Gearbox feature loop, the five
   `keyFunctions`, the `/manual` and `/speedo` commands, the whole 116-line
   Driving settings tab, the `core` load/save/reset lines, the manifest
   entries and the version pins.

   **573 lines removed, 97 added.** autobind 4173 -> 4083; menus -120;
   keybinds -33; commands -31; features -18; core -6.

   `/manual` and `/speedo` moved to `driving` in the same change: they could
   only be claimed once autobind stopped registering them, since
   `sampRegisterChatCommand` does not arbitrate.

   **User config is deliberately left on disk.** `config/autobind/gearbox.json`
   and `speedo.json` are not deleted - `driving` copied them rather than moving
   them, and a user who removes that mod should still find their settings. It
   simply stops being read or written.

   The claims wiring stays in autobind even though it now claims nothing: the
   machinery is what the fastmap extraction will need, and leaving it in place
   means step 5 of that split is a one-line `claim()` rather than a re-import.

Steps 5 and 6 are deliberately in that order despite FastMap being the original
target. The driving pair is one sixth the size with a quarter of the coupling;
finding out that step 2-4's interfaces are wrong costs a day there and a week in
FastMap.

## Config migration

Already partly namespaced, which is the good news.

| Key | Today | Becomes |
|---|---|---|
| FastMap | `config/autobind/fastmap.json` | move |
| GPS | `config/autobind/gps.json`, `gps_graph.bin`, `gps_poi.json` | move |
| Gearbox | `config/autobind/gearbox.json` | move |
| Speedo | `config/autobind/speedo.json` | move |
| FastMap bind | key `FastMap` inside `config/autobind/keybinds.json` | **key-level surgery** |
| Driving binds | `GearUp`, `GearDown`, `Clutch`, `ManualGearbox`, `Speedometer` in the same file | **key-level surgery** |
| Window positions | `FastMap`, `Speedometer` inside `config/autobind/windows.json` `positions`/`colors`/`states` | **key-level surgery** |

Four whole-file moves; two files needing per-key extraction. Migration must be
idempotent and must back up the original, since it rewrites user data.

## Hazards

- **Double-draw.** Both autobind and an extracted mod hooking `onD3DPresent`
  will render the same overlay twice during side-by-side verification. The flag
  has to gate the render hook, not just the config value. This is what
  `akacross.claims` is for.
- **Duplicate keybinds.** `VK_M` (FastMap) and `VK_Z`/`VK_X`/`VK_LCONTROL`
  (gearbox) would fire in both scripts at once. Note the entry's own comment
  that the bare-M FastMap bind is already delicate.
- **`gearbox` mutates game state.** It parks an ffi buffer's address in the
  driven vehicle's handling pointer and `autobind.lua` restores it on terminate
  ([autobind.lua:2436](../autobind.lua#L2436)). Whoever owns gearbox owns that
  restore, and two owners writing that pointer is a crash, not a glitch.
- **Load order.** Neither mod may assume autobind loaded first.
- **Memory offsets** stay in one marked module; see
  [RADAR_MEMORY.md](RADAR_MEMORY.md) and [GPS.md](GPS.md).

## Status

- [x] 1. `akacross.scale`
- [x] 2. `akacross.config`
- [x] 3. `akacross.window`
- [x] 4. `akacross.claims`
- [x] 5. extract driving
- [x] 6. extract fastmap
- [x] 7. remove from autobind (driving + fastmap)
