# Photos Exporter

Photos Exporter is a native macOS app that backs up photos and videos from Apple Photos to a local folder, an external drive, or Google Drive for desktop. Choose a compression preset or keep the original media files. After export, you can review your backups and choose which items to remove from Photos.

- **Choose what to export.** Filter by media type, album, or capture date. Try up to 20 items before a full export.
- **Resume large exports.** Saved history tracks completed files, including both parts of a Live Photo. The dashboard shows progress, retries, and files waiting for iCloud.
- **Review previous backups after restarting.** Find completed exports from the main screen without running another export.

## Screenshots

| Export settings | Export dashboard |
| :---: | :---: |
| ![Photos Exporter settings with media filters, destination, compression, and performance options](screenshots/Home.png) | ![Photos Exporter dashboard with progress, transfer statistics, system status, and active files](screenshots/Exporting.png) |

## Build and launch

**Requirements** are an Apple silicon Mac running macOS 27 or later and Xcode with the macOS 27 SDK. The SwiftUI app uses PhotoKit, ImageIO, AVFoundation and SQLite. FFmpeg is used by tests only.

```sh
git clone https://github.com/Rahul-Sahani04/mac-photos-to-custom.git
cd mac-photos-to-custom
./build.sh
open "Photos Exporter.app"
```

The build creates an ad-hoc signed app bundle. Keep it together if you move it to Applications. Rebuilding may cause macOS to request Photos access again.

## First export

1. Open **Photos Exporter.app**.
2. Click **Scan library**. Allow Photos access when prompted. PhotoKit uses read/write access for scanning, exporting and optional removal. Exporting alone leaves your library unchanged. If access is denied, check **System Settings → Privacy & Security → Photos**.
3. Check the counts. Choose an album or capture date range if desired. Hidden items and Shared Albums are excluded from export by default. macOS can restrict what PhotoKit can see, including locked Hidden items. The scan indexes metadata of accessible items, including those filtered out of the export.
4. Choose **Browse**. For Google Drive, open the correct account in Finder and select **My Drive** or a folder inside it. Check the full path shown in the app. Files go under **Photos Export** in that folder. A local folder or connected external drive works too.
5. Start with **Trial export**. This writes up to 20 real items across the selected media types. Check quality, dates, playback and location metadata. A trial uses the same destination and history as a full run.
6. Choose **Start export**. Leave **Skip previously exported files** enabled. Previously completed trial items count toward the full run. Keep the Mac on power and the lid open for a large library.
7. Select **View issues** if it appears. You can save the report or retry just the failed items after the run. The report includes file names and asset identifiers. Verify Google Drive's own sync status and cloud quota. Local completion only confirms the Finder copies.

The app remembers the destination, preset, performance mode and folder layout. Use **Scan again** to pick up new photos and edits. After a restart, select the same filters and start another run. Pause stops new work at file boundaries. Cancel can wait for an active PhotoKit download or file copy to return.

## Remove backed-up items from Photos

1. From the export dashboard, click **Review for removal…**. After restarting, choose **Review previous exports…** on the main screen. It scans if needed and looks up saved records without exporting, modifying history or writing to your backup. Use the same destination, compression preset and folder layout. The current media, date and album filters apply. A dashboard review covers just its run, including skipped items, while the main screen can find matching backups from earlier runs.
2. Check the copies in Finder using the folder icon beside each item. Confirm any cloud uploads separately. Compressed presets can lose quality or keep only the edited version. **Original** saves source files without Photos edits. No preset preserves the complete library database.
3. Nothing starts selected. Choose individual items, **Select all** (including videos), or **Select only** for older backups, photos or videos.
4. If your selection includes copies without an export-time checksum, **Check older backups** appears first. The app checks each file against the history record, reads its contents, and tests whether the image decodes or the movie or audio has a readable track and duration. This can download files from Drive. The app excludes files that fail checks and makes **Remove from Photos…** available for the remaining selection. Checksums created during review detect changes from that point onward and expire when you close the review. To get an export-time checksum, run a new export with skipping off.
5. Click **Remove from Photos…**, review the final count and confirm **Delete from Photos**. Before requesting deletion, the app compares all selected files to their export or review checksums and checks for changes in Photos. If any final check fails, the entire selection stays in Photos. Approve the macOS prompt if shown.

**This deletes from the Photos library, including albums.** With iCloud Photos, [deletion syncs to other devices and can affect Shared Library participants](https://support.apple.com/guide/icloud/delete-and-recover-photos-and-videos-mm08b49040b5/icloud). Exported files stay in Finder. To undo a deletion, open [Recently Deleted in Photos](https://support.apple.com/en-euro/guide/photos/pht3bfab2f96/mac) and recover the items within 30 days. The app never empties Recently Deleted.

Each match requires the same Photos identifier and revision and all expected files, including both parts of a Live Photo. A matching filename alone is insufficient. Hidden assets, bursts, Shared Album and computer-synced assets, items without a known revision and assets Photos won't let you delete are excluded. An interrupted export can be reviewed from **Review previous exports…** for items with complete records.

## Performance and monitoring

Choose **Performance** independently of compression. Switching speed modes leaves the export history usable. For a 16 GB M1 the normal upper limits are as follows.

| Mode | Concurrent image encodes | iCloud workers | Suggested use |
| --- | ---: | ---: | --- |
| Maximum Speed | 4 | 2 | Plugged in, dedicated export |
| Balanced (default) | 3 | 1 | Everyday use |
| Low Power | 1 | 1 | Sharing resources with other apps |

All modes limit video encoding to one at a time and serialize destination writes. PhotoKit first attempts to read locally. With iCloud enabled, files reported as needing the network move to separate workers while local items continue. Completed parts of a Live Photo carry over. Image concurrency can decrease as the Mac warms up, memory pressure rises, Low Power Mode activates or image throughput falls. The queue tries to restore capacity when conditions improve. Maximum Speed permits more parallel work and may have little effect on a slow network or a video-heavy library.

Each scan obtains the latest accessible assets from Photos. For unchanged non-hidden items with known sizes and modification dates, the app reuses file names, media categories and sizes from a local cache in `~/Library/Caches/local.rsahani.PhotosExporter`. The cache contains no image or video files. Removing it forces a fresh scan without clearing export history.

The dashboard shows processed items (exported, skipped or failed), retries, remaining work, active files, system pressure and local folder status. Speed and time remaining use the average processed items per second, excluding paused time. Skips and long videos can make the initial estimate optimistic. Byte totals cover files actually written in this run and can include components of a partially completed item. Unknown source sizes are marked. A writable Drive folder does not verify Google Drive sync.

**View issues** shows warnings and failures during the run. **Retry failed** starts a new run with just the failed items, always checking for completed components. Save any report you want to keep before leaving the dashboard or retrying. The failure list is held in memory for this run. After interruption, choose **Back to settings** and rerun the original selection with skipping enabled to cover unstarted work too.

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

The app stages media in its own temporary directory, limits concurrent encodes according to performance mode, and reduces image concurrency under memory or thermal pressure. A large video may require space for input, encoded output and a destination copy. Google Drive can also cache files locally. Low space or an unavailable destination can stop the queue. Reconnect or free space and rerun.

History lives at `~/Library/Application Support/Photos Exporter/history.sqlite`. Each record identifies a destination, asset revision, preset and component. Existing output size and modification time are checked on subsequent runs. Missing or changed files are exported again. Names that collide receive numbered suffixes. Changing presets, editing an asset, clearing history or disabling skipping can produce additional copies. No exported files are automatically deleted when something is removed from Photos.

## Tests

Tests require FFmpeg to create synthetic fixtures. Run `./test.sh` in a normal macOS Terminal session. Use `./test.sh --storage` for storage, queue, cache and scheduling checks without native encoding. To test in a native window, run `./test.sh --window` and open `.build/Exporter Checks.app`. The checks use temporary media and never request Photos access.

For a real-library smoke test, use a small album with one edited photo, a Live Photo, an iCloud-only item, a screenshot and a video. Check the trial files, run again to verify skips, then try a different destination. Check HDR and slow-motion playback on the intended viewing device before committing to a compression preset.
