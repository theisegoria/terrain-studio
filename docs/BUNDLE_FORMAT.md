# Terrain bundles 1.0 through 1.2

A 1.0 export has the original `version: 1` manifest, no minor field and no transient raster. All ground, drainage and mesh files keep their [existing meanings](Engine.md). Width and height count one-metre grid samples, row major with X increasing first. Ground units are centimetres, unsigned little endian.

Opting into transient water adds `versionMinor: 1` to that manifest. Read `water_depth.u16` as width × height unsigned little-endian depths above the ground, one millimetre each. The manifest records `water_unit_m` (0.001), `water_step_s` (0.05), `water_ticks` (authoring steps before export), `water_bytes` and `water_crc32` (unsigned decimal IEEE CRC-32 of those bytes). Reject malformed lengths and checksums, other major versions or unsupported units. Reject depths above 65.535 m. A reader that only renders the static terrain may ignore these additions.

This is an initial state for a game. Start with empty pipe accumulators. Exact resumption mid-simulation also needs the pipe values and rates described in [the deformation contract](DEFORMATION_CONTRACT.md).

## Optional scatter in 1.2

Active scatter layers select `versionMinor: 2`. The legacy height, drainage, mesh and optional water members retain their existing encoding. Without active scatter, the exporter omits every scatter key and file and retains the original 1.0 or 1.1 layout.

The `scatter` array in the manifest lists layer IDs, counts and member descriptors with relative path, byte count and unsigned IEEE CRC-32. Each layer ID uses lowercase ASCII letters, digits, underscores and hyphens. Within `scatter/` each ID names four files.

| Suffix | Record |
|---|---|
| `.json` | Schema version, tile size, layer rules, classes, seed, counts and integrated density |
| `.instances.f32` | Five little-endian floats per instance in order X, Y, Z, yaw in radians, uniform scale |
| `.class.u16` | Little-endian zero-based index into that layer’s class array |
| `.cell.u32` | Little-endian row-major support sample index, Z × width + X |

The three arrays share record order. The support sample's centimetre height converted to metres supplies Y. Hosts use the class prototype ID to resolve their own meshes. The exported glTF is unchanged. See [the deformation contract](DEFORMATION_CONTRACT.md) for displacement behaviour.
