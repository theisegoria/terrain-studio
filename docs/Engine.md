# Terrain Studio

## Gameplay analysis

Choose **Analysis → Traversal** in the sidebar. Start with **Overview**, then select **Passability**, **Fords**, **Chokepoints** or **Local relief** to inspect one measurement. Click or drag over the map, or enter X and Z in the inspector. Each cell shows its ground height, steepest step, water depth and height relative to its neighbours. Use the target buttons to move to the next ford or chokepoint.

Change **Max grade** and **Max depth** to try a different movement profile. The app keeps the same ground and water while it recalculates the limits. Switching views only recolours the map. The values belong to the window. **Reset** returns to 35% grade and 450 mm water depth. **Export maps…** writes the current result to a new folder. Wait for the recalculation to finish before exporting.

On the 257 × 257 River valley sample, those limits admit 4,683 of 66,049 cells, including 127 ford cells and 1,105 chokepoints. Some cells can be both. The overview draws chokepoints above fords. The inspector lists both classifications for the selected cell.

Run `terrain-studio gameplay sample.terrainproject --max-grade-pct 35 --max-depth-mm 450 --out maps` to analyse the full 1 m heightfield without changing the project or its bundle. The two limits are optional. Water comes from the project's transient simulation when enabled, otherwise from the initial lake and river depths. The manifest records this choice, both input checksums, grid reference when present, and a CRC32 for each raster.

With transient water off, traversal measures lakes up to 655.35 m deep. The movement limit still tops out at 65,535 mm, so deeper water always blocks a crossing. StudioKit callers can read the exact depth with `TraversalSnapshot.waterDepthMM(at:)`. The compact `depthMM` array caps values at 65,535 mm. A genuine transient depth of exactly 65,535 mm remains passable at that limit if the grade allows it.

`waterCRC32` covers row-major little-endian millimetres. For a static map with any depth above 65,535 mm, the manifest sets `waterSampleBits` to 32 and the checksum covers unsigned 32-bit samples across the whole grid. Otherwise the field is absent and the checksum keeps its original unsigned 16-bit encoding. Transient simulation still requires every initial depth to fit in 16 bits.

Rows run west to east, ordered from the first to the last grid row. The three masks use 255 for true and 0 for false.

- `passability.u8` marks cells within the depth limit whose elevation difference to every available orthogonal neighbour is within the grade limit. On this grid 35% means at most 35 cm in 1 m.
- `fords.u8` marks shallow traversable water with an uninterrupted straight crossing between dry, traversable banks along either grid axis.
- `chokepoints.u8` marks cells whose removal splits a connected traversable area in the four-neighbour graph. Wider bottlenecks and diagonal paths are outside this definition.
- `height_advantage.i32` gives signed little-endian centimetres above the nearest-centimetre mean of the surrounding samples within eight grid steps on each axis. The window excludes the centre and ends at the map edge.

These estimates omit caves, vegetation, agent size and current speed. They describe a snapshot of the terrain and water, and do not establish that a route is navigable in a particular game.

## Procedural landforms

Choose **Landforms…** (⌥⌘G) in a procedural document. Compare the same seed across five surfaces. **Shuffle** changes the draft seed. **Use Landform** records the seed and selection as one undoable change. **Cancel** leaves the project alone. Each shaded thumbnail uses up to 257 × 257 ground samples with erosion, brush strokes and protected areas. Full simulation uses the document grid and can give different erosion and drainage at higher resolution.

**fBm base** lets you choose the shape directly. Increase **Feature scale** to broaden details, or raise **Domain warp** to bend them. The **Ridged noise** layer still controls ridge height. The valley is the original procedural ground at scale 1 and warp 0. Use **Full** when checking export geometry. Custom landforms use the physical solver because the learned preview was trained on the original generator.

| Shape | Ground before editing | Use in a level |
| --- | --- | --- |
| `valley` | Winding low channel with descending banks | Follow a river corridor |
| `highlands` | Noise ridges interrupted by narrow valleys | Find passes through high ground |
| `canyon` | Broad shelves separated by steep steps | Plan routes along ledges |
| `caldera` | Irregular ring around a basin | Place a lake or enclosed arena |
| `islands` | Broken chain of hills tapering to zero height | Use the low ground as a shoreline reference |

The dark zero-height background in the island preview represents ground. Ocean rendering and a sea level belong to the host. Terrain Studio computes water separately from drainage and optional transient flow. Relief sets a vertical scale. It does not clamp every peak to that height.

~~~sh
work=$(mktemp -d)
terrain-studio generate --landform canyon --seed 41 --size 129 --scale 0.8 --warp 0.45 \
  --relief-m 124 --erosion 10 --out "$work/Canyon.terrainproject"
terrain-studio export "$work/Canyon.terrainproject" --out "$work/Canyon.terrain"
terrain-studio gameplay "$work/Canyon.terrainproject" --out "$work/Traversal"
svo-bake bake "$work/Canyon.terrain" --region 24,40,64 --cell-cm 50 --out "$work/Canyon.svo"
~~~

`generate` writes a new project or a new bundle. `build` also accepts these options for procedural bundles. An imported raster supplies its own shape. Choosing a raster clears procedural shape, scale and warp overrides. A saved non-valley project stores its identifier in the optional `landform` field. Use a reader that understands this field when exchanging projects. For older hosts, export the final bundle.

### Example measurements

The four [new projects](../Examples/Landforms) and the original sample were evaluated on a 257 × 257 grid at the default traversal limits. Counts are cells, so a crossing spanning three wet cells contributes three. The highlands example uses seed 32, scale 1.25 and warp 0.4. The others use seed 19 and the default scale and warp.

| Project | Height range (m) | Passable | Ford cells | Chokepoints |
| --- | ---: | ---: | ---: | ---: |
| River valley | 5.87–76.43 | 4,683 | 127 | 1,105 |
| Highlands | 15.61–78.93 | 3,677 | 134 | 881 |
| Terraced canyon | 2.15–79.86 | 34,327 | 2,628 | 1,109 |
| Caldera | 4.39–81.08 | 24,077 | 2,101 | 176 |
| Island chain | 0–63.38 | 36,415 | 632 | 310 |

[Run the comparison](../script/check_landforms.sh) with one or more CLI paths. The Release package CLI and both Debug Xcode CLIs produced byte-identical example bundles, inspection JSON and traversal maps on the test Mac. Regenerating the original sample also matched its pre-gallery export. The tests check coordinates shared between the 65 and 129 grids before erosion for seeds 0, 19 and 999.

## Authoring a landscape

Start with the procedural landscape or import a square PGM (P2 or P5) or little-endian unsigned R16 height map. Imports support 2–4097 samples per side. Imported values are normalized to the selected relief and bilinearly resampled. The seed changes the procedural source only.

To retain physical heights, import a [centimetre raster](BUNDLE_FORMAT.md#exact-centimetre-sources-and-local-reference) with the `.u16` extension. Import sets the grid exponent from the sample count, clears any previous grid origin and sets erosion passes and protected radius to zero. The map uses its own peak for brush strength and display, with a 5 m minimum. The preview reads actual samples at an integer stride. **Full** and export use every sample. The learned preview stays off for these rasters. Brush, scatter and cave layers already on the document still apply, so start from a blank project when comparing raw bytes. An incompatible cave stack prevents the replacement.

The optional **Grid origin** in the base inspector records metres at the north-west corner. Enter the coordinates, then choose **Apply**. A [grid north bearing and a UTM zone](BUNDLE_FORMAT.md#optional-grid-transform) are optional. With a zone, **Dig and flow** shows latitude and longitude for the selected sample. **Clear origin** removes them from the current project state. Older history entries may retain them. A saved water snapshot includes the current reference. Read the [session contract](DEFORMATION_CONTRACT.md#replay-a-cut-on-a-centimetre-map) before using edited terrain with a game.

Select a stage in the layer stack to edit its settings. The inspector separates thermal transport, hydraulic erosion and fluvial incision. Hydraulic pickup and transport scale the rate of material removal. Increasing deposition reduces the net transfer. Bedrock, soil and sediment hardness attenuate that rate for each layer. The three adjustable rates are a simplified model. They do not independently simulate suspended particles. Overlay switches expose flow, wetness, surface strata and protected regions.

Select **Full** to solve the document grid in the background. A new edit supersedes an in-progress solve. Cancel returns to the preview. To limit GPU memory, the viewport samples a regular mesh of at most 257 points per side from the resulting full field. The bundle retains every original grid point. Export verifies raster lengths, JSON structure and total outlet accumulation before installing the completed directory.

### Shaded relief

Open **Overlays** in the inspector and enable **Shaded relief** (Shift-Command-R). Start with the [caldera](../Examples/Landforms/Caldera.terrainproject) in **Full** and orbit the shore. Toggle shading to compare the same terrain from the same camera. In **3D** brush mode, the white footprint stays on the same surface in both views. The setting starts off and belongs to the window. It leaves the saved project and export unchanged.

The light comes from the north-west of the map and stays fixed as the camera turns. The preview blends soil, grass, rock and snow colours using height, slope and wetness. The colour variation stays attached to the ground and fades below pixel size. It adds no ridges or other collision geometry. The terrain mesh, water surface, picking grid and brush coordinates all come from the current simulation.

**Flow**, **Protected regions** and the plant and rock markers retain their diagnostic colours. **Wetness** and **Strata** take precedence until you switch them off. The top-down map, traversal analysis and cave surface use their usual views.

#### Water at the bank

Thin films darken the ground. Deeper water shifts from teal to blue. Each visible triangle uses its own wet vertices to find where the water meets the bank. For example, a lake 30 cm deep next to a bank that rises 1 m ends 30% of the way up that edge. Two pools can meet the same dry corner at different levels. Each edge uses its own pool. On a downhill spill the water tapers to zero at the dry endpoint.

Ground heights and static reservoir depths remain in integer centimetres. Transient water stays in integer millimetres. The two measurements travel separately to Metal, which converts them to millimetres before adding them. This preserves the full range, including 65,535 mm of water above 65,535 cm of ground. The resulting surface height is 720,885 mm.

With **Shaded relief** active, leave painting mode and turn on **Inspect water depth** (Shift-Command-D) in **Overlays**. Move the pointer across the bank. When the pointer leaves the viewport, a crosshair marks the centre while you orbit. The readout reports both depths in millimetres.

- **Pointer depth** or **Centre depth** estimates the water column at the indicated point using the same triangle and bank calculation as the shader.
- **Nearest sample** reports the depth stored at the closest visible grid point. **Visible grid** gives its zero-based [x, z] coordinates and the number of samples per side. A dry point can sit next to a wet sample.

The visible grid can be coarser than the export, so narrow channels can fall between samples. Use the water tools or exported depth grid for full-resolution measurements. Moving the pointer leaves the simulation and saved project unchanged. Shading needs no external texture assets. Its two optional textures use 16 bytes per visible grid point, up to 1,056,784 bytes before device alignment. If either allocation fails the renderer draws the standard view.

Run `swift test -c release --filter TerrainReliefTests` to check grid sampling, water units, bank interpolation, edge normals and unchanged geometry. On a Mac with Metal, `TERRAIN_BRUSH_RESULTS="$PWD/build/ReliefExamples" ./script/check_surface_brush.sh` writes matched images to a new folder. The check compares colour and depth, omits each optional texture in turn and runs the Metal shoreline function on the edges of the sample landscapes, including unequal pools. It compares the depth readout with Metal inside both triangles of every visible grid cell and along their shared diagonal. It then times one orbit of each sample landscape with shading off and on, at 2560 × 1440 with the app's antialiasing, and stops if one frame in twenty is too slow for 60 a second. Run it on an idle Mac.

### Paint on the terrain

Choose **Brushes** (Shift-Command-B). Select **3D** for the surface or **Map** for a top-down view. Choose **Apply at coordinates…** (Option-Command-P) to enter precise start and end points, radius and strength. The upper-left corner of the map is (0, 0). The brush radius is a fraction of the map width.

On the 65 × 65 grid, a 1% dab can fall between all four samples around the pointer. New strokes use a minimum radius of one grid cell for the preview ring, painting and export. The saved radius stays at the requested fraction, so a 1% brush returns to exactly 1% on grids of 129 × 129 or larger. Strokes narrower than 1/64 of the map width carry `"minimumRadius": "oneCell"` in the project. Strokes without this field keep their original footprint after reopening and saving.

In **Map**, press and drag to paint, then release to commit one undoable stroke. Escape cancels it. The stroke keeps the tool, radius and strength you chose when you pressed. Resizing the map or changing its preview cancels an unfinished stroke.

With **Flow** on, the brush map marks each pixel containing a river sample, including the outlet. This keeps one-metre channels visible between the map’s terrain samples in **Full**. Gold protection markers take priority. A blue pixel shows the river’s route and can cover more than one metre. Use the exported grid for precise measurements.

In **3D**, hold Option before pressing the mouse button to orbit. Each drag keeps the mode it started in, even if you change the modifier key. Point at the slope and check the white radius ring. Click to dab or drag to trace a stroke. The gold trail previews its footprint. Release to add one undoable layer. Esc cancels an active 3D stroke. To prevent accidental edits across a gap, the path stops when the pointer leaves the terrain or jumps across a depth discontinuity. Wait for the new surface before starting another stroke. Switch to **Orbit camera** (Shift-Command-B) to navigate without the brush.

Both views keep the first and last points of a long stroke. At the 256-point limit, each new point replaces the least pronounced bend along the path. This helps preserve tight turns when you double back to protect a strip of land before raising the ground beside it. Existing projects replay their saved points unchanged.

Picking follows the visible triangles of the current preview, including the water surface. A stroke on water edits the land beneath the selected point. Flow lines and scatter markers do not intercept the brush. The footprint follows map coordinates, so a brush near a ridge can reach over its crest. The trail shows the input area before protection, erosion and drainage. Cave interiors use the separate volume tools.

The Full view solves the entire map and draws the terrain with up to 257 samples per side. River lines and the bases of plant and rock markers follow those visible triangles even when a narrow valley falls between samples. Exports keep the original full-resolution flow paths and placement heights.

Raise and Lower change elevation by up to one quarter of the relief multiplied by strength. Smooth blends a 3 × 3 neighbourhood. Protect locks cells against later strokes and erosion. Protected areas appear gold on the map. Use the checkbox, arrows and trash buttons to toggle, reorder or remove layers.

Flatten uses the ground elevation at the start of the stroke. Ramp grades between the two endpoints. New strokes read the current layer's input heights at the exact coordinates, using the same triangle diagonal as the mesh. For example, a ramp along a straight slope keeps its centreline grade even when both ends fall between samples.

When you drag a Ramp around bends, the grade follows the distance along the drawn path. A 96 m switchback that climbs 24 m gains 8 m on each 32 m leg at full strength. The brush still fades toward its edges and skips protected samples. Where the path crosses itself, the strongest pass wins and equal passes use the first one. If the stroke ends exactly on a grid sample, that sample keeps its original height.

New Ramp layers store `"rampGrade": "path"`. Projects without this field retain the original grade along the straight line joining the endpoints. Redraw an older ramp to use the path distance. Earlier versions ignore the field when replaying a new project.

The editor writes `"anchorSampling": "surface"` on new Flatten and Ramp layers. Include this field when writing these layers in project JSON for the CLI. Layers without it keep the original nearest-vertex heights, including after saving and reopening a project that mixes old and new strokes. Earlier versions ignore the field, so use the current app or CLI to replay new strokes accurately.

Strokes are stored as normalized points in the document, so changing the export grid replays the same path. Each layer stores up to 256 points. There are at most 256 layers. The map first evaluates base heights and an optional protected plateau, then the ordered brush layers, erosion and drainage. The solver preview uses a 65 × 65 grid. The U-Net view uses up to 257 × 257 samples. Exports run the full configured resolution of 2 raised to the grid exponent, plus one sample on each axis. Exponents 6–11 span 65–2049 samples.

Run `swift test -c release --filter TerrainSurfaceTests` for an independent screen-space comparison. On a Mac with Metal, `./script/check_surface_brush.sh` also checks the depth attachment, temporary brush feedback, project round-trip and undo/redo. Set `TERRAIN_BRUSH_RESULTS` to a new folder to retain three PNGs.

The same script hosts the brush in a hidden window. It delivers synthetic AppKit mouse events directly to the view under the pointer and Escape to the first responder. It checks hover, a drag with a changing Option key, release, cancellation, busy and replaced previews, orbiting, sky clicks, undo/redo and a single dab. These checks do not measure physical input, window-server routing or display latency.

### Incremental previews

Each window keeps its last successful terrain solve in memory. Another edit cancels the pending job. A failed or cancelled job leaves the last complete cache intact. Closing the window discards it. The document stores the source and edits. Export always starts from those inputs.

| Edit | What the editor reuses |
| --- | --- |
| Add a stroke | All earlier strokes, including protected cells |
| Undo, disable, reorder or change a stroke | The brush stack before the first difference, when its patches are available |
| Edit erosion parameters | Painted heights, protection and the starting runoff area when available |
| Change the river threshold | Eroded heights, strata, flow directions and accumulation |
| Change transient rainfall or water ticks | The terrain, steady drainage and river drawing order |
| Edit a cave or switch overlays | The same solved ground, peak and river reaches at that resolution |

The preview keeps one 32-bit sample index per visible river segment and a brush map mask of up to 129 × 129 bytes, even when flow is hidden. It uses the same cutoff and junctions as `rivers.json` without building the export polylines on each redraw. A change to the terrain or the cutoff in cells rebuilds the index and mask.

The editor records each brush's previous heights or protection within its bounding rectangle. Up to 16 MiB of these patches are kept per window, in addition to the base, completed solve and scatter tiles. Older edits outside that budget replay from the cached base. Changing the source, generator, plateau or evaluation grid starts a fresh base. Learned and physical views keep their solver results separate. A brush can move a drainage divide far away, so erosion and drainage downstream of a height edit still cover the full evaluation grid.

See the [2049 × 2049 edit measurements](Benchmarks.md#editor-refresh) for timings and a repeatable comparison.

## Erosion, drainage and learning

The conservative solver uses a thermal slope threshold and a runoff-weighted incision term. Each pass moves material to a lower cardinal neighbour, preferring loose sediment, then soil and finally bedrock. Protected cells never transfer material. The solver alternates scan direction and stops when a full pass moves no material. It skips all passes when both transport mechanisms are inactive. The editor can then reuse the painted surface's drainage when you turn erosion back on.

Only fluvial incision needs runoff from the initial field. With fluvial erosion off, hydraulic erosion still uses the uniform rain term. All modes calculate final drainage for rivers, wetness and water. Enable [transient water](DEFORMATION_CONTRACT.md) to follow the simplified erosion model with fixed time steps. Erosion and transient flow remain separate.

An integer priority flood fills closed basins from the perimeter. Eight-direction routing chooses the steepest downhill slope. For a positive drop of `d` centimetres, both Swift and C++ compare `2 × d²` for cardinal steps and `d²` for diagonal steps using 64-bit integers. This ranks slopes exactly without a square root. Equal slopes keep the first direction clockwise from east. Flat cells retain a flood parent. Reverse traversal calculates upstream area, including the current cell.

Earlier builds used weights of 1000 and 707. For example, a 99 cm diagonal drop now wins over a 70 cm cardinal drop. Rebuilding a project with such close slopes can change runoff, erosion and downstream river paths. Use the matching runtime when recomputing drainage for a bundle. The raster formats are unchanged.

### Tiled neural preview

Choose **U-Net** for the experimental Metal preview. On first use the app trains a 1,096,440-parameter convolutional network on eight solver-generated landscapes. The app retains its weights in memory until quit. No downloads or remote services are involved. Training and graph setup can take several seconds. Use Relief for the standard solver view.

The MPSGraph encoder operates at four resolutions with 24, 48, 96 and 192 channels. Strided convolutions reduce resolution. The decoder duplicates rows and columns, concatenates the corresponding encoder features, then applies two convolutions per level. A final 1 × 1 convolution predicts the change in elevation. The model receives eight local height differences, stream power, talus slope, erosion passes and the protection mask. It trains all 15 convolution kernels using Adam, with a default of 64 steps on 64 × 64 patches. The loss uses squared residual errors in units of two metres.

At inference, 256 × 256 tiles overlap by 32 samples along each shared edge. The engine blends predicted residuals with complementary weights on both axes. Edge tiles repeat border samples and the solver restores protected heights exactly. An iteration count of zero bypasses inference. When editing custom erosion or hardness settings outside the network inputs, the app switches to the physical solver preview and labels the change. The model predicts heights only. Its approximation can change material volume, so **exports always run the conservative simulation independently**.

```sh
swift run -c release terrain-studio train-unet --out model.json --steps 64
swift run -c release terrain-studio compare-unet model.json Examples/Sample.terrainproject
swift run -c release terrain-studio build --size 2049 --seed 19 --out valley.terrain
swift run -c release terrain-studio hydro valley.terrain/height.u16 --out drainage
```

The CLI writes the learned Float32 kernels and training loss history into a JSON model. The comparison uses the project’s export grid size and runs the full solver on exactly the same terrain. A local 64-step run yielded the following height errors on seeds outside the training set. Each number is root mean square error in centimetres. The first and last eight training steps averaged 0.4281 and 0.0722 loss respectively.

| Seed | Grid | Tiles | U-Net | Before erosion |
|---|---|---|---|---|
| 19 | 65 × 65 | 1 | 63.38 | 162.96 |
| 19 | 257 × 257 | 4 | 25.80 | 47.53 |
| 271 | 257 × 257 | 4 | 26.17 | 48.30 |
| 672 | 513 × 513 | 9 | 19.70 | 23.55 |
| 19 | 2049 × 2049 | 100 | 6.00 | 6.77 |

The 2049 × 2049 prediction took 1.34 seconds including graph creation on this run. This excludes training, terrain generation and reference calculation. A speed advantage over the solver has not been established. The benchmark covers procedural inputs at default erosion settings. Imported maps and extreme controls may have larger errors.

The earlier 157-parameter predictor remains available through `train --out small.json` and `compare small.json`. On seed 19 at 65 × 65 it measured 91.85 cm RMSE. Use its own JSON format and commands for compatibility.

## Terrain bundle version 1

An export creates a new directory. Choose an unused name to avoid replacing earlier results. Read the dimensions and scale from `manifest.json`. Rasters are little-endian, row major with X varying fastest and Z increasing down the map. Samples are spaced one metre apart. Elevation and layer thickness use centimetres.

| File | Meaning |
|---|---|
| height.u16 | Surface elevation |
| bedrock.u16, soil.u16, sediment.u16 | Thicknesses that sum to the surface elevation |
| filled.u16 | Surface after filling depressions for drainage |
| flow_direction.u8 | E, SE, S, SW, W, NW, N, NE encoded as 0–7. Boundary outlets use 255 |
| flow_accumulation.u32 | Catchment area in cells |
| wetness.u8, protected.u8 | Relative drainage intensity and binary protection |
| rivers.json | Array of polylines segmented at confluences, each point given by [X, Z] |
| lakes.json | Inclusive row spans [Z, first X, last X, water level in cm] |
| scene.gltf | Embedded 65 × 65 surface or the combined volume mesh in world metres with Y up. `--mesh` chooses 129, 257, 513 or 1025 vertices per side |
| scene.glb | The same scene as one binary file, only with `--glb`. The manifest then names it in `meshBinary` |

The standard glTF mesh samples the full solve every `meshStep` cells. When [volume edits](BUNDLE_FORMAT.md#optional-caves-and-overhangs-in-13) are active, `meshStep` gives the volume spacing in metres and the glTF contains the combined surface. Use the rasters for full-resolution heights. To verify an independent C++23 solve against the bundle, run the following from this repository.

```sh
swift test
clang++ -std=c++23 -O2 Tests/Runtime/parity.cpp -o /tmp/terrain-parity
/tmp/terrain-parity valley.terrain 2049
```

The parity program reads `height.u16` through `Runtime/terrain_hydro.hpp`, recomputes the drainage and compares every direction, filled level and accumulation value.

## Heightmap and weight maps

`export-maps` writes the ground as ordinary images, for tools that import a heightmap. In the app, choose **Heightmap and weight maps** in the Export panel.

```sh
"$cli" export-maps Examples/Sample.terrainproject --out build/SampleMaps
```

| File | Meaning |
|---|---|
| height.png, height.r16 | The same 16-bit samples, as a grey PNG and as raw little-endian values |
| weight_cliff.png, weight_channel.png, weight_wet.png, weight_sediment.png, weight_high.png, weight_ground.png | 8-bit weights that add up to 255 at every sample |
| manifest.json | Size, spacing, the height scale, each weight rule and the optional grid reference |

The height samples cover this terrain's own range, so 0 is its lowest point and 65535 its highest. Read `minimumMeters`, `maximumMeters` and `metersPerStep` from the manifest to restore metres. A terrain with less than one metre of relief keeps a range of one metre. The first row is minimum Z, and the images have no colour profile.

When you set **Grid origin**, the maps manifest includes the same [grid reference](BUNDLE_FORMAT.md#optional-grid-transform) as the terrain folder. Add `datumM` to the local height in metres to get the elevation. Check a sample with `terrain-studio locate "Turned Maps" --cell 43,161`. To share the maps without their location, choose **Clear origin** before exporting.

Each weight rises from none to full between two measured values, and takes its share of what the layers before it left:

| Layer | Measured from | None | Full |
|---|---|---|---|
| cliff | Slope | 32° | 42° |
| channel | Upstream area, as a multiple of the river threshold | 0.5 | 1 |
| wet | `wetness.u8` | 25 | 128 |
| sediment | Loose sediment | 0.1 m | 0.5 m |
| high | Position in the height range | 0.7 | 0.85 |
| ground | Whatever is left | | |

These maps leave out caves, scatter and water. `notIncluded` in the manifest names the ones the project has. Use the terrain bundle for those.

## Plants and rocks

Choose **Plants and rocks → Add scatter layer**. Seed, density in instances per hectare, clustering, maximum slope and depth, river setback, protected-region access, ground-change tolerance and class radii are editable. Undo works on layer changes. **Full** evaluates the actual export grid. The small preview evaluates a 65 × 65 grid, so placement and counts can differ. Both use the physical solver. Green upright and tan low markers stand in for plant and rock prototypes. The viewport samples at most 12,000 markers and reports the full count. Actual meshes belong to the host game.

```sh
swift build -j 3
cli="$(swift build --show-bin-path)/terrain-studio"
"$cli" scatter Examples/Sample.terrainproject --rules Examples/Forest.json --out Forest.terrainproject
"$cli" export Forest.terrainproject --out Forest.terrain
"$cli" scatter-check Forest.terrain
./script/test_scatter.sh
```

The `scatter` command can write a new project with embedded settings or directly export a new bundle. See [Forest.json](../Examples/Forest.json) for the complete rule schema. A JSON array defines up to eight layers of up to 32 classes each. CLI overrides apply to the first layer. Use `--mask mask.pgm` for a binary gate or `--density-map multiplier.pgm` for continuous weighting. Both accept square P2/P5 images up to 8 MB each, embedded in the saved project as base64. Values are bilinearly sampled across the full extent. Gate values below 0.5 exclude a sample. A density value of 0 suppresses it and 1 preserves full density. Use lowercase ASCII alphanumerics, hyphens or underscores for layer and prototype identifiers.

When replacing an export, Terrain Studio reads the previous manifest to identify generated files. It preserves other files in `scatter/`, including custom JSON and nested directories. Replacement stops if a new layer would overwrite an unlisted file or if the manifest has an unsupported header. Before swapping the folders, Terrain Studio checks the destination again for changes to its manifest, file list, file identities, sizes and timestamps. If another tool changed the files, retry after it finishes or choose a new folder.

### Placement

Use a new file for `demo` and for project copies from `scatter`. If history is enabled, save the copy beside the source so linked assets stay valid. A change records **Edit scatter layers** under the project's history budget. Reapplying identical settings preserves redo.

Each 1 m² ground cell proposes its minimum-X, minimum-Z sample. Eligibility applies the authored height range, slope from finite differences, wetness, upstream area in cells, sediment thickness, protection, depth and river filters. Without transient water the filled level minus height supplies lake depth. With it, the authored tick result supplies depth. Setback measures distance to D8 river segments. At integer sample positions the closest point is an endpoint or the midpoint of a diagonal.

Each 64 m tile has a coordinate-derived seed per layer. The integral of eligible density determines its stochastically rounded target. A weighted random order favours denser samples and, with clustering enabled, selected 8 m patches. The sampler accepts candidates until it reaches the target or exhausts the tile. Classes use relative weights. Each footprint reserves its nominal radius multiplied by the larger of one and the stored uniform scale. Neighbours closer than the sum of those radii conflict, including across layers. Earlier layers have first choice inside a tile.

A single priority comparison against all original neighbouring proposals settles cross-tile conflicts. This prevents chains of replacements spreading beyond the affected margin. The kit can regenerate selected tile IDs with sufficient surrounding proposals for their maximum footprint. The editor keeps one placement cache per window. A brush can change downstream water, so the editor checks the actual physical masks across the whole grid before reusing any tile. Where inputs remain unchanged beyond this margin, records remain identical, although offsets in concatenated arrays can shift. Dense or oversized footprints may prevent the requested count. The proposal limit is one million.

### Brush edits and placement reuse

Select **Full** to use the export resolution. In **Brush strokes** or **Plants and rocks**, **Resampled** counts the 64 m tiles whose candidate lists were rebuilt. **Spacing checked** also includes neighbours close enough to gain or lose a blocking proposal. The 65 × 65 preview has just one tile.

A cache key stores eight layer-eligibility bits per site plus the exact support height in centimetres for eligible sites. For a fixed resolution and rule list, a positive density depends only on the layer and cell coordinates. This makes an exact comparison possible without a hash or a guessed brush boundary. A resolution or rule change rebuilds the cache. During a brush edit, the cache also detects changes in water depth, river setbacks, sediment and slope wherever these change eligibility. Rebuilding a neighbouring tile's spacing uses all original proposals in its own margin, including proposals which lost a previous tie. The footprint bound accounts for the stored Float scale. The editor publishes a completed frame and its cache together. Undo, redo, cancellation and switching documents do not change the exported format.

To check the editor path against full placement, follow the [two-project walkthrough](Tutorial.md#plants-and-rocks). `scatter-refresh` accepts two documents and an optional odd run count from 1 to 21. Tile IDs are zero-based, in row-major order from the minimum X and Z. Each trial starts with the same before-state. The command alternates execution order and compares every byte in the metadata, transforms, class IDs and cell IDs after each pair of runs. A mismatch exits with an error. The time samples include eligibility checks, placement and conflict resolution. Terrain generation, water simulation, serialization, drawing and storage are outside these timings.

| Width | Edit | Resampled / total | Spacing checked | Equal bytes per run | Full median | Refresh median |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 257 | Protect | 1 / 16 | 4 | 32,623 | 2.896 ms | 1.074 ms |
| 513 | Protect | 4 / 64 | 9 | 196,762 | 15.077 ms | 3.745 ms |
| 1,025 | Protect | 4 / 256 | 16 | 812,965 | 62.507 ms | 11.933 ms |
| 1,025 | Raise | 5 / 256 | 19 | 814,880 | 62.975 ms | 12.500 ms |

Seven Release trials per pair on an Apple M5, macOS 27.2.1. The 513 and 1,025 runs set `values.power` in both projects to 9 and 10 respectively. Raise uses the same centre and radius as Glade, replacing Protect with Raise and setting strength to 0.85. The raised area overlaps tiles 17, 18, 33 and 34. The input comparison also caught a change in tile 50. Timings depend on the workload and system load.

### Measured fixture

The default 257² sample and Forest rules produced 906 plants and 325 rocks against an integral of 1,245.895, a 1.20% shortfall. The package and native CLI produced byte-identical bundles. The portable reader matched all 1,231 support samples and kept each instance at exactly 15 cm of displacement while rejecting 16 cm. The tests cover spacing across layers and tile edges, zero density, a 70 m radius, individual physical gates, rain, partial regeneration and CRC corruption. The 5% density target is a fixture result. It cannot hold when the requested footprints exceed available space.
