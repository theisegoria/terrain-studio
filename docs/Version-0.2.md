# Terrain Studio 0.2: targets and what was built

Most of this plan has been built. Each section starts with its current state and then keeps the original target, so the measurements can be compared with it. A target that was missed says so. The [changelog](https://github.com/theisegoria/terrain-studio/blob/main/CHANGELOG.md) lists what a user can do today, and the [roadmap](Roadmap.md) lists what comes next. The app and `terrain-studio` share one offline StudioKit implementation.

## Add moving water, ground cover and caves

The [current landscape](Engine.md) uses integer priority-flood drainage, protected brush layers and a conservative export solve. `Hydrology.swift` and `Runtime/terrain_hydro.hpp` describe steady routing. `TerrainWriter.swift` exports a `.terrain` directory with a `version` 1 manifest, centimetre heights, three strata and a sampled glTF surface. Keep physical exports independent of the optional learned preview.

Document additive bundle changes in `BUNDLE_FORMAT.md` and host behaviour in `DEFORMATION_CONTRACT.md`. Retain the existing integer major version and specify a minor revision field for optional files after testing old readers. Omit new fields and preserve the original bytes when exporting without new features. Include sizes and CRCs for new arrays. Define unit conversions once for the app, `terrain-studio` and portable readers.

### 0.2-P0-1 · Deterministic transient water

**Implemented preview.** See the [deformation contract and measurements](DEFORMATION_CONTRACT.md) and [bundle format](BUNDLE_FORMAT.md). The app and CLI use the same C99 core as the host example. A [deterministic session](DEFORMATION_CONTRACT.md#replay-a-cut-on-a-centimetre-map) carries water state between digs on procedural or imported ground, respects protected areas and cave footprints, and updates displaced scatter on export. Exact centimetre imports accept an optional projected origin with a [grid rotation and a WGS 84 UTM zone](BUNDLE_FORMAT.md#optional-grid-transform). `terrain-studio locate` converts between samples, projected metres and latitude and longitude. No datum shift or geoid model is applied. [Session files](DEFORMATION_CONTRACT.md#save-and-resume-a-session) resume a run byte for byte. [Six settling families](DEFORMATION_CONTRACT.md#settling-fixtures) now measure 136 cases. Three of them missed the one-quantum target by up to 3 mm, and a long trough keeps 1 mm of slope per cell. Surveyed field comparison remains open. The remaining work includes game integration and calibration of transport on real maps. The following targets describe the original plan.

The [local rates example](DEFORMATION_CONTRACT.md#local-sources-and-sinks) combines springs, cell rain overrides, edge inflow and evaporation with a dig. The Mac app and CLI save the rates and a C99 host can continue the same run.

An optional [still-pool pass](DEFORMATION_CONTRACT.md#level-still-pools) reduces the maximum rough-floor error to 1 mm and the terraced result to 10 mm. All eight high-rim channels reached the exact volume-balance level. Two original low-rim channels spilled water. Flooded relief still misses the proposed target by 3 mm. The ordinary tick is unchanged.

For a movable shoreline, the separate [Settle water operation](DEFORMATION_CONTRACT.md#settle-water-across-a-shoreline) reduced peak error to 1 mm on the 16 flooded relief cases and 6 mm on 18 independent relief maps. The original low-rim comparison still misses the 10 mm target by 5 mm. These results concern an explicit static edit. The live simulation and fixed-shore pass retain their previous limits.

First establish a reproducible top-down dig, its removed volume and the steady drainage comparison. Use steady routing to place initial rivers and lakes. Add `hydro_water_init`, `hydro_water_step(state, ground, region)` and `hydro_water_total` to the portable library. Persist optional `water_depth.u16`, `water_unit_m` and `water_step_s`. Default to 1 mm per unit and reject overflow above 65.535 m.

- Specify a fixed tick, stable flux gain, four signed 32-bit fixed-point outflows per cell, wide intermediates and exact rounding. Limit transfers to available depth and carry fractional remainders per cell. Derive the active region and neighbours deterministically. Use integer arithmetic, fixed iteration order and a single thread.
- Account for rain, springs, evaporation, edge inflow and water removed by digging. Track sediment separately from transient flow. If shallow water oscillates, freeze sub-threshold motion while retaining the water in the mass total.
- Require exact closed-system mass after each of 100,000 steps. Pin five scenario hashes across unoptimised, optimised and sanitised builds. Match full-grid results bit for bit for 100 random dig-and-flood cases. Check symmetric four-way flow on a flat plane and downhill travel on a 45° slope.
- Compare the settled lake and crater to priority-flood volume balance within one height quantum. Under steady rain target at least 95% coverage of reference river cells. Report steps per second on a 1,025 × 1,025 map with 128 × 128 active cells.

### 0.2-P0-2 · Plants and rocks

**Implemented preview.** See the [placement guide and measured fixture](Engine.md#plants-and-rocks), [1.2 bundle](BUNDLE_FORMAT.md) and [host contract](DEFORMATION_CONTRACT.md#plants-and-rocks). The kit accepts a tile subset. The editor [reuses unaffected placements](Engine.md#brush-edits-and-placement-reuse) after checking the physical masks. The CLI compares a refresh with a full solve down to the serialized bytes. Game-specific assets and live host integration remain outside this preview.

After verifying protection, mask generation and bundle validation, add scatter layers with prototype IDs, radii, scale and yaw ranges. Combine density and clustering with height, slope, wetness, flow, sediment and user masks. Use multi-class Poisson sampling on 64 m tiles seeded by coordinates and layer seed. Resolve shared margins deterministically. Exclude excessive water depth, river setbacks and protected cells unless explicitly permitted.

Store classes, rules, seed and counts in `scatter/<layer>.json` with matching `.instances.f32` for XYZ, yaw and scale, `.class.u16` and `.cell.u32`. Preserve the support height with the instance. The host supplies meshes and decides when to remove or tip an instance after ground movement exceeds the documented threshold.

Require exact spacing across class and tile boundaries, zero exclusion violations and byte-identical repeat exports. Over regions larger than 100 times the expected area per instance, target counts within 5% of integrated density. A brush edit must leave all bytes outside affected tiles and margins unchanged. Include zero density and a radius larger than a tile.

### 0.2-P1-1 · Caves and overhangs

**Implemented preview.** [Terrain 1.3](BUNDLE_FORMAT.md#optional-caves-and-overhangs-in-13) adds ordered spheres, boxes and polyline tunnels, sparse signed samples, per-surface materials, a full-resolution volume preview, a combined glTF export and the `volume-check` replay command. [Host limits](DEFORMATION_CONTRACT.md#caves-and-overhangs) keep all existing simulation on the height field. Seeded displacement works on every primitive. [Surface comparisons](BUNDLE_FORMAT.md#surface-and-measured-limits) cover Hermite dual contouring and an independent marching cubes reference. The [three-cave renderer](BUNDLE_FORMAT.md#three-cave-metal-measurement) met 180 of 180 paced offscreen camera deadlines on the test Mac. Live editing and display presentation still need separate measurement. The following targets describe the original plan.

Extend the layer stack and glTF export with add and carve operations for spheres, boxes, polyline capsule tunnels and noise displacement, each carrying a material. Keep a narrow-band signed distance field in sparse 8³ bricks, default cell size 0.5 m. Use the height field elsewhere. Define `volume/bricks.json`, `volume/sdf.i16` and `volume/material.u8` here so a voxel importer can consume either the bricks or the exported mesh. Water and strata continue to use the height field. Exclude digs under overhangs from the contract.

Compare dual contouring with marching cubes and analytic spheres and capsules. Require distances within half a cell, exactly two incident faces per closed edge, convergence to analytic volume as cell size halves and byte-identical legacy exports with new layers disabled. Measure a three-cave viewport against a 60 fps target.

## Shared suite work

Transport, benchmark and history code comes from the local `studio-suite` project. This tool includes its own copies and builds independently.

### 0.2-S1 · Local live link

**Available in the source preview.** [Studio Link 1.0](STUDIOLINK.md) supports whole `.terrain` folders and their scatter layers. Use the toolbar, the 500 ms send-on-save option or `terrain-studio link send`. [Pinned files](../script/studio-link-1.0.sha256) cover the Swift sender, editor integration, C99 receiver and checks. The full bundle is simulation data. Only the authoritative host should apply it. The presentation-only scatter option leaves out all terrain rasters.

The shared test host saw 1,000 ordered tickets from two senders. A separate test exercised 1,000 process exits at 28 points in publication, including incomplete temporary writes. No committed payload was missing or had an incorrect CRC. The 60 Hz polling test measured about 9 ms median and 20 ms maximum from the start of the marker rename to a returned ticket on this Mac. This excludes export and any subsequent host work. No allocator callbacks or direct header allocations were detected after opening. System library internals were outside the measurement.

### 0.2-S2 · Benchmark history

**Shared benchmark preview.** The [local benchmark guide](Benchmarks.md) lists the implemented metrics and the remaining noise limitations. Each CLI can generate a combined offline board. Additional metrics and long-duration gates remain proposed.

The original target was `terrain-studio bench [--gate cpu|gpu|long] [--out file]`. Only the `cpu` gate exists. Record erosion mass and timing, routing parity, solver and U-Net preview error and cost, water totals and throughput, scatter density and volume mesh quality. Document stable metric IDs in the README. Append one `studio.bench` schema 1 JSON record per metric to ignored `.bench/history.jsonl` with tool version, commit or `unknown`, dirty flag, UTC date, machine model, chip, memory, OS, gate, metric, value, unit, better direction, item, threshold and seed.

The standalone `studio-bench` command emits deterministic Markdown and standalone HTML with inline SVG trends, latest values, bounds and status. Separate machines and gates. Use the previous five clean runs per metric, median baseline and noise equal to 1.4826 times median absolute deviation with a floor of 1% of the baseline magnitude. Flag a worsening beyond three noise units, any threshold breach or any exact hash change. Show insufficient history explicitly. Let `--fail-on-regression` return a failing status.

Check every injected shift of at least four noise units on seeded histories. Target fewer than 1% false alarms across 100 noise-only series of 50 runs. Report misses and false alarms before adopting the rule. Test machine isolation, a single changed hash, absent metrics and renames via an alias map and byte-identical board regeneration.

### 0.2-S3 · Project history

**Available in the source preview.** The [portable project format](STUDIO_PROJECT.md) stores an optional versioned history block in each `.terrainproject` document. The window’s undo manager and `terrain-studio history` operate on the same saved cursor. The first edit offers to keep history. File links use relative paths and SHA-256 checks. Editing after undo discards the redo branch.

Paint a stroke or toggle a layer and reopen the saved project. The terrain bundle, water state and scatter exports stay separate.

The local history covers edits that change the document. A separate CLI export or training run is independent. Record an external model or dataset explicitly with a file or manifest reference. Updating a reference is an undoable action. The linked asset stays intact.

## Migration and release evidence

The history schema has its own version. Existing readers still see their usual fields and tool format version. Test each reader against the included plain sample and an upgraded copy. Older writers can drop unknown fields on save. To keep the original project, use `history extract --original` with a fresh output path. For an inspection folder, use `history unpack`.

Run `./script/test_history.sh` for CLI checks or pass both the new and old executable paths to compare readers. Run `STUDIO_HISTORY_LONG=1 swift test -c release --filter projectHistoryReplay` for 1,000 sequences of 50 edits. Each sequence checks intermediate payloads through undo, redo and reopening. The short suite checks corruption, partial journal recovery, pruning and unchanged source files after failed edits. The shared sources and tests are pinned in `script/studio-project-1.0.sha256`.

Run the [release checks](Release.md), app and CLI fixtures, portable runtime tests and applicable hardware gates. Publish measured comparisons including failed targets, skipped gates and exact blockers. Keep the simpler reference as default when an approximation loses. List the pinned suite revision and observed feature status alongside the benchmark results. For comparisons needing an empirical limit, measure first and then allow 20% deterioration in the relevant direction. Keep hardware observations specific to the machine tested.
