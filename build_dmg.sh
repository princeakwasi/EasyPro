#!/bin/bash
set -e

cd "$(dirname "$0")"

APP_NAME="EasyPro"
VERSION="1.0"
APP_BUNDLE="$APP_NAME.app"
DMG_NAME="${APP_NAME}-${VERSION}.dmg"
STAGING_DIR="dmg_staging"
VOLUME_NAME="$APP_NAME"
TMP_DMG="tmp_${DMG_NAME}"
MOUNT_DIR="/Volumes/$VOLUME_NAME"

echo "Building release app bundle..."
./package_app.sh

if [ ! -d "$APP_BUNDLE" ]; then
    echo "Error: $APP_BUNDLE not found after build." >&2
    exit 1
fi

echo "Preparing DMG staging directory..."
rm -rf "$STAGING_DIR" "$DMG_NAME" "$TMP_DMG"
mkdir -p "$STAGING_DIR"
cp -R "$APP_BUNDLE" "$STAGING_DIR/"
# The Ga, NIV and NKJV Bibles are for this Mac only, so they are left out of the DMG that gets shared.
find "$STAGING_DIR/$APP_BUNDLE" \( -name "ga2020-private.json" -o -name "niv2011-private.json" -o -name "nkjv1982-private.json" \) -delete
codesign --force --deep --sign - --identifier "com.example.EasyPro" "$STAGING_DIR/$APP_BUNDLE"
ln -s /Applications "$STAGING_DIR/Applications"

echo "Creating writable DMG..."
hdiutil create -volname "$VOLUME_NAME" -srcfolder "$STAGING_DIR" -ov -format UDRW "$TMP_DMG" -quiet

echo "Mounting DMG to lay out the installer window..."
if [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet -force 2>/dev/null || true
fi
hdiutil attach "$TMP_DMG" -mountpoint "$MOUNT_DIR" -nobrowse -quiet

# Give Finder a moment before scripting it.
sleep 1

osascript <<APPLESCRIPT
tell application "Finder"
    tell disk "$VOLUME_NAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 700, 470}
        set theViewOptions to the icon view options of container window
        set arrangement of theViewOptions to not arranged
        set icon size of theViewOptions to 96
        try
            set position of item "$APP_NAME.app" of container window to {130, 160}
        end try
        try
            set position of item "Applications" of container window to {370, 160}
        end try
        close
        open
        update without registering applications
        delay 1
    end tell
end tell
APPLESCRIPT

echo "Unmounting..."
sync
hdiutil detach "$MOUNT_DIR" -quiet

echo "Compressing final DMG..."
rm -f "$DMG_NAME"
hdiutil convert "$TMP_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_NAME" -quiet

rm -f "$TMP_DMG"
rm -rf "$STAGING_DIR"

echo "Done: $DMG_NAME"
