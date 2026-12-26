# Ground deformation and transient water

Use contiguous row-major centimetre heights and millimetre depths on a 1 m grid. Each integer millimetre represents one litre. A top-down cut removes the requested centimetres up to the available ground. Remove all standing water in the cut cell and account for it separately. The host enforces protected cells, removes sediment, then soil, then bedrock, and recomputes steady routing with `terrain_hydro::solve` when it needs new catchments. A transient tick moves water only.

At load use the optional water raster, or use the filled level minus ground times ten, with a minimum of 10 mm on threshold river cells. A zeroed raster gives a dry start. Use `Runtime/terrain_water.h` in a C99 or C++ host. See [the bundle specification](BUNDLE_FORMAT.md) for storage.

## Host loop

1. Pass a fresh `hydro_water_state`, side 2–4097 and a pointer to side² depths to `hydro_water_init`. The function copies the initial depth. Null means dry. Ground remains caller-owned. Do not shallow-copy owning state.
2. Call `hydro_water_source` to set per-tick rainfall, spring supply, evaporation and inflow on a cell. Each is unsigned millimetres. Only perimeter cells accept inflow. The boundary otherwise retains all water. To excavate, call `hydro_water_dig` with cell index and centimetres. It updates the ground, clears that cell’s pipes, returns the actual cut in centimetres and charges drained water to `removed`. Use `10 * cut` for litres of ground.
3. Call `hydro_water_step(&state, ground, hydro_water_auto())` once per 50 ms tick. Pass half-open bounds for any additional edits made directly to ground or depths. A full grid rectangle requests the reference path. Failure means invalid input or an unrepresentable depth. No depth, flow, counter or active-bound change commits on failure.
4. Compare `hydro_water_total` with initial litres plus `added` minus `evaporated` and `removed`. Call `hydro_water_destroy` when finished. See [crater.c](../Examples/Water/crater.c) for an example.

## Integer update

The four outgoing pipe values are signed 32-bit eighths of a millimetre per tick, ordered east, south, west, north. Surface head is ten times the ground height plus depth. For a head drop greater than 1 mm, request the drop in eighths plus the previous pipe’s low three bits. Clear inactive pipes. The ideal update is a four-neighbour diffusion stencil with gain 1/8, below the 1/4 nonnegative centre-weight limit. There is no momentum term. Subthreshold differences and unsplittable symmetric remainders may leave a shallow film.

When summed demand exceeds eight times depth, multiply each request by that budget in 64 bits, divide by summed demand and round down. Transfer the whole millimetres. The low bits carry each pipe’s fractional demand. Undistributed water stays in the cell. Read all heads before committing any new depths. Add sources after transport and cap evaporation at the available water. Computation is single-threaded in row-major order. No sediment moves in this phase.

The active rectangle encloses pending flows, changed cells and sources. Merge dirty bounds, examine one neighbour ring and include another ring for receiving water. Distant active cells can therefore cause extra work between them. State storage and scratch together use 46 bytes per cell. No allocation occurs inside a tick. For exact rollback or a later restart, [save a record](#save-and-resume-a-session) of depths, pipes, rates, tick, totals, ground and bounds.

## Reproduction and limitations

Run `./script/test_water.sh` for unoptimised, optimised and AddressSanitizer plus UndefinedBehaviorSanitizer checks. On an Apple M5 all three builds matched the five pinned depth-and-pipe hashes at tick 188. Closed mass was checked every tick over 100,000 steps on each of five small seeded grids. A hundred dig-and-spring trials matched full-grid depths and pipes at every step. Additional fixtures cover fourfold symmetry, a 45° slope, overflow and source accounting.

A one-cubic-metre lake beside a one-cell crater settled to 500 mm on each cell, the equal-floor volume-balance reference. The 65² rain fixture wetted 2,079 of 2,079 reference river cells, with 2,040 transferring whole millimetres. Uniform rain also wets non-river cells. The optimised run measured about 3,731 steps/s on 1,025² with a forced 128² region plus neighbour rings over 200 ticks. Results vary by hardware and load.

### Settling fixtures

Six seeded families run until no depth changes for 256 ticks. Mass is checked on every tick. Each reference is a volume balance or a flood fill computed in the test, independent of the pipe update. The level column is the largest difference in head on cells the reference leaves wet. The film column is the deepest water on cells it leaves dry. All three builds produced the same final depths and pipes.

| Family | Cases | Level (mm) | Film (mm) | Longest settle (ticks) |
|---|---:|---:|---:|---:|
| Lake beside a dug crater, areas 1 to 36 cells, unequal floors | 40 | 7 | 3 | 694 |
| Rough floor drowned from one side, 6² to 15² cells | 24 | 11 | 0 | 1,046 |
| Sloping beach with a shoreline, 8 to 23 cells long | 24 | 6 | 6 | 936 |
| Three terraced pools joined by one-cell sills | 24 | 13 | 0 | 2,613 |
| Rough 33² relief flooded, cut in eight cells and flooded again | 16 | 13 | 9 | 6,279 |
| Flat trough filled from one end, 16 to 128 cells long | 8 | 79 | 0 | 43,902 |

The crater and beach families met the original one-quantum target of 10 mm. The rough floor, the terraces and the relief missed it by up to 3 mm. The trough missed it by a wide margin. Flow stops when neighbouring heads differ by 1 mm, so a settled surface can keep a slope of 1 mm per cell. The 128-cell trough kept 126 mm from end to end. Expect that residual slope across any wide lake that fills from one side.

The relief family uses a four-neighbour flood fill, the connectivity of the pipes. `terrain_hydro::solve` spills across diagonals. Its level was lower on 4,214 of 15,376 cell comparisons, by up to 330 mm, and settled lakes stood up to 287 mm above it. A session seeded from the steady solve can therefore hold more water in a pit with a diagonal outlet than the drainage rasters show. The tests allow each measured limit to worsen by 20% and pin the six final-state hashes. These fixtures use synthetic ground. They do not establish physical accuracy or agreement on a surveyed basin.

The app and CLI replay up to 120 ticks from steady-state seeds with uniform rain and optional local rates. Use the host API for continuous play or changing rates during a run. Project brush edits rebuild the initial terrain. The optional water raster preserves depth only. A [session file](#save-and-resume-a-session) preserves the whole state.

### Level still pools

Call `hydro_water_level_pools(&state, ground, &report)` as a separate, explicit operation between ticks. All four source and sink rates must be zero on every cell. An invalid state, a missing ground or report pointer, or a nonzero rate returns zero and leaves the simulation unchanged. A successful call returns one, including when no pools qualify. In lockstep play every participant must request the operation at the same point in the edit sequence. The ordinary 50 ms tick remains unchanged.

The operation visits four-connected wet components in row-major seed order. It leaves moving pools alone. A pool is still when no wet cell has more than a 1 mm head advantage over a neighbour, including a dry one. Dry land separates pools. A pool already within 1 mm across its entire surface stays untouched.

For a still pool with a residual slope, divide its summed surface heads by its cell count. The quotient gives the lower target head in millimetres. Allocate one additional millimetre to as many eligible cells as the remainder requires, in breadth-first order with east, south, west, north neighbours. This tie break is deterministic and can be asymmetric. Require every cell to stay wet, depth to fit UInt16, and no boundary head to exceed a neighbouring dry floor by more than 1 mm. If the lower target or remainder cannot satisfy those conditions, leave the whole pool untouched. Never move water across a dry sill.

The pass uses integer arithmetic and reuses the existing delta and pending-pipe scratch buffers. It allocates nothing and visits the full grid in linear time. It clears outgoing fractions in adjusted pools. Ticks, rates, active bounds and accounting stay unchanged. Saving the resulting depths and pipes uses the existing record layout. The report counts levelled, already level, moving and constrained pools, cells changed, litres moved and peak head spread before and after on adjusted pools. The report describes one operation and is separate from the saved session.

In **Hydrology solve → Dig and flow**, pause and choose **Level still pools** with zero rain and no local rates. In `simulate`, append `--level-pools` after the other arguments to apply the pass once, after all ticks and digs, before saving. This option returns a JSON object with `simulation` for the ordinary water ledger and `leveling` for the operation report. Without it, the command still prints the ordinary ledger alone.

Open [StillPool.terrainproject](../Examples/Water/StillPool.terrainproject). In **Dig and flow**, select X 34, Z 32, set **Cut** to 1 cm and choose **Dig here** before the first tick. Run to the 120-tick limit. Record the depths at X 30 through 34 along Z 32, then level the pools. The last floor is 10 mm lower, so it should retain 10 mm more water when level.

For a repeatable pause at tick 100, run from the checkout with a Release CLI. With the installed app, set `cli="/Applications/Terrain Studio.app/Contents/MacOS/terrain-studio"` instead.

```sh
cli=.build/release/terrain-studio
out=$(mktemp -d "${TMPDIR:-/tmp}/pool.XXXXXXXX")
project=Examples/Water/StillPool.terrainproject
"$cli" simulate "$project" --ticks 100 --rain-mm 0 --dig 0,34,32,1 \
    --save-session "$out/After.terrainsession" --out "$out/Pool.terrain" --level-pools
"$cli" water-check "$out/Pool.terrain"
"$cli" simulate "$project" --ticks 120 --resume "$out/After.terrainsession" \
    --save-session "$out/Resumed.terrainsession"
```

The portable example isolates the same five cells. Compile from the checkout or mounted image with the command line developer tools installed. Continue in the same shell. The imported project takes its name from the file (`StillPool`), while the example is named `Still pool`. Compare the saved simulation states after the same dig and 100 ticks.

```sh
cc -std=c99 -O2 Examples/Water/level_pools.c -o "$out/pools"
"$out/pools"
"$out/pools" --height > "$out/StillPool.u16"
"$cli" import-height "$out/StillPool.u16" --out "$out/Rebuilt.terrainproject"
"$cli" simulate "$out/Rebuilt.terrainproject" --ticks 100 --rain-mm 0 --dig 0,34,32,1 \
    --save-session "$out/Rebuilt.terrainsession" --level-pools
cmp "$out/After.terrainsession" "$out/Rebuilt.terrainsession"
```

The dig drains 60 L. At tick 100 the host held 240 L in five depths of 48, 47, 46, 45 and 54 mm. Leveling moved 3 L into the lower cells. Depths of 46, 46, 46, 46 and 56 mm have a common surface elevation of 19,986 mm. The Studio also seeds unrelated rivers below the bank. Its ledger covers the full grid, with 550 L initially and 490 L after the dig. At tick 100, 19 other pools were moving, one was constrained and one was level. The embedded Debug and standalone Release commands produced byte-identical depth maps, sessions and resumed records at tick 120.

### Results on the settling fixtures

Each original final state was copied before the optional operation. The earlier hashes still apply to the ordinary tick. The tests pin seven additional results and check that a second pass changes nothing. The same digests and counts were observed with `-O0`, `-O2`, and AddressSanitizer with UndefinedBehaviorSanitizer.

| Family | Cases | Largest level error before → after (mm) | Pools adjusted |
|---|---:|---:|---:|
| Joined basins | 40 | 7 → 3 | 37 |
| Rough floor | 24 | 11 → 1 | 24 |
| Sloping beach | 24 | 6 → 6 | 12 |
| Terraced pools | 24 | 13 → 10 | 18 |
| Flooded relief | 16 | 13 → 13 | 0 |
| Original troughs | 8 | 79 → 17 | 8 |
| High-rim troughs | 8 | 63 → 0 | 8 |

The original 128-cell channels initially hold a 16 m column over a 1 m bed. The 9 m rim lets water escape. The narrow channel left 2,094 of 64,000 L outside the rim. The four-cell-wide one left 3,724 of 256,000 L outside. The original comparison assumes all water stays inside. Against the volume actually retained in each channel, every original trough reached its balance level within 1 mm. With a 20 m rim, no water escaped and the original volume comparison is exact.

Flooded relief still misses the 10 mm target. The quiet-tick test counts unchanged depth. A thin film can keep a head difference greater than 1 mm even when no full millimetre can move. All 55 wet components in these 16 cases failed the stricter stillness check. The operation leaves them for the tick solver. No surveyed shoreline or game network integration was evaluated.

### Settle water across a shoreline

The optional **Settle water** operation lets water spread across dry ground and drain shallow films. Call `hydro_water_settle(&state, ground, cycles, &report)` explicitly between ticks, with every source and sink set to zero. Keep all peers on the same cycle budget. The operation changes depths and pipes without advancing the clock. It represents static equilibration. Use the ordinary tick to animate flow, or **Level still pools** to hold a fixed shoreline.

The cycle count must be from one through `hydro_water_settle_limit(side)`. The limit is 8,388,608 divided by the cell count, rounded down and clamped to 1…64. The Studio uses this limit. A failed input check returns zero before changing the simulation. A successful call returns one, whether it reached a quiet cycle or exhausted its budget.

1. Apply the existing fixed-shore pass to qualifying pools.
2. In row-major order, visit each east and south edge once. Compare surface heights in integer millimetres. If they differ by at least two, move half the difference rounded down from the higher cell to the lower one. Cap by available water and remaining depth capacity. A dry upper cell cannot donate.
3. Walk each unvisited four-connected plateau of wet cells at exactly the same surface elevation. Select its highest adjacent wet donor and its lowest adjacent receiver with free capacity. Require the donor to stand above the plateau and the receiver below it. Transfer at most the smaller of the two height differences. Also cap by donor depth and receiver capacity. Every intermediate cell receives and releases the same volume. A dry cell can receive water but cannot relay it. Equal choices go to the first boundary neighbour encountered by the breadth-first walk in east, south, west, north order.
4. Repeat the edge and plateau passes in reverse seed order, visiting south edges before east. Stop if the complete cycle moved nothing.

Transfers take effect immediately. Every transfer reduces the summed gravitational potential of the water columns. Endpoints clear their pipe fractions and expand the active rectangle for subsequent ticks. The solver reuses the existing per-cell scratch space. A cycle is linear in the cell count. A remaining symmetric millimetre can move in just one direction, determined by traversal order. The ordinary tick retains its original symmetry and hashes.

The report counts completed cycles and litres moved by leveling, edge transfers and plateau relays separately. A litre may move multiple times, so these are work counts. Only the ledger represents stored volume. A quiet result means a full cycle moved no water. Full neighbours can still block a head drop. The last cycle records blocked edge visits separately. A limited result can be continued through the existing session format.

In **Dig and flow** pause before settling. Keep rain and all local rates at zero. The command `simulate --settle-water` applies the same operation after all ticks and digs. Select either `--settle-water` or `--level-pools` per invocation. The settling receipt contains `simulation` and `settling`. The other commands and saved formats are unchanged.

For a direct comparison, reopen [StillPool](../Examples/Water/StillPool.terrainproject), dig 1 cm at X 34, Z 32 and choose **Settle water** before the first tick. Inspect the water depth in the freshly cut cell. For a longer run, open the resulting session and continue ticking normally.

```sh
cli=.build/release/terrain-studio
out=$(mktemp -d "${TMPDIR:-/tmp}/settle.XXXXXXXX")
project=Examples/Water/StillPool.terrainproject
"$cli" simulate "$project" --ticks 0 --rain-mm 0 --dig 0,34,32,1 --settle-water \
    --save-session "$out/Settled.terrainsession" --out "$out/Settled.terrain"
"$cli" water-check "$out/Settled.terrain"
"$cli" simulate "$project" --ticks 12 --resume "$out/Settled.terrainsession" \
    --save-session "$out/Resumed.terrainsession"
cc -std=c99 -O2 Examples/Water/level_pools.c -o "$out/pools"
"$out/pools" --settle-water
```

The standalone C99 channel reached depths of 46, 46, 46, 46 and 56 mm after five cycles at tick zero. It moved 96 L across adjacent edges and 19 L across plateaus. The Studio holds the same 240 L in the channel and another 250 L elsewhere. Its full grid finished in seven cycles at tick zero with identical channel depths. The standalone Release and embedded Debug commands produced byte-identical snapshots, sessions and resumed records.

### Measurements with a movable shoreline

Run `script/test_water.sh` to reproduce the comparisons. The test copies each final state from the ordinary simulation, then applies up to 64 cycles. Each cell contributes its absolute depth difference from the same reference used for the ordinary tick. Wet columns below show the peak error where the reference contains water. Dry columns show maximum film depth on nominally dry ground. The count of worse cells compares the same locations before and after the edit. Quiet counts cases that finished a whole cycle without a transfer.

| Family | Cases | Wet (mm) | Dry (mm) | Sum of absolute errors (mm) | Worse cells | Quiet |
|---|---:|---:|---:|---:|---:|---:|
| Joined basins | 40 | 7 → 2 | 3 → 1 | 2,378 → 702 | 94 / 1,292 | 40 |
| Rough floor | 24 | 11 → 1 | 0 → 0 | 6,170 → 1,026 | 127 / 2,301 | 24 |
| Sloping beach | 24 | 6 → 0 | 6 → 0 | 1,336 → 0 | 0 / 1,604 | 24 |
| Terraced pools | 24 | 13 → 3 | 0 → 1 | 3,662 → 966 | 2 / 1,020 | 22 |
| Flooded relief | 16 | 13 → 1 | 9 → 1 | 20,167 → 4,927 | 3 / 15,376 | 13 |
| Original troughs | 8 | 79 → 15 | 0 → 0 | 27,282 → 5,349 | 80 / 1,200 | 6 |
| High-rim troughs | 8 | 63 → 0 | 0 → 0 | 26,600 → 0 | 0 / 1,200 | 8 |
| Independent relief | 18 | 14 → 6 | 14 → 6 | 19,082 → 4,631 | 8 / 13,650 | 13 |

The independent relief tests use a different seed, six grades and roughness ranges on each of 17 × 17, 25 × 25 and 41 × 41 maps, and 750 mm initial depth per interior cell. They compare against four-neighbour priority flood. The solver was frozen before evaluating this set. The ordinary tick and fixed-shore correction both left a peak error of 14 mm.

The lower total error comes with local regressions. A terraced pool can leave 1 mm on a previously dry cell. The original low-rim comparison still assumes water that spilled out remains in the channel. Twelve cases reached the cycle limit without a quiet cycle. A quiet result guarantees neither a global minimum nor matching the eight-neighbour drainage map. These synthetic tests do not establish field accuracy.

## Local sources and sinks

In **Hydrology solve → Dig and flow**, set the uniform rain and choose **Reset**. Select the sample with the map or X and Z controls. Choose **Cell rates…**, set the desired amounts and choose **Apply**. Purple dots mark edited cells. **Local rates** lists their coordinates, including on a downsampled preview. **Clear** restores the selected cell to uniform rain. **Clear cell rates** removes all overrides. Rates are fixed once the first tick starts. **Reset** clears the water changes and digs, retains the configured rates and unlocks editing. Save the session before resetting if you need to continue it.

The overview is at most 129 × 129 pixels. On larger grids, each pixel shows the deepest water among cells you can dig. In dry areas a cut without surviving support takes priority over an exclusion, then a surviving support point, then the terrain. The elevation, depth and permission to dig always refer to the exact selected cell. A dry cell can share a blue pixel with a narrow pool.

Each option takes `x,z,mm`. Coordinates are zero-based samples from the north-west corner. Amounts are whole millimetres per 50 ms tick. Over a one-square-metre cell, 1 mm is 1 L.

| Flag | Range | Effect |
| --- | ---: | --- |
| `--rain-at` | 0–10 | Replaces the uniform rain at the cell. Set it to zero to shelter a cell. |
| `--spring` | 0–65535 | Adds water locally, including on interior cells. |
| `--inflow` | 0–65535 | Adds river water at a perimeter cell. |
| `--evaporate` | 0–65535 | Removes up to this much water after flow and supply. A dry cell loses nothing. |

Combine different rates at one cell or repeat a flag at different cells. A duplicate value for the same flag and cell is rejected. A rain override equal to the uniform rate is redundant and is removed. A step exceeding 65,535 mm of depth fails without advancing the session. The ledger reports actual evaporation, which can be lower than its configured limit.

Try this from the folder containing `Examples` with `terrain-studio` on your PATH.

```sh
base=${TMPDIR:-/tmp}
out=$(mktemp -d "${base%/}/River.XXXXXXXX") && (
  set -e
  project=Examples/Sample.terrainproject
  terrain-studio simulate "$project" --ticks 12 --rain-mm 1 \
    --spring 110,128,35 --evaporate 110,128,3 --rain-at 110,128,0 \
    --inflow 0,128,6 --dig 4,110,128,15 --save-session "$out/Half.terrainsession"
  terrain-studio simulate "$project" --ticks 24 --resume "$out/Half.terrainsession" \
    --out "$out/River.terrain" --save-session "$out/End.terrainsession"
  terrain-studio water-check "$out/River.terrain"
  echo "$out"
)
```

Run [check_cell_rates.sh](../Examples/Water/check_cell_rates.sh) with the path to the CLI to reproduce the checks. The script compares a continuous run against the resumed snapshot, ledger and session. It compiles [cell_rates.c](../Examples/Water/cell_rates.c) three ways and advances the first checkpoint to the second with the C99 runtime. Use two checkpoints from the same project with no additional digs between them.

On 15 December 2026, the 257² example supplied 1,586,136 L, evaporated 72 L, drained 61 L through the cut and ended with 8,531,153 L. From tick 12 through tick 24, the host verified the balance at every tick and reproduced all 1,849,440 bytes of the water record at `-O0`, `-O2` and with AddressSanitizer and UndefinedBehaviorSanitizer. This checks repeatability on generated terrain. Water transport on a surveyed site still needs calibration.

## Replay a cut on a centimetre map

Use fresh output paths. The example uses a generated landscape and an illustrative origin in metres. It does not require a survey or a network connection.

```sh
swift build -c release
t=.build/release/terrain-studio
"$t" export Examples/Sample.terrainproject --out Source.terrain
"$t" import-height Source.terrain/height.u16 --origin-m 600000,6100000,-120 --out Grid.terrainproject
"$t" scatter Grid.terrainproject --rules Examples/Forest.json --out Forest.terrainproject
"$t" volume Forest.terrainproject --rules Examples/ThreeCaves.json --out Area.terrainproject
"$t" simulate Area.terrainproject --ticks 24 --rain-mm 1 \
  --dig 6,6,60,15 --dig 12,6,60,1 --dig 20,8,8,40 --out Cut.terrain
"$t" water-check Cut.terrain
"$t" scatter-check Cut.terrain
"$t" volume-check Cut.terrain
```

Each `--dig` gives the elapsed tick, X, Z and requested centimetres. Tick 0 precedes the first step. Supply at most 512 cuts in time order. Equal ticks preserve argument order. The last tick is inclusive. The session starts from priority-flood water, even if the source project has transient water disabled or a different tick count. Rain defaults to the project's rate and may be overridden with 0–10 mm per tick. A tick advances 50 ms of simulation. The sheet makes no frame-rate guarantee. Select a cell on its sampled map or use X and Z for a precise address. With a [grid reference](BUNDLE_FORMAT.md#optional-grid-transform), `--dig-at tick,easting,northing,cm` cuts the sample nearest to a projected position. It shares the tick ordering and the 512-cut limit with `--dig`. Pause to edit, then advance. Changing rainfall requires Reset.

A dig drains the selected cell, clears its pipes and removes sediment, then soil, then bedrock down to zero. Neighbours retain their previous state. A zero-height cell does nothing. Protected cells and the conservative horizontal footprints of active cave layers reject edits. Each sphere, box or tunnel segment has a rectangular exclusion extending beyond its XZ bounds by its noise amplitude, three volume grid spacings and one metre of interpolation support, rounded outwards. Water remains a single surface over the underlying height field. Cave interiors have no separate flow state.

Scatter is generated once from the initial water. Each support keeps its original ground height. A cumulative drop strictly greater than the layer tolerance displaces the instance once. Surviving instances follow the new ground with unchanged XZ coordinates, class, yaw, scale and relative ordering. The initial density estimate is retained. Flooding alone does not remove instances. No automatic repopulation occurs. Snapshots recompute steady drainage, strata, surviving scatter and the optional volume mesh around the edited ground. The [manifest](BUNDLE_FORMAT.md#exact-centimetre-sources-and-local-reference) stores cumulative accounting. It omits the edit history, so keep the command for exact replay or [save the session](#save-and-resume-a-session).

A release run on the 257² example above started with 6,945,150 L. Rain supplied 1,585,176 L, cuts drained 28 L and the final raster held 8,530,298 L. The three cuts removed 560 L of ground across two cells. One of 1,231 supports was displaced. The cave mesh contained 273,572 triangles across a field with 153 bricks. Both runs matched across all 21 files. A cut at (128,91) was rejected before writing a destination. These checks use synthetic ground and do not establish accuracy on a surveyed catchment. A 65² legacy export with water disabled matched the earlier CLI output byte for byte.

## Save and resume a session

`hydro_water_save` writes the state and the caller's ground to a buffer of `hydro_water_save_size(side)` bytes. `hydro_water_load` fills a fresh state and a side² ground array from that buffer. A loaded state continues exactly as the saved one would have, so an interrupted run and an uninterrupted run agree on every later tick. A failed load leaves the state zeroed and the ground untouched. See [resume.c](../Examples/Water/resume.c).

All fields are little endian on every host. The record is 64 + 28 × side² + 4 bytes.

| Offset | Field |
|---:|---|
| 0 | `HWS1` |
| 4 | Version 1, unsigned 32-bit |
| 8 | Side, unsigned 32-bit |
| 12 | Zero, unsigned 32-bit |
| 16 | Active bounds x0, z0, x1, z1, signed 32-bit. All zero when nothing is active |
| 32 | Ticks, added, evaporated and removed, unsigned 64-bit |
| 64 | Ground in centimetres, unsigned 16-bit per cell |
| then | Depth in millimetres, unsigned 16-bit per cell |
| then | Four pipe values per cell, signed 32-bit, ordered east, south, west, north |
| then | Rain, spring, evaporation and inflow per cell, unsigned 16-bit |
| end | IEEE CRC-32 of every preceding byte, unsigned 32-bit |

Loading rejects another version, a length that does not match the side, a failed checksum, bounds outside the grid and inflow on an interior cell. Scratch buffers are rebuilt and are not stored.

The app and CLI wrap that record in a `.terrainsession` file. In **Dig and flow**, choose **Save session…** and later **Open session…** on the same project. On the command line, `--save-session` writes the state after the last tick and its cuts, and `--resume` continues from it. `--ticks` and every cut keep their absolute ticks. A resumed command accepts cuts from the saved tick onwards. They apply after the cuts already saved at that tick. Omit `--rain-mm` or repeat the saved rate. Give `--out`, `--save-session` or both.

```sh
"$t" simulate Area.terrainproject --ticks 12 --rain-mm 1 \
  --dig 6,6,60,15 --dig 12,6,60,1 --save-session Half.terrainsession
"$t" simulate Area.terrainproject --ticks 24 --resume Half.terrainsession \
  --dig 20,8,8,40 --out Resumed.terrain
diff -r Cut.terrain Resumed.terrain
```

| Offset | Field |
|---:|---|
| 0 | `TERRSESS` |
| 8 | Version 1 for uniform rain or 2 for local rates, unsigned 32-bit |
| 12 | Side, rain in millimetres per tick, digs, initial instances, displaced instances, unsigned 32-bit each |
| 32 | Initial water and excavated ground in litres, unsigned 64-bit each |
| 48 | SHA-256 of the project |
| 80 | The water record above |
| end | IEEE CRC-32 of every preceding byte, unsigned 32-bit |

The hash covers the project's canonical JSON without its name, the `overlay.` display values and the three authoring water controls. Any other change to the project refuses the session. On resume the tool rebuilds the source ground, exclusions and scatter from the project, then checks the record against them. Ground may only be lower than its source and only outside exclusions. Soil and sediment are recomputed from the total cut. The rates, supplied water, excavated volume, dig count, displaced count and water balance must all agree. The 120-tick limit counts ticks before and after the pause. The file holds the state and no edit history. It records local grid data only and no file paths.

Version 2 uses the same 80-byte header and the same embedded `HWS1` record. Rates are restored from the per-cell entries in that record. At least one cell must differ from the uniform default in version 2. Version 1 rejects such differences and keeps its original layout and bytes for uniform sessions. The CLI rejects local rate flags together with `--resume`. The [snapshot manifest](BUNDLE_FORMAT.md#local-water-rates) lists the rates separately for host inspection.

On the 257² example, stopping at tick 12 and resuming to tick 24 reproduced all 21 files of the uninterrupted `Cut.terrain` byte for byte. The session file was 1,849,524 bytes. On a 65² fixture with a protected area, a cave footprint and scatter, pauses at ticks 0, 1, 3, 6, 7, 10 and 12 of 12 each reproduced every exported file and the final session file. So did a run in three segments that divided the cuts of one tick between two commands. The portable test resumed 60 seeded runs with springs, evaporation, edge inflow and digs. It compared depths, pipes, rates, bounds, counters and ground over 6,532 later ticks in unoptimised, optimised and sanitised builds. Flipping a bit in each of the 1,076 bytes of a small record made every load fail.

## Plants and rocks

The host resolves a prototype by layer and class ID. Keep the instance’s original Y and support cell even if the ground changes. After an authoritative edit, compare the current height in centimetres to the original Y rounded back to centimetres. If the absolute change exceeds the layer’s `displacementM`, remove the instance or tip it according to the host’s gameplay rules. Equality keeps the instance. The default is 0.15 m. Movement caused only by water has no effect on this ground-height test.

[terrain_scatter.h](../Runtime/terrain_scatter.h) is a self-contained C99 view. Check the bundle version, declared counts, CRCs and paths, then pass the three arrays to `terrain_scatter_init`. Retain their storage. Resolve each `terrain_scatter_read` result using the corresponding `rules.classes` entry. Call `terrain_scatter_displaced` with its current support height and the layer tolerance. The [portable fixture](../Tests/Runtime/scatter.cpp) exercises the exact threshold boundary.

## Caves and overhangs

The [optional 1.3 volume](BUNDLE_FORMAT.md#optional-caves-and-overhangs-in-13) changes the rendered surface. The height field still controls ground edits, erosion, drainage, strata, water depth and scatter support. A tunnel does not drain a lake. A ledge does not lift a plant. Check placements near entrances and remove or reposition conflicting instances in the host.

Digs beneath overhangs, cave flooding and live volumetric collision updates fall outside this contract. If a host changes the underlying ground, rebuild the bricks and combined mesh from the updated raster and layer stack before using them together. Check the height and mesh checksums against the same manifest. For a host that needs a single-valued ground everywhere, export with the volume layers disabled.
