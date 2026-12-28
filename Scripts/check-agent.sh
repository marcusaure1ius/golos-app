#!/bin/bash
# A filtered run must fail if tests are renamed, skipped, or no report is produced.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
unset GOLOS_AGENT_TRIAL GOLOS_CONFIRM_PAID_TRIAL GOLOS_TRIAL_BASE GOLOS_TRIAL_MODEL GOLOS_TRIAL_USD GOLOS_TRIAL_REPORT
export GOLOS_AGENT_EVAL_REPORT="$PWD/.build/agent-quality.json"
export GOLOS_PROJECT_AGENT_REPORT="$PWD/.build/agent-project.json"
: > "$GOLOS_AGENT_EVAL_REPORT"
: > "$GOLOS_PROJECT_AGENT_REPORT"
args=()
case "${1:-}" in
  "") args=(--filter 'Agent(Quality|Execution|Benchmark|Protocol|Flow)Tests') ;;
  --all) ;;
  *) exit 2 ;;
esac
rc=0
swift test --package-path Modules ${args[@]+"${args[@]}"} 2>&1 | tee .build/agent-tests.log || rc=$?
python3 - <<'PY'
import json, os
from pathlib import Path
p = Path(os.environ["GOLOS_AGENT_EVAL_REPORT"])
log = p.with_name("agent-tests.log").read_text(errors="replace")
required = {
    "AgentExecutionTests": [
        "testExecutionBudgetAndOrder", "testNoReadAfterProjectChangeOrNarrowingScope",
        "testCancellationBeforeFirstTool", "testOtherIntentsStayOnTheirExistingRoutes",
        "testUnavailableRecordingCannotSilentlyFallBackToOlderMeeting",
    ],
    "AgentQualityTests": [
        "testLinkedTasksBenchmark", "testScoringRejectsUncitedClaimsAndWrongCitations",
    ],
    "AgentFlowTests": [
        "testThreeMeetingsEditCancelPersistAndRepeat",
        "testWorkspaceConflictRollsBackAllProposedChanges",
        "testLinkedTasksAreNotExpandedToAllTasksByAPlanner",
        "testUpdatedPermissionsEditedCardsAndSelectionInvalidateReview",
        "testSelectedDocumentIsolationPreviewAndStaleVersion",
        "testMemorySourceApprovalAndRevalidation",
        "testMemoryFromChangingFolderExplainsHowToPinWithoutSilentlySaving",
        "testMissingNoteAndAmbiguousAssignments",
        "testCorrectionsOverrideHistoricalQuotesAndDeletedSourceInvalidatesNote",
        "testExplicitComparisonDistinguishesManualFactFromOriginalEvidence",
        "testDeadlineReleasesChatBeforeUncooperativeReaderOrPlannerReturns",
        "testTimeoutCancellationAndProjectChangeStopProgress",
    ],
    "AgentProtocolTests": [
        "testEndpointCannotLeakCredentialsToOtherOrigins",
        "testStreamBoundsBytesBeforeAnyLineBreak",
        "testOnlyAllowedStepsAreAdvertisedAndExecuted",
        "testInterruptedStreamNeverCompletesOrReplaysPartialContent",
        "testPartialComparisonIsNeitherOfferedNorExecuted",
        "testAnExplicitMemoryRequestCannotSilentlyBecomeJustReading",
    ],
    "AgentBenchmarkTests": ["testProjectSuite", "testRejectsUnsupportedClaims"],
}
missing = [name for suite, names in required.items() for name in names
           if f"WorkspaceKitTests.{suite} {name}]' passed" not in log]
if not p.stat().st_size:
    raise SystemExit("Нет отчёта о качестве агента.")
r = json.loads(p.read_text())
cases = r["cases"]
failures = [case["id"] for case in cases if not case["passed"]]
summary = (f"### Агент · {r['dataset']}\n\n"
           f"Пройдено {r['passed']} из {len(cases)}. "
           f"Точность выбора задач {r['precision']:.1%}, полнота {r['recall']:.1%}. "
           f"Точные наборы ссылок в {r['exactCitations']} из {len(cases)} сценариев.\n")
if failures:
    summary += "\nОшибки в сценариях " + ", ".join(failures) + "\n"
print(summary)
if missing:
    print("Нет подтверждения прохождения тестов", ", ".join(missing))
if os.environ.get("GITHUB_STEP_SUMMARY"):
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
        output.write(summary)
if missing or failures or not cases or r["passed"] != len(cases) or r["exactCitations"] != len(cases) or min(r["precision"],r["recall"]) < 1:
    raise SystemExit(1)
PY
python3 Scripts/agent-quality.py --offline "$GOLOS_PROJECT_AGENT_REPORT"
exit "$rc"
