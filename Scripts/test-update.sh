#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export GOLOS_SIGN_IDENTITY="${GOLOS_SIGN_IDENTITY:-Apple Development}"
app="${1:-$PWD/dist/Голос.app}"
test -d "$app"
base=$(mktemp -d "${TMPDIR:-/tmp}/golos-app-qa-update.XXXXXXXX")
trap 'if [[ "$base" == */golos-app-qa-update.* ]]; then /usr/bin/find "$base" -depth -delete; fi' EXIT
for path in working broken; do
  mkdir "$base/$path"
  /usr/bin/ditto "$app" "$base/$path/Голос.app"
done
for path in rollback upgrade; do
  mkdir "$base/$path"
  copy="$base/$path/Голос.app"
  if [[ -n "${GOLOS_UPDATE_FROM:-}" ]]; then
    # Exercise the actual previous release helper. Never modify or launch the source bundle.
    test -x "$GOLOS_UPDATE_FROM/Contents/Helpers/golos-updater"
    /usr/bin/ditto "$GOLOS_UPDATE_FROM" "$copy"
    /usr/bin/codesign --verify --strict -R='identifier "com.golos.golos-meet" and anchor apple generic' "$copy"
    continue
  fi
  /usr/bin/ditto "$app" "$copy"
  /usr/bin/plutil -replace CFBundleShortVersionString -string 0.0.1 "$copy/Contents/Info.plist"
  /usr/bin/plutil -replace CFBundleVersion -string 1 "$copy/Contents/Info.plist"
  /usr/bin/codesign --force --options runtime --timestamp=none --sign "$GOLOS_SIGN_IDENTITY" "$copy"
done
# A genuinely signed candidate with an executable that immediately exits.
echo 'import Darwin; exit(1)' > "$base/exit.swift"
xcrun swiftc "$base/exit.swift" -o "$base/broken/Голос.app/Contents/MacOS/Голос"
/usr/bin/codesign --force --options runtime --timestamp=none --sign "$GOLOS_SIGN_IDENTITY" "$base/broken/Голос.app"
for path in working broken; do
  bash Scripts/sign-release.sh "$base/$path"
done
export GOLOS_UPDATE_TEST_DIR="$base"
python3 Scripts/test-modules.py --package-path Modules --filter SignedUpdateTests
