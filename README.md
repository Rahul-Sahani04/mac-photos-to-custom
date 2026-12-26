# Photos Exporter

A native macOS app for exporting your System Photo Library to a folder in Finder. This build targets Apple silicon and macOS 27 or later. The app uses SwiftUI, PhotoKit, ImageIO, AVFoundation and SQLite. It needs no Python environment, Google login of its own, or FFmpeg at runtime.

## First export

1. Double-click **Photos Exporter.app**. Keep the app bundle together if you move it to Applications.
2. Click **Scan library**. Allow Photos access when prompted. PhotoKit uses the system read/write authorization level to read existing items. The app has no code to edit or delete library assets. If access is denied, check **System Settings → Privacy & Security → Photos**.
3. Check the counts. Choose an album or capture date range if desired. Hidden items and Shared Albums are excluded from export by default. macOS can restrict what PhotoKit can see, including locked Hidden items. The scan indexes metadata of accessible items, including those filtered out of the export.
4. Choose **Browse**. For Google Drive, open the correct account in Finder and select **My Drive** or a folder inside it. Check the full path shown in the app. Files go under **Photos Export** in that folder. A local folder or connected external drive works too.
5. Start with **Trial export**. This writes up to 20 real items across the selected media types. Check quality, dates, playback and location metadata. A trial uses the same destination and history as a full run.
6. Choose **Start export**. Leave **Skip previously exported files** enabled. Previously completed trial items count toward the full run. Keep the Mac on power and the lid open for a large library.
7. Check **Save issues** if it appears. The report includes file names and asset identifiers. Verify Google Drive's own sync status and cloud quota. Local completion only confirms the Finder copies.

The app remembers the destination, preset and folder layout. Use **Scan again** to pick up new photos and edits. After a restart, select the same filters and start another run. Pause stops new work at file boundaries. Cancel can wait for an active PhotoKit download or file copy to return.

## Presets and preservation

| Setting | Ordinary still photos | Ordinary videos |
| --- | --- | --- |
| High quality | Full-size HEIC, quality 0.90 | Full-size HEVC |
| Balanced | Full-size HEIC, quality 0.80 | HEVC up to 1080p |
| Maximum savings | HEIC up to 2048 px, quality 0.70 | HEVC up to 720p |
| Compatibility | JPEG, quality 0.90 | H.264 in MP4 |
| Original | Original source files | Original source files |

- The first three presets keep a smaller source when re-encoding would grow the file. High quality skips existing HEIC and HEVC. VideoToolbox acceleration is managed by Apple's media frameworks. Estimated sizes use approximate preset ratios before skipping existing files. Unknown sizes are excluded. Actual savings vary.
- Compressed exports request the current version for edited media. Photos may require an iCloud download. Original exports use unmodified media resources. A Live Photo includes the original still and motion file with a shared name stem, plus the edited still and edited motion resource when available. A RAW pair can produce several files. A Live Photo counts as one item. A failed item may have some completed files that can be reused on retry.
- Screenshots and transparent images favor lossless PNG. RAW, animated images and many depth or gain-map photos keep their source formats. When an unedited file cannot be encoded, the app attempts to save the source and records a warning. Compatibility therefore does not guarantee every file is JPEG or MP4.
- Capture dates control folder names in the Mac's local time zone. Files without a date use **Undated**. The app requests file timestamps and retains supported embedded metadata where possible. GPS coordinates can be included. Changes made to location and dates inside Photos may differ from embedded metadata. Re-encoding may change HDR, slow motion, spatial features and other specialized metadata. Use **Original** when fidelity matters.
- This exports media files. A restorable Photos library also includes album relationships, edits, captions and other database records. Keep a separate backup of the library.

## Recovery and storage

The app stages media in its own temporary directory, limits simultaneous work to one video or Live Photo and up to three stills, and reduces image concurrency under memory or thermal pressure. A large video may require space for input, encoded output and a destination copy. Google Drive can also cache files locally. Low space or an unavailable destination can stop the queue. Reconnect or free space and rerun.

History lives at `~/Library/Application Support/Photos Exporter/history.sqlite`. Each record identifies a destination, asset revision, preset and component. Existing output size and modification time are checked on subsequent runs. Missing or changed files are exported again. Names that collide receive numbered suffixes. Changing presets, editing an asset, clearing history or disabling skipping can produce additional copies. No exported files are automatically deleted when something is removed from Photos.

## Build and checks

With Xcode and the macOS 27 SDK installed, run `./build.sh` from the project folder. It creates and verifies a locally ad-hoc signed app. Rebuilding may cause macOS to request access again. The app has no notarization for distribution.

Tests require FFmpeg to create synthetic fixtures. Run `./test.sh` in a normal macOS Terminal session. Use `./test.sh --storage` for file and history checks only. To test in a native window, run `./test.sh --window` and open `.build/Exporter Checks.app`. The checks use temporary media and never request Photos access.

For a real-library smoke test, use a small album with one edited photo, a Live Photo, an iCloud-only item, a screenshot and a video. Check the trial files, run again to verify skips, then try a different destination. Check HDR and slow-motion playback on the intended viewing device before committing to a compression preset.
