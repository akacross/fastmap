# Versioned mimgui

`require('mimgui')` is the unmodified THE-FYP **v1.7.1** release, built on Dear
ImGui **1.72**. Its six runtime files are restored byte for byte.

Akacross scripts use `require('akacross.mimgui')`. The default is the preserved
modified **1.72** build (wrapper `_VERSION = '1.7.2'`), including `DeferPresent`,
`RenderForeign`, and the DX9 context handling. Change `version` in
[`settings.lua`](settings.lua) to `1.92.8` to select the newer build, then restart
the game so every script, including the shared overlay host, uses that choice.
Existing `config/mimgui` settings were copied to the private 1.72 configuration
directory during this migration; the original settings remain available to stock
mimgui.

For a single script, select a version **before loading any UI modules**:

```lua
local imgui = require('akacross.mimgui.loader').load('1.92.8')
-- Later require('akacross.mimgui') calls return this same instance.
```

The packages are also available directly as `akacross.mimgui.v1_72` and
`akacross.mimgui.v1_92_8` for standalone scripts. Use the selector when importing
the shared akacross UI modules. `_IMGUI_VERSION` reports the Dear ImGui version;
`_VERSION` reports the wrapper version.

| Package | DLL | Configuration directory |
| --- | --- | --- |
| `mimgui` | `lib/mimgui/cimguidx9.dll` | `config/mimgui` |
| `akacross.mimgui.v1_72` | `v1_72/cimguidx9_v1_72.dll` | `config/akacross.mimgui.v1_72` |
| `akacross.mimgui.v1_92_8` | `v1_92_8/cimguidx9_v1_92_8.dll` | `config/akacross.mimgui.v1_92_8` |

Each version has separate Lua module names, DLL names, and ImGui configuration
files. Different MoonLoader scripts have separate Lua states and can select
different versions. Within one Lua state, LuaJIT's FFI types and metatypes are
shared: load only one ImGui binding and reload the script to switch. The guard
rejects mixed loads before registering conflicting types. Stock mimgui remains
available to other scripts that do not load an akacross build.

The selector's `compat72` layer also fixes the draw-list stroke contracts:
`AddRect(..., rounding, corners, thickness)`,
`AddPolyline(..., closed, thickness)`, and `PathStroke(color, closed, thickness)`
retain their 1.72 argument order on both builds. This bypasses the newer
bundle's ambiguous numeric argument guessing, which could round one corner,
drop the minimap border, or pass invalid stroke flags to native ImGui. Corner
enums from either build and legacy numeric masks are accepted. New-ABI callers
can use the raw `imgui.lib.ImDrawList_*` entry points explicitly.
`AddImage` and `AddImageQuad` also adapt legacy texture handles without probing
`handle[0]` in `pcall` on every draw. The new ABI receives a by-value scratch
reference; dynamic atlas references keep their live `_TexData` pointer.

The 1.92.8 package includes xrlmdev's upstream legacy compatibility wrappers.
Its six upstream `_c` struct tags are renamed to their canonical names (such as
`struct ImVec2` and `struct ImVec4`) so carbJsonConfig can load saved 1.72 values
and write compatible type labels. This changes LuaJIT type names only; native
layouts and DLL entry points are unchanged.
Application settings keep their existing `config/<mod>` paths across both
versions. `carbJsonConfig` also accepts either vector-tag spelling and writes
canonical labels, including when loading an unmodified upstream binding.
An incomplete config load blocks saving that table, so skipped fields cannot
be overwritten with defaults. A successful reload or explicit config reset
allows saves again.
Both bundles now carry the deferred-rendering extensions `DeferPresent` and
`RenderForeign`, so cross-mod window compositing works on either. It is still
same-version only: `ImDrawData`'s layout is not stable across ImGui releases,
so the overlay host compares `_IMGUI_VERSION` and refuses a pointer from a
different build, and those producers render locally instead. Existing UI and
font behavior on 1.92.8 still needs in-game validation before making it the
default.

## Running 1.72-era code on 1.92.8

[`compat72.lua`](compat72.lua) bridges the names cimgui renamed, and the
loader applies it automatically when 1.92.8 is selected. Most of the
difference is naming rather than behaviour:

| 1.72 | 1.92.8 | Handled by |
| --- | --- | --- |
| `require('mimgui')` | `require('mimgui.new')` | the selector: `require('akacross.mimgui')` either way |
| `imgui.DrawCornerFlags` | `imgui.DrawFlags` | `ImGuiEnumRemap` in the bundle's `init.lua` |
| `imgui.PushFont(font)` | `PushFont(font, size)` | argument shim in the bundle's `imgui.lua` |
| `ImTextureID` | `ImTextureRef` | upstream keeps `ImTextureID` working |
| `imgui.GetGlyphRangesCyrillic()` | same | restored when the bundle is built |
| `BeginChild(id, size, bool, flags)` | third argument is `ChildFlags` | upstream still accepts `true`/`false` |
| `PushIDStr`, `ComboStr`, `MenuItemBool`, … | `PushID_Str`, `Combo_Str`, `MenuItem_Bool`, … | `compat72.lua` |
| `GetWindowPos_nonUDT2`, … | `GetWindowPos`, … | `compat72.lua` |

The suffix change is cimgui's overload disambiguation: 1.72 glued it on,
1.92.8 separates it with an underscore. The `_nonUDT2` variants returned small
structs through an out-parameter; the newer binding returns them by value, so
the plain name already behaves the way the old `_nonUDT2` one did. Both are
therefore plain aliases.

Name aliases in `compat72.lua` never overwrite a name the bundle already
defines. Stroke and image adapters intentionally replace wrappers with
corrected argument handling. `mimgui_compat72_test.lua` checks that every
bridged name was really in 1.72, really exists in 1.92.8 under the mapped
name, and that **no** 1.72 name is left unbridged - a typo in either column
would otherwise only surface as a nil call in game.

The image adapters also remove per-call exception probes and temporary
texture references from `Image`/`ImageWithBg`, and preserve legacy image
tints. See [the skin performance investigation](../../../docs/MIMGUI_SKIN_PERFORMANCE.md)
for native measurements, migration notes and in-game profiling commands.

## carbJsonConfig

`require('carbJsonConfig')` stays the unmodified upstream library, the same way
stock `mimgui` does. akacross code requires
[`akacross.carbJsonConfig`](../carbJsonConfig.lua) instead.

The fork exists because of this dual build: cjc persists a cdata value's full
struct tag as the config's type label, and upstream 1.92.8 names its vector
tags `ImVec2_c` / `ImVec4_c`. Without normalising, a config written under one
build would not load under the other and would silently fall back to defaults.
The fork canonicalises those two tags on read and write, and additionally
refuses to save a table whose load reported problems, so a partial read cannot
overwrite good settings.

[`SOURCES.json`](SOURCES.json) records the source URLs, latest inspected commit,
original snapshot hashes, and installed bundle hashes. The newer version is
**1.92.8**, as named by [xrlmdev/mimgui](https://github.com/xrlmdev/mimgui), not
1.98.2. The native DLL and generated bindings come from the same release asset;
they must be updated together. The release manifest generator includes both
bundles and treats their native files as matched vendor dependencies.

Validation: all three DLLs loaded with 32-bit Windows LuaJIT under Wine. The
native smoke check verifies the reported version, ImGui structure sizes, context
creation, vector operations, ABGR conversion, and rejection of mixed versions.
Run `lib/akacross/test/mimgui_native_test.lua` with argument `stock`, `1.72`, or
`1.92.8` in separate Windows LuaJIT processes. It stubs the MoonLoader memory
patch and does not initialize DirectX or simulate in-game input.
