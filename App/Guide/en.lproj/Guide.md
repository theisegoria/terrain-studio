# Terrain Studio

Make a landscape, shape it by hand, and export heights and water that a game can read. Everything runs on this Mac.

## Start with an example

Choose **File → Open Example**. Each one opens as an untitled copy, so you can change anything and the original stays as it is.

- **Caldera** is a basin with an uneven volcanic rim.
- **Terraced canyon** is a channel that steps down between cliffs.
- **Protected glade** keeps a clearing free of trees with a brush stroke.
- **Still pool** is a small map for trying the water tools.

## Shape the ground

- A new document starts with five shapes to compare. Choose **Landforms…** (⌥⌘G) to see them again. **Shuffle** tries another seed.
- Press ⇧⌘B, choose a brush, then drag on the terrain. Hold Option and drag to turn the view.
- Press Esc to cancel a stroke, or ⌘Z to undo it.
- Choose **Full** to see the terrain at the size you will export.

## Follow the water

- Under **Overlays** in the inspector, turn flow, wetness and shaded relief (⇧⌘R) on or off.
- In **Hydrology solve**, open **Dig and flow** to dig a hole and run water through it. Choose **Save session…** to continue later, or **Export snapshot…** to use the result in a game.
- In **Traversal**, look for crossings and narrow places a player has to pass.

## Export

Choose **Export** (⇧⌘E). You get a folder with the heights, the water, a mesh and a manifest that explains each file. Exporting to the same name replaces the earlier export.

Under **Format**, choose **Heightmap and weight maps** if your tool imports images: a 16-bit heightmap, masks for cliffs, channels and wet ground, and the scale. These leave out caves, plants and water.

## Good to know

- Erosion and water are quick estimates made for games. They are not a survey or a flood forecast.
- Choose **Keep History** to save undo with the project. A project with history can hold work you deleted, so make a clean copy before you share it.
