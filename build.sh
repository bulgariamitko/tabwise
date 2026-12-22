#!/bin/bash
# Builds Tabwise.app into ./build.noindex for local use (signed with your Apple Development certificate).
# `./build.sh install` also copies it to /Applications. For a public release use ./release.sh.
set -euo pipefail
cd "$(dirname "$0")"

SCRATCH="$HOME/Library/Caches/Tabwise-build"   # keep build products out of Dropbox
APP="build.noindex/Tabwise.app"
VERSION="$(cat VERSION 2>/dev/null || echo 0.1.0)"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
UNIVERSAL="${UNIVERSAL:-0}"   # 1 = Apple Silicon + Intel in one binary (for releases)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
if [ "$UNIVERSAL" = "1" ]; then
  # SwiftTerm's build plugin breaks multi-arch builds, so build each architecture and merge.
  # Each build writes to the same bin path, so copy it out before the next one (asking SwiftPM, because the path
  # moves between toolchains; a hard-coded one silently shipped a stale binary in 0.1.18).
  SLICES=()
  for t in arm64-apple-macosx14.0 x86_64-apple-macosx14.0; do
    swift build -c release --scratch-path "$SCRATCH" --triple $t
    cp "$(swift build -c release --scratch-path "$SCRATCH" --triple $t --show-bin-path)/Tabwise" "$APP/Contents/MacOS/Tabwise.$t"
    SLICES+=("$APP/Contents/MacOS/Tabwise.$t")
  done
  lipo -create -output "$APP/Contents/MacOS/Tabwise" "${SLICES[@]}"
  rm "${SLICES[@]}"
else
  swift build -c release --scratch-path "$SCRATCH"
  cp "$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)/Tabwise" "$APP/Contents/MacOS/Tabwise"
fi
# Sparkle (auto-updates) ships inside the app.
ditto "$SCRATCH/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" \
  "$APP/Contents/Frameworks/Sparkle.framework"

# Icon (regenerated only when missing).
if [ ! -f build.noindex/AppIcon.icns ]; then
  ICONSET="$SCRATCH/AppIcon.iconset"
  rm -rf "$ICONSET" && mkdir -p "$ICONSET"
  swift scripts/make-icon.swift "$SCRATCH/icon.png"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$SCRATCH/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$SCRATCH/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o build.noindex/AppIcon.icns
fi
cp build.noindex/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/statusline.sh "$APP/Contents/Resources/statusline.sh"   # built-in status line
cp CHANGELOG.md "$APP/Contents/Resources/CHANGELOG.md"            # Tabwise → What's New
chmod +x "$APP/Contents/Resources/statusline.sh"
ditto Resources/voice "$APP/Contents/Resources/voice"               # `rec` for voice mode without a microphone

# Claude Code mods (plugin folders) loaded into every session; dev-only files stay behind.
MODS_DIR="${MODS_DIR:-$(cd .. && pwd)/mods}"
if [ -d "$MODS_DIR" ]; then
  for m in "$MODS_DIR"/*/; do
    [ -f "$m.claude-plugin/plugin.json" ] || continue
    rsync -a --exclude .claude-plugin/types --exclude tests --exclude tsconfig.json --exclude node_modules \
      --exclude .git --exclude .DS_Store "$m" "$APP/Contents/Resources/mods/$(basename "$m")/"
  done
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Tabwise</string>
  <key>CFBundleDisplayName</key><string>Tabwise</string>
  <key>CFBundleIdentifier</key><string>com.dimitarklaturov.tabwise</string>
  <key>CFBundleExecutable</key><string>Tabwise</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>© 2026 Dimitar Klaturov. MIT License.</string>
  <key>NSMicrophoneUsageDescription</key><string>Claude Code voice mode (hold Space to talk) records from the microphone inside Tabwise's terminals.</string>
  <key>NSAppleEventsUsageDescription</key><string>Tabwise closes the old Terminal windows of sessions you import.</string>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>New Tabwise Session Here</string></dict>
      <key>NSMessage</key><string>newSession</string>
      <key>NSPortName</key><string>Tabwise</string>
      <key>NSSendFileTypes</key><array><string>public.folder</string></array>
      <key>NSRequiredContext</key><dict/>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Continue Tabwise Session Here</string></dict>
      <key>NSMessage</key><string>continueSession</string>
      <key>NSPortName</key><string>Tabwise</string>
      <key>NSSendFileTypes</key><array><string>public.folder</string></array>
      <key>NSRequiredContext</key><dict/>
    </dict>
  </array>
  <key>TabwiseLive</key><integer>1</integer>
  <key>SUFeedURL</key><string>https://github.com/bulgariamitko/tabwise/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>Bssoy3sPcGjJ4B5GJsbgfv1ylCjUXk/m6cubgoc1Sws=</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>
  <key>SUScheduledCheckInterval</key><integer>14400</integer>
</dict>
</plist>
PLIST

# Local builds: sign with the same Developer ID certificate as releases when it's installed, so macOS
# treats them as the same app. Permissions are tied to the signature: a build signed differently
# (Apple Development, or ad-hoc, which changes every build) that asks for e.g. Screen Recording takes
# the grant over, and the installed release then keeps asking although Settings shows it allowed.
if [ "${SKIP_SIGN:-}" != "1" ]; then
  SIGN_ID="${SIGN_ID:-$(security find-identity -p codesigning -v | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
  SIGN_ID="${SIGN_ID:-$(security find-identity -p codesigning -v | awk -F'"' '/Apple Development/{print $2; exit}')}"
  # Dropbox tags files in this folder and codesign rejects extended attributes. Dropbox can tag one again
  # between the two commands, so try a few times.
  for attempt in 1 2 3 4; do
    xattr -cr "$APP"
    codesign --force --deep -s "${SIGN_ID:--}" "$APP" && break
    [ "$attempt" = 4 ] && exit 1
    sleep 1
  done
  echo "Signed with: ${SIGN_ID:-ad-hoc}"
fi
echo "Built $APP ($VERSION, build $BUILD_NUMBER)"

if [ "${1:-}" = "install" ]; then
  rm -rf "/Applications/Tabwise.app"
  cp -R "$APP" /Applications/
  echo "Installed to /Applications/Tabwise.app"
fi
