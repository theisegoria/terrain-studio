# Terrain Studio architecture and roadmap

The document window and `terrain-studio` share StudioKit. The front end owns selection, camera and playback. The kit owns project decoding, the processing pipeline, preview geometry and export. The game-facing reader lives in `Runtime`. The app does not need a game checkout.

A `.terrainproject` project is a versioned JSON document with the tool identifier, a name, numerical controls and optional embedded input. Imports may contain private data. Inspect a project before sharing it. `.terrain` is the runtime export. The [engine guide](Engine.md) covers the format and supported inputs.

## Validation and development priorities

These are targets for continued development. A passing demo covers only the included fixture.

1. Compare priority-flood drainage and accumulation against a portable reader.
2. Evaluate tiled learned previews against full simulation.
3. Expand brush replay and material layers.
