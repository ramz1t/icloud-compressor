# icloud-compressor

A macOS app for finding large videos in Apple Photos and compressing them
with FFmpeg and HEVC. The default is 1080p at the original frame rate.

## Build and run

1. Use Xcode on macOS 14 or later. File sizes require macOS 27 and a matching SDK.
2. Place a standalone FFmpeg executable with `libx265` at `build/tools/ffmpeg`.
   Xcode bundles it during the build. The binary is excluded from Git.
3. Open `icloud-compressor.xcodeproj`, run on **My Mac**, and allow Photos access.

## Export

Check videos, click **Continue**, choose resolution and frame rate, then
click **Confirm** to review size estimates. **Export Compressed Copies** offers
two options.

- **Export to Folder Only** saves compressed videos and metadata locally.
- **Export and Import into Photos** also imports eligible smaller copies.
  The app verifies the local imports. Check each copy in iCloud before
  confirming **Delete Originals**. Deletion syncs across devices.

Keep a backup of the originals. Compression can reduce quality, and some
metadata and album memberships may not transfer.

## Retry deletion after an import

From the library, click **Retry Deletion…** and choose the original
**Compressed Videos XXXXXXXX** folder. Keep its name, numbered subfolders,
videos and metadata files intact. The app checks the whole folder regardless
of row selection. It may download videos to verify them, without re-encoding
or importing anything. Review the pairs and confirm iCloud sync before deleting.
If a pair cannot be verified, the whole batch stops.

## Unsupported MP4 data tracks

If FFmpeg rejects an unrecognized data track in MP4 or M4V, the app retries
the local export and saves those tracks as separate `data-track-N.bin` files.
They contain raw payloads without packet timing. Keep the original for complete
metadata. The app skips Photos import and deletion for these videos.
