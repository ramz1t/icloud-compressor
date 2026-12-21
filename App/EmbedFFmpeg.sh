#!/bin/sh
set -eu

if [ ! -x "$FFMPEG_EXECUTABLE" ]; then
    echo "warning: No standalone FFmpeg at $FFMPEG_EXECUTABLE. Export requires a bundled FFmpeg executable."
    exit 0
fi

destination="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/ffmpeg"
/bin/mkdir -p "$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH"
/usr/bin/install -m 755 "$FFMPEG_EXECUTABLE" "$destination"
/usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" \
    --identifier "$PRODUCT_BUNDLE_IDENTIFIER.ffmpeg" "$destination"
