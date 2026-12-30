# Terrain bundles 1.0 through 1.3

A 1.0 export has the original `version: 1` manifest, no minor field and no transient raster. All ground, drainage and mesh files keep their [existing meanings](Engine.md). Width and height count one-metre grid samples, row major with X increasing first. Ground units are centimetres, unsigned little endian.

Opting into transient water adds `versionMinor: 1` to that manifest. Read `water_depth.u16` as width × height unsigned little-endian depths above the ground, one millimetre each. The manifest records `water_unit_m` (0.001), `water_step_s` (0.05), `water_ticks` (authoring steps before export), `water_bytes` and `water_crc32` (unsigned decimal IEEE CRC-32 of those bytes). Reject malformed lengths and checksums, other major versions or unsupported units. Reject depths above 65.535 m. A reader that only renders the static terrain may ignore these additions.

This is an initial state for a game. Start with empty pipe accumulators. Exact resumption mid-simulation also needs the pipe values and rates. A [session record](DEFORMATION_CONTRACT.md#save-and-resume-a-session) outside the bundle carries them.

## Optional scatter in 1.2

Active scatter layers select `versionMinor: 2`. The legacy height, drainage, mesh and optional water members retain their existing encoding. Without active scatter, the exporter omits every scatter key and file. In the absence of volume layers this retains the original 1.0 or 1.1 layout.

The `scatter` array in the manifest lists layer IDs, counts and member descriptors with relative path, byte count and unsigned IEEE CRC-32. Each layer ID uses lowercase ASCII letters, digits, underscores and hyphens. Within `scatter/` each ID names four files.

| Suffix | Record |
|---|---|
| `.json` | Schema version, tile size, layer rules, classes, seed, counts and integrated density |
| `.instances.f32` | Five little-endian floats per instance in order X, Y, Z, yaw in radians, uniform scale |
| `.class.u16` | Little-endian zero-based index into that layer’s class array |
| `.cell.u32` | Little-endian row-major support sample index, Z × width + X |

The three arrays share record order. The support sample's centimetre height converted to metres supplies Y. Hosts use the class prototype ID to resolve their own meshes. Scatter itself leaves the glTF unchanged. See [the deformation contract](DEFORMATION_CONTRACT.md) for displacement behaviour.

## Optional caves and overhangs in 1.3

[Example rules](../Examples/Caves.json) add a round outcrop and a box ledge, then cut a winding tunnel and a chamber. Use fresh output paths. The first command replaces the project’s volume stack in a new editable copy. If the input already saves history, this registers a single undoable edit in the copy. Set its output extension to `.terrain` to export directly.

```sh
terrain-studio volume Examples/Sample.terrainproject --rules Examples/Caves.json --out Caves.terrainproject
terrain-studio export Caves.terrainproject --out Caves.terrain
terrain-studio volume-check Caves.terrain
```

`volume-check` verifies lengths and checksums, rebuilds the field from the exported centimetre raster and active rules, and compares the index, signed samples, materials and combined mesh. Use `water-check` and `scatter-check` separately when those features are enabled.

### Authoring rules

The optional project key `volume` contains the same object as the rules file. Choose `cellM` from 0.25, 0.5, 1 or 2 metres. The file default is 0.5 m. For a new stack the editor suggests 0.5 m on small maps, 1 m on the 257-sample demo or 2 m on larger maps to leave room for steep faces. The ordered `layers` array holds up to 32 entries. A layer has an `operation` of `add` or `carve`, a `shape`, a `material` slot from 1 through 255 and a `points` array of [X, Y, Z] world positions in metres with Y up. Omitting `enabled` turns the layer on.

| Shape | Points | Size |
|---|---|---|
| `sphere` | One centre | `radius` |
| `box` | One centre | `halfExtents` along X, Y, Z |
| `tunnel` | 2–32 successive centres | `radius` shared by all capsule segments |

Keep successive points at least one micrometre apart and centre heights within ±1,024 m. Radii and half extents range from half a cell to 128 m. Keep the full shape at least one cell inside the map perimeter in X and Z. Features close to the sampling limit can disappear or change topology. Use several cells across a passage and inspect the result at export resolution.

The preview and exporter limit the map span to 512 volume cells per side, candidate bricks to 4,096, estimated evaluation cost to 48 million units (one per primitive or segment plus eight for each displaced layer at each candidate node) and the mesh to 900,000 vertices and 900,000 triangles. Increase the cell size or reduce the terrain extent if these limits are exceeded. A stack with no enabled layers retains all previous bundle bytes. An active stack with no changed dense samples fails export.

### Displacement and reconstruction

New stacks may store `mesher` as `dualContouring` or `surfaceNets`. The index in `volume/bricks.json` repeats this optional field. If the field is missing, the mesher uses surface nets. New editor stacks select dual contouring. The binary sample arrays, material slots, checksums, glTF structure and transport file list keep their 1.3 encodings. Older tools can still display the combined mesh. Use a current reader for editing or exact replay of the new recipes.

The index also records `"topology":"separateFans"` on new exports. This selects a separate vertex for each disconnected surface patch in a cell. The editing project needs no new setting. When verifying an existing archive that lacks this key, `volume-check` uses the original single vertex per cell and checks the exact earlier mesh bytes. Re-exporting a project uses the new rule, so rebuild any derived mesh caches. Projects with no active volume layers keep their previous output.

Any sphere, box or tunnel can include a `noise` object with `amplitudeM`, `wavelengthM` and an unsigned 32-bit `seed`. For example, `"noise":{"amplitudeM":0.8,"wavelengthM":4,"seed":73}` displaces a surface by at most 0.8 m. Amplitude must be positive and no larger than 16 m or half the smallest radius or half extent. Wavelength ranges from two cells to 256 m. Include the amplitude in the perimeter clearance. Omit the object for a smooth primitive. Disabled layers contribute no displacement.

At each world-space sample, divide the position in metres by the wavelength. Evaluate seeded 3D value noise at the eight surrounding integer coordinates. Interpolate first in X, then Y, then Z with the quintic weight `t³(6t² − 15t + 10)`. Subtract the noise value times the amplitude from the primitive distance before applying the ordered addition or carving operation. This displaces the implicit surface on either operation. As with any overlap, the result need not be a Euclidean distance. The stored samples and mesh are authoritative for consumers. To reproduce the lattice values, use unsigned 32-bit words with wrapping multiplication, logical shifts and two’s-complement conversion of negative coordinates. The [Swift implementation](../Sources/Kit/VolumeNoise.swift) uses these operations.

```text
a = seed XOR (x × 0x9e3779b1) XOR (y × 0x85ebca77) XOR (z × 0xc2b2ae3d)
a = (a XOR (a >> 16)) × 0x7feb352d
a = (a XOR (a >> 15)) × 0x846ca68b
a = a XOR (a >> 16)
value = Double(a) × (2 / 4294967295) − 1
```

### Reading the field

An active stack selects `versionMinor: 3`. The existing centimetre raster, drainage, strata, water and scatter files keep their original meaning. The root `meshStep` is now the volume spacing in metres, which can be fractional. The `--mesh` option does not apply to this mesh. The `volume` object contains `schemaVersion` 1, `cellM`, `brickSide` 8, `brickCount`, `denseBrickCount`, `vertices`, `triangles`, `heightCRC32` over `height.u16`, `meshBytes` and `meshCRC32` over `scene.gltf`, and an ordered `members` array. Each member gives `path`, `bytes` and unsigned IEEE `crc32` over the file bytes.

| Member in order | Contents |
|---|---|
| `volume/bricks.json` | `schemaVersion` 1, `cellM`, `brickSide` 8, `unitsPerCell` 8192, `bandCells` 3, ordered active `layers` and `bricks` |
| `volume/sdf.i16` | 512 little-endian signed 16-bit values per dense brick |
| `volume/material.u8` | 512 unsigned material slots per dense brick |

Read the signed brick `index` as [bx, by, bz]. Records sort by Z, then Y, then X. Each local node [x, y, z] lies in 0…7. Its world position equals `(8 × index + local) × cellM`. Use floor division for negative coordinates. A dense brick has a `firstSample` equal to 512 times its zero-based dense ordinal. Read sample `i = firstSample + x + 8 × (y + 8 × z)` at byte offsets `2 × i` in the signed file and `i` in the material file. A uniform saturated brick instead supplies `constant` (−24576 or 24576) and `material` with no array storage. Honour these records to preserve solid interiors and deep cavities.

For an absent brick, use the unedited field with material 0. Bilinearly interpolate `height.u16` at world X and Z, convert to metres and subtract that height from world Y. Clamp X and Z at the map edge for boundary samples. This base value measures vertical separation and can overestimate distance on slopes. At edited nodes, start from the same base and combine each shape's signed distance in order. Addition takes the minimum of the current value and the shape distance. Carving takes the maximum of the current value and the negated shape distance. A strict change sets the layer's material. Ties retain the previous value and slot.

Divide by `cellM`, clamp to ±3 cells, multiply by 8192 and round to nearest with ties away from zero. Zero and negative codes denote solid. Multiply a stored code by `cellM / 8192` to recover metres. This narrow band supports local interpolation and sign tests. Use conservative collision handling near slopes, overlaps and saturated regions.

### Surface and measured limits

`scene.gltf` contains a single combined surface with embedded Float32 XYZ positions and UInt32 triangle indices grouped by material. Read `extras.materialSlot` on each material to recover the original slot. Slot 0 is ground. The three example colours repeat for additional slot IDs. The preview uses the same ground solve, surface and colours. The height profile remains a ground-only view.

Dual contouring reconstructs Hermite data from the quantised field. Each crossed edge supplies a linearly interpolated zero and a normal interpolated from central differences at both endpoints. With unit normals `n`, local intersections `p` and their centroid `c`, solve the three-variable quadratic error function `Σ(n·(x−p))² + 0.01 |x−c|²`. Clamp each component to [1/1024, 1−1/1024] inside the cell to avoid coincident vertices. Surface nets use the centroid directly. Both methods connect the four cells around a sign change and split ambiguous faces around the solid corners.

A cell may contain several separate patches. For each cube face with two crossed edges, join them. If all four edges cross, pair them around the two solid corners. Collect each connected loop of crossings into a separate fit, using only its own intersection points and normals. In cells with several loops, limit each fitted vertex's displacement from its centroid to 45% of the distance to the nearest other centroid. This leaves separation even if two fitted vertices would otherwise clamp to the same corner. Neighbouring cells choose vertices by the shared crossing edge, regardless of material or brick.

The map perimeter remains open. The [marching cubes reference](../Tests/KitTests/MarchingCubesReference.swift) independently generates all 256 sign cases using cube-face connectivity. It shares edge vertices between cells and triangulates each crossing loop. Tests compare both methods on the same isolated closed sphere and capsule, using a 3.2 m radius and a 6 m capsule segment. Every tested closed edge had two oppositely wound incident triangles. The maximum vertex error measures the greatest distance to either analytic surface.

| Method | Cell size | Sphere volume (m³) | Capsule volume (m³) | Maximum vertex error (m) |
|---|---:|---:|---:|---:|
| Dual contouring | 1 m | 138.747 | 331.797 | 0.097038 |
| Dual contouring | 0.5 m | 137.667 | 330.829 | 0.026931 |
| Dual contouring | 0.25 m | 137.357 | 330.391 | 0.006926 |
| Marching cubes | 1 m | 129.243 | 318.373 | 0.037945 |
| Marching cubes | 0.5 m | 135.255 | 327.301 | 0.009447 |
| Marching cubes | 0.25 m | 136.757 | 329.541 | 0.002419 |
| Analytic | — | 137.258 | 330.278 | 0 |

Both methods converged on these fixtures. Dual contouring yielded smaller volume errors. Marching cubes placed individual vertices closer to the curved surfaces. The signed samples themselves were within 0.000031 m of the analytic sphere and capsule distances at 0.5 m spacing inside the narrow band. Inspect thin features and complex intersections separately.

### Repeating the cave checks

Run `swift test -j 2 --filter volume` for signed distances, seeded displacement, topology, preview, compatibility and corruption tests. The tests compare the edge groups for all 256 cube sign patterns with the independent marching cubes reference. At each mesh vertex the neighbouring triangles must form one connected fan, a cycle inside the map or a path on the perimeter. Edge counts alone missed the pinches in these two sample exports.

| River valley example | Bricks | Vertices | Triangles | Paired edges | Pinched vertices before → after |
|---|---:|---:|---:|---:|---:|
| [Caves](../Examples/Caves.json), surface nets | 37 | 133,753 | 265,872 | 397,990 | 76 → 0 |
| [ThreeCaves](../Examples/ThreeCaves.json), dual contouring | 153 | 137,597 | 273,568 | 409,534 | 102 → 0 |

The sizes are from the exact drainage rule of December 25, 2026. The pinched vertices were counted before it, on meshes with two more vertices.

Both exported glTF files had 1,636 open map perimeter edges, opposite winding on every paired edge, no degenerate triangles and no duplicate vertex positions. The signed sample and material files were byte-identical to the earlier exports. Both earlier archives also passed exact replay with the updated CLI. The audit checks mesh connectivity. It cannot rule out intersections between unrelated triangles.

The ten layers of `ThreeCaves.json` use 1 m cells. Tests sample all three tunnel centrelines from open entrances through the outcrops and check that each chamber has air at its centre and a solid roof.

```sh
terrain-studio volume Examples/Sample.terrainproject --rules Examples/ThreeCaves.json --out Three.terrain
terrain-studio volume-check Three.terrain
TERRAIN_CAVES_FIXTURE=ThreeCaves script/test_caves.sh
script/test_volume_preview.sh
```

The cave script compares direct and saved project exports, undoes and redoes an import, replays the volume and inspects its simulation ticket in a private C99 host. Pass the paths to the Terrain and Voxel executables in that order for the optional end-to-end check. At 1 m resolution the combined mesh from the bundle, the glTF and a saved viewer project all produced byte-identical octrees for each example, with 128,511 occupied voxels for `Caves` and 135,223 for `ThreeCaves`.

### Three-cave Metal measurement

These timings precede the vertex separation change. The viewport probe uses the app's renderer, shaders and vertex buffer with a 2560 × 1440 offscreen target and 4× multisampling. On an Apple M5 running macOS 27.2.1, building the three-cave preview took 299.755 ms, the one-time upload took 3.446 ms and the first draw took 30.669 ms. Four camera angles gave distinct pixel checksums. A repeat of the initial view matched exactly.

After 12 warm-up draws, the probe measured wall time from camera update through GPU completion. A separate orbit submitted at 60 Hz counted each completion against the next absolute deadline, including scheduling delays. All 180 paced draws met their deadlines on this run.

| Camera motion | Draws | Median (ms) | p95 (ms) | Maximum (ms) |
|---|---:|---:|---:|---:|
| Four fixed angles | 240 | 1.805 | 1.869 | 2.039 |
| Continuous orbit | 240 | 1.794 | 1.924 | 3.293 |
| Paced orbit | 180 | 3.321 | 3.452 | 7.545 |

These timings measure camera motion with the uploaded mesh unchanged. Input handling, SwiftUI updates, display presentation and recomputing edits are outside the timed draws. Run `script/test_volume_preview.sh Caves` to check the original example separately.

## Exact centimetre sources and local reference

A project can embed `height.u16` directly. Unlike normalised PGM and R16 files, this is an unsigned little-endian centimetre raster at one metre per sample. The exact grid sides are 65, 129, 257, 513, 1025 and 2049. Imports retain the input dimensions. A blank project starts with zero erosion passes and no plateau. Existing brush layers still apply. Grid changes require a new import.

An optional project and manifest object `gridReference` records `eastingM`, `northingM` and `datumM` in metres. Sample (0,0) is the north-west sample centre. At indices X,Z the coordinates are easting + X, northing − Z and datum + height/100. The reference is user-supplied. No coordinate system inference, datum shift or geoid conversion occurs. All runtime coordinates, glTF vertices, volume shapes and scatter rules remain local. Exports and game transfers include the reference when present. Omit it when sharing locations would be inappropriate.

### Optional grid transform

`gridReference.transform` is an optional object with `version` 1 and up to three optional members. Without it the reference keeps its original bytes and north-up meaning. Reject a `version` you do not know. Terrain Studio builds from before this field ignore it, report north-up coordinates and drop it when they save the project.

| Member | Meaning |
|---|---|
| `rotationDeg` | Bearing of grid north (−Z) in degrees clockwise from projected north, greater than −360 and less than 360 |
| `utmZone` | WGS 84 UTM zone of the projected frame, 1 through 60 |
| `southern` | `true` when northings include the 10,000,000 m southern offset. Needs `utmZone` |

With θ = `rotationDeg`, sample X,Z lies at easting + X cos θ − Z sin θ and northing − X sin θ − Z cos θ. The inverse gives fractional X = ΔE cos θ − ΔN sin θ and Z = −ΔE sin θ − ΔN cos θ. The nearest sample rounds each to the closest integer, with halves away from zero. One sample is one projected metre. Ground distances differ from projected distances by the point scale, 0.9996 on the central meridian.

A zone converts projected metres to WGS 84 latitude and longitude with the Krüger series to the third order of the third flattening. It accepts 80° S to 84° N within 6° of the zone's central meridian, at 6 × zone − 183°. [terrain_grid.h](../Runtime/terrain_grid.h) is the single C99 implementation behind the app, the CLI and [the host example](../Examples/Grid/locate.c). It also returns the point scale and the grid convergence. Add the convergence to `rotationDeg` for the bearing of grid north from true north. Heights stay relative to `datumM`. Convert another datum or a geoid height before import.

```sh
terrain-studio import-height height.u16 --origin-m 334000,6252000,-120 --rotation-deg 30 --utm-zone 56S --out Turned.terrainproject
terrain-studio locate Turned.terrainproject --cell 128,64
terrain-studio locate Turned.terrainproject --projected 334078.851,6251880.574
terrain-studio locate Turned.terrainproject --geodetic -33.8603507,151.2063442
```

`locate` also reads an exported `.terrain` folder or a [heightmap and weight maps folder](Engine.md#heightmap-and-weight-maps) with a grid reference. It prints the fractional grid position, projected metres, the nearest sample and its elevation when the position is inside the grid, and the geodetic values when the reference has a zone. For maps it reads the selected `height.r16` sample and reverses the manifest scale to recover centimetres. Older maps without a reference need a fresh export from the referenced project. `simulate --dig-at tick,easting,northing,cm` cuts the nearest sample and rejects a position outside the grid.

Run `./script/test_grid.sh` for unoptimised, optimised and sanitised checks against references that do not use the series. On an Apple M5 the central-meridian northing stayed within 0.062 mm of Simpson quadrature of the meridian arc from 80° S to 84° N. Central differences at 6,000 points across five zones and both hemispheres matched the reported scale within 5.0 × 10⁻¹⁰, a right angle between the meridian and the parallel within 2.0 × 10⁻⁹ and the reported convergence within 2.4 × 10⁻⁹ degrees. Forward then inverse returned within 0.072 mm. A published zone 17 landmark at 630,084 m E and 4,833,438 m N computed as 630,084.31 and 4,833,438.55 from coordinates rounded to 0.1 arc second. A rotated frame round trip stayed within 10⁻⁹ m over 100,000 random samples. These checks cover the mathematics. They do not compare a surveyed site.

A live water snapshot uses the existing 1.1 through 1.3 layouts. An optional `simulation` object in the manifest records cumulative water, excavation and scatter counts at the saved tick. Its `initialWaterL + suppliedWaterL − drainedWaterL − evaporatedWaterL` equals `waterL`. Each millimetre over a one-square-metre cell is one litre. The snapshot represents a new initial state. Pipe accumulators and the edit sequence are not persisted in the bundle. Save a [session file](DEFORMATION_CONTRACT.md#save-and-resume-a-session) beside it to continue the same run exactly.

### Local water rates

A `simulate` snapshot with local rates adds `simulation.cellRates`, an array in increasing `z * width + x` order. Each cell appears once. A row such as `{"x":110,"z":128,"springMM":35,"evaporationMM":3,"inflowMM":0,"rainMM":0}` adds a spring and disables rain on that cell. Omitted `rainMM` inherits `simulation.rainMM`. A snapshot with no overrides omits the array. The depth payload and its CRC retain their existing format.

`water-check` checks the coordinate order and bounds, perimeter inflows and [integer rate limits](DEFORMATION_CONTRACT.md#local-sources-and-sinks). At each tick, supply is uniform rain across the grid plus local adjustments, springs and inflow. The cumulative supply must equal this rate times the elapsed ticks. Actual evaporation must not exceed the sum of the per-cell limits times the elapsed ticks. The ledger must balance against the depth raster. This checks accounting. To reproduce the evolving pipe state, save the corresponding session.

## Ground Scan captures

Ground Scan is the iPhone companion in [`iOS/`](../iOS). It measures real ground with the phone's LiDAR scanner and saves a `.groundscan` folder (type `io.github.theisegoria.groundscan`). The folder holds `manifest.json` and the files it lists. `CompanionFormat` in `Sources/CompanionFormat` is the one implementation, shared by the phone and the Mac.

`manifest.json` has `format` (`io.github.theisegoria.groundscan`), `formatVersion` (1), `captureId` (a UUID), `createdAt` (ISO 8601, UTC), `app` (`name`, `version`, `build`), `device` (`model`, `systemVersion`, `capabilities`), `clock` (`source`, `unit`), `files`, optional `notes`, and a `studio` object. Each entry of `files` has `path`, `role`, `bytes` and `sha256` (lowercase hex). A reader rejects the whole folder when the format differs, when `formatVersion` is newer than it knows (the message names both versions), when a listed file is missing, is not a regular file, has another size or another hash, or when the folder is over 1 GiB. Fields a reader does not know are kept when the manifest is rewritten.

The `studio` object records `mode` (`field` or `patch`), `side` (samples per side), `cellM` (metres per sample), `baseM`, `percentile`, `pointCount`, `measuredCells`, `filledCells` and `north`. `north` is always `scan`: the top row faces the way the walker faced at the start marker, which is not true north. No location is recorded. Optional members are `loopClosureM` (`horizontal` and `vertical` metres between leaving and returning to the start marker), `driftCorrected`, `walks`, `durationS` and, for a patch, `roughnessWindowsM`.

All rasters are `side` × `side`, row major, north row first, west column first, little endian.

| File | Role | Mode | Contents |
|---|---|---|---|
| `height.u16` | `height` | field | Centimetres above `baseM`, unsigned 16-bit. This is the studio's own exact centimetre source at one metre per sample, with `side` 65, 129 or 257 |
| `height.f32` | `height-float` | both | Height in metres in the scan's own frame, Float32 |
| `coverage.u8` | `coverage` | both | 0 no data, 1 filled from neighbouring cells, 2 measured with few hits, 3 measured |
| `roughness.f32` | `roughness` | patch | One Float32 raster per entry of `roughnessWindowsM`: RMS height in metres after removing the best-fit plane in a window of that width |
| `ortho.heic` | `image` | both, optional | Mean camera colour per cell |
| `puddles.json` | `puddles` | field, optional | `version` 1 and `outlines`, a list of closed polygons as `[column, row]` pairs in fractional grid samples |

Ground Scan checks the complete encoded manifest against the reader's 1 MiB limit before publishing a scan or its recording description. Notes share this space with metadata and the file list. The UTF-8 text and JSON escapes both count. The manifest and listed payloads together must fit in 1 GiB. If a note is too long, shorten it in Review and save again. The map, undo state and recorded walk remain available.

Ground Scan builds the map live. If its separate depth recording fails, the map and notes can still be saved. Drift correction and stitching require a complete walk with the recorded frame count and an in-range return index when present.

For stitching, start both walks on the same marker facing the same direction. The alignment needs at least 60 overlapping measured cells. A sample exactly on a grid point needs only that measurement. Between points every contributing corner must be measured. Filled heights never count. Among shifts within 0.01 mm of the lowest RMS height error, Ground Scan prefers the smallest horizontal move from the marker and still corrects a constant elevation difference. This keeps floating-point rounding from moving a level strip. A wide overlap with distinct slopes gives a more reliable fit on noisy ground.

The walk stores depth and camera poses. The photo is already averaged by cell, so a sideways correction cannot move the original colours with the terrain. Ground Scan asks before omitting the photo. Undo restores the original map, photo and slope choice until the scan is saved. Vertical correction alone keeps the photo. If HEIC encoding fails, retry the save or explicitly choose to save without the photo.

Saving outlines replaces only the file already listed with the `puddles` role. The first save requires a vacant `puddles.json` name. Files added separately stay private. Ground Scan prepares both files before publishing the new manifest and restores the previous outlines if publication fails. If a concurrent edit prevents restoration, it keeps the displaced file under a hidden `.capture-` name for recovery. Check the scan folder before sharing. Recovery files are absent from the manifest and stay out of transfers.

Ground Scan and Terrain Studio check that the rasters describe one surface. `baseM` must match the lowest sample of `height.f32` at Float32 precision. For a field, subtract that minimum from each Float32 height in double precision, multiply by 100, then round to the nearest centimetre with ties rounded up. Every result must match `height.u16`. The measured count must equal the number of coverage cells in classes 2 and 3, and the filled count must equal the number in class 1. A conflict fails the read even when every file hash is valid.

The height of a cell is the 20th percentile of the depth hits in it by default, which helps read the ground under short grass. The default fill takes the first square ring with a measurement, expands it by two cells and weights measured heights by inverse squared distance. A hole several cells wide on a slope can be wrong by tens of centimetres.

For a field, the optional **Follow local slopes in gaps** setting fits a plane to nearby measurements using the same weights. It tries one through six square rings. The first usable fit needs at least six measurements across all four compass sectors, sufficiently independent horizontal coordinates, a rise of at most two metres per metre along each axis and a predicted height within the observed range. Other holes keep the default estimate. Neither method uses filled cells as inputs. The optional `studio.slopeFilledCells` records the number fitted, between 1 and `filledCells`. It is absent for default fills and patches. Both kinds of estimates retain coverage 1 and the selected heights appear in both height files.

```sh
terrain-studio import-scan Field.groundscan --out Field.terrainproject
terrain-studio compare-scan Patch.groundscan Field.terrainproject --region 0,0,65,65
terrain-studio compare-scan Field.groundscan Field.terrainproject --puddles --wet-mm 5
```

`import-scan` accepts a field scan. It checks every hash, stages the listed files under `captures/` beside the new project, then verifies the copy against the revision it read. If a transfer changes a file during the copy, let the transfer finish and retry the import. The last cancellation check happens before the copy appears under its final name. An existing capture or project is preserved.

The project imports `height.u16` exactly as `import-height` does and links the copy in its history with kind `capture` and role `ground-scan`. The reference pins the SHA-256 of the copy's `manifest.json`, which in turn pins every file. `import-capture <scan> --project <new project>` is the same command. In the app, File > Import Capture… does the same and opens the project.

`compare-scan` reads a scan beside a square region of a project (`--region x,z,w,h` in samples, with w equal to h). It prints JSON with roughness at the window widths both share, the fitted roughness exponent of each, the share of cells in each slope class (edges at 2, 5, 10, 20, 30 and 45 degrees) and depression volume per square metre. A 2 cm patch and a 1 m project share no window, so it also extends the project's fitted power law down to the scan’s smallest window. That estimate is an extrapolation. With `--puddles` it runs the project's own transient water (the project must have water ticks set) and reports the intersection over union of the outlined puddles and the wet cells at the `--wet-mm` threshold. It appends `scan-compare` records to `.bench/history.jsonl`, or to the file given with `--bench`.

These commands are checked on generated surfaces only. No scan from a phone has been imported yet; the device checks are listed in [`iOS/docs/DEVICE_CHECKS.md`](../iOS/docs/DEVICE_CHECKS.md).

### Compare a scan in the editor

In **fBm base** or **Hydrology solve**, choose **Compare Ground Scan…**. Open a capture from the [phone inbox](PhoneLink.md), AirDrop or Files. **Project Scan** uses the pinned field scan beside the project. The inspector checks the manifest against its history pin, then verifies every listed file before comparing the current terrain, including unsaved edits.

Select a square project region in samples or use the full grid. The report compares the whole scan with the selected project region. For a patch, a dash in the terrain column means that the project has no measured roughness at that window size. The slope rows show the percentage of interior samples in each interval, with the lower edge included. Depression storage is expressed as millimetres of water over the whole comparison area.

To check outlines from the phone, use the full field and set at least one water tick under **Hydrology solve**. **Compare puddles** compares the marked area and simulated wet cells by intersection over union. The original grid and the scan must agree. The CLI also checks puddles across the whole field when a smaller region is selected for shape statistics.

**Save Report…** writes the same sorted JSON as `compare-scan`. Only the CLI appends benchmark records. On a synthetic field the editor model and the CLI produced identical JSON. Matching outlines for 1,138 wet cells gave 100% overlap. The automated check also shifts the outlines and confirms that overlap decreases.
