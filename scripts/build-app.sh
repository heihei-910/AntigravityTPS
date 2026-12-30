#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUTPUT_DIR="${1:-$PROJECT_DIR/dist}"

VERSION="$(sed -n '1p' "$PROJECT_DIR/VERSION" | tr -d '[:space:]')"
BUILD="$(sed -n '2p' "$PROJECT_DIR/VERSION" | tr -d '[:space:]')"

echo "Building Antigravity TPS v${VERSION} (${BUILD})..."
cd "$PROJECT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)"
EXECUTABLE="$BIN_PATH/AntigravityTPS"
BUNDLE_RES="$BIN_PATH/AntigravityTPS_TPSCore.bundle"

APP_DIR="$OUTPUT_DIR/Antigravity TPS.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/Source"

cp "$EXECUTABLE" "$APP_DIR/Contents/MacOS/AntigravityTPS"
chmod 755 "$APP_DIR/Contents/MacOS/AntigravityTPS"

# Copy icons, licenses, changelog, and config JSON directly into Resources
cp "$PROJECT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/"
cp "$PROJECT_DIR/Resources/Zstd-LICENSE.txt" "$APP_DIR/Contents/Resources/"
cp "$PROJECT_DIR/Resources/ThirdParty-LICENSE.txt" "$APP_DIR/Contents/Resources/"
cp "$PROJECT_DIR/CHANGELOG.md" "$APP_DIR/Contents/Resources/"
cp "$PROJECT_DIR/Sources/TPSCore/Resources/ModelCatalogConfig.json" "$APP_DIR/Contents/Resources/"

# Copy SwiftPM resource bundle alongside Contents/Resources for Bundle.module compatibility
if [ -d "$BUNDLE_RES" ]; then
    cp -R "$BUNDLE_RES" "$APP_DIR/Contents/Resources/"
fi

# Include clean source snapshot
cp "$PROJECT_DIR/Package.swift" "$PROJECT_DIR/VERSION" "$APP_DIR/Contents/Resources/Source/"
cp -R "$PROJECT_DIR/Sources" "$APP_DIR/Contents/Resources/Source/"

# Generate Info.plist from the single VERSION source
cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDisplayName</key>
	<string>Antigravity TPS</string>
	<key>CFBundleExecutable</key>
	<string>AntigravityTPS</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>local.ryan.AntigravityTPS</string>
	<key>CFBundleName</key>
	<string>Antigravity TPS</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD}</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>Local Antigravity Real-Time &amp; Historical TPS Monitor</string>
</dict>
</plist>
EOF

# Remove extended attributes / resource fork detritus so strict codesign succeeds
xattr -cr "$APP_DIR"

# Ad-hoc sign the app bundle
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "Built and signed: $APP_DIR"
