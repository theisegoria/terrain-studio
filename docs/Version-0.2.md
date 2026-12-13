# Terrain Studio 0.2 plan

**Proposed work.** The commands, formats and acceptance targets below describe future changes. The [roadmap](Roadmap.md) and [engine guide](Engine.md) describe the starting point. Keep the native macOS 27 SwiftUI app and `terrain-studio` on one offline StudioKit implementation. Resolve each prerequisite before starting its dependent feature. P0 covers the core workflow, followed by P1 integration and any P2 calibration.

## Add moving water, ground cover and caves

The [current landscape](Engine.md) uses integer priority-flood drainage, protected brush layers and a conservative export solve. `Hydrology.swift` and `Runtime/terrain_hydro.hpp` describe steady routing. `TerrainWriter.swift` exports a `.terrain` directory with a `version` 1 manifest, centimetre heights, three strata and a sampled glTF surface. Keep physical exports independent of the optional learned preview.

Document additive bundle changes in `BUNDLE_FORMAT.md` and host behaviour in `DEFORMATION_CONTRACT.md`. Retain the existing integer major version and specify a minor revision field for optional files after testing old readers. Omit new fields and preserve the original bytes when exporting without new features. Include sizes and CRCs for new arrays. Define unit conversions once for the app, `terrain-studio` and portable readers.

### 0.2-P0-1 · Deterministic transient water

**Implemented preview.** See the [deformation contract and measurements](DEFORMATION_CONTRACT.md) and [bundle format](BUNDLE_FORMAT.md). The app and CLI use the same C99 core as the host example. The remaining work includes game integration, broader settling fixtures and calibration of transport on real maps. The following targets describe the original plan.

First establish a reproducible top-down dig, its removed volume and the steady drainage comparison. Use steady routing to place initial rivers and lakes. Add `hydro_water_init`, `hydro_water_step(state, ground, region)` and `hydro_water_total` to the portable library. Persist optional `water_depth.u16`, `water_unit_m` and `water_step_s`. Default to 1 mm per unit and reject overflow above 65.535 m.

- Specify a fixed tick, stable flux gain, four signed 32-bit fixed-point outflows per cell, wide intermediates and exact rounding. Limit transfers to available depth and carry fractional remainders per cell. Derive the active region and neighbours deterministically. Use integer arithmetic, fixed iteration order and a single thread.
- Account for rain, springs, evaporation, edge inflow and water removed by digging. Track sediment separately from transient flow. If shallow water oscillates, freeze sub-threshold motion while retaining the water in the mass total.
- Require exact closed-system mass after each of 100,000 steps. Pin five scenario hashes across unoptimised, optimised and sanitised builds. Match full-grid results bit for bit for 100 random dig-and-flood cases. Check symmetric four-way flow on a flat plane and downhill travel on a 45° slope.
- Compare the settled lake and crater to priority-flood volume balance within one height quantum. Under steady rain target at least 95% coverage of reference river cells. Report steps per second on a 1,025 × 1,025 map with 128 × 128 active cells.

### 0.2-P0-2 · Plants and rocks

**Implemented preview.** See the [placement guide and measured fixture](Engine.md#plants-and-rocks), [1.2 bundle](BUNDLE_FORMAT.md) and [host contract](DEFORMATION_CONTRACT.md#plants-and-rocks). The kit accepts a tile subset. Editor refresh still evaluates the entire field. Game-specific assets and live host integration remain outside this preview.

After verifying protection, mask generation and bundle validation, add scatter layers with prototype IDs, radii, scale and yaw ranges. Combine density and clustering with height, slope, wetness, flow, sediment and user masks. Use multi-class Poisson sampling on 64 m tiles seeded by coordinates and layer seed. Resolve shared margins deterministically. Exclude excessive water depth, river setbacks and protected cells unless explicitly permitted.

Store classes, rules, seed and counts in `scatter/<layer>.json` with matching `.instances.f32` for XYZ, yaw and scale, `.class.u16` and `.cell.u32`. Preserve the support height with the instance. The host supplies meshes and decides when to remove or tip an instance after ground movement exceeds the documented threshold.

Require exact spacing across class and tile boundaries, zero exclusion violations and byte-identical repeat exports. Over regions larger than 100 times the expected area per instance, target counts within 5% of integrated density. A brush edit must leave all bytes outside affected tiles and margins unchanged. Include zero density and a radius larger than a tile.

### 0.2-P1-1 · Caves and overhangs

Extend the layer stack and glTF export with add and carve operations for spheres, boxes, polyline capsule tunnels and noise displacement, each carrying a material. Keep a narrow-band signed distance field in sparse 8³ bricks, default cell size 0.5 m. Use the height field elsewhere. Define `volume/bricks.json`, `volume/sdf.i16` and `volume/material.u8` here so a voxel importer can consume either the bricks or the exported mesh. Water and strata continue to use the height field. Exclude digs under overhangs from the contract.

Compare dual contouring with marching cubes and analytic spheres and capsules. Require distances within half a cell, exactly two incident faces per closed edge, convergence to analytic volume as cell size halves and byte-identical legacy exports with new layers disabled. Measure a three-cave viewport against a 60 fps target.

## Shared suite work

Define the three contracts first in a proposed `studio-suite` package with a C99 header, Swift utilities and conformance vectors. Pin each imported file by version and SHA-256. Test the vendored vectors here so this project can build independently. The work below is part of this tool’s 0.2 scope.

### 0.2-S1 · Local live link

Send `terrain_bundle` for an entire `.terrain` directory with simulation authority, or `terrain_scatter` for an independent presentation layer. Stage and verify every member before publishing one manifest ticket. Simulation changes need the authoritative host and its replication path. Add **Send to Game**, a channel picker, the last acknowledgement and optional send-on-save with a 500 ms debounce. Expose `terrain-studio link send <asset> --channel <name>`. Use a watched `StudioLink/<channel>` folder in per-user Application Support, with no network or socket. Aim for a visible change within one second.

Specify `STUDIOLINK.md`. Flush and atomically rename the staged asset before publishing its ticket the same way. Use sorted JSON `studiolink.ticket` schema 1 with sender identity, monotonically increasing 64-bit `seq`, tool and version, `assetKind`, stable `assetId`, relative path, byte count, CRC32, format version and authority. Retain at most 32 tickets per asset, removing only sender-owned data. The single-threaded `studiolink.h` receiver has no global state and exposes `sl_open`, `sl_poll` and `sl_ack`. The host validates the asset, chooses a frame boundary and returns applied or rejected with a reason. Only the authoritative host may accept simulation changes.

Test 1,000 tickets across two senders in per-sender order and 1,000 interrupted writes with zero incomplete published assets. Require rejection acknowledgements for CRC and version errors, bounded offline retention and no allocations after warm-up. Measure rename-to-poll latency at 60 Hz against a 100 ms target and report idle polling cost.

### 0.2-S2 · Benchmark history

**Shared benchmark preview.** The [local benchmark guide](Benchmarks.md) lists the implemented metrics and the remaining noise limitations. Each CLI can generate a combined offline board. Additional metrics and long-duration gates remain proposed.

Add `terrain-studio bench [--gate cpu|gpu|long] [--out file]`. Record erosion mass and timing, routing parity, solver and U-Net preview error and cost, water totals and throughput, scatter density and volume mesh quality. Document stable metric IDs in the README. Append one `studio.bench` schema 1 JSON record per metric to ignored `.bench/history.jsonl` with tool version, commit or `unknown`, dirty flag, UTC date, machine model, chip, memory, OS, gate, metric, value, unit, better direction, item, threshold and seed.

The proposed `studio-bench` command emits deterministic Markdown and standalone HTML with inline SVG trends, latest values, bounds and status. Separate machines and gates. Use the previous five clean runs per metric, median baseline and noise equal to 1.4826 times median absolute deviation with a floor of 1% of the baseline magnitude. Flag a worsening beyond three noise units, any threshold breach or any exact hash change. Show insufficient history explicitly. Let `--fail-on-regression` return a failing status.

Check every injected shift of at least four noise units on seeded histories. Target fewer than 1% false alarms across 100 noise-only series of 50 runs. Report misses and false alarms before adopting the rule. Test machine isolation, a single changed hash, absent metrics and renames via an alias map and byte-identical board regeneration.

### 0.2-S3 · Project envelope and persistent undo

The current `.terrainproject` is a flat JSON file. Keep its extension and embedded inputs. On first upgraded save, explain the change once and retain the original. Propose `version` 2 with an inline `suite` block and a project-specific companion directory for history and derived files. Define copy, rename and recovery behaviour before enabling migration. Keep export files independent of this directory.

Specify `STUDIO_PROJECT.md` with `studio.project` schema 1, project UUID, tool, tool format version, creating version and references by kind, role, relative path and SHA-256 of the file or folder manifest. Use CryptoKit for hashes. Identify stale references and offer explicit relinking.

Journal brush strokes, layer moves, protection masks, erosion settings, scatter rules and volume edits. Keep the authored layer order intact. Link external maps by hash. Store sequence, operation, parameters and before/after hashes in `history/journal.jsonl`, deduplicated bytes in `history/objects/<sha256>` and position in `history/head.json`. Integrate the window’s UndoManager and `terrain-studio history list|undo|redo|verify`. Verify by replaying from the oldest retained step. Editing after undo discards redo. Prune oldest images first at a default 2 GB budget. Undo changes pointers only for training runs and never removes datasets or exports.

Run 1,000 sequences of 50 edits covering at least five real operation kinds. Require byte-exact initial and final states after undo and redo across relaunch. Warn and ignore a torn final line, detect altered content and retain exact replay within the pruned range.

## Migration and release evidence

Write format specifications before changing writers. Generate small golden fixtures with the existing project and asset writers. Load them in new readers, check equivalent results with optional sections absent and reject malformed lengths and unsupported versions. `Project.read` in [Types.swift](../Sources/Kit/Types.swift) currently requires `version == 1`. Document the old reader’s rejection of a v2 project in a migration test. Provide and reopen a v1-compatible copy for representable content. Warn before omitting unsupported features.

Run the [release checks](Release.md), app and CLI fixtures, portable runtime tests and applicable hardware gates. Publish measured comparisons including failed targets, skipped gates and exact blockers. Keep the simpler reference as default when an approximation loses. List the pinned suite revision and observed feature status alongside the benchmark results. For comparisons needing an empirical limit, measure first and then allow 20% deterioration in the relevant direction. Keep hardware observations specific to the machine tested.
