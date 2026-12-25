# Terrain Studio walkthrough

A longer tour of the app and the command line, one feature at a time. For the short version, start with the [README](../README.md). The app also has a guide of its own under Help.

## Try the sample

Open `TerrainStudio.xcodeproj` with Xcode 27 and run the app, or use `./script/build_and_run.sh`. Open [Sample.terrainproject](../Examples/Sample.terrainproject) from the File menu. The sample uses generated data and runs locally.

Choose **Landforms…** (⌥⌘G) to compare all five shapes with the same seed and brush strokes. **Shuffle** tries a new seed without changing the document. Choose **Use Landform** to apply the shape and seed in one edit. Or open a [ready-to-edit canyon](../Examples/Landforms/Canyon.terrainproject), [caldera](../Examples/Landforms/Caldera.terrainproject), [island chain](../Examples/Landforms/Islands.terrainproject) or [highlands](../Examples/Landforms/Highlands.terrainproject).

In **fBm base**, adjust the [feature scale and domain warp](Engine.md#procedural-landforms). Adjust relief and erosion passes, then switch to the flow view. Change the grid exponent to export a larger map.

Open the [caldera](../Examples/Landforms/Caldera.terrainproject), choose **Full** and turn on **Overlays → Shaded relief** (⇧⌘R). Orbit the rim and turn off **Flow** for a clearer view. Enable **Inspect water depth** (⇧⌘D) and move the pointer across the shore to compare the [estimated water depth and nearest grid sample](Engine.md#water-at-the-bank).

Press **⇧⌘B** and choose **Raise**. In **3D**, Option-drag to turn the hill towards you. Drag on the slope to [paint a ridge](Engine.md#paint-on-the-terrain). The white outline follows the terrain. Release to apply the stroke or press Esc to cancel. Switch to **Map** for an overhead view or press **⌥⌘P** for precise coordinates.

Choose **Full**, paint a stroke and undo it. The editor [reuses the earlier layers](Engine.md#incremental-previews) and recalculates erosion and drainage in the background. Try switching the wetness overlay on and off to inspect the same simulation. Export starts from the current document inputs.

Choose **Analysis → Traversal** to [inspect the terrain for movement](Engine.md#gameplay-analysis). Change the maximum grade and water depth, find stream crossings and chokepoints, then export the four maps for use in a game.

Drag to orbit, use the zoom slider to inspect details, and double-click to reset the camera. Save the project to preserve the inputs. Export creates a separate runtime artifact.

## Sculpt a cave

Open the built-in river valley and choose **Caves and overhangs → Try three caves**. Drag to orbit the outcrops and compare **Ground only** with **Volume surface**. Edit a layer, change its material or move it in the stack. Choose **Add volume layer** for a sphere, box or tunnel. Positions and sizes are in metres, with Y up.

Enable **Noise displacement** to roughen a surface. Set the amplitude in metres, the wavelength and a repeatable seed. **Mesher** switches between dual contouring and surface nets. **Try the cave example** still loads the original surface nets example. Both examples use the 257 × 257 river valley grid.

```sh
terrain-studio volume Examples/Sample.terrainproject --rules Examples/ThreeCaves.json --out Three.terrainproject
terrain-studio export Three.terrainproject --out Three.terrain
terrain-studio volume-check Three.terrain
```

The [Terrain 1.3 guide](BUNDLE_FORMAT.md#optional-caves-and-overhangs-in-13) explains sparse distance bricks and command-line replay. Export includes a combined mesh and preserves the original elevation raster for water, erosion and scatter. For a volume-aware octree, use a Voxel Octree Baker build that accepts Terrain 1.3. Older column readers reject these bundles.

## Import measured heights and try a dig

Choose **Import** with a square `height.u16` in little-endian centimetres on a 1 m grid. Use a new project for an exact round trip. Existing brushes and enabled layers still apply. Under **fBm base → Grid origin**, you can record projected coordinates, an elevation datum, a grid north bearing and a WGS 84 UTM zone. The exported manifest will contain those values. `terrain-studio locate` converts between samples, projected metres and latitude and longitude. See [input dimensions and coordinates](BUNDLE_FORMAT.md#exact-centimetre-sources-and-local-reference).

Open **Hydrology solve → Dig and flow**. Select a cell, dig, advance one tick or run, then pause to inspect the depth and displaced plants and rocks. **Export snapshot** writes the edited terrain and water together. To resume the simulation later, choose **Save session…** and then **Open session…** on the same project. If you’ve exported only a snapshot, **Done** and **Open session…** still ask before discarding unsaved simulation changes. Reset starts again without asking. The project remains unchanged.

Before the first tick, select a cell and choose **Cell rates…**. Set **Spring** to 35 and **Evaporation limit** to 3. Apply, then choose a cell along the map edge to add river inflow. The purple dots mark local rates. Use **Local rates** to return to a cell. **Reset** discards the current run but keeps these settings. [Replay the example in a C99 host](DEFORMATION_CONTRACT.md#local-sources-and-sinks).

With rain and local rates off, choose **Level still pools** to remove a residual slope without changing a shoreline or advancing the clock. In the [five-cell example](../Examples/Water/StillPool.terrainproject), moving 3 L eliminates a 4 mm difference in surface height. The [CLI and C99 guide](DEFORMATION_CONTRACT.md#level-still-pools) includes the measured limits on rough ground.

To let a shallow film drain or reach dry cells, pause and choose **Settle water**. This can move the shoreline without advancing time. The [worked example](DEFORMATION_CONTRACT.md#settle-water-across-a-shoreline) fills a fresh cut, checks the saved depth map and resumes the run. The same edit is available through `simulate --settle-water` and the C99 runtime.

The [scripted example](DEFORMATION_CONTRACT.md#replay-a-cut-on-a-centimetre-map) reimports the sample at full precision, adds forest and cave layers, and checks the water balance after three digs.

## Transient water preview

In **Hydrology solve**, enable **Transient water** and choose the number of 50 ms ticks and rain in millimetres per tick. The water tint deepens with depth. **Full** shows the export grid. Disable the option to restore the original steady terrain export. The same integer solver is available in the CLI and as a [C99 header](../Runtime/terrain_water.h).

```sh
swift run terrain-studio water Examples/Sample.terrainproject --ticks 12 --rain-mm 1 --out Rain.terrain
swift run terrain-studio water-check Rain.terrain
./script/test_water.sh
```

See the [crater example](../Examples/Water/crater.c), [deformation contract](DEFORMATION_CONTRACT.md) and [bundle format](BUNDLE_FORMAT.md). A [session file](DEFORMATION_CONTRACT.md#save-and-resume-a-session) saves a dig-and-flow run and resumes it byte for byte, as [resume.c](../Examples/Water/resume.c) shows for a host. Run `./script/test_grid.sh` for the [grid transform](BUNDLE_FORMAT.md#optional-grid-transform) checks.

## Plants and rocks

Choose **Plants and rocks → Add scatter layer** to place prototype markers. Set spacing, density and exclusions, then choose **Full** to inspect the export grid. The exported [1.2 bundle](BUNDLE_FORMAT.md) contains transforms, classes and ground support records. A host supplies meshes. Without active scatter, existing exports retain the original format.

```sh
swift run terrain-studio scatter Examples/Sample.terrainproject --rules Examples/Forest.json --out Forest.terrain
swift run terrain-studio scatter-check Forest.terrain
./script/test_scatter.sh
```

To see local regeneration, open [Glade](../Examples/Glade.terrainproject), select **Full** and disable the Protect stroke in the layer stack. The inspector shows one resampled tile and four spacing checks out of sixteen. Undo restores the clearing. Compare the editable example with the unprotected forest from the command line.

```sh
swift run terrain-studio scatter Examples/Sample.terrainproject --rules Examples/Forest.json --out Forest.terrainproject
swift run terrain-studio scatter-refresh Forest.terrainproject Examples/Glade.terrainproject --runs 7
```

See the [placement guide](Engine.md#plants-and-rocks) and [portable reader](../Runtime/terrain_scatter.h).

## Scan real ground with an iPhone

[Ground Scan](../iOS) is an iPhone companion that measures ground with the LiDAR scanner of an iPhone Pro. A field scan is a 65, 129 or 257 sample `height.u16` at one metre per sample. Send the `.groundscan` folder to the Mac with AirDrop or Files, then choose **File → Import Capture…** or run `terrain-studio import-scan Field.groundscan --out Field.terrainproject`. Use **Hydrology solve → Compare Ground Scan…** or `terrain-studio compare-scan` to compare the terrain with a 2 cm patch or field scan. A patch can serve as a reference only. The [format](BUNDLE_FORMAT.md#ground-scan-captures) is checked on generated surfaces. The [device checks](../iOS/docs/DEVICE_CHECKS.md) are still open. Build the app from `iOS/` with `xcodegen generate` and your own signing team.

On the iPhone finish screen, **Follow local slopes in gaps** previews a second estimate for field holes surrounded by measurements. Switch it off to restore the original heights before saving. Either way, blue cells stay marked as estimates. The [synthetic field measurements](../iOS/docs/FIXTURES.md#estimating-missing-field-heights) and [bundle details](BUNDLE_FORMAT.md#ground-scan-captures) explain what changes.

## Pair Ground Scan with this Mac

From **File → Pair iPhone…**, display a one-use QR code. On the iPhone, choose **Library → Macs → Scan Pairing Code** in [Ground Scan](../iOS), then open a saved scan, choose **Send to Mac** and confirm the transfer on both devices. Back in Terrain Studio choose **File → Import Received Capture…** to create a project from a field scan. Patch scans are comparison references. See [local transfer and checks](PhoneLink.md).

## Interoperability

[One terrain, two consumers](../Examples/Interop/README.md) exports a 65 × 65 landscape as glTF, trains an indirect-light field with Neural Light Studio and bakes 25 cm cells with Voxel Octree Baker. The optional C++ checker compares both runtime outputs against the source.

## Project history

After an edit, choose **Keep History** to save undo and redo with the `.terrainproject` file. Use **Project History** in the toolbar to inspect edits, change the storage limit or relink a moved asset. Paint a stroke or toggle a layer and reopen the saved project. The terrain bundle, water state and scatter exports stay separate.

Open a writable copy of [History.terrainproject](../Examples/History.terrainproject) to try it. Three edits are active. Choose **Edit → Redo** for “Simulate 18 rainfall ticks”, then undo to return to the saved state.

A project with history may contain deleted data. Use the [history commands](STUDIO_PROJECT.md) to make a clean copy of the current content before sharing.

```sh
mkdir -p build
work=$(mktemp -d "$PWD/build/history-demo.XXXXXXXX")
swift build -c release --product terrain-studio
cli=.build/release/terrain-studio
"$cli" history init Examples/Sample.terrainproject --out "$work/Working.terrainproject"
"$cli" history verify "$work/Working.terrainproject"
"$cli" history extract "$work/Working.terrainproject" --out "$work/Current.terrainproject"
```

## Send to Game

Use **Send to Game** (⌥⌘L) to publish a snapshot into a local development channel. The [Studio Link guide](STUDIOLINK.md) covers optional sending after save, file transfer and host acknowledgements. This tool supports whole `.terrain` folders and their scatter layers. The full bundle is simulation data. Only the authoritative host should apply it. The presentation-only scatter option leaves out all terrain rasters.

To send an existing asset, substitute its path in `terrain-studio link send Valley.terrain --channel preview --id sample`. Use the returned sequence number with `terrain-studio link status --channel preview --seq 1`. Run `./script/check_link.sh` for an isolated sender and C99 receiver check. The inspection receiver deliberately rejects updates.

## Local benchmarks

Run `terrain-studio bench` to record a local measurement. The [benchmark guide](Benchmarks.md) explains how to compare measurements, combine histories and interpret alerts.

The CPU gate measures 20 water ticks over a 257 × 257 landscape with one millimetre of rain per tick, volume-balance discrepancy and a digest of the integer depth raster. A separate dry scatter pass records generation time and relative deviation from integrated density.
