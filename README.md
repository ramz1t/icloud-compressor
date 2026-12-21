# icloud-compressor

A macOS app for finding large videos in Apple Photos and compressing them
with FFmpeg and HEVC. The default is 1080p at the original frame rate.

## Build and run

1. Use Xcode on macOS 14 or later. File sizes require macOS 27 and a matching SDK.
2. Place a standalone FFmpeg executable with `libx265` at `build/tools/ffmpeg`.
   Xcode bundles it during the build. The binary is excluded from Git.
3. Open `icloud-compressor.xcodeproj`, run on **My Mac**, and allow Photos access.

## Encoding

**Use hardware encoding** is on by default. FFmpeg uses Apple's VideoToolbox
HEVC encoder and retries with CPU encoding (libx265) if the encoder is
unavailable. Turn it off in compression settings to use libx265 directly.
Scaling and frame rate conversion still run on the CPU.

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

## Camera data tracks

When FFmpeg rejects an MP4 or M4V data track, the app tries to restore the
original data tracks, including their sample timing, inside the compressed file.
This supports nonfragmented movies with data tracks after the audio and video
and up to 128 MiB of track payloads. The app checks each chunk against the
source before allowing the usual Photos import and verification.

If the layout cannot be verified, the app keeps the export local and saves
raw data in separate `data-track-N.bin` files without timing. Keep the original.
Earlier exports with separate files need a new export from the original.
