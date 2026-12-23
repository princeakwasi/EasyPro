#!/bin/bash
set -e

cd "$(dirname "$0")"

echo "Building EasyPro release package..."
BUILD_PRODUCT="EasyWorshipClone"
APP_DISPLAY_NAME="EasyPro"
BUNDLE_DIR="$APP_DISPLAY_NAME.app"

# Build both architectures and glue them into one universal binary. Without this, an app
# built on this Intel Mac only runs on Intel — on Apple Silicon it needs Rosetta 2, which is
# not guaranteed to be installed and can fail in ways that show up as "quit unexpectedly"
# rather than a clear "wrong architecture" message. Falls back to a single-arch build (with
# a warning) if the other architecture's SDK isn't available to cross-compile against.
swift build -c release --triple x86_64-apple-macosx14.0
X86_64_BIN=".build/x86_64-apple-macosx/release/$BUILD_PRODUCT"

ARM64_BIN=""
if swift build -c release --triple arm64-apple-macosx14.0; then
    ARM64_BIN=".build/arm64-apple-macosx/release/$BUILD_PRODUCT"
else
    echo "Warning: couldn't cross-compile for arm64 — shipping an Intel-only build. It will need Rosetta 2 on Apple Silicon Macs."
fi

BUILD_DIR=".build/x86_64-apple-macosx/release"

echo "Creating application bundle structure..."
rm -rf "$BUNDLE_DIR"
mkdir -p "$BUNDLE_DIR/Contents/MacOS"
mkdir -p "$BUNDLE_DIR/Contents/Resources"

if [ -n "$ARM64_BIN" ]; then
    lipo -create "$X86_64_BIN" "$ARM64_BIN" -output "$BUNDLE_DIR/Contents/MacOS/$APP_DISPLAY_NAME"
    echo "Created universal binary (x86_64 + arm64)."
else
    cp "$X86_64_BIN" "$BUNDLE_DIR/Contents/MacOS/$APP_DISPLAY_NAME"
fi

# Copy Swift Package Manager's generated resource bundle(s) (e.g. bundled kjv.json) into the
# app's Resources folder — the correct, codesign-compliant location (code no longer relies on
# SwiftPM's generated Bundle.module accessor, which looks in the wrong place for a packaged
# .app and crashes outright if its lookup fails; see bundledResourceURL in BibleLibrary.swift).
for bundle in "$BUILD_DIR"/*.bundle; do
    if [ -d "$bundle" ]; then
        cp -R "$bundle" "$BUNDLE_DIR/Contents/Resources/"
    fi
done

if [ -f "AppIcon.icns" ]; then
    cp "AppIcon.icns" "$BUNDLE_DIR/Contents/Resources/AppIcon.icns"
fi

# Bundle the NDI runtime (libndi.dylib) directly into the app so a machine that never
# installed the NDI SDK can still use NDI sources — its install name is already
# "@rpath/libndi.dylib", and we add a matching rpath below, so no install_name_tool
# rewriting is needed, just copying the file in.
mkdir -p "$BUNDLE_DIR/Contents/Frameworks"
if [ -f "/usr/local/lib/libndi.dylib" ]; then
    cp "/usr/local/lib/libndi.dylib" "$BUNDLE_DIR/Contents/Frameworks/libndi.dylib"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$BUNDLE_DIR/Contents/MacOS/$APP_DISPLAY_NAME" 2>/dev/null || true
    echo "Bundled NDI runtime (libndi.dylib) for zero-install NDI support on other machines."
else
    echo "Warning: libndi.dylib not found at /usr/local/lib — NDI support won't work in this build."
    echo "Install it with: brew install --cask libndi"
fi

cat << EOF > "$BUNDLE_DIR/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$APP_DISPLAY_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon.icns</string>
    <key>CFBundleIdentifier</key>
    <string>com.example.EasyPro</string>
    <key>CFBundleName</key>
    <string>$APP_DISPLAY_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>EasyPro uses the microphone to listen for spoken Bible references and display them live.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>EasyPro uses speech recognition to detect spoken Bible references (e.g. "John 3:16") and display them on the live output.</string>
    <key>NSCameraUsageDescription</key>
    <string>EasyPro uses the camera to preview and send a live camera feed to the presentation output.</string>
    <key>NSCameraUseContinuityCameraDeviceType</key>
    <true/>
</dict>
</plist>
EOF

# Ad-hoc sign the bundle (no paid Apple Developer account is set up on this Mac, so a real
# Developer ID isn't available). This still matters: an unsigned app has no stable identity,
# so macOS's privacy system (TCC) can't recognize "the same app" across launches and re-asks
# for Downloads/Desktop/Documents/camera/mic access essentially at random. Signing — even
# ad-hoc — gives the bundle a real CodeDirectory hash tied to this exact build, so permission
# grants actually stick between ordinary launches of this build.
echo "Signing app bundle..."
codesign --force --deep --sign - --identifier "com.example.EasyPro" "$BUNDLE_DIR"

echo "Build complete!"
echo "App bundle '$BUNDLE_DIR' created successfully!"
