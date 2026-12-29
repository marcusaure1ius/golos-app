#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=$1
case $mode in
  qa|preview|acceptance) configuration=Debug ;;
  release) configuration=Release ;;
  *) exit 2 ;;
esac
derived=${DERIVED_DATA:-"$PWD/.build/xcode"}
if [[ $mode == release ]]; then
  xcodebuild build -configuration Release -disableAutomaticPackageResolution -skipPackageUpdates \
    -scheme golos-meet -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
fi
# Both protocols ship with their Swift clients. Fix target directories so
# unrelated Cargo settings cannot substitute a binary from a previous run.
export CARGO_NET_OFFLINE=true
target=$(rustc -vV | awk '$1 == "host:" {print $2}')
[[ "$target" == *-apple-darwin ]] || { echo "Нужна нативная сборка macOS" >&2; exit 1; }
# ort-sys skips discovery of its own downloaded archive in offline mode.
# Select the exact CPU build in the locked crate's manifest, never a random
# library from another version of the cache.
if [[ -z "${ORT_LIB_PATH:-}" ]]; then
  runtime_version() {
    awk '$0 == "name = \"ort-sys\"" {getline; gsub(/"/, "", $3); print $3; exit}' "$1"
  }
  runtime=$(runtime_version asr/Cargo.lock)
  [[ -n "$runtime" && "$runtime" == "$(runtime_version Modules/VoiceASR/Cargo.lock)" ]]
  for manifest in "${CARGO_HOME:-$HOME/.cargo}"/registry/src/index.crates.io-*/ort-sys-"$runtime"/build/download/dist.txt; do
    [[ -r "$manifest" ]] || continue
    digest=$(awk -v target="$target" '$1 == "none" && $2 == target {print $4; exit}' "$manifest")
    [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || continue
    dir="$HOME/Library/Caches/ort.pyke.io/dfbin/$target/$digest"
    if [[ -s "$dir/libonnxruntime.a" ]]; then export ORT_LIB_PATH="$dir"; break; fi
  done
fi
: "${ORT_LIB_PATH:?Для автономной сборки укажи ORT_LIB_PATH с libonnxruntime.a}"
[[ -s "$ORT_LIB_PATH/libonnxruntime.a" ]] || { echo "В ORT_LIB_PATH нет libonnxruntime.a" >&2; exit 1; }
CARGO_TARGET_DIR="$PWD/asr/target" cargo build --target "$target" --release --locked --offline --manifest-path asr/Cargo.toml --bin golos-asr
CARGO_TARGET_DIR="$PWD/.build/voice-asr" cargo build --target "$target" --release --locked --offline --manifest-path Modules/VoiceASR/Cargo.toml --bin golos-asr
sourceApp="$derived/Build/Products/$configuration/Голос.app"
out=$(mktemp -d "$PWD/.build/$mode.XXXXXX")
app="$out/Голос.app"
mkdir -p "$app/Contents"
for name in Frameworks Info.plist PkgInfo MacOS Resources; do
  ditto "$sourceApp/Contents/$name" "$app/Contents/$name"
done
plist="$app/Contents/Info.plist"
if [ "$mode" = qa ]; then
  plutil -replace CFBundleIdentifier -string local.golos.combined.qa "$plist"
elif [ "$mode" = acceptance ]; then
  run=$(uuidgen | tr -d - | tr A-F a-f)
  [[ "$run" =~ ^[a-f0-9]{32}$ ]]
  plutil -replace CFBundleIdentifier -string "local.golos.acceptance.$run" "$plist"
  plutil -insert GolosAcceptanceRun -string "$run" "$plist"
  plutil -replace CFBundleDisplayName -string "Голос · Проверка" "$plist"
  plutil -replace CFBundleName -string "Голос · Проверка" "$plist"
fi
plutil -remove CFBundleIconName "$plist" 2>/dev/null || true
plutil -replace CFBundleIconFile -string AppIcon "$plist"
cp Modules/Golos.icns "$app/Contents/Resources/AppIcon.icns"
cp Modules/THIRD_PARTY_LICENSES.md Modules/LICENSE "$app/Contents/Resources/"
cp "asr/target/$target/release/golos-asr" "$app/Contents/Resources/golos-asr"
cp ".build/voice-asr/$target/release/golos-asr" "$app/Contents/MacOS/golos-dictation-asr"
codesign --force --sign - --timestamp=none "$app/Contents/Resources/golos-asr"
codesign --force --deep --sign - --timestamp=none "$app"
codesign --verify --strict --deep "$app"
test ! -e "$app/Contents/PlugIns"
if [[ $mode == release ]]; then
  [[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == com.golos.golos-meet ]]
  [[ "$(plutil -extract CFBundleDisplayName raw "$plist")" == Голос ]]
  [[ ! -e "$app/Contents/MacOS/Голос.debug.dylib" && ! -e "$app/Contents/MacOS/__preview.dylib" ]]
  # Executing --version exercises the dynamic loader without opening an audio
  # device, allocating a model, or running either recognition protocol.
  for binary in "$app/Contents/Resources/golos-asr" "$app/Contents/MacOS/golos-dictation-asr"; do
    "$binary" --version | grep -q '^golos-asr '
  done
  while IFS= read -r -d '' binary; do
    if file -b "$binary" | grep -q 'Mach-O'; then
      otool -L "$binary" | awk 'BEGIN {bad=0} /^\t/ && $1 !~ /^(\/System\/Library\/|\/usr\/lib\/|@(rpath|loader_path|executable_path)\/)/ {print "External library: " $1; bad=1} END {exit bad}'
    fi
  done < <(find "$app/Contents" -type f -perm -111 -print0)
fi
echo "$app" > "$out/path"
mv "$out/path" ".build/$mode.path"
echo "$app"
