#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -nE 's/^version:[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+)\+[0-9]+$/\1/p' pubspec.yaml)
test -n "$version"
image="agents-$version-macos-universal.dmg"

flutter pub get --enforce-lockfile
flutter build macos --release --no-pub

app=build/macos/Build/Products/Release/Agents.app
info="$app/Contents/Info.plist"
test "$(plutil -extract CFBundleShortVersionString raw "$info")" = "$version"
for binary in "$app/Contents/MacOS/Agents" "$app/Contents/Frameworks/App.framework/App" \
    "$app/Contents/Frameworks/FlutterMacOS.framework/FlutterMacOS"; do
  lipo "$binary" -verify_arch arm64 x86_64
  lipo -archs "$binary"
done
codesign --verify --deep --strict --verbose=2 "$app"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Agents.app"
ln -s /Applications "$stage/Applications"
mkdir -p dist
hdiutil create -volname "Agents $version" -fs HFS+ -srcfolder "$stage" -format UDZO "dist/$image"
(
  cd dist
  shasum -a 256 "$image" > "$image.sha256"
  shasum -c "$image.sha256"
)
