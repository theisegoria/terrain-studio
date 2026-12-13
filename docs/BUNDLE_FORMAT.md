# Terrain bundle 1.1

A 1.0 export has the original `version: 1` manifest, no minor field and no transient raster. All ground, drainage and mesh files keep their [existing meanings](Engine.md). Width and height count one-metre grid samples, row major with X increasing first. Ground units are centimetres, unsigned little endian.

Opting into transient water adds `versionMinor: 1` to that manifest. Read `water_depth.u16` as width × height unsigned little-endian depths above the ground, one millimetre each. The manifest records `water_unit_m` (0.001), `water_step_s` (0.05), `water_ticks` (authoring steps before export), `water_bytes` and `water_crc32` (unsigned decimal IEEE CRC-32 of those bytes). Reject malformed lengths and checksums, other major versions or unsupported units. Reject depths above 65.535 m. A reader that only renders the static terrain may ignore these additions.

This is an initial state for a game. Start with empty pipe accumulators. Exact resumption mid-simulation also needs the pipe values and rates described in [the deformation contract](DEFORMATION_CONTRACT.md).
