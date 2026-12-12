# Terrain Studio

## Authoring a landscape

Start with the procedural landscape or import a square PGM (P2 or P5) or little-endian unsigned R16 height map. Imports support 2–4097 samples per side. Imported values are normalized to the selected relief and bilinearly resampled. The seed changes the procedural source only.

Choose **Brushes** (Shift-Command-B) for the top-down map. A drag records one undoable layer. Raise and Lower change elevation by up to one quarter of the relief multiplied by strength. Smooth blends a 3 × 3 neighbourhood. Flatten uses the start elevation. Ramp interpolates between the elevations at each end. Protect locks cells against later strokes and erosion. Protected areas appear gold on the map. Use the eye, arrow and trash buttons to toggle, reorder or remove layers. Choose **View in 3D** to return to the orbit camera.

Strokes are stored as normalized points in the document, so changing the export grid replays the same path. Each layer stores up to 256 points. There are at most 256 layers. The map first evaluates base heights and an optional protected plateau, then the ordered brush layers, erosion and drainage. The 65 × 65 preview is illustrative. Exports run the full configured resolution of 2 raised to the grid exponent, plus one sample on each axis. Exponents 6–11 span 65–2049 samples.

## Erosion, drainage and learning

The conservative solver uses a thermal slope threshold and a runoff-weighted incision term. Each pass moves material to a lower cardinal neighbour, preferring loose sediment, then soil and finally bedrock. Protected cells never transfer material. The solver alternates scan direction, computes runoff from the initial field and recomputes drainage after the last pass. It is a simplified transport model. It does not simulate a time-dependent fluid volume.

An integer priority flood fills closed basins from the perimeter. Eight-direction routing chooses the steepest descent, with integer weights 1000 and 707. Flat cells retain a flood parent. Reverse traversal calculates upstream area, including the current cell. The Swift and C++ implementations use the same queue and tie order. Determinism applies to the hydrology solve given identical integer heights.

The **Learned** view uses a 157-parameter local network trained on demand on six generated landscapes. It predicts a height residual from eight neighbours, rain, slope, iteration count and a constant. The 12 hidden units use tanh. Training runs locally, once per process, with no downloads. The prediction is experimental and may lose or gain material. Exports always use the conservative solver. The model has no full-resolution or tiled training path.

```sh
swift run -c release terrain-studio train --out erosion.json
swift run -c release terrain-studio compare erosion.json
swift run -c release terrain-studio compare erosion.json Examples/Sample.terrainproject
swift run -c release terrain-studio build --size 2049 --seed 19 --out valley.terrain
swift run -c release terrain-studio hydro valley.terrain/height.u16 --out drainage
```

The comparison reports root mean square error in centimetres for both the learned result and the uneroded field against the solver on the same 65 × 65 grid. The sample seed 19 is outside the six training seeds. One local run measured 91.85 cm and 162.96 cm respectively. This single landscape does not establish performance on imported maps or other settings.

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
| scene.gltf | Embedded 65 × 65 surface mesh in world metres with Y up |

The glTF mesh samples the full solve every `meshStep` cells. Use the rasters for full-resolution heights. To verify an independent C++23 solve against the bundle, run the following from this repository.

```sh
swift test
clang++ -std=c++23 -O2 Tests/Runtime/parity.cpp -o /tmp/terrain-parity
/tmp/terrain-parity valley.terrain 2049
```

The parity program reads `height.u16` through `Runtime/terrain_hydro.hpp`, recomputes the drainage and compares every direction, filled level and accumulation value.
