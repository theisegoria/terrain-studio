# One terrain, two consumers

Generate a 64 m × 64 m landscape and send the same embedded glTF to Neural Light Studio and Voxel Octree Baker. The two outputs are a trained indirect-light field and a sparse voxel octree with **25 cm cells**. All data comes from Terrain Studio's procedural generator with seed 19.

## Run offline

Use a Metal-capable Mac running macOS 27 with Xcode 27 and its C++ compiler installed. Supply absolute paths to three local executables. The sample never downloads tools, installs dependencies or searches neighbouring checkouts.

From the Terrain Studio repository root, replace the three executable paths and run the following commands. The parent of the output directory must exist. Choose a fresh output name on each run.

```sh
terrain=/path/to/terrain-studio
light=/path/to/neural-light
voxel=/path/to/svo-bake
mkdir -p build
Examples/Interop/run.sh \
  --terrain "$terrain" --light "$light" --voxel "$voxel" \
  --out "$PWD/build/valley-25cm"
(cd build/valley-25cm && shasum -a 256 -c SHA256SUMS)
```

To test runtime integration, pass either or both header directories from the matching releases. The Neural Light directory must contain `nlight_decoder.h` and the Voxel directory must contain `svo.hpp`.

```sh
Examples/Interop/run.sh \
  --terrain "$terrain" --light "$light" --voxel "$voxel" \
  --light-runtime /path/to/light/Runtime \
  --voxel-runtime /path/to/voxel/Runtime \
  --out "$PWD/build/valley-runtime"
diff -u build/valley-25cm/SHA256SUMS build/valley-runtime/SHA256SUMS
```

The script exits on the first failed check. It keeps the output directory for diagnosis, including the compiled checker and intermediate files.

## What to inspect

1. Terrain Studio builds `valley.terrain` with a 65 × 65 grid, 1 m spacing and centimetre height units. The checker compares each vertex in `scene.gltf` with `height.u16` and tests the winding of every triangle in Y-up coordinates.
2. Neural Light embeds the glTF in `valley.nlightproject`. The script compares those bytes against the original, samples both default lights into `samples.f32`, trains `valley.nlight` and records the comparison in `lighting.txt`. See `decoded-rgb.txt` for a world-space probe at the brightest sample. With the C decoder header, the checker also decodes the full field and measures error on the trainer's held-out subset.
3. Voxel bakes `valley.svo` and renders `view.ppm`. The script passes `--cell-cm 25` to **both** `bake` and `compare` on the original glTF. It requires `voxel_size_m` in `octree.json` and `cell_m` in `depth.json` to equal 0.25. The default 2 cm grid would exceed the 1,024-cell limit per axis. If the comparison rejects or ignores the flag, check that `svo-bake --help` lists it for `compare`.
4. Read `checks.txt` for geometry, lighting and render checks. With the C++ runtime header, the checker also reads the saved octree and casts a ray straight down at every raster vertex.

## Observed run

These measurements came from local release CLIs on Apple silicon with macOS 27.2.1 and Xcode 27.2. The offline runs with and without the optional headers produced matching SHA-256 digests for all five files in the manifest. Changing tool versions, hardware or training defaults can change the numbers.

| Measurement | Result |
| --- | --- |
| Raster agreement and winding | 4,225 vertices matched and 8,192 triangles faced up |
| Samples with positive indirect light | 8,104 of 8,192 across both layers |
| Two-layer field | 17,248 bytes, held-out relative MSE 0.027846 on 1,170 samples |
| Portable light decoder | 8,187 nonzero predictions, held-out relative MSE 0.027846 |
| Octree | 249,538 occupied cells in 1,021 chunks, 2,689,784 bytes |
| +Z projection, 128 × 128 rays | 1,945 matched hits, 0 missed triangle hits, 41 extra voxel hits |
| Absolute depth error on matched rays | Mean 0.793 m, 95th percentile 1.171 m |
| Downward rays through the saved octree | 4,225 hits, mean absolute height error 0.468 m, 95th percentile 0.795 m |

Cell size describes the grid spacing. It does **not** bound surface error. Steep slopes can put a voxel's first intersection well above a vertex, and the +Z comparison measures depth along a different axis. A full set of downward hits still leaves measurable height error.

The light samples represent indirect illumination. The validation set comes from this same scene. These measurements say little about other landscapes or final game rendering. The checker deliberately targets this fixture's embedded glTF layout, the two-layer NLGT v1 field and SVOB v1. Use a glTF library for arbitrary assets.
