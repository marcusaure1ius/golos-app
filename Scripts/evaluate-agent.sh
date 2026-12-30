#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${GITHUB_ACTIONS:-}" != true ]]
case "${GOLOS_AGENT_TRIAL:-}" in
  loopback) : "${GOLOS_TRIAL_BASE:?Нужен адрес локального сервера}" ;;
  openrouter) : "${GOLOS_TRIAL_USD:?Нужен лимит расходов}"
              [[ "${GOLOS_CONFIRM_PAID_TRIAL:-}" == synthetic-only ]] || exit 2 ;;
  *) echo "Выберите локальную модель или отдельно разрешённое испытание OpenRouter. См. Docs/Agent.md"; exit 2 ;;
esac
: "${GOLOS_TRIAL_MODEL:?Укажите идентификатор модели}"
quality=()
case "${GOLOS_ALTERNATE_TRIAL:-0}" in
  0) ;;
  1) [[ "$GOLOS_AGENT_TRIAL" == loopback ]] || exit 2
     quality=(--alternate) ;;
  *) echo "GOLOS_ALTERNATE_TRIAL принимает 0 или 1"; exit 2 ;;
esac
mkdir -p .build
run=$(mktemp -d "$PWD/.build/agent-model.XXXXXXXX")
export GOLOS_TRIAL_REPORT="$run/report.json"
echo "Отчёт $GOLOS_TRIAL_REPORT"
python3 Scripts/test-modules.py --package-path Modules --filter 'ModelTrialTests.testSyntheticProvider'
python3 Scripts/agent-quality.py ${quality[@]+"${quality[@]}"} "$GOLOS_TRIAL_REPORT"
