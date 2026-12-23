# Changelog

Dates are when the work landed in this repository. Terrain Studio is a developer preview: file formats stay readable, but commands and controls can still change.

## 0.2.0 (not released yet)

The first version meant for download. Everything below was built since December 13, 2026.

### Make terrain

- Five landforms from one seed: river valley, highlands, terraced canyon, caldera and island chain. A new document opens a gallery that compares them before you choose.
- Brush strokes painted on the 3D surface or on a map, with layers you can reorder, protect and switch off.
- Hydraulic, thermal and fluvial erosion, with strata of different hardness.
- Caves and overhangs from spheres, boxes and tunnels.
- A shaded relief view with grass, rock, snow and water depth. It changes neither the project nor the export.
- Plants and rocks placed by rules for height, slope, wetness and spacing. The export holds positions and classes, not meshes.
- Import of square 16-bit height maps in centimetres, with optional map coordinates.

### Work with water

- Drainage, rivers and lakes solved for the whole map.
- Dig and flow: cut into the ground, run water through it, and save the session to continue later.
- Springs, rain, evaporation and river inflow. Still pools can be levelled without moving their shore.
- Traversal maps for passable ground, fords, narrow places and height advantage.

### Use it in a project

- Folder export with a manifest, checksums, a sampled mesh and C99 readers.
- Exporting to a name you have used before now replaces that export. Files the export didn't write, such as an engine's sidecar files, stay. An unrelated folder is never replaced.
- Heightmap and weight maps as plain images: a 16-bit PNG and `.r16` with the scale written out, and masks for cliffs, channels, wet ground, sediment and high ground.
- A choice of mesh density from 65 to 1025 vertices per side, and `scene.glb` as one binary file.
- Commands refuse to write over a file they are reading, including through a link.
- `--version` for the command-line tool.
- Undo history saved with the project, if you ask for it.
- Studio Link sends an export to a running game on the same Mac.
- Ground Scan captures from an iPhone can be imported or compared. Importing shows its progress and can be cancelled without leaving anything behind. The iPhone app is not part of this download.

### Find your way around

- File > Open Example, a short offline guide in English and Japanese, and Help > Check for Updates.
- Open Demo is now Shift-Command-N. Its old shortcut belongs to the Dock.
- Licenses and credits are inside the app, under Acknowledgements.

### Known limits

- Erosion and water are estimates made for games. Some settled pools miss their target height by a few millimetres. [Engine.md](docs/Engine.md) and [DEFORMATION_CONTRACT.md](docs/DEFORMATION_CONTRACT.md) list the measurements.
- The exported mesh is a sample of the map, 65 × 65 vertices unless you choose more, up to 1025 × 1025. When there are caves it is the combined surface.
- The Japanese interface has not been reviewed by a native reader.
