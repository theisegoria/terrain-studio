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

The active rectangle encloses pending flows, changed cells and sources. Merge dirty bounds, examine one neighbour ring and include another ring for receiving water. Distant active cells can therefore cause extra work between them. State storage and scratch together use 46 bytes per cell. No allocation occurs inside a tick. For exact rollback save depths, pipes, rates, tick, totals, ground and bounds, or recompute bounds using a full-grid tick on restore.

## Reproduction and limitations

Run `./script/test_water.sh` for unoptimised, optimised and AddressSanitizer plus UndefinedBehaviorSanitizer checks. On an Apple M5 all three builds matched the five pinned depth-and-pipe hashes at tick 188. Closed mass was checked every tick over 100,000 steps on each of five small seeded grids. A hundred dig-and-spring trials matched full-grid depths and pipes at every step. Additional fixtures cover fourfold symmetry, a 45° slope, overflow and source accounting.

A one-cubic-metre lake beside a one-cell crater settled to 500 mm on each cell, the equal-floor volume-balance reference. The 65² rain fixture wetted 2,079 of 2,079 reference river cells, with 2,040 transferring whole millimetres. Uniform rain also wets non-river cells. The optimised run measured about 3,731 steps/s on 1,025² with a forced 128² region plus neighbour rings over 200 ticks. Results vary by hardware and load. These small cases do not establish agreement on arbitrary basins or physical accuracy.

The app and CLI replay up to 120 ticks from steady-state seeds with optional uniform rain. Use the host API for continuous play, local sources, evaporation and live digs. Project brush edits rebuild the initial terrain. The optional water raster preserves depth only. A 65² legacy export with water disabled matched the earlier CLI output byte for byte.

## Plants and rocks

The host resolves a prototype by layer and class ID. Keep the instance’s original Y and support cell even if the ground changes. After an authoritative edit, compare the current height in centimetres to the original Y rounded back to centimetres. If the absolute change exceeds the layer’s `displacementM`, remove the instance or tip it according to the host’s gameplay rules. Equality keeps the instance. The default is 0.15 m. Movement caused only by water has no effect on this ground-height test.

[terrain_scatter.h](../Runtime/terrain_scatter.h) is a self-contained C99 view. Check the bundle version, declared counts, CRCs and paths, then pass the three arrays to `terrain_scatter_init`. Retain their storage. Resolve each `terrain_scatter_read` result using the corresponding `rules.classes` entry. Call `terrain_scatter_displaced` with its current support height and the layer tolerance. The [portable fixture](../Tests/Runtime/scatter.cpp) exercises the exact threshold boundary.

## Caves and overhangs

The [optional 1.3 volume](BUNDLE_FORMAT.md#optional-caves-and-overhangs-in-13) changes the rendered surface. The height field still controls ground edits, erosion, drainage, strata, water depth and scatter support. A tunnel does not drain a lake. A ledge does not lift a plant. Check placements near entrances and remove or reposition conflicting instances in the host.

Digs beneath overhangs, cave flooding and live volumetric collision updates fall outside this contract. If a host changes the underlying ground, rebuild the bricks and combined mesh from the updated raster and layer stack before using them together. Check the height and mesh checksums against the same manifest. For a host that needs a single-valued ground everywhere, export with the volume layers disabled.
