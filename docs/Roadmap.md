# Terrain Studio architecture and roadmap

See [0.2 targets and what was built](Version-0.2.md) for the state of each feature, its original target and the measurements.

The document window and `terrain-studio` share StudioKit. The front end owns selection, camera and playback. The kit owns project decoding, the processing pipeline, preview geometry and export. The game-facing reader lives in `Runtime`. The app does not need a game checkout.

A `.terrainproject` project is a versioned JSON document with the tool identifier, a name, numerical controls and optional embedded input. Imports may contain private data. Inspect a project before sharing it. `.terrain` is the runtime export. The [engine guide](Engine.md) covers the format and supported inputs.

## Validation and development priorities

These are targets for continued development. A passing demo covers only the included fixture.

1. Extend the existing C++ drainage parity tests to multi-basin worlds and larger imported maps.
2. Broaden the [tiled U-Net comparison](Engine.md) to custom maps and measure solver and inference latency together.
3. Expand brush replay and material layers.
