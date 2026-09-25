# Radar parity - when the game draws its radar, and what FastMap does

The mini map replaces GTA:SA's radar, so it should appear, disappear and
behave under exactly the conditions the radar does. This is the list of those
conditions, each one traced to the function in
[gta-reversed](https://github.com/gta-reversed/gta-reversed) that implements
it, and what FastMap reads to reproduce it.

Every address below was read out of the gta-reversed source (the
`StaticRef<T>(0x...)` declarations, or a struct offset counted from the header
and cross-checked against an anchor). None comes from memory. Where an offset
had to be counted, the anchor is named.

The full map is not in this table. It stands in for the pause-menu map
(`FrontEndMenuManager.m_bDrawingMap`), which the game draws inside the menu
and never gates on any of this.

## How the game reaches the radar

```
Idle()                         app/app_game.cpp
  if !m_bMenuActive && fade != NAME_FADE_IN
    Render2dStuff()
      CHud::Draw()             Hud.cpp:317
        if !bScriptDontDisplayRadar && !TheCamera.m_bWideScreenOn
          if vital stats wanted && on foot -> DrawVitalStats() instead
          else CHud::DrawRadar()               Hud.cpp:1102 (0x58A330)
                 CRadar::DrawMap()             Radar.cpp:1608
                   m_radarRange, vec2DRadarOrigin
                   if outside && mode != BLIPS_ONLY -> DrawRadarMap()
                 [BLIPS_ONLY: DrawBlips() and return]
                 ring (plane), altimeter, radar disc
                 CRadar::DrawBlips()           Radar.cpp:1841
  DoFade()                     drawn over the HUD
```

## Visibility

| # | Condition (hides the radar unless noted) | gta-reversed | FastMap reads | Status |
|---|---|---|---|---|
| 1 | Pause menu active | `Idle`, app/app_game.cpp:316 - `FrontEndMenuManager.m_bMenuActive` | `0xBA67A4` (CMenuManager+0x5C; anchors below) | Done |
| 2 | Menu opens next frame | `CHud::Draw`, Hud.cpp:318 - `m_bActivateMenuNextFrame` | `0xBA677B` (+0x33) | Done |
| 3 | Screen fully faded (fade alpha 255 = `NAME_FADE_IN`) | `Idle` app_game.cpp:316, `CCamera::GetScreenFadeStatus` Camera.cpp:432 | `TheCamera.m_fFadeAlpha` `0xB6FC24` (+0xBFC) | Done |
| 4 | Partial fade dims the radar (`DoFade` runs after `Render2dStuff`) | app_game.cpp:376 | same float; mini map alpha = 1 - fade/255 | Done |
| 5 | Replay playback | `CHud::Draw` Hud.cpp:318 - `CReplay::Mode == MODE_PLAYBACK` | `0xA43088` (int8, 1) | Done |
| 6 | Taking a photo (camera weapon) | Hud.cpp:318 - `CWeapon::ms_bTakePhoto` | `0xC8A7C1` | Done |
| 7 | Cinematic camera frame | Hud.cpp:318 - `gbCineyCamProcessedOnFrame == CTimer::m_FrameCounter` | `0xB6EC40` vs `0xB7CB4C` | Done |
| 8 | Script/SA-MP hid the radar (opcode 0581 `DISPLAY_RADAR`, and SA-MP's own toggle) | Hud.cpp:346 - `CHud::bScriptDontDisplayRadar`; `DisplayRadar` Scripts/Commands/GameCommands.cpp:105 | `0xBAA3FB` | Done - see "Hiding the game radar" |
| 9 | Widescreen / cutscene borders | Hud.cpp:346 - `TheCamera.m_bWideScreenOn` | `0xB6F065` (+0x3D) | Done |
| 10 | Vital stats replace the radar (on foot, action key held) | Hud.cpp:349 - `CPad::GetDisplayVitalStats`, sets `CHud::bDrawingVitalStats` | `0xBAB1DE`, which the game keeps writing because CHud::Draw still runs | Done |
| 11 | Walking through an interior door (fade states 1 and 2) | `CHud::DrawRadar` Hud.cpp:1103 - `CEntryExitManager::ms_exitEnterState` | `0x96A7CC` (int32) | Done |
| 12 | Radar mode Off (Display settings) | Hud.cpp:1105 - `m_nRadarMode == RADAR_MODE_OFF` | `0xBA676C` (int32, +0x24) | Done |
| 13 | Radar flashing (script "flash HUD item") - hidden on frames where `(frame & 8) == 0` | Hud.cpp:1106 - `m_ItemToFlash == ITEM_RADAR` (8), `EachFrames(8)` Timer.h:119 | `0xBAB1DC` (int16), `0xB7CB4C` | Done |
| - | HUD display toggle (`m_bHudOn`, Display > HUD) | Hud.cpp:336 gates only DrawPlayerInfo/DrawWanted | nothing | Matches: the radar ignores it |
| - | Script HUD toggle (opcode 0826, `CTheScripts::bDisplayHud`) | Hud.cpp:336, same | nothing | Matches: the radar ignores it |
| - | Player wasted / busted | no radar condition of its own; the radar stays up until the respawn fade (#3/#4) | fade | Done via #3/#4 |

CMenuManager anchors: `FrontEndMenuManager` is `0xBA6748` (MenuManager.cpp:21).
The header has no `VALIDATE_OFFSET`s, so the offsets were counted from
MenuManager.h and checked against samp.dll: `m_bHudOn` at +0x21 = `0xBA6769`
is the byte SA-MP's radar toggle writes next to `bScriptDontDisplayRadar`
(disassembled, see below), and `m_nRadarMode` at +0x24 = `0xBA676C` follows
from the same count, as does `m_bMenuActive` at +0x5C = `0xBA67A4`.
CCamera: +0x3D is counted over 38 consecutive bools after `CPlaceable` (`VALIDATE_SIZE(CPlaceable, 0x18)`); +0xBFC is the float
after the header's own `field_BF8`, and counting on from there lands the next
named anchors, `field_C9C` and `field_D58`, exactly.

## How the radar is drawn

| # | Behaviour | gta-reversed | FastMap | Status |
|---|---|---|---|---|
| 14 | Blips-only mode: no map, no gang zones, no disc, no ring or altimeter; blips, player arrow and north still drawn | `CHud::DrawRadar` Hud.cpp:1116, `CRadar::DrawMap` Radar.cpp:1610 | `m_nRadarMode == 1`: tiles, turfs, frame and flight chrome skipped | Done |
| 15 | Interiors: no map section and no gang overlay (both live in DrawRadarMap) | `DrawMap` Radar.cpp:1610 - `!CGame::currArea && ped->GetAreaCode() == 0` | `getActiveInterior()` and `getCharActiveInterior(PLAYER_PED)`; turfs were still drawn before | Done |
| 16 | Interiors: blips cut to a whitelist | `DisplayThisBlip` Radar.cpp:605, same two tests | now both tests, was `currArea` only | Done |
| 17 | Radar range: 180 on foot, 180..350 by speed in a car, 340..350 by altitude in a plane | `DrawMap` Radar.cpp:1616-1642 | `fastmap.radar.range()`; before this it only fed the short-range test, and the mini map was drawn at a fixed zoom | Done - the mini map's radius now IS the range |
| 18 | Script radar zoom (`CTheScripts::RadarZoomValue`) shrinks the on-foot range, and hides every short-range blip while set | Radar.cpp:1617, :1673 | `0xA444A3` (uint8) | Done |
| 19 | Short-range blips only inside the radar | `DrawCoordBlip` Radar.cpp:1677 | distance against the effective (zoomed) range | Done |
| 20 | Edge clamp: a point past the radar is normalised onto the unit circle BEFORE the screen transform; the blip's centre sits on the rim | `LimitRadarPoint` Radar.cpp:357, `TransformRadarPointToScreenSpace` :409 | see "Edge icons on the round radar" | Fixed |
| 21 | North marker on the rim, rotating with the map | `DrawBlips` Radar.cpp:1883 - `RADAR_SPRITE_NORTH` at `range * sqrt(2)` | FastMap's N/E/S/W compass, now centred on the rim like the rest | Kept FastMap's look |
| 22 | Height markers: box, up/down triangle at +2 / -4 m | `DrawCoordBlip` GetHeight Radar.cpp:1695 | unchanged | Already matched |
| 23 | Coord-blip alpha when `m_bBlipFade` is clear: `max(70, 255 - dist/6*255)` on the radar, 255 on the pause map | `CalculateBlipAlpha` Radar.cpp:396 | ported for the mini map | Done |
| 24 | Blip priority passes and waypoint last | `DrawBlips` Radar.cpp:1890, `DisplayThisBlip` | unchanged | Already matched |
| 25 | Sprite size is fixed (8 design px half-extent), independent of range | `DrawRadarSprite` Radar.cpp:1421 | mini map icon sizes no longer follow the (now dynamic) zoom | Done |
| 26 | Player arrow is not drawn in a plane (the horizon replaces it) | `DrawBlips` Radar.cpp:1966 | skipped in planes other than the Vortex | Done |
| 27 | Plane: green artificial horizon, pitch-driven, under the blips | `DrawRadarMap` Radar.cpp:1581 - `DrawAreaOnRadar` {20,175,20,200} | ported, cut to the frame | Done |
| 28 | Plane: roll ring; plane/heli/parachute: altimeter | `CHud::DrawRadar` Hud.cpp:1123-1159 | already present (drawn inside the frame) | Already matched |
| 29 | Contact-point blips hidden on a mission | `DrawCoordBlip` Radar.cpp:1665 | not ported: SA-MP has no mission state | Not applicable |
| 30 | Map-reveal fog (`HasThisBlipBeenRevealed`) | Radar.cpp:1680 | not ported: SA-MP reveals the whole map | Not applicable |
| 31 | Pause-map legend toggles (`m_ShowLocationsBlips` ...) | `DisplayThisBlip` - only consulted for `priority < 0`, i.e. the legend list | nothing | Matches: no effect on drawing |

## Hiding the game radar

FastMap used to hide the game's radar with `displayRadar(false)` (opcode
0581), which writes `CHud::bScriptDontDisplayRadar`. That made row 8
impossible: the flag FastMap needs to read was the one it was writing. SA-MP
writes it too - samp.dll's radar toggle is

```
mov  ecx, [esp+4] / xor eax, eax / cmp ecx, eax / jz hide
mov  byte [0xBA6769], 1      ; FrontEndMenuManager.m_bHudOn
mov  [0xBAA3FB], al          ; CHud::bScriptDontDisplayRadar = 0
```

- so a server hiding the radar never reached the mini map, and FastMap
handing the radar back on unload could un-hide it under SA-MP.

Now FastMap patches the first byte of `CHud::DrawRadar` (`0x58A330`,
Hud.cpp:47) to `ret` while the mini map is up, and restores the saved byte
after - but only if it still reads `ret`, so a hook installed on top in the
meantime is never overwritten. `CHud::Draw` still runs every branch, which is
what keeps `bDrawingVitalStats` (row 10) live. samp.dll does not hook
DrawRadar itself: it replaces the CALL in CHud::Draw with a wrapper that saves
and restores its widescreen radar scale around `mov edx, 0x58A330; call edx`,
which is harmless when the callee returns at once. If the patch cannot be
applied, FastMap falls back to `displayRadar` and logs it.

## Zoom presets (the Z key)

The mini map's radius is the radar range. Each of three presets MULTIPLIES
that range: 1.0 is the game's own radar, and the defaults are 0.6 / 1.0 / 1.8,
with 1.0 active. A multiplier and not an override, because an override would
pin the map to one radius and throw away the one thing the radar does with
its scale: pulling out as you speed up and as a plane climbs. With a
multiplier "far" still breathes with your speed, just further out. The
short-range test compares against the multiplied radius, which is the radius
actually on screen, so a local icon appears as it crosses the rim.

- **Key:** Z by default, rebindable in the Keybinds tab (`MiniMapZoom`). Each
  press goes to the next preset and wraps (2 -> 3 -> 1 -> 2), so the first
  press from the default zooms out, as in GTA V.
- **Ignored** while chat input, a SA-MP dialog, the scoreboard, the SAMPFUNCS
  console or the pause menu is up, while a key is being rebound, and while any
  ImGui text field has focus: this mod's own, or any other mod's drawn through
  `akacross.window` 0.7.0. Each of those publishes "a field of mine was focused
  at tick T" to a process-wide environment variable once a frame while one is
  focused, and a hotkey treats anything under 250 ms old as typing.
- **Transition:** the multiplier eases toward the target in log space with a
  0.12 s time constant, so it is about 95% of the way there in ~0.35 s, and
  every step takes the same time however far apart the presets are. The auto
  range itself is not smoothed; the game does not smooth it either.
- **Editing:** the Mini Map tab has a slider per preset (0.25x to 4x) and a
  Use button. `/fastmap zoom` steps, `/fastmap zoom 2` selects,
  `/fastmap zoom 3 2.5` sets preset 3 to 2.5x and selects it. The command
  saves the config straight away; the sliders are saved by Save or on exit,
  like the rest of the tab. Both go to `MiniMapZoomPresets` and
  `MiniMapZoomPreset` in fastmap.json.
- **Replaced:** the mini map's old "Start zoom" (`MiniMapZoom`) is gone,
  since the zoom is now derived every frame. Marker sizes on the mini map are
  sized against a fixed reference zoom of 1.0, the old default, so they no
  longer follow the zoom. The game's blip sprites are a fixed size too
  (`DrawRadarSprite`).

## Edge icons on the round radar

The game clamps in radar space: `TransformRealWorldPointToRadarSpace` divides
by the range and rotates, `LimitRadarPoint` normalises anything past the unit
circle back onto it, and only then does `TransformRadarPointToScreenSpace`
scale it to the screen. The blip is drawn centred on that point, so every edge
blip's centre sits on the same circle and half of the blip hangs over the rim.

FastMap clamps in screen space after its rotation. For a circle that is
equivalent: the rotation pivot is the player, who is the centre of the circle,
and a circle is unchanged by rotation about its centre. There is no
aspect-ratio transform to get in the way either, since the map is drawn in
square pixels. The defect was the radius. `clampToMapRound` pulled each marker
in by its own half diagonal (plus its icon padding), so every marker size ended
up on a different ring inside the rim, and a marker nearing the edge stopped
short of it instead of sliding onto it. Now the limit is the content radius for
every marker, which is the inner edge of the border, where the game's content
circle meets the disc. A second clip fix lets the half of a marker that hangs
over the rim draw at the four points where the rim meets the window edge. The
player arrow also passed its centre where a top-left corner was expected, so
it pinned half its size off; that is fixed too. Rounded-rect and square frames
keep their old pinning.

## Moondev and the real game

moondev maps the game's address range zero-filled, so every flag above reads
0: the mini map is visible, the radar mode is "map and blips", nothing is
flashing and nothing is faded. The patch is skipped there (`MOONDEV`). What
moondev cannot show - cutscenes, interiors, flight, death, the pause menu -
is below.

## Real-game test steps

Run with the mini map on, Circle on (Mini Map tab), at the default zoom.

1. **Pause menu:** press Esc. The mini map goes with the HUD and comes back on
   resume.
2. **Fades and death:** die (or `/kill` if the server has it). The mini map
   stays up through "Wasted", dims with the fade to black, is gone while the
   screen is black, and fades back in on respawn.
3. **Interiors:** walk into a building through a yellow door marker. The mini
   map disappears for the length of the door fade. Inside, there are no map
   tiles and no turfs; only whitelisted icons (waypoint, casinos, cash, school)
   remain. Step outside: tiles and turfs return. On SA-MP interiors set with
   SetPlayerInterior, check the same.
4. **Cutscene borders:** anything that turns on the black bars (a server
   camera sequence with widescreen, the game's own cutscenes) hides the mini
   map for as long as the bars are up.
5. **Server/script hides the radar:** class selection and spectating, where
   SA-MP hides the radar, should hide the mini map too. Any Lua/CLEO script
   calling `displayRadar(false)` (opcode 0581) hides it as well.
6. **Game radar stays off:** with the mini map on, the original radar must
   never be visible, not even for a frame on spawn. Turn the mini map off in
   the tab: the original radar comes back. Reload or unload
   fastmap, or quit: the original radar comes back.
7. **Vital stats:** on foot with no gun, hold the Action key (Tab by default).
   On SA-MP, Tab also opens the scoreboard, which already hides the mini map;
   if the stats panel appears, the mini map must stay hidden while it shows.
8. **Radar mode:** Options > Display > Radar Mode. Off hides the mini map.
   Blips Only shows icons, the player arrow and the compass with no map, no
   turfs, no frame and no flight gauges.
9. **Cinematic camera:** in a car, cycle the camera (V) to the cinematic
   view. The mini map hides while it is active.
10. **Range:** on foot, note what fits in the circle. Drive and speed up: it
    pulls out smoothly to about twice the radius at full speed and back in as
    you stop. Get into a plane: it sits near 350 and grows slightly with
    altitude.
11. **Flight:** in a plane (not the Vortex), there is no player arrow; a green
    horizon fills the lower part of the map and rises when you dive, drops
    when you climb. The roll ring and altimeter still show. In a helicopter:
    the altimeter only, and the arrow stays.
12. **Zoom key:** press Z: the map eases out to the far preset in about a
    third of a second, again for close, again for default. Open the chat and
    type a Z: no zoom. Same inside a SA-MP dialog input, the SAMPFUNCS
    console, this mod's settings (click into a slider's text entry), and a
    text field in another akacross mod (autobind's settings, for instance).
    Rebind it in the Keybinds tab and check the new key.
13. **`/fastmap zoom 3 2.5`:** preset 3 becomes 2.5x and is selected; reconnect
    and it is still 2.5x.
14. **Edge icons:** with Circle on, drive so several shop icons and players
    are out of range. Every one of them sits centred on the rim, all on one
    circle, and slides smoothly onto it as it leaves rather than stopping
    short. Repeat at all three zoom presets and at another resolution.
15. **Flashing:** only reachable from a script (`flash HUD item` for the
    radar); if you have one, the mini map should blink, not close and reopen.
