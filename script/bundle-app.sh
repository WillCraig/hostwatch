#!/usr/bin/env bash
# Builds HostwatchBar.app into build-app/ (not "build" or "dist"), bundles the CLI inside it, and ad-hoc signs it.
#   CONFIG=release|debug   ARCHS="arm64 x86_64" for a universal binary   OUT=build-app
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
ARCHS="${ARCHS:-}"
OUT="${OUT:-build-app}"
APP="$OUT/HostwatchBar.app"

ARCH_FLAGS=()
for a in $ARCHS; do ARCH_FLAGS+=(--arch "$a"); done

swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product hostwatch
swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product HostwatchBar
BIN="$(swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

VERSION="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/HostwatchCore/Model/Event.swift | head -1)"
BUILD="${BUILD_NUMBER:-1}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/HostwatchBar" "$APP/Contents/MacOS/HostwatchBar"
cp "$BIN/hostwatch" "$APP/Contents/Resources/hostwatch"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>HostwatchBar</string>
  <key>CFBundleIdentifier</key><string>com.willcraig.hostwatch.bar</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>HostwatchBar</string>
  <key>CFBundleDisplayName</key><string>Hostwatch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License. Copyright 2026 Will Craig.</string>
</dict>
</plist>
PLIST

# Sign inside-out with an ad-hoc identity (no developer account needed).
codesign --force --sign - "$APP/Contents/Resources/hostwatch"
codesign --force --sign - "$APP"

mkdir -p bin
cp "$BIN/hostwatch" bin/hostwatch
echo "built $APP (version $VERSION, $CONFIG${ARCHS:+, archs: $ARCHS})"
