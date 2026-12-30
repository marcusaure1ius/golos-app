#!/bin/bash
# A filtered run must fail if tests are renamed, skipped, or no report is produced.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
unset GOLOS_AGENT_TRIAL GOLOS_CONFIRM_PAID_TRIAL GOLOS_TRIAL_BASE GOLOS_TRIAL_MODEL GOLOS_TRIAL_USD GOLOS_TRIAL_REPORT GOLOS_ALTERNATE_TRIAL
export GOLOS_AGENT_EVAL_REPORT="$PWD/.build/agent-quality.json"
export GOLOS_PROJECT_AGENT_REPORT="$PWD/.build/agent-project.json"
export GOLOS_PROJECT_ALTERNATE_REPORT="$PWD/.build/agent-alternate.json"
: > "$GOLOS_AGENT_EVAL_REPORT"
: > "$GOLOS_PROJECT_AGENT_REPORT"
: > "$GOLOS_PROJECT_ALTERNATE_REPORT"
args=()
case "${1:-}" in
  "") args=(--filter 'Agent(Quality|Execution|Benchmark|Protocol|Flow|Evidence)Tests') ;;
  --all) ;;
  *) exit 2 ;;
esac
rc=0
python3 Scripts/test-modules.py --package-path Modules ${args[@]+"${args[@]}"} 2>&1 | tee .build/agent-tests.log || rc=$?
python3 - <<'PY'
import os
from pathlib import Path
p = Path(os.environ["GOLOS_AGENT_EVAL_REPORT"])
log = p.with_name("agent-tests.log").read_text(errors="replace")
required = {
    "AgentEvidenceTests": ["testSameTitleAndTimecodePreserveTheActualMeeting"],
    "AgentExecutionTests": [
        "testExecutionBudgetAndOrder", "testNoReadAfterProjectChangeOrNarrowingScope",
        "testCancellationBeforeFirstTool", "testOtherIntentsStayOnTheirExistingRoutes",
        "testUnavailableRecordingCannotSilentlyFallBackToOlderMeeting",
        "testLastMeetingDoesNotDropFiltersOrReadUnrelatedCards", "testNamedDraftDoesNotConsumeQuotedScopeOrDeadline",
        "testQuestionFramingPreservesLiteralAndTopic",
    ],
    "AgentQualityTests": [
        "testLinkedTasksBenchmark", "testScoringRejectsUncitedClaimsAndWrongCitations",
    ],
    "AgentFlowTests": [
        "testThreeMeetingsEditCancelPersistAndRepeat",
        "testWorkspaceConflictRollsBackAllProposedChanges",
        "testLinkedTasksAreNotExpandedToAllTasksByAPlanner",
        "testMarkDoneRequiresUnambiguousPositiveRequestAndApproval",
        "testRecentMeetingTaskListsCannotProposeNewWork",
        "testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools",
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
    "AgentBenchmarkTests": ["testProjectSuite", "testAlternateProjectQuestions", "testRejectsUnsupportedClaims"],
}
missing = [name for suite, names in required.items() for name in names
           if f"WorkspaceKitTests.{suite} {name}]' passed" not in log]
if missing:
    raise SystemExit("Нет подтверждения прохождения тестов " + ", ".join(missing))

PY
python3 Scripts/agent-quality.py --offline --links "$GOLOS_AGENT_EVAL_REPORT" "$GOLOS_PROJECT_AGENT_REPORT"
python3 Scripts/agent-quality.py --offline --alternate "$GOLOS_PROJECT_ALTERNATE_REPORT"
if [[ "${1:-}" == --all ]]; then
  python3 Scripts/verify-tests.py modules .build/agent-tests.log
  python3 Scripts/test_release.py -v
fi
exit "$rc"
