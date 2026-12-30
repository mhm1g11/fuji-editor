#!/bin/bash
# Builds an unsigned IPA for SideStore, which signs it on the phone.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen"; exit 1; }
xcodegen
xcodebuild build -project FujiEditor.xcodeproj -scheme FujiEditor -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO -quiet
rm -rf build/ipa && mkdir -p build/ipa/Payload
cp -R build/DerivedData/Build/Products/Release-iphoneos/FujiEditor.app build/ipa/Payload/
(cd build/ipa && zip -qry ../FujiEditor.ipa Payload)
echo "Wrote build/FujiEditor.ipa"
