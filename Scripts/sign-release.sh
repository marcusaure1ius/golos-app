#!/bin/bash
# Create only the two assets used by the updater. Never package the checkout or Runtime.
set -euo pipefail
dir="$1"
app="$dir/Голос.app"
id="com.golos.golos-meet"
zip="$dir/golos-app-macOS-arm64.zip"
test ! -f "$zip" && test ! -f "$zip.sig" || { echo "Архив уже существует."; exit 2; }
version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
/usr/bin/codesign --verify --deep --strict -R="identifier \"$id\" and anchor apple generic" "$app"
/usr/bin/codesign --verify --strict -R="identifier \"$id.updater\" and anchor apple generic" "$app/Contents/Helpers/golos-updater"
/usr/bin/ditto -ck --keepParent --norsrc --noextattr "$app" "$zip"
/usr/bin/codesign --sign "$GOLOS_SIGN_IDENTITY" --timestamp=none --identifier "$id.update.$version" --detached "$zip.sig" "$zip"
/usr/bin/codesign --verify --strict --detached "$zip.sig" -R="identifier \"$id.update.$version\" and anchor apple generic" "$zip"
echo "v$version"
/usr/bin/shasum -a 256 "$zip" "$zip.sig"
