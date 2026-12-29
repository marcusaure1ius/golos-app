#!/bin/bash
# Exercise the complete suite, including Vision and NaturalLanguage, on the signing Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
sha=$(git rev-parse HEAD)
[[ -z "$(git status --porcelain)" ]]
mkdir -p .build
: > .build/verified-release
log="$PWD/.build/release-check-$sha.log"
work=$(mktemp -d /private/tmp/golos-release-check.XXXXXXXX)
trap 'if [[ "$work" == /private/tmp/golos-release-check.* ]]; then find "$work" -depth -delete; fi' EXIT
git archive "$sha" | tar -xf - -C "$work"
make -C "$work" check XCODE_PACKAGE_FLAGS="-disableAutomaticPackageResolution -parallel-testing-enabled NO" 2>&1 | tee "$log"
for suite in DocumentFormatImportTests LocalDocumentExtractorTests MeetingAssignmentRuntimeTests MeetingAssignmentTests; do
  grep -Fq "Suite $suite passed" "$log" || { echo "Нет подтверждения для $suite"; exit 1; }
done
python3 "$work/Scripts/verify-tests.py" host "$log"
python3 "$work/Scripts/verify-tests.py" modules "$log"
grep -Eq 'testPreviewChannelAndNumericOrdering.* passed' "$log"
[[ "$(git rev-parse HEAD)" == "$sha" && -z "$(git status --porcelain)" ]]
echo "$sha" > .build/verified-release
