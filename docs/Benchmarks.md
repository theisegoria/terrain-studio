# Local benchmarks

The CPU gate measures 20 water ticks over a 257 × 257 landscape with one millimetre of rain per tick, volume-balance discrepancy and a digest of the integer depth raster. A separate dry scatter pass records generation time and relative deviation from integrated density.

The edit fixture appends a Smooth stroke over a Raise stroke at the same grid size. It reports `terrain.edit.incremental` and `terrain.edit.cold` in milliseconds through the final drainage pass. It checks heights, directions and accumulation against a fresh solve and records the height digest as `terrain.edit.height`.

Run a Release build on the same Mac as previous runs. Each command appends to `.bench/history.jsonl` in the working directory. This directory is ignored by Git. Choose an empty destination directory name for the report.

```sh
swift build -c release --product terrain-studio
cli="$(swift build -c release --show-bin-path)/terrain-studio"
"$cli" bench --gate cpu
mkdir -p build
"$cli" bench report .bench/history.jsonl --out build/benchmark-board
```

Open `index.html` or `index.md` in the result directory. Both work offline. The HTML trend covers at most the last 30 values in each group. To combine tools, supply multiple JSONL paths or project directories after `bench report`. Use `--out other.jsonl` on a measurement to choose another history. Existing histories are validated before appending. Avoid putting personal or unrelated data in a history file.

## Editor refresh

These timings cover the CPU work to produce a full preview, including mesh vertices, plan colours and metrics. They exclude the editor's 65 ms delay to combine rapid edits, Metal drawing and screen presentation. The reference was the same Release engine starting from the source each time.

| Edit to the 2049 × 2049 River valley | Fresh median | Reusing earlier work |
| --- | ---: | ---: |
| Append a Lower stroke | 805.8 ms | 671.9 ms |
| Change hydraulic pickup to 1.4 | 907.0 ms | 549.4 ms |
| Show wetness | 899.3 ms | 14.6 ms |

Apple M5, Xcode 27.3, seed 19, eight erosion passes, four initial strokes. Each row uses five pairs in alternating order. The test compares every vertex position, normal and colour, the plan map, profile curves, labels and metrics. All 15 pairs matched. The four starting brush patches occupied 5,685,120 bytes. Other work was running on the Mac, so compare paired results on your own machine before drawing performance conclusions.

~~~sh
TERRAIN_TIMING_2049=1 swift test -c release -j 4 --filter TerrainPreviewTests/fullResolutionRefresh
~~~

The normal test run uses a 129 × 129 grid for this comparison. A separate test writes a bundle from the incremental result after a protected stroke is disabled. It compares every file with a fresh export, including water and scatter data.

From a source checkout, run `./script/check_editor_latency.sh` to exercise the native document and Undo Manager on a procedural 2049 × 2049 valley with history enabled. It applies and undoes three strokes, checks the restored map and profile and samples the main actor every 2 ms while the previews run. A synchronous edit, undo or scheduling gap of 100 ms or more fails this check. Run on an idle machine. This headless measurement excludes the window, SwiftUI layout and Metal presentation.

## Long diagonal brush strokes

The brush now checks a narrower range of columns on each row crossed by a long diagonal.
The weight buffer and undo journal share these ranges when the saved samples outweigh
the row index. Dabs and broad rectangular strokes keep the simpler layout.

The 25 December 2026 fixture uses a 2049 × 2049 River valley, seed 19, zero erosion passes,
and six diagonal strokes at 1.5% radius. The first measurement paints Raise, Lower and
Smooth on a fresh copy of the source. The second starts with all six strokes and removes
Protect, Ramp and Flatten in one refresh. It includes the final drainage calculation.
Neither measurement includes mesh construction, drawing or SwiftUI.

| Operation | `48f9e4b` | With row ranges |
|---|---:|---:|
| Paint three strokes | 19.19 ms | 4.73 ms |
| Return from six strokes to three, including drainage | 151.15 ms | 131.02 ms |
| Retained patch storage after six strokes | 8,404,960 bytes | 3,128,880 bytes |

These are local Release medians from five runs after one warmup on the same Apple silicon Mac.
The baseline ran first. Its 16 MiB journal had discarded the patches needed for this edit and
replayed all three surviving strokes. The new journal restored the last three patches and
reused the first three strokes. The resulting height rasters had identical SHA-256 digests.
Both versions matched fresh solves for protection, flow direction and accumulation.

~~~sh
TERRAIN_TIMING_2049=1 swift test -c release -j 2 --no-parallel --filter TerrainPreviewTests/diagonalBrushHistory
~~~

The regular test uses a 129 × 129 grid and a smaller patch budget. A separate comparison
against `48f9e4b` covered 318 seeded strokes with all six brush tools on grids from 65 to
2049 samples per side. Heights and protection matched at all 39,850,302 sample positions.

## Confirm a timing alert

Keep the original report and history. From the same clean revision, machine, build and gate, record four fresh runs in a **separate** file. Use a new folder for each investigation. This CPU example uses the executable selected above.

~~~sh
mkdir -p build
check=$(mktemp -d "$PWD/build/repeat.XXXXXXXX")
for trial in 1 2 3 4; do
  "$cli" bench --gate cpu --out "$check/repeats.jsonl" || break
done
"$cli" bench report .bench/history.jsonl --confirm-with "$check/repeats.jsonl" --out "$check/board" --fail-on-confirmed
~~~

The original alert still requires a change strictly worse than three noise units. To confirm it, all four fresh values must be worse by more than two units against the **same** five original clean samples. Repeated values never enter that baseline. `--fail-on-confirmed` also fails on incomplete evidence and immediate hash or acceptance-limit failures. `--fail-on-regression` keeps the original alert gate. Choose just one exit policy. A missing or stale repeat file cannot confirm a result.

The extra column reports each repeat. Independent noise can cancel an isolated spike. Repeating the same interference can confirm a false signal, and genuine changes can fail to reproduce. Keep the original alert visible when investigating.

## Interpreting the report

- Each row is scoped by the originating tool, local installation, hardware, OS, build configuration, gate, seed, metric, unit and direction. Seed zero denotes a deterministic fixture without a dedicated random seed. Histories never require a network connection.
- A random installation ID in `~/Library/Application Support/StudioBench/installation.txt` distinguishes similar Macs on the same configuration. The tools read no hardware serial number. Records contain the chip name, model identifier, memory size, OS, UTC time and Git revision when run at the matching repository root. That revision describes the checkout. Rebuild after edits to measure the intended code. Unknown revisions and dirty trees cannot supply baseline values.
- Copied records with the same run ID and metric count once. Conflicting copies are rejected. Separate runs in one millisecond have distinct IDs. A metric absent from the most recent run is marked missing. Use `--aliases names.json` with a JSON object mapping earlier metric names directly to their current names. Alias chains are rejected.
- An exact-byte metric compares the full SHA-256 against the last clean result. A numeric threshold violation is flagged immediately. Other numeric checks compare against the median of five prior clean results. The noise estimate is the larger of 1.4826 times the median absolute deviation and 1% of the absolute median. Worsening by more than three noise units flags a regression. The command writes the report before returning nonzero when `--fail-on-regression` is set and a regression is found.
- The [suite’s Swift reference experiment](https://github.com/theisegoria/studio-suite/blob/main/STUDIO_BENCH.md) uses seed 761 with a fixed generator and 100 histories of 50 observations. The initial rule flagged 13 of 4,500 steady samples at 1% variability and 339 at 5%. It detected all deterministic shifts of four estimated noise units. With measurement noise, it detected 69.78% and 80.02% of four-standard-deviation shifts. Confirm noisy alerts with four independent repeats against the original five-run baseline.

## Source and scope

The CLI uses the same `studio.bench` schema 1 implementation in each independent repository. [StudioBench.swift](../Sources/Kit/StudioBench.swift) has SHA-256 `2e55dec13b9b300c34e137936d57467dd37a99ce8ece87eefbcd85d8d371f041`. [BenchMeasurements.swift](../Sources/Kit/BenchMeasurements.swift) contains the tool-specific fixture and metric list. Tests cover threshold direction, machine separation, clean-history selection, duplicates, missing and renamed metrics, deterministic reporting and malformed input. Longer validation suites remain separate from these quick runs.
