<img src="Resources/IconArtwork/Previews/Default-128.png" width="112" alt="">

# Terrain Studio

Shape and erode a layered landscape, then export its heightfield and deterministic drainage network.

**Developer preview** · macOS 27 on Apple silicon · Swift 6 · Apache-2.0

## Try the sample

Open `TerrainStudio.xcodeproj` with Xcode 27 and run the app, or use `./script/build_and_run.sh`. Open [Sample.terrainproject](Examples/Sample.terrainproject) from the File menu. The sample uses generated data and runs locally.

Adjust relief and erosion passes, then switch to the flow view. Change the grid exponent to export a larger map.

Drag to orbit, use the zoom slider to inspect details, and double-click to reset the camera. Save the project to preserve the inputs. Export creates a separate runtime artifact.

## Command line

```sh
swift build
cli="$(swift build --show-bin-path)/terrain-studio"
mkdir -p build
"$cli" inspect Examples/Sample.terrainproject
"$cli" preview Examples/Sample.terrainproject
"$cli" export Examples/Sample.terrainproject --out build/Example.terrain
"$cli" --help
```

[Engine guide](docs/Engine.md) · [Runtime](Runtime) · [Architecture and roadmap](docs/Roadmap.md) · [Contributing](CONTRIBUTING.md) · [Packaging](docs/Release.md)

## Verification

Run `swift test` for package checks. On a Mac with a graphical login, `./script/test.sh` also builds the application, checks sample reproducibility and export, opens the sample in a dedicated instance and waits for a completed offscreen Metal frame and verified test process exit. Use a new output path for each export.

| Check | Evidence |
| --- | --- |
| Build | Swift package and Xcode application |
| Tests | [Test sources](Tests) and the local verification script |
| Device | The smoke check covers a Mac GPU frame. External hardware and host-game behaviour require separate testing. |
| Reference | See the [engine guide](docs/Engine.md) for methods, limits and reproducible checks. |

This is a source preview. Published binaries, when available, are distributed through GitHub Releases.

## License

[Apache License 2.0](LICENSE) · [NOTICE](NOTICE)
