#!/bin/bash
# Local component tests. This does not run XCUITest or manipulate accessibility.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-standard}
case "$mode" in standard|models|ui) ;; *) exit 2 ;; esac
: "${TMPDIR:?macOS TMPDIR missing}"
derived=${DERIVED_DATA:-"$PWD/.build/xcode"}
mkdir -p .build
out=$(mktemp -d "$PWD/.build/check-local.XXXXXX")
echo "Отчёт проверки в $out"
mkdir -p "$out"/{pills,workspace,agent-chat,documents,memory}
# Neither a personal recording folder nor an API key in the invoking shell
# should opt the host into an external integration. Pass an allowlist only.
clean=(/usr/bin/env -i "HOME=$HOME" "TMPDIR=$TMPDIR" "PATH=/usr/bin:/bin:/usr/sbin:/sbin")
if [[ -n "${DEVELOPER_DIR:-}" ]]; then clean+=("DEVELOPER_DIR=$DEVELOPER_DIR"); fi
modules=("GOLOS_PILL_RENDER=$out/pills" "GOLOS_WORKSPACE_RENDER=$out/workspace" "GOLOS_COMPOSER_RENDER=$out/compact")
uiArgs=("$out")
if [[ -n "${GOLOS_UI_BASELINE:-}" ]]; then
  [[ "$GOLOS_UI_BASELINE" == /* && -d "$GOLOS_UI_BASELINE/workspace" && -d "$GOLOS_UI_BASELINE/pills" ]] ||
    { echo "Укажи абсолютный путь к выбранному прогону с папками workspace и pills" >&2; exit 1; }
  uiArgs+=("$GOLOS_UI_BASELINE")
fi
host=(GOLOS_MEET_TEST_MODE=1 GOLOS_MEET_MENU_PREVIEW=1 GOLOS_MEET_RENDER_TALK_SETTINGS=1
    "GOLOS_ARCHIVE_REPORT=$out/archive-search.json" "GOLOS_ANSWER_REPORT=$out"
    "GOLOS_MEET_RENDER_MEMORY_PANEL=$out/memory"
    "GOLOS_MEET_RENDER_AGENT_CHAT=$out/agent-chat" "GOLOS_MEET_RENDER_UI_E2E=$out/documents")

if [[ "$mode" == models ]]; then
  # All paths must be explicit. Only synthetic speech generated for this run
  # is used. Neither the microphone nor the meeting library is opened.
  : "${GOLOS_CHECK_APP:?Укажи путь к локальной сборке Голос.app}"
  : "${GOLOS_MEET_GIGAAM_DIR:?Укажи путь к папке GigaAM}"
  : "${GOLOS_MEET_WHISPER_E2E_BIN:?Укажи путь к ggml-large-v3.bin}"
  : "${GOLOS_MEET_E5_FOLDER:?Укажи папку установленной E5}"
  for path in "$GOLOS_CHECK_APP" "$GOLOS_MEET_GIGAAM_DIR" "$GOLOS_MEET_WHISPER_E2E_BIN" "$GOLOS_MEET_E5_FOLDER"; do
    [[ "$path" == /* && -e "$path" ]] || { echo "Ожидался абсолютный путь к локальному ресурсу" >&2; exit 1; }
  done
  recording="$GOLOS_CHECK_APP/Contents/Resources/golos-asr"
  dictation="$GOLOS_CHECK_APP/Contents/MacOS/golos-dictation-asr"
  [[ -x "$recording" && -x "$dictation" && -s "$GOLOS_MEET_GIGAAM_DIR/model.onnx" ]]
  /usr/bin/codesign --verify --strict --deep "$GOLOS_CHECK_APP"
  mkdir "$out/voice"
  /usr/bin/say -v Milena -o "$out/voice/mic.aiff" "Мария придёт на встречу в четверг. Проверим результаты до пятницы."
  /usr/bin/say -v Milena -o "$out/voice/system.aiff" "Мы договорились с командой проверить документы и подготовить отчёт."
  for channel in mic system; do
    /usr/bin/afconvert -f WAVE -d LEI16@16000 -c 1 "$out/voice/$channel.aiff" "$out/voice/$channel.wav"
  done
  host+=("GOLOS_MEET_E5_FOLDER=$GOLOS_MEET_E5_FOLDER" "GOLOS_MEET_E5_REPORT=$out/e5.json"
    "GOLOS_MEET_ASR_BIN=$recording" "GOLOS_MEET_GIGAAM_DIR=$GOLOS_MEET_GIGAAM_DIR"
    "GOLOS_MEET_WHISPER_E2E_BIN=$GOLOS_MEET_WHISPER_E2E_BIN"
    "GOLOS_MEET_E2E_SYNTHETIC=$out/voice" "GOLOS_MEET_E2E_SRC=$out/voice")
  modules+=("GOLOS_DICTATION_E2E_MODEL=$GOLOS_MEET_GIGAAM_DIR"
    "GOLOS_DICTATION_E2E_BIN=$dictation" "GOLOS_DICTATION_E2E_SYNTHETIC=$out/voice")
fi

review_revision() {
  local sha
  sha=$(git rev-parse HEAD 2>/dev/null || true)
  if [[ -n "$sha" && -n "$(git status --porcelain --untracked-files=normal)" ]]; then sha+=+; fi
  printf '%s' "$sha"
}
revision=$(review_revision)
swiftArgs=(--package-path Modules --disable-automatic-resolution)
if [[ "$mode" == ui ]]; then swiftArgs+=(--filter 'WorkspaceVisualTests|pillStatesOnLightAndDarkBackgrounds'); fi
"${clean[@]}" "${modules[@]}" /usr/bin/python3 Scripts/test-modules.py "${swiftArgs[@]}" 2>&1 | tee "$out/modules.log"
grep -q 'Test workspaceScreens.*passed' "$out/modules.log"
grep -q 'Test pillStates.*passed' "$out/modules.log"
if [[ "$revision" != "$(review_revision)" ]]; then
  echo "Исходники изменились во время отрисовки. Повтори проверку для одной версии." >&2
  exit 1
fi
"${clean[@]}" /usr/bin/xcrun swiftc -O Modules/review-ui.swift -o "$out/review-ui"
echo "Снимки и сравнение в $out/review.html"
"${clean[@]}" "GOLOS_REVIEW_REVISION=$revision" "$out/review-ui" "${uiArgs[@]}" 2>&1 | tee "$out/ui.log"
grep -q '^UI_COMPOSER checked=4 visibleLines=6$' "$out/ui.log"
if [[ "$mode" == ui ]]; then exit 0; fi
"${clean[@]}" /usr/bin/xcodebuild build-for-testing -disableAutomaticPackageResolution -skipPackageUpdates \
  -scheme golos-meet -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual 2>&1 | tee "$out/build.log"
app="$derived/Build/Products/Debug/Голос.app/Contents"
bundle="$app/PlugIns/golos-meetTests.xctest"
[[ -d "$bundle" ]]
platform=$(xcrun --show-sdk-platform-path --sdk macosx)
# Launching the bundle directly skips the Xcode scheme. Isolate Foundation
# and preferences in addition to the host's explicit synthetic profile.
test_home=$(mktemp -d "$out/host-home.XXXXXX")
host+=("HOME=$test_home" "CFFIXED_USER_HOME=$test_home" "GOLOS_TEST_HOME=$test_home")
"${clean[@]}" "${host[@]}" \
  "DYLD_FRAMEWORK_PATH=$app/Frameworks:$platform/Developer/Library/Frameworks" \
  "DYLD_LIBRARY_PATH=$app/MacOS:$platform/Developer/usr/lib" \
  "$(xcrun --find xctest)" "$bundle" 2>&1 | tee "$out/tests.log"
if [[ -e "$test_home/Library/Application Support/Golos Workspace" ]]; then
  echo "Хост обратился к стандартному профилю в изолированной папке." >&2
  exit 74
fi
# Fail on missing test discovery, gated paths that failed to start, or missing screenshots.
grep -qE 'Executed [1-9][0-9]* tests, with 0 failures' "$out/modules.log"
grep -qE 'Test run with [1-9][0-9]* tests in .* passed' "$out/tests.log"
grep -qE 'Test run with [1-9][0-9]* tests .* passed' "$out/modules.log"
grep -q 'Test archiveWithDuplicateTitlesAndAChangedSource.*passed' "$out/tests.log"
[[ -s "$out/literal.json" && -s "$out/archive-search.json" ]]
for folder in agent-chat documents memory pills; do
  count=$(find "$out/$folder" -name '*.png' -type f -size +0 -print | wc -l)
  [[ "$count" -gt 0 ]] || { echo "Нет рендеров в $folder" >&2; exit 1; }
done
python3 Scripts/verify-memory-ui.py "$out/review-ui" "$out/memory"
if [[ "$mode" == models ]]; then
  grep -q 'Test packagedDictation.*passed' "$out/modules.log"
  grep -q 'Test whisperRecognisesBothSyntheticTracksLocally.*passed' "$out/tests.log"
  grep -q 'PipelineE2ETests.*Всего сегментов: [1-9]' "$out/tests.log"
  [[ -s "$out/hybrid.json" && -s "$out/e5.json" ]]
fi
echo "Завершена локальная проверка ($mode). Журналы и снимки в $out"
