#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export GOLOS_SIGN_IDENTITY="${GOLOS_SIGN_IDENTITY:-Apple Development}"
[[ "$(uname -m)" == arm64 && -z "$(git status --porcelain)" ]]
sha=$(git rev-parse HEAD)
version=$(plutil -extract version raw Release.json)
build=$(plutil -extract build raw Release.json)
preview=$(plutil -extract preview raw Release.json)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[1-9][0-9]*$ ]]
[[ "$preview" == true || "$preview" == false ]]
dir="$PWD/dist/releases/v$version"
[[ ! -e "$dir" ]] || { echo "Для этой версии уже есть сборка в $dir"; exit 2; }
make release-local
swift build --package-path Modules -c release --product GolosUpdater
mkdir -p "$PWD/dist/releases"
work=$(mktemp -d "$PWD/dist/releases/.build.XXXXXXXX")
trap 'if [[ "$work" == "$PWD"/dist/releases/.build.* && -d "$work" ]]; then find "$work" -depth -delete; fi' EXIT
app="$work/Голос.app"
ditto "$(cat .build/release.path)" "$app"
plist="$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$build" "$plist"
plutil -replace GolosPreviewUpdates -bool "$preview" "$plist"
plutil -replace GolosCommit -string "$sha" "$plist"
mkdir -p "$app/Contents/Helpers"
cp Modules/.build/release/GolosUpdater "$app/Contents/Helpers/golos-updater"
sign() {
  codesign --force --options runtime --timestamp=none --sign "$GOLOS_SIGN_IDENTITY" "$@"
}
sign --identifier com.golos.golos-meet.updater "$app/Contents/Helpers/golos-updater"
for bin in "$app"/Contents/Frameworks/* "$app/Contents/Resources/golos-asr" "$app/Contents/MacOS/golos-dictation-asr"; do
  sign "$bin"
done
sign "$app"
bash Scripts/sign-release.sh "$work"
[[ -z "$(git status --porcelain)" && "$(git rev-parse HEAD)" == "$sha" ]]
echo "$sha" > "$work/commit.txt"
mv "$work" "$dir"
echo "$dir"
