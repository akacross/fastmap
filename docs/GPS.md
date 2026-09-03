# FastMap GPS - path-node routing

`lib/fastmap/gps/` computes a drivable route across the whole of San Andreas
and draws it on the `fastmap` mod's full map and mini map, and on the road ahead
in 3D. It is client-side navigation only: it reads path nodes off disk and the
radar trace array out of memory, and it sends nothing.

Everything below was checked against the
[gta-reversed](https://github.com/gta-reversed/gta-reversed) decompilation
(`source/game_sa/PathFind.cpp`, `PathFind.h`, `NodeAddress.h`, `Radar.cpp`,
`Radar.h`, `RoadBlocks.cpp`, `CompressedVector.h`) and measured against this
install's own data files.

## Modules

| File | Owns |
|---|---|
| `gps/init.lua` | Public API, lifecycle, the per-frame tick, destination resolution from the game |
| `gps/nodes.lua` | `NODES*.DAT` parsing, graph construction, the binary cache |
| `gps/astar.lua` | Resumable A* with an FFI binary heap |
| `gps/route.lua` | Lane offsetting, pruning, progress, ETA, recalculation policy |
| `gps/poi.lua` | Named destinations, aliases, diacritic-insensitive fuzzy matching |
| `gps/render_map.lua` | Route drawing on FastMap/MiniMap and the 3D ribbon |
| `gps/config.lua` | Defaults, schema, migration |
| `gps/test/gps_test.lua` | Host test (`luajit lib/fastmap/gps/test/gps_test.lua "<game dir>"`) |

There is no `render_hud.lua` any more - see **The HUD is gone** below.

`render_map.lua` is named that rather than the more obvious `render_radar.lua`
because **the stock GTA radar is deliberately not a target**. Enabling FastMap
calls `displayRadar(false)`, which stops `CHud::DrawRadar`, which stops
`CRadar::DrawMap` - and `DrawMap` is the only writer of `vec2DRadarOrigin` and
`m_radarRange`. Any layer built on `CRadar::TransformRealWorldPointToRadarSpace`
would be transforming against statics frozen at login for as long as it was
visible. See "The two radar statics are a trap" in `RADAR_MEMORY.md`. MiniMap
stands in for the radar and FastMap for the pause map, which is the same
substitution `fastmapIcons` already makes.

## Why the files and not memory

`CPathFind` streams path node areas with the world: `m_pPathNodes[area]` is
null for every area that is not near the player. A memory-only reader cannot
see the far side of the map, so it cannot produce a cross-map route. The 64
files on disk are the whole graph.

## On-disk layout

Ground truth is `CPathFind::LoadPathFindData` at `0x4529F0`, **not** the GTAMods
wiki page - the wiki has the trailing blocks in the wrong order. Per file:

```
uint32 numNodes, numVehicleNodes, numPedNodes, numNaviNodes, numLinks
CPathNode             [numNodes]         28 bytes   (0x1C)
CCarPathLink          [numNaviNodes]     14 bytes   (0xE)
-- the following four only when numLinks > 0, and note that three of them are
-- sized numLinks + NUM_DYNAMIC_LINKS_PER_AREA * 12 (= +192), engine slack for
-- runtime dynamic links:
CNodeAddress          [numLinks + 192]    4 bytes   (0x4)
CCarPathLinkAddress   [numLinks]          2 bytes
uint8                 [numLinks + 192]    link lengths
CPathIntersectionInfo [numLinks + 192]    1 byte
```

Verified on this install: the size that layout predicts equals the on-disk size
for **all 64 files**, exactly, with zero mismatches. `readHeader` re-runs that
identity at load, so a modded or truncated file fails loudly instead of
producing a silently wrong graph.

Two further invariants, checked across all 68,237 nodes and re-asserted per
node at parse time: `m_wNodeId` equals the node's array index, and `m_wAreaId`
equals the file number.

Positions are `CompressedLargeVector` = `FixedVector<int16, 8.0f>`, so world
units are the stored int16 divided by 8. Navi node direction is
`FixedVector2D<int8, 100.f>` and its width `FixedFloat<int8, 16.f>`.

### `CPathNode::flags`

MSVC packs the four declared bitfield groups LSB-first into one uint32:

| Bits | Field |
|---|---|
| 0-3 | `m_nNumLinks` |
| 4 | `m_onDeadEnd` |
| 5 | `m_isSwitchedOff` |
| 6 | `m_bRoadBlocks` |
| 7 | `m_bWaterNode` |
| 8 | `m_isSwitchedOffOriginal` |
| 10 | `m_bDontWander` |
| 12 | `m_bNotHighway` |
| 13 | `m_bHighway` |
| 16-19 | `m_nSpawnProbability` |
| 20-23 | `m_nBehaviourType` (1 = roadblock, 2 = parking) |

## What this install actually contains

| | |
|---|---|
| Nodes | 68,237 (30,587 vehicle, 37,650 ped) |
| Navi nodes | 31,466 |
| Link addresses | 143,622 |
| Vehicle graph | 30,587 nodes, 62,936 directed links |
| Flood-fill groups | group 1 holds 27,083 of the 30,587 vehicle nodes - the whole mainland road network across all three cities |

## Navi node orientation - measured, not assumed

The navi node for a road segment sits at the segment's **midpoint** (61,162 of
62,936 directed links; the rest are links so short the midpoint rounds onto an
endpoint), and each undirected segment has exactly **one** navi node shared by
both of its directed links - 31,466 navi nodes for 62,936 directed links, a
clean 2:1.

`m_dir` points **from the navi node toward `m_attachedTo`**. That was measured
over all 31,466 navi nodes: the dot product of `m_dir` with
`attachedTo - naviPos` has a mean of 0.999 and **zero** counter-examples.

That is geometry, and it is solid. **Which lane field is ours does not follow
from it**, and assuming it did was a bug that survived two rewrites of this
section. Travelling `u -> v`:

- navi attached to `v` - our lanes are `m_numOppositeDirLanes`
- navi attached to `u` - our lanes are `m_numSameDirLanes`

which is what `CPathFind::DoPathSearch`'s `sameLaneOnly` branch does. An earlier
revision of this document had it the other way up and explained the discrepancy
away: DoPathSearch searches backwards, seeding the open list with the target, so
its edge `node -> linked` is travel `linked -> node` - undo that flip and it
supposedly agrees. The premise is true and the conclusion is not. DoPathSearch
is simply right.

**What settles it is chirality, and nothing else can.** Swapping the two fields
is exactly reversing every one-way link, so the graph becomes its own transpose:
reachability is identical (measured: 83% strongly connected either way) and
route costs merely mirror, A-to-B under one reading equalling B-to-A under the
other. No symmetric measurement can tell the two apart. Left and right can:

| Measured over the stock graph | fields as they were read | swapped |
|---|---:|---:|
| Divided carriageways whose ONCOMING side is on the left | 0 of 1,800 | 1,800 of 1,800 |
| Off-ramps leaving to the right | 0 of 24 | 25 of 25 |
| On-ramps joining from the right | 3 of 32 | 28 of 30 |

San Andreas drives on the right, so all three want the second column. The first
column is the whole map driving on the left - a sign error, not a tendency.

The damage was not limited to mislabelling one-way streets. Both carriageways of
a divided road are in the graph, so the router did not fail, it just took the
other one: a motorway leg came out on the far side of the median, which is how
this was noticed. Worst case measured, a 425 m run along one carriageway routed
as a 3.4 km loop.

Two cross-checks, one of which is worthless on its own: 12,287 of 62,936
directed links (19.5%) have zero lanes in the direction of travel, and 12,287 is
exactly `count(m_numSameDirLanes == 0) + count(m_numOppositeDirLanes == 0)`.
That identity has to hold if each lane field governs one direction of each
segment - but it is symmetric, so it held just as well while the fields were the
wrong way round. The carriageway-side count is the one with a handedness in it,
and `gps_test` asserts it directly.

## Cost model

Base cost of a link is its true 3D length in world units. The game stores a
rounded byte per link (`CPathFind::m_pLinkLengths`) and sums that instead;
measured over all 143,622 links the ratio `distance / byte` is 1.00 at the
first percentile and 1.05 at the median, with the whole spread coming from
links under a unit long. `Gps.UseGameLinkLengths` switches to the byte and
reproduces retail `DoPathSearch` ordering exactly.

The highway preference is applied as a **penalty on ordinary roads**, not as a
discount on motorways, even though `Gps.CostHighway` reads as a discount. The
two express the same preference - the ratio is `1/CostHighway` either way - but
a multiplier below 1.0 makes an edge cheaper than its own length, which forces
the heuristic to be scaled by the same factor to stay admissible, and that
scaling is what costs. Measured over four cross-map routes:

| `CostHighway` | as a discount | as a penalty |
|---|---|---|
| 1.00 | 24,781 | 24,781 |
| 0.82 | 32,132 | 27,444 |
| 0.50 | **40,637** | **27,247** |

So the shipped default of 0.50 costs essentially nothing over no preference at
all, and the figure barely moves however strong it is set. In game the search
is limited by the frame budget, so expansions are frames-until-the-route-appears.

Node flags multiply the cost of entering a node. They are penalties, never
exclusions - a destination reachable only through a dead end still routes. The
weights are all in `Gps.*` and documented in `gps/config.lua`.

Reachability uses the same gate retail does: `DoPathSearch` bails when the two
nodes' `m_nFloodFill` differ, and so does `astar.begin`, before a single node is
expanded.

**Admissibility.** Every weight above 1.0 only makes an edge dearer, so the
straight-line heuristic stays admissible against them. The two things that can
make an edge *cheaper* than its geometric length are the highway bias
(`CostHighway < 1`) and the game link-length byte (as low as half the true
distance - the measured maximum ratio is exactly 2.0). `hScale` folds both in,
so the heuristic never over-estimates and A* still returns the true optimum.

## Stacked roads and the Z axis

San Andreas stacks roads, and this is the single easiest thing to get wrong.

Standing on the street in Idlewood at `(1610, -1700, 13)`, the nearest node by
plain 3D distance is the **elevated freeway deck 14 units overhead**. A route
started there begins on a motorway with no ramp within reach - reported from a
live session as "it is trying to route me up a road you cannot go up", and it
is the same spot the server's NPC bots get stuck in. The sunken roads north of
Idlewood are the same problem inverted: they sit around z 2 under a street at
z 12.

`findClosestNode` therefore takes a `zMode`:

- **`'deck'`** - the caller's height is real. Only nodes within
  `Gps.SnapZTolerance` (7.0 units) of it are considered, ranked on ground
  distance; the whole radius with height weighted 4x is a fallback for when
  nothing on your own level is in range. This is what the player snaps with,
  including on every recalculation. Measured: at three sampled points under the
  freeway, a plain 3D snap landed on the deck 3 times out of 3 and deck
  snapping 0 times out of 3, while a position actually on the deck still snaps
  to the deck.
- **`'flat'`** - the caller's height is a placeholder. A map waypoint carries
  whatever z the click produced (routinely 0) and a POI is a zone centroid with
  no height at all. Feeding that into a 3D search does not ignore height, it
  biases the result towards whichever road nearby sits lowest. Swept over 1,681
  map points with z = 0, flat and plain-3D disagree at **299 of them**; the
  worst is on Mount Chiliad, where flat picks a road 5 units away and plain 3D
  picks one **236 units away** purely because it sits closer to sea level.
- **`nil`** - plain 3D, for callers that genuinely want it.

`Gps.setDestination(x, y, z, label, zKnown)` carries the distinction: a
player's coordinates or an explicit `/gps x y z` pass `zKnown = true`, a map
click or a POI passes false. It is persisted with the last destination so
`/gps last` snaps the way the original request did.

The graph itself is not the problem and never was. Only **16 links in the
entire map** span more than 6 units of height over less than 10 units of
ground, and they are genuine steep ramps (two pairs on Mount Chiliad, one in
south Los Santos). There is no way to drive up a wall through the link data;
the router was simply being *placed* on the wrong deck. The host test asserts
that count stays small.

## Pruning has to be 3D

Collinear pruning deletes a route point when the heading barely changes through
it. Done in plan view alone that is wrong on any ramp: a ramp climbs steadily
along a straight line as seen from above, so every one of its nodes counts as
collinear and the whole thing collapses to a single chord from the bottom to
the top - which in 3D passes straight through the embankment.

Measured on a real route out of the Los Santos aqueduct (z 2.4 up to z 22.8),
2D-only pruning produced 17 points whose worst miss against the actual road was
5.2 units, 4.9 of it vertical. That is what "it is making me go up the side of
a wall in the highway" looks like from the driver's seat, and it was reported
exactly that way.

A point therefore also survives when dropping it would misrepresent the height:
its z is compared against the straight interpolation between the last kept
point and the next, at the position along the ground it actually occupies
(`Gps.PruneZTolerance`, 1.0 units). The same route then keeps 22 points with a
worst vertical miss of 0.3 units, and cross-map routes stay within 1.5.

The lesson for the test suite is worth recording: the original deviation test
measured distance to the nearest *segment* in 2D, which is precisely why it
passed while the line was cutting through concrete.

## Routes cannot start where there is no road

A route can only ever begin at the nearest road node. Park somewhere with no
road at your level and it legitimately starts somewhere else - and two things
follow that both had to be handled:

- **The recalculation corridor is measured per route, not from zero.** If the
  nearest road is 63 units away, every possible route starts 63 units away, and
  a flat corridor reads that as permanently off route: it recomputes, gets the
  same 63 units back, waits out the debounce, and recomputes again forever.
  Seen live as "off route by 63 units" and then "off route by 64 units" four
  seconds later with the car stationary. `route.baseOffDist` records how far off
  the line you were when it was built and `M.recalcThreshold` measures from
  there.
- **The 3D ribbon is not drawn while off route.** A line painted on the world
  is an instruction; a line on a map is information. The router cannot invent a
  road that is not in the node data, so rather than paint a world-space
  instruction that cannot be followed, the ribbon stops and the map layers
  carry on. The chat also says so once, naming the distance and whether the
  road it found is on a different level.

## Lane offsetting

San Andreas is X east, Y north, Z up, so the right-hand perpendicular of a
travel direction `(dx, dy)` is `(dy, -dx)`. The game drives on the right, so the
drawn line is pushed that way (flip with `Gps.LaneSide`).

With `opp` lanes coming the other way and `same` going ours, the cross-section
left to right is `[opp][same]`, the centreline is at `(opp+same)/2` lanes from
the left edge, and the middle of our block is at `opp + same/2`. The offset from
the centreline is the difference: **`opp / 2` lanes**. A one-way street
(`opp == 0`) therefore draws down the middle, which is right.

Lane width is 5.0 units, from `CRoadBlocks::GetRoadBlockNodeInfo`, which sizes a
roadblock spanning the whole road as `(numLanes + 1) * 5.0`.

**The magnitude comes from the TOTAL lane count, not the oncoming one.** Using
only the oncoming count assumes the node sits on the road's shared centreline.
That holds for an ordinary two-way street and fails on anything divided, where
the node sits on the carriageway centre and the counts are reported
asymmetrically: divided segments appear as `2+0` travelling one way and `0+2`
the other, in exactly equal numbers (2,192 each in a stock graph). The old
formula gave those `+5.0` and `0.0`, so the line swapped sides with the
direction of travel - which is why motorways drew left-hand while ordinary
streets (an even `1+1`, 37,828 of them) drew right.

`opp + same` is the same number whichever way you travel, so:

    offset right = ((opp + same) / 2 - 0.5) lanes

Both readings of a divided carriageway give `+2.5`, an ordinary two-way street
stays at `+2.5`, and a single-lane road correctly gets `0`. Verified across
20,002 reverse link pairs (zero disagreed on the total) and over a cross-map
route: 360 vertices offset right, 16 centred, **zero left**.

Vertices carry the offset, not segments: offsetting each segment independently
tears the polyline apart at every corner, so each vertex takes the mean of its
two adjacent segment offsets.

## Gradient: which "vehicle paths" are really drivable

The files classify a node as vehicle or ped, and the split is clean - the
vehicle graph contains no ped nodes (verified: zero cross-type links). But
"vehicle path" in the data does not mean "sensible to drive". Gradients across
the vehicle graph:

| Gradient | Links | Share |
|---|---|---|
| 0-10 deg | 57,972 | 92.1% |
| 10-20 deg | 4,350 | 6.9% |
| 20-30 deg | 560 | 0.89% |
| over 30 deg | **54** | **0.086%** |

The worst is 82 degrees. Those 54 are the aqueduct banks and a few dirt
climbs - the game will drag a car up them, and its own traffic never uses them.
Links past `Gps.SteepAngle` (25 deg) cost up to `Gps.CostSteep` (14x) more,
scaled by how far past they are, so a router with a real ramp available takes
the ramp. It is a penalty, not a wall: the floor of the aqueduct is served by
those banks and nothing else, so a route out of it still uses one and simply
says so in the cost.

## The destination is a shortlist, not a node

A divided road is **two separate node chains about 19 units apart** (measured
on the highways: median 19, p10 13, p90 32). Committing the destination to the
single nearest node is therefore a coin toss between carriageways, and when it
lands on the far one the route has to drive past and loop back to reach it -
reported as "I shouldn't even have to go around any loop to get to this spot".

So `findClosestNodes` returns the `Gps.SnapCandidates` (6) nearest, and the
search treats all of them as goals, terminating on whichever it reaches first.
The heuristic aims at the destination *point* rather than at a node, with the
furthest goal's offset subtracted so it stays admissible: the true cost from
`v` to the nearest goal is at least `dist(v, point) - dist(point, goal)`.

Measured over 119 destinations placed as points beside a road, which is what a
dropped waypoint actually is: the search picked a goal other than the nearest
node in **95%** of them, and **40 routes got shorter** - average 256 units,
best 4,171.

The **start** stays a single node. A shortlist works at the far end because any
of those nodes is a fine place to arrive; it does not work here, because the
seed cost for a candidate is the straight-line distance to it and that badly
understates what it costs to actually get there - a node on the opposite
carriageway is 19 units away and a U-turn's drive. Allowing it made routes
begin up to 37 units from the player, outside the corridor, reading as
off-route the moment they appeared. The heading bias is what disambiguates
that end.

> A bug worth remembering: the first version filtered starts and goals in one
> nested loop and `break`ed on the first flood-fill match, which kept only
> **one** goal. The search still ran and still returned a route, so it looked
> like multi-goal simply did not help - three separate measurements read 0%
> before a constructed sanity case (goals `{far, near}` picking `far`, and the
> reverse order picking `near`) exposed it. The suite now asserts
> order-independence for exactly that reason.

## Facing direction

A route should not open by telling you to turn round when carrying on forward
is about as good, so the way the player is pointing feeds two separate
decisions:

1. **Which node you snap to.** Mirrors `CPathFind::FindNodeClosestToCoors
   FavourDirection` (0x44FCE0), whose scoring is

   ```
   dotScore = |dx| + |dy| + 3*|dz|
   score    = dotScore - (dir . normalize(toNode) - 1) * 20
   ```

   The direction term is reproduced exactly - up to **40 world units** of
   handicap for a node directly behind you. The distance term stays Euclidean
   and keeps the height GATE described above, because that gate is what stops a
   snap crossing between stacked roads and retail's soft 3x weight does not.

2. **Which way you leave it.** Picking the right node is only half the job:
   from a node on a two-way street both directions are still open. The first
   link out of the start node carries the same handicap, `(1 - dot) * weight`,
   additive and never negative so the heuristic stays admissible. It applies to
   that first link only.

Heading comes from `CPlaceable::GetHeading`, which is `atan2(-fwd.x, fwd.y)` -
so forward is `(-sin, cos)` with the angle in radians, and MoonLoader hands it
back in degrees. In a vehicle the vehicle's heading is used rather than the
ped's, since on a bike the two differ.

It is a preference, not a rule. Sampled over 200 routes in the Los Santos grid,
facing the opposite way to the natural first move changed which way the route
left in **4% of them**, and the alternative cost at most **+26 units** of extra
driving - the rest of the time the direct move was already the forward one.
`Gps.HeadingWeight` (default 20, retail's own constant) sets the strength; 0
disables it, as does `Gps.HeadingBias`.

## Travel modes

What you are travelling in changes two routing decisions, mirroring the
arguments GTA-GPS-Redux feeds into `DoPathSearch` from the vehicle class:

| In | Effect |
|---|---|
| Boat | Routes on the water nodes: the water penalty is inverted so boat lanes are free and dry land is what costs, snapping stops filtering water nodes out, and the highway bias is switched off. Retail expresses this as `DoPathSearch`'s `waterPath` argument. |
| On foot | Routes on the **ped network** when `Gps.PedGraph` is on - a separate 37,650-node / 80,686-link graph in the same files, covering pavements and alleys rather than carriageways. Falls back to the roads when it is off. One-way ignored, no lane offset. |
| Bicycle | One-way streets are ignored. GTA-GPS-Redux passes `sameLaneOnly = false` for `VEHICLE_BMX`, and it is right - a cyclist is not held to the direction of traffic, so sending them the long way round a one-way system is just wrong. |
| Everything else | Normal road rules, motorbikes included. `VEHICLE_BIKE` is not `VEHICLE_BMX`. |

The three bicycle models (481, 509, 510) are the whole of SA's `VEHICLE_BMX`
class, which is why they are listed rather than tested: MoonLoader exposes
`isThisModelABoat` / `ACar` / `APlane` / `AHeli` but has no bicycle predicate.
`Gps.AutoTravelMode` turns the whole thing off.

## What this borrows from GTA-GPS-Redux

[GTA-GPS-Redux](https://github.com/juicermv/GTA-GPS-Redux) is an ASI plugin
solving the same problem from the other end, and it is worth reading before
touching this module. The differences are deliberate:

- **It makes the game do the pathfinding.** It patches `ToBeStreamed` to all-1
  so every path area stays resident, enlarges `aNodesToBeCleared` to 50,000
  (`0x4518F8` / `0x4519B0`), and then just calls `ThePaths.DoPathSearch`. That
  is elegant and it inherits retail behaviour exactly. It is not available to
  us: a MoonLoader script that patches world streaming changes the client for
  every other script too, and the whole point of parsing the files is to avoid
  touching the running game at all. It also explains their known issue that
  "some coordinates break it and make it not generate any path" - retail's
  search has limits ours does not.
- **It runs the search on a background thread** (`std::async` + a mutex on the
  result). MoonLoader is single-threaded per script, so this one chunks across
  frames instead.
- **It recalculates every tick**, guarded only by whether the previous search
  is still running. That keeps the route always starting exactly at the player,
  which is a nice property; we get the same result from the snap point and a
  debounced corridor test, at a fraction of the cost.
- **It does not lane-offset.** Its `shift[0]`/`shift[1]` are the two sides of a
  triangle strip at `lineWidth`, both centred on the node, so its line runs
  down the middle of the road.
- **It clips the radar line with a D3D scissor rect** set to the radar's own
  screen rect, and scales line width by `m_fMapZoom` on the pause map. We draw
  into ImGui inside an existing clip rect, so neither applies.

## The 3D ribbon needs its own near-plane test

`convert3DCoordsToScreenEx` returns a bool that looks like it means "this point
is visible". It does not mean enough. Underneath is
`CSprite::CalcScreenCoors`, which only rejects a point once it is **at or
behind** the camera plane; anything even slightly in front counts as valid and
projects to a coordinate that grows without bound as it approaches that plane.

On foot the camera sits two or three units behind the player, so a route point
beside them is routinely a unit or two from the plane. Reported as a zig-zag
spanning the whole screen for a route only **92 units long** - the route was
correct (`8 pts from 14 nodes, 92 units, start 9 away -1.1 z`), three of its
points were simply projecting to nonsense, and the map layer showed it
perfectly the whole time.

The ribbon therefore does its own near-plane test in world units, against the
real camera (`getActiveCameraCoordinates` / `getActiveCameraPointAt`, not the
player position), dropping anything closer than 3.0 units along the camera's
forward axis, plus a sanity bound on the projected coordinate. Measured for the
on-foot camera arrangement: a point behind the player reads -1.89 units, one
beside the camera 0.08, a grazing point 1.00 - all three under the clip and all
three previously drawn.

`M.nearPlaneDistance` is the pure part and is unit-tested; the rest needs a
live camera.

## The cache is data the search indexes with, so it is validated

`gScore[linkTo[li]] = ...` - astar reads a value out of the graph and uses it
as an index into a per-node array it then writes to. That makes the cache file
not merely a performance artefact but a source of array indices, and bad bytes
in it are not a wrong route: they are an **out-of-bounds write into the Lua
heap**, which corrupts the allocator's free list and crashes later, somewhere
unrelated.

That is what happened. A live session died with `ACCESS_VIOLATION at
lua51.dll+0x5FD8`, twice. Disassembling that offset:

```
mov  0xc(%esp),%ebx          ; malloc_state *m
bsf  0x4(%ebx),%eax          ; lowest set bit of m->treemap
mov  0x128(%ebx,%eax,4),%edx ; m->treebins[eax]
mov  0x10(%edx),%eax         ; chunk->child[0]
mov  0x14(%edx),%edx         ; chunk->child[1]
+0x5fd8:
mov  0x4(%edx),%ecx          ; <-- fault, chunk->head
```

`bsf` on a bitmap, `treebins[]` at `+0x128`, child pointers at `+0x10/+0x14`:
that is dlmalloc's `tmalloc_small`, i.e. LuaJIT's bundled allocator walking a
corrupted free list. Heap corruption, therefore an out-of-bounds *write*.

The design fault was that the fingerprint validates the **source** `NODES`
files, not the cache file. A cache truncated by a crash mid-write, or corrupted
on disk, passed magic, version, fingerprint and section-length checks and was
then trusted absolutely - so one crash could leave a bad cache that reproduced
the crash on every subsequent launch.

Four layers now, cheapest first:

1. **A checksum over the payload** in the header (FNV-1a, word at a time,
   ~430k iterations for a 1.7 MB cache). Catches truncation and bit rot.
2. **Structural validation** of every graph on load *and* of every graph the
   parser builds, before it is used or written: CSR offsets monotonic and
   inside `linkCount`, every `linkTo` inside `0..count-1`, `areaBase`
   partitioning the node array in order, navi indices in range. O(nodes +
   links), well under a millisecond.
3. **A bounds check in astar** on the link target before it is used as an
   index. One comparison per edge against a cached upvalue; on failure the
   search fails cleanly with a message naming the link, instead of writing at
   that index.
4. **Atomic cache writes** - a temporary file moved into place - so a crash
   part-way through a write cannot leave a half cache behind.

`CACHE_VERSION` went to 4, which also discards every cache written before any
of this existed.

Cached load cost went from 3 ms to 15 ms, against a 300 ms budget.

The test suite corrupts a cache four ways and checks each layer catches its
own: truncation and a single flipped byte are caught by the checksum, an
out-of-range link target with a repaired checksum is caught by the structural
pass and then refused again by astar, and an older version header is refused
outright.

## Reading a LuaJIT fault address

Two different faults have shown up in `lua51.dll`, and decoding the offset is
what tells them apart. `objdump -d --start-address=<0x10000000 + rva>` against
`lua51.dll` (image base `0x10000000`) is enough:

| RVA | What it is | What it means |
|---|---|---|
| `+0x5FD8` | `bsf` on a bitmap, `treebins[]` at `+0x128`, chunk children at `+0x10/+0x14` - dlmalloc `tmalloc_small` | The allocator is walking a corrupted free list. Something wrote out of bounds. |
| `+0x77D8` | `index2adr` then `cmp 0x18(%ecx)` / `mov 0x8(%ecx)` with 8-byte elements - LuaJIT `GCtab.asize` at `+0x18` and `.array` at `+0x8`, i.e. `lua_rawgeti` | A table reference handed to the C API is garbage. |

Both are symptoms of heap or GC corruption rather than causes, and neither can
be produced by pure Lua: `lua_rawgeti` is only reached from C, so the immediate
caller is MoonLoader, mimgui/cimgui, or one of the loaded Lua C libraries
(`lfs`, `socket`, `ssl`, `iconv`, `crypto_lua`).

When one of these appears, the first thing worth establishing is whether this
module is involved at all. `/gpsoff` saves `Gps.Enable = false`; with it off at
startup `init` does not even load the graph, so a session in that state
exonerates or implicates the whole subsystem in one run. Check the moonloader
log for `[gps] route(...)` lines too - if none were logged, the router computed
nothing that session and only the graph load ran.

## FFI anchoring - the crash that was not in any of the logic

Every graph array is an `ffi.cast` into one allocation, and **a cast pointer
owns nothing**. If the allocation is not reachable from something the graph
itself keeps alive, the collector can take it out from under a live search. The
symptom is not a Lua error at the point of the bug: it is an access violation
inside the Lua allocator, arbitrarily later. One turned up in a live session as
`ACCESS_VIOLATION at lua51.dll+0x5FD8`, roughly two seconds after a script
reload - which is exactly when the loader runs.

There were two of these:

1. **The parser.** `readFileAligned` returns a `uint8_t*` cast into a
   `uint32_t[]`, and the caller kept the array in a plain local that was never
   read again (`anchor = nil` after the call is a write, not a use). LuaJIT is
   free to collect a value whose local slot is dead, so the buffer could go
   while the parse was still dereferencing it. It is now held in an upvalue,
   which is a genuine reachability edge from the running closure.
2. **The cache.** The anchor lived on the wrapper table `readCache` returns,
   not on the graph tables inside it. astar holds a graph directly (`st.g`, and
   its scratch cache is keyed on it), so a graph outliving the wrapper - which
   is what a rebuild does when it drops `state.graphs` - was left pointing at
   freed memory. Each graph now carries its own `_anchor`.

Reverting either one makes the host test **segfault outright** (exit 139, no
output), which is what the two GC-safety cases in the suite exist to catch:
one collects the wrapper and then routes across the map on the surviving graph
with the collector stepping during the search, the other runs a full parse with
`collectgarbage('step')` on every yield and compares the result byte for byte
against an unstressed build.

If you add another array to a graph, or another `ffi.cast` into a shared
buffer, that is the rule: the anchor goes wherever the pointers go.

## Address table

Only one raw address is used, and only for reading.

| Symbol | Address | Extent | How to verify |
|---|---|---|---|
| `CRadar::ms_RadarTrace` | `0xBA86F0` | 175 x `0x28` | gta-reversed `Radar.h` declares it there with `VALIDATE_SIZE(tRadarTrace, 0x28)`. Independently: `0xBA86F0 + 175 * 0x28 == 0xBAA248`, which is exactly where `vec2DRadarOrigin` begins - the next symbol is butted against the array, so neither the base nor the count can be off by one. |

It is read for two things: the map waypoint (a trace with
`RADAR_SPRITE_WAYPOINT` = 41 and the `TRACKING` flag set) and a player's last
known position (`BLIP_COORD` whose `m_nColour` holds the SA-MP player id, which
is SA-MP's own convention - see `RADAR_MEMORY.md`).

The cdef type is named `gpsRadarTrace`, not `tRadarTrace`: `fastmap.fastmap`
already cdef'd that tag into the same Lua state and `ffi.cdef` refuses to
redefine one.

Everything else the module touches goes through MoonLoader APIs
(`getGameDirectory`, `getCharCoordinates`, `getSubZoneName`, `findFirstFile`,
`convert3DCoordsToScreenEx`, `renderDrawLine`) or through `fastmap.fastmap`'s
exported projection. `MOONDEV` short-circuits every memory read, so the module
loads on the desktop runtime.

## Destinations

Three sources feed one list:

1. The 169 zone boxes from `data/info.zon`, reduced to centroids. Those
   coordinates come out of the game's own zone file rather than being typed
   from memory, but `info.zon` stores GXT keys, not names.
2. The display name for each key, resolved at runtime with `getSubZoneName` at
   the centroid. This is what makes non-English clients work: the names come
   back in whatever language the installed GXT is, and they are the same
   strings the server and the HUD use.
3. A curated alias table for the shorthand players type, plus twelve landmarks
   that are not zones.

The merged list is written to `config/fastmap/gps_poi.json` on first run so it
is editable; delete the file to rebuild it from the built-ins.

Matching folds case, punctuation and diacritics before comparing, in UTF-8 and
in the single-byte Windows codepages - Latin-1 plus the Latin Extended-A set
(c-caron, c-acute, s-caron, z-caron, d-stroke and friends). Scoring bands are
ordered so a prefix always beats a substring and a substring always beats a
typo-corrected match; below `MatchDecisiveMargin` the caller gets the ranked
shortlist instead of a pick.

## Integration

The module files are self-contained; these are the lines in `fastmap.lua` (the
entry) that wire them in. This section used to describe autobind's wiring - GPS
moved out with the rest of the map in the `fastmap` split, and the shape changed
with it: the entry owns the globals the modules read, so there is no host script
to graft onto any more.

| Where | What |
|---|---|
| config tables | `Gps = require('fastmap.gps.config').build()` |
| config set | `cfg:register('gps', Gps)` - load/save/reset come from the registry |
| module requires | `local gpsM = require('fastmap.gps')` |
| `Keybinds` | `GpsWaypoint` (ALT+N), `GpsClear` (ALT+J) |
| keybind actions | `keyFunctions.GpsWaypoint` / `GpsClear` |
| settings window | a `GPS` tab calling `settingsM.renderGpsSettings()` |
| init | `gpsM.init({Paths = Paths})` - a table, not autobind's `core` |
| main loop | `if owns('gps.route') then gpsM.tick() end`, per tick |
| `onD3DPresent` | `gpsM.drawWorld()` for the 3D ribbon |
| commands | `/gps` (alias `/route`) with `clear`, `3d`, `on`, `off`, `rebuild`, `diag` |

`gpsM.tick()` runs at interval 0 and is self-limiting: with no route it is two
table reads, the A* pump stops at `MaxExpandPerFrame` or `FrameBudgetMs`, and
progress only re-snaps every `ResnapFrames` frames.

**`lib/fastmap/fastmap.lua`** - exports `convertGameToImGuiMapCoords`,
`getGameRadarOrientation` and `mapRotation()`, and calls
`gps().renderRouteLayer(...)` in `renderMap` right after the gangzone pass, so
the route sits over the tiles and under every blip.

The non-rotating converter is exported rather than
`convertGameCoordsToImGuiMapCoords` on purpose: that one calls
`getGameRadarOrientation` per point, which reaches into `CCamera` through FFI,
and a 500-point route would make that call 500 times per window per frame.
`render_map` hoists the angle once and rotates the points itself.

`fastmap.gps` and `fastmap.fastmap` require each other, so both sides use the
lazy-resolve pattern (`local function gps() ... end`). Same for `settings`,
which loads before `gps` in the entry sequence.

**The HUD is gone.** `gps/render_hud.lua` and the `/gpshud` command were removed;
the route overlay that reported next turn and ETA no longer exists. `Gps.Hud*`
keys survive in `gps/config.lua` with no reader. `Gps.Units`,
`Gps.UseMeasuredSpeed` and `Gps.AvgSpeed` are still live - they feed the
distance and ETA strings in `/gps diag`.

**Coexistence.** The entry claims `gps.route` through `akacross.claims` and
declares `supersedes = {'autobind'}`. autobind no longer claims anything, so
this resolves to owned whenever fastmap is loaded.


## Public API

```lua
local gpsM = require('fastmap.gps')

gpsM.isReady()                            --> bool (graph loaded)
gpsM.setDestination(x, y, z [, label])    --> ok, err
gpsM.setDestinationByName(query)          --> ok, matches|err   (table = ambiguous)
gpsM.routeToWaypoint()                    --> ok, err
gpsM.routeToPlayer(playerId)              --> ok, err
gpsM.routeToLast()                        --> ok, err
gpsM.clear()
gpsM.getRoute()                           --> { points, pointCount, totalDistance,
                                          --    remainingDistance, travelled, eta,
                                          --    nextTurn, label, destination, offRoute }
gpsM.onArrival(fn)  gpsM.onRecalculate(fn)
gpsM.diagnose()                           --> array of human-readable lines
```

`points` is an FFI `float[3n]` of x,y,z triples, not a Lua table.

## Measured performance

Host LuaJIT, this install's data, ped graph on:

| | Budget | Measured |
|---|---|---|
| Cold graph build | under ~5 s, never >4 ms in a frame | **11 ms total**, worst single slice **3.09 ms** (the configured budget) |
| Cached load | under ~300 ms | **3 ms** |
| Cross-map route (LS to SF) | under ~30 ms, chunked | **8.0 ms** in one go; chunked into **5 slices**, worst **2.26 ms** |
| Resident graph | stated figure | **1,671 KB** vehicle + **1,833 KB** ped = **3,504 KB**, all in FFI arrays |
| Cache file | - | 3,505 KB |

Route shape for LS to SF: 13,629 nodes expanded, 493 path nodes, pruned to 138
drawn points, 6,645 world units.

The in-game figures are higher, and a live capture showed why: 11,876
expansions spread over 941 ms, which is ~46 frames of exactly 256 expansions -
the old fixed clock-check interval. One chunk of 256 was already overrunning
the 3 ms budget, so each slice checked the clock once, found it late and
returned, never mind that `MaxExpandPerFrame` allowed ten times as much. The
chunk now sizes itself from how long the previous one took, bounded below by 64
and above by `MaxExpandPerFrame`, so a slow frame backs off and a fast one uses
its whole budget. The route log line reports `expanded over N slices (chunk C)`
so this is visible: a high slice count with a low chunk means the search is
being starved by the frame budget rather than by the size of the graph.

## Test plan

`luajit lib/fastmap/gps/test/gps_test.lua "/path/to/GTA San Andreas"` runs 120
assertions covering the file layout, the CSR graph, the cache round trip,
snapping, A* (whole and chunked), the one-way mapping, route post-processing,
the recalculation policy, POI folding and matching, and the whole controller
end to end. It needs no game and no MoonLoader.

In-game checks it cannot make:

**Los Santos to San Fierro, across the bridge.** `/gps san fierro` from Grove
Street. The route must cross the Gant Bridge rather than run down to the water,
and it must appear without a visible hitch. `/gpsdiag` reports the graph size
and the live route.

**Unreachable.** Pick a spot with no road connection to the mainland - a
rooftop, or the far offshore water - and `/gps <x> <y>`. Expect a clear
"unreachable: the destination is not connected to your road network" naming the
two flood-fill groups, immediately, with no search. (The host test asserts this
path with a real disconnected node.)

**Same-block hop.** `/gps unity station` from Pershing Square. Expect a handful
of points, tens of expansions, and no motorway detour - that is
`HighwayBiasDistance` doing its job.

**Lane offsetting, visually.** Open FastMap and zoom right in on a divided road
you are driving. The line should sit on your side of the centreline and swap
sides when you turn around and re-route. On a one-way street it should run down
the middle. If it is consistently on the wrong side, flip `Gps.LaneSide`.

If it is wrong only on motorways, do not reach for `LaneSide` - that is the lane
fields being read the wrong way up (see **Navi node orientation**), and it shows
up as the route taking the far carriageway rather than as an offset error. Run
`gps_test`: the carriageway-side check catches it directly, and no amount of
route-cost or reachability testing will, because swapping those fields transposes
the graph and every symmetric measure is blind to it.

**Trailing line.** The live leg is cut at the player's projection onto the
line, not at the vertex behind them - after pruning, a straight run is a single
segment that can be hundreds of units long, so cutting at the vertex left the
whole stretch already driven still painted ahead of the car.
`route.updateProgress` publishes that projection as `snapX/snapY` and both the
map layer and the 3D ribbon splice it in as their first point. `Gps.DimTravelled`
(off by default) decides only whether a faint trail is left behind.

**Spurious arrival.** Arrival is two direct distance tests - near the requested
destination, or near the last point of the polyline - and deliberately *not*
`remaining <= arrivalRadius`. `remaining` comes from the snap, and a bad snap
collapses it to nothing from anywhere on the map, which used to delete the
route with no arrival in sight and no recalculation (arrival is tested before
the recalculation policy). Relatedly, `updateProgress` only adopts its global
rescan when that rescan puts the player *inside* the corridor; taking it merely
because it was closer is what let a route passing near itself - the two
carriageways of a divided road, a cloverleaf, a road running under itself -
throw the cursor forward onto a much later segment.

**Stacked roads.** Drive the street under the elevated freeway past Idlewood
and route somewhere. The route must start on the street, not on the deck. Then
drive onto the deck and route again - it must start on the deck. Drop a
waypoint on a hill (Mount Chiliad is the extreme case) and check the route ends
on the road at the top rather than one far below it.

**Travel modes.** Get in a boat and route somewhere across water - the line
must follow the water, not the coast road. Get on a bicycle and route through a
one-way system - it should take the direct way. Get on a motorbike and it
should not.

**Recalculation, visually.** With a route active, deliberately turn off it.
Nothing should happen for `RecalcDebounce` seconds, then exactly one
recalculation. Changing lanes, overtaking, or driving under a flyover must
produce none at all. `/ab perf` shows whether the tick is costing anything.

**Waypoint bind.** Drop a map waypoint, press ALT+N. The route must appear
within a frame or two of the press - if it does not, the graph was not warm and
`Gps.WarmOnStart` is off or the loader failed (`/gpsdiag`).

**Missing path nodes.** Rename `data/Paths/NODES40.DAT` and restart. Expect a
logged, readable failure, GPS disabled cleanly, and no error at render time -
the GPS tab shows the reason and offers Retry.
