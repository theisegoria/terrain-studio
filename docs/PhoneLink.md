# Receive a Ground Scan capture

Both devices need the same local network. Keep the phone unlocked during delivery. The link sends one saved capture at a time, with no cloud relay. To use AirDrop or Files instead, choose **Share** on the phone and **File → Import Capture…** on the Mac.

1. In Terrain Studio, choose **File → Pair iPhone…** and keep the window open. Only this window starts a listener. **Stop Listening** or closing the window stops new connections.
2. In Ground Scan, choose **Library → Macs → Scan Pairing Code**. Allow camera and local network access. The iPhone stores the certificate pin in its Keychain. The QR code expires after five minutes and works once. Scanning alone sends no capture.
3. Open a saved scan in Library and choose **Send to Mac**. Check the paired Mac, then tap **Send to Mac** on the transfer screen.
4. On the Mac, review the capture ID, file count and size. Approve within two minutes. Declining consumes the code. A new capture needs a fresh code.
5. Return to the studio and choose **File → Import Received Capture…**. Pick a field scan and a new project path. A patch scan is suitable for comparison only.

The Mac saves approved files under `~/Library/Application Support/Terrain Studio/Captures/`. Delivery and project import are separate. Importing copies the package into the project’s `captures/` folder and pins the manifest in its history. The original stays in the inbox. Use **Show Latest in Finder** to find it. An existing capture ID cannot be overwritten. To receive a revised copy with the same ID, move the previous inbox copy elsewhere first.

To revoke a pin, choose **Settings → Macs → Forget Mac** on the iPhone. **Reset Pairing…** on the Mac discards its local certificate and requires a new pairing. Keep the QR code private.

## Compatibility checks

The [CompanionLink 1.0 transport](../Sources/CompanionLink/LinkProtocol.swift) is pinned to the six source files and one test file from Face Animation Studio. Bonjour advertises `_studiocompanion._tcp` with the studio ID `terrain-studio`. This studio accepts only `io.github.theisegoria.groundscan`. The transfer includes `manifest.json` and its listed files, up to 256 files and 1 GiB in total. Unlisted files stay on the phone. Successful transport confirms file hashes. Studio validation checks the manifest and capture content again before use.

Run `./script/check_companion_link.sh` on macOS to verify all pinned hashes and exercise the local TLS transfer tests. The application-specific replay builds a synthetic field scan, sends it to a local listener with Bonjour disabled, checks the received files and imports the package into a test project. It also checks invalid pairing codes, damaged payloads and invalid sizes. The tests use temporary identities and in-memory secrets. They cannot validate the camera, real Wi-Fi discovery, Keychain access in a signed app or phone hardware. These remain in the [device checklist](../iOS/docs/DEVICE_CHECKS.md).

The [Ground Scan bundle reader](../Sources/CompanionFormat/CaptureBundle.swift) is shared with Voxel Octree Baker and pinned in `script/capture-bundle-1.0.sha256`. On import it checks the package folder and every parent folder inside it before reading each payload. Symbolic links are refused. If a copied package contains links, export a fresh package with its files stored inside the folder.
