#!/bin/zsh
# Builds Spot.app into ./build. Signs with your Apple Development identity when present so
# macOS folder-access grants survive rebuilds; otherwise ad-hoc.
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/Spot.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp .build/release/Spot $APP/Contents/MacOS/Spot
cp Resources/Info.plist $APP/Contents/Info.plist
ID=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')
codesign --force --options runtime --sign "${ID:--}" $APP
echo "built $APP (signed: ${ID:-ad-hoc})"
