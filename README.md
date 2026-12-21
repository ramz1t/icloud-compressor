# iCloud Compressor

A macOS app for finding large videos in Apple Photos and compressing them
with FFmpeg and HEVC. The default is 1080p at the original frame rate.

## Quick start

1. [Build and run the app](#build-and-run), then grant full Photos access.
2. Check one video in the app and click **Continue**. Keep the default
   settings and click **Continue** again.
3. Choose **Save to folder only** and pick a folder. Open the compressed
   copy to check the quality. Your Photos library stays unchanged.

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

1. Select videos in Photos and click **Continue**.
2. Choose your compression options and click **Continue**.
3. Choose **Save to folder only** to leave Photos unchanged, or **Also add
   to Photos** to import smaller copies. Pick a folder for the local files.

Check every imported copy in iCloud before confirming **Delete originals**.
Deleting affects all synced devices. Choose **Keep originals** if unsure.
Keep a backup. Compression can reduce quality, and some metadata and album
memberships may not transfer.

The results compare the actual video sizes for completed exports. They
don’t measure free iCloud space. Click **Start again** to clear the selection.

## Camera data tracks

When FFmpeg rejects an MP4 or M4V data track, the app tries to restore the
original data tracks, including their sample timing, inside the compressed file.
This supports nonfragmented movies with data tracks after the audio and video
and up to 128 MiB of track payloads. The app checks each chunk against the
source before allowing the usual Photos import and verification.

If the tracks cannot be restored, the app saves raw data locally in separate
`data-track-N.bin` files without timing. The compressed video can still be
imported and verified. Deletion requires acknowledging the missing data as
well as checking iCloud sync. Keep the original if you need the full data.
Earlier local-only exports need a new export from the original.
