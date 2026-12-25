# Ground Scan device checks

Everything Ground Scan does with real sensors is untested until someone runs
it on a phone. The simulator has no LiDAR, so the automated tests only cover
the replayed fixtures (see `FIXTURES.md`). This list is what has to be checked
by hand on an iPhone Pro with a LiDAR scanner.

Result is one of **Pass**, **Fail** or **Unverified**. Every row starts as
Unverified. Change a row only after doing the check on a device, and record
the details below the table.

For each session, record: the phone model, the iOS build, the date and time,
the battery level at the start and the end, the loop closure the Finish screen
reports, and the coverage percentage.

## Install and first run

| # | Check | Expected | Result |
| --- | --- | --- | --- |
| 1 | Build and install on an iPhone Pro with your own signing team set in Xcode (the project ships with none) | The app installs and launches | Unverified |
| 2 | First-run screen | Explains what is recorded and where it goes; shows "LiDAR scanner: yes" | Unverified |
| 3 | Install on an iPhone without LiDAR | First run shows "LiDAR scanner: no"; both scan modes are disabled with the reason; sample replays still work | Unverified |
| 4 | Start a field scan for the first time | iOS asks for the camera with the app's reason text; refusing leaves a clear message, not a blank screen | Unverified |

## Field scan

| # | Check | Expected | Result |
| --- | --- | --- | --- |
| 5 | Scan a flat 64 m field: sixteen passes 4 m apart, start and end on the marker | Height range of the saved map under 0.2 m; loop closure under 0.3 m in height | Unverified |
| 6 | Scan a field with a visible slope, and measure the fall between two points with a level or a known reference | The map's fall between those points matches within a few centimetres | Unverified |
| 7 | Heading convention: face a known direction when setting the start marker | The map's top edge is the way you faced; the first pass runs up the west edge; the position arrow moves the way you walk | Unverified |
| 8 | Coverage at 4 m pass spacing in landscape, phone aimed about 3 m ahead | No uncovered strips between passes | Unverified |
| 9 | The same walk holding the phone in portrait | Note whether strips are left between passes; if so the guide spacing needs to change for portrait | Unverified |
| 10 | LiDAR range in bright sun on grass | Note the distance at which high-confidence depth stops; the default limit is 4 m | Unverified |
| 11 | Pass guide during the walk | Pass number, direction and sideways offset agree with where you are | Unverified |
| 12 | Long grass (over 10 cm) | Note how far above the true ground the map sits at the 20% setting, and whether a lower percentile helps | Unverified |
| 13 | Walk a full 64 m field from a full charge | The scan completes; record battery used and whether a heat warning appeared | Unverified |
| 14 | Leave the phone in the sun until it is hot, then scan | The heat warning appears and the scan keeps working or stops cleanly | Unverified |
| 15 | Lock the phone, or take a call, in the middle of a scan | The tracking badge reports the interruption; on return the scan either continues without a visible step in the map, or the step shows up as a large loop closure | Unverified |
| 16 | Finish without returning to the marker | Finish screen says drift is unknown and still lets you save | Unverified |
| 17 | Drift correction on a walk whose loop closure is over 0.3 m | "Correct drift" rebuilds the map; a known flat area is flatter afterwards | Unverified |
| 18 | Two walks of the same square, each covering half with a shared strip, both started on the same marker facing the same way | "Stitch" produces one map with no step along the shared strip | Unverified |

## Patch scan

| # | Check | Expected | Result |
| --- | --- | --- | --- |
| 19 | Scan a patch of bare ground from about a metre | Coverage over 95%; the shaded map shows the relief you can see | Unverified |
| 20 | Scan a flat board or paving slab | Roughness at 0.1 m close to the sensor noise; record the value as the noise floor | Unverified |
| 21 | Scan a patch with an object on it (a bag, a chair leg) | Record whether mesh classification marks the object's cells as excluded outdoors. iOS only classifies indoor surfaces (floor, wall, seat, table and so on) and has no plant class, so this may do nothing on grass | Unverified |
| 22 | Colour | The orthophoto in the saved bundle looks like the ground and is not rotated or mirrored against the height map | Unverified |

## Puddles

| # | Check | Expected | Result |
| --- | --- | --- | --- |
| 23 | After rain, outline the real puddles on a field scan made of the same ground | Outlines save into the scan and reappear when reopened | Unverified |
| 24 | On the Mac, `terrain-studio compare-scan` with `--puddles` on that scan | Reports an overlap score; record it with the rain amount used | Unverified |

## Storage and hand-off

| # | Check | Expected | Result |
| --- | --- | --- | --- |
| 25 | Share a saved scan by AirDrop to a Mac | A `.groundscan` folder arrives intact | Unverified |
| 26 | Save a scan to Files, copy it to the Mac | The same | Unverified |
| 27 | `terrain-studio import-scan <scan> --out <project>` on a real field scan | A project is created; the capture is copied beside it and listed as a reference | Unverified |
| 28 | Run drainage on the imported real map in Terrain Studio | Water collects where it does on the real ground | Unverified |
| 29 | File protection: with a passcode set, lock the phone during a scan and for a minute after | The scan in progress keeps recording (its log is readable while open); saved scans cannot be read over a cable while locked | Unverified |
| 30 | Duplicate a scan in Files, then delete one copy in Ground Scan | The other copy keeps its recording. Deleting the last copy removes the completed recording. | Unverified |
| 31 | Choose Settings → Delete all scans in a library containing only saved scans and their complete recordings | Storage used drops to zero | Unverified |
| 32 | Record and review in aeroplane mode | Recording and review work offline without location access. A Mac transfer needs local Wi-Fi. | Unverified |

## Mac link

| # | Check | How | Result |
| --- | --- | --- | --- |
| 33 | Scan Pairing Code shows the right Mac and asks for local network access. | Open File → Pair iPhone in Terrain Studio, then Library → Macs → Scan Pairing Code on the same Wi-Fi. | Unverified |
| 34 | Exactly one approved capture arrives. | Choose Send to Mac. Match its identifier and size on the Mac, accept once, then open File → Import Received Capture and import a field scan. | Unverified |
| 35 | Decline, timeout or disconnect makes no new capture available. | Try each with a fresh code and a new capture. Check the inbox in Finder. | Unverified |
| 36 | Forget Mac removes the remembered Mac and disables delivery. | Forget it in Settings → Macs, then reopen the app. Pair again to send. | Unverified |
| 37 | An expired code or code for a different studio is refused. | Scan a code after five minutes, then one from another studio. | Unverified |
| 38 | Denied permissions leave Share usable. | Deny camera access or local network access, then share an existing capture with Files. | Unverified |

## Field gap preview

| # | Check | Expected | Result |
| --- | --- | --- | --- |
| 39 | Replay the sample field, then toggle **Follow local slopes in gaps** twice before saving. | The preview reports 17 of 18 cells and about 17.4 cm largest change. Disabling restores the first map and both previews show identical measured coverage. | Unverified |
| 40 | Scan a known incline, leave an interior gap, correct drift, enable the slope option and import the saved field on the Mac. | The height agrees with the selected preview to centimetre rounding. Coverage keeps the hole marked as estimated. Compare both estimates with a level and record the errors. | Unverified |

## Library and sharing safety

Use disposable sample scans and a dummy text file. Keep real walks elsewhere during these checks.

| # | Check | Expected | Result |
| --- | --- | --- | --- |
| 41 | Put a dummy text file inside a saved `.groundscan` in Files. Share from the library row, detail screen and saved review. Repeat with Send to Mac. | Each received copy contains exactly the original manifest and its listed files. The dummy file stays on the phone. | Unverified |
| 42 | Replace the selected scan in Files before sharing, editing puddles or confirming deletion. | Ground Scan refuses the old selection. The replacement stays intact. | Unverified |
| 43 | Add a text file to Scans and an unfinished walk to Recordings. Choose Delete all scans. | Only the listed scans and their completed, unshared recordings go away. Unrelated files and the unfinished walk remain. | Unverified |
| 44 | Cancel the share sheet, then share the same scan again. | The original remains available. Each share uses a new temporary folder that is removed after dismissal. | Unverified |
| 45 | Record colour on a field with sideways drift, add notes and try Correct drift. Cancel once, then correct and undo. | The warning precedes any change. Undo restores the original map, slope setting and colour. Notes survive. Correct again and save, then check that the map has no photo and puddle marking uses shaded heights. | Unverified |
| 46 | On a test phone, interrupt a test recording while the live map still updates. Finish and save. | The warning explains the missing walk. The saved map includes later measurements, with no drift correction or stitching offered for that walk. | Unverified |
| 47 | In Review, paste a note larger than 1 MiB into a disposable field scan and tap Save. Shorten the note to a few Japanese characters and quotes, then save again. | The field scrolls within five lines. The first attempt leaves the text, map and undo controls available. The retry creates one scan that reopens on both the phone and Mac with the edited text intact. | Unverified |
| 48 | Record two field strips from one marker with a level overlap and a visible bank in the second strip. Stitch in Library, then import the result on the Mac. | Both original recordings remain available. Check the bank position and height against the second walk, and record the measured overlap and any shift. | Unverified |

## Session records

Add one entry per session: phone, iOS build, date and time, battery start and
end, loop closure, coverage, and the numbers of the checks done.
