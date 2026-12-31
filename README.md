<img src="Resources/IconArtwork/Previews/Default-128.png" width="112" alt="">

# Terrain Studio

Make eroded terrain with rivers, lakes, caves and plants on your Mac, then export it as plain files a game can read.

[日本語](README.ja.md) · [Walkthrough](docs/Tutorial.md) · [What changed](CHANGELOG.md)

## Get it

Check [Releases](https://github.com/theisegoria/terrain-studio/releases) for Mac downloads or [build from source](#build-from-source).
If you have a disk image, drag Terrain Studio to Applications and copy the Examples folder somewhere writable.

You need a Mac with Apple silicon and macOS 27. The app works offline and has no account.

## A two-minute first example

1. Choose **File → New**. Compare five shapes made from one seed, press **Shuffle** for a new seed, then choose **Use Landform**. **Landforms…** (⌥⌘G) opens the gallery again later.
2. Press ⇧⌘B, choose **Raise** and drag on the slope to paint a ridge. Erosion and drainage are worked out again in the background.
3. Choose **Export** (⇧⌘E) and pick a name.

**File → Open Example** has a caldera, a canyon, a planted glade and a still pool to take apart. The [walkthrough](docs/Tutorial.md) covers caves, digging, plants, iPhone scans and saved history.

## What it exports

An export is a folder ending in `.terrain`. It holds:

- `manifest.json`, which describes every other file, with sizes and checksums
- the height of the ground in centimetres, one sample per metre, as unsigned 16-bit values
- drainage and, if you turn them on, water depth, plant and rock positions, and caves
- `scene.gltf`, a mesh for a quick look in any glTF viewer. Choose its density in the Export panel, and add a binary `scene.glb` if you want one file

The Export panel can also write a **heightmap and weight maps** instead: a 16-bit PNG, the same samples as `.r16`, and 8-bit masks for cliffs, channels, wet ground, sediment, high ground and the rest. A manifest gives the scale in metres.

The [format is documented](docs/BUNDLE_FORMAT.md), and [Runtime](Runtime) has C99 readers with no dependencies. Exporting to the same name again replaces that export and keeps any files your engine added beside it.

## Known limits

- Erosion and water are estimates made for games, not for engineering or flood planning. [Engine.md](docs/Engine.md) lists the methods and measurements.
- The mesh is a sample of the ground, 65 × 65 unless you choose more, up to 1025 × 1025. With caves it is the combined surface, and the cave cell size sets its density.
- The heightmap and weight maps leave out caves, plants, rocks and water.
- Plants and rocks are exported as positions and classes. You supply the models.
- The exports are plain files. They have not been tested inside a game engine.
- The Japanese interface has not been reviewed by a native reader.

## Build from source

You need Xcode 27.

```sh
git clone https://github.com/theisegoria/terrain-studio.git
cd terrain-studio
./script/build_and_run.sh
```

Or open [TerrainStudio.xcodeproj](TerrainStudio.xcodeproj), select **My Mac** and press ⌘R. A development team is not needed.

The command-line tool does the same work without a window:

```sh
swift build
cli="$(swift build --show-bin-path)/terrain-studio"
mkdir -p build
"$cli" inspect Examples/Sample.terrainproject
"$cli" export Examples/Sample.terrainproject --out build/Example.terrain
"$cli" export-maps Examples/Sample.terrainproject --out build/ExampleMaps
"$cli" --help
```

Run `swift test` for the package tests, `./script/verify_xcode.sh` for the three Xcode schemes, and `./script/test.sh` for everything, including a check that opens the app. See [Contributing](CONTRIBUTING.md), the [architecture and roadmap](docs/Roadmap.md) and [how releases are packaged](docs/Release.md).

## Credits and license

Made by Benjamin Haire. [Apache License 2.0](LICENSE) · [NOTICE](NOTICE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
