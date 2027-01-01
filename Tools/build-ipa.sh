#!/bin/bash
# Builds an unsigned IPA for SideStore, which signs it on the phone.
set -euo pipefail
cd "$(dirname "$0")/.."
# Build files stay out of the repository folder, which may be in iCloud Drive.
CACHE="$HOME/Library/Caches/fuji-editor"
command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen"; exit 1; }
xcodegen
xcodebuild build -project FujiEditor.xcodeproj -scheme FujiEditor -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$CACHE/DerivedData" CODE_SIGNING_ALLOWED=NO -quiet
rm -rf build/ipa && mkdir -p build/ipa/Payload
cp -R "$CACHE"/DerivedData/Build/Products/Release-iphoneos/FujiEditor.app build/ipa/Payload/
(cd build/ipa && zip -qry ../FujiEditor.ipa Payload)
echo "Wrote build/FujiEditor.ipa"
