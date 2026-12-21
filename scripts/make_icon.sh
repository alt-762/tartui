#!/bin/bash
# Compile both macOS icon resources from the same artwork.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

xcrun actool Resources/Assets.xcassets --compile "$WORK" --platform macosx \
  --minimum-deployment-target 14.0 --app-icon AppIcon \
  --output-partial-info-plist "$WORK/partial.plist"
cp "$WORK/AppIcon.icns" "$WORK/Assets.car" Resources/
cp Resources/Assets.xcassets/AppIcon.appiconset/TartUI-512@2x.png Resources/AppIcon.png
