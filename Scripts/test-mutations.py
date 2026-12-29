#!/usr/bin/env python3
"""Demonstrate that a broken production invariant causes its regression test to fail.

A compile failure, test crash, skipped case, timeout or filter matching nothing
is a failure of this experiment. Never mutate the checkout or the installed app.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from test_log_checks import interrupted

ROOT = Path(__file__).resolve().parents[1] / "Modules"

# One deliberate defect, one independent observable consequence, one test.
DEFECTS = [
    ("InboxActivity", "fresh.rows.contains(row), owner.canCite(row.links)", "owner.canCite(row.links)",
     "ProactiveInboxTests.testMemoryWithdrawalDuringReadInvalidatesTheOldQuoteAndDoesNotMarkItRead"),
    ("InboxActivity", "(offer == nil || snapshot.memoryRevision == fresh.memoryRevision)",
     "snapshot.memoryRevision == fresh.memoryRevision",
     "ProactiveInboxTests.testFirstClickDuringSlowMemoryRefreshChecksTheExactLiveQuote"),
    ("ConstanceReplica", "peer == nil, boundIDs.contains(ack.id)", "peer == nil, !boundIDs.contains(ack.id)",
     "ConstanceSyncTests.testRestoringALateMarkerCannotClaimAnAlreadyImportedRemoteIDTwice"),
    ("InsightScan", "guard host?.m.inbox == true, linked, let snapshot = insights,",
     "guard host?.m.inbox == false, linked, let snapshot = insights,",
     "ProactiveInboxTests.testReopeningInboxAfterAnotherProjectEditedMemoryRevalidatesBeforeFirstClick"),
    ("Library", "    url = location\n    #if UITEST", "    url = location ?? WorkspaceStorage.defaultFile\n    #if UITEST",
     "WorkspaceDurabilityTests.testImplicitWorkspaceNeverLoadsOrSavesAnyProfile"),
    ("ProjectBrief", "rows.first(where: { link.includesPassage($0.source) })", "rows.first",
     "ProjectBriefTests.testBriefHonorsOnlyThePinnedTranscriptLineAndLocalFileParagraph"),
    ("Generation", "passages: passages,", "passages: [],",
     "GenerationTests.testServerQuestionRetainsSelectedDocumentAndTranscriptPassage"),
    ("Recordings", "required: topic, selected: turn.targets.first", "required: topic, selected: nil",
     "ProjectBriefTests.testDirectPhraseLookupCannotQuoteTheRecordingLineNextToThePin"),
    ("Assistant", "previous.citations.isEmpty ? previousScope : previous.citations", "previous.citations.isEmpty ? previous.files : previous.citations",
     "ProjectBriefTests.testEmptySecondAnswerCannotWidenTheNextFollowUp"),
    ("TranscriptMatches", "text: excerpt ?? line.text", "text: line.text",
     "ProjectBriefTests.testOnlyTheSelectedSubrangeCanReachTheBriefSearchAndAgent"),
    ("ProjectBrief", "next.count <= 12", "next.count <= 13",
     "ProjectBriefTests.testTwelveSourceBoundaryIsAtomicForACitationPairAndInitialConflict"),
    ("ConstanceMCP", '"create_task", args', '"create_task_bad", args',
     "ConstanceTransportTests.testBoardCreateUpdateMoveAndDeleteFollowTheSixToolContract"),
    ("ConstanceMCP", 'response["id"] as? String == id', 'response["id"] is String',
     "ConstanceTransportTests.testRejectStaleMalformedAndUnexpectedRepliesEvenWithValidPayload"),
    ("AnalysisCheckpoint", "try inputs.digest(access: permission, memory: revision) == run.inputDigest",
     "run.inputDigest != nil",
     "AutomationFlowTests.testDurableComparisonCannotPublishAfterEditAndCanBeRefreshedOnce"),
    ("AgentScope", "guard !used, let access,", "guard let access,",
     "ProjectBriefTests.testPermitRejectsExtraMissingAndReplayedConsent"),
    ("AgentChanges", "try recent?.check(model)", "// Ignore newer cancellations",
     "AgentFlowTests.testReviewRequiresTheSameRecentMeetingWindow"),
    ("AgentChanges", "model.work == before, let (i,j)", "let (i,j)",
     "AgentFlowTests.testUpdatedPermissionsEditedCardsAndSelectionInvalidateReview"),
    ("ConstanceGrant", "!rows.contains(where: { $0.policy == .denied })", "true",
     "ConstanceSyncTests.testQuotedCardRequiresAllSourceOwnersOnPreviewAndAgainBeforeEveryWrite"),
    ("ConstanceSync", "keyOwner?.reserveCatalogWrite() != false", "true",
     "ConstanceTransportTests.testStaleWindowCannotRestoreOrEvenBrieflyRewriteARevokedCredential"),
    ("ConstanceReplica", "row.needsIdentification && (present || !ignored.contains(id))", "row.needsIdentification",
     "ConstanceSyncTests.testDeletingAnExcludedUnknownTaskUnblocksImportsAndKeepsItsLateReceipt"),
    ("ConstanceReplica", "if let marker, let ack = byMarker[marker]", "if marker == nil, let marker, let ack = byMarker[marker]",
     "ConstanceSyncTests.testOfflineApprovalAndLostCreateSurviveDiskRestartExactlyOnce"),
    ("MeetingComparison", "!TaskDeadline.bareDecimal(tail)", "true",
     "CommitmentRegressionTests.testReleaseNumbersRemainSeparateFromEachOtherAndFromExplicitDeadlines"),
    ("MeetingComparison", "outcome == .proposed && !truncated", "outcome == .proposed",
     "CommitmentRegressionTests.testLastLineCanCancelAnEarlierCommitmentEvenBeyondTheReadingLimit"),
    ("InsightActions", "inboxSettings.snoozed?[id] = date", "inboxSettings.snoozed?[id] = nil",
     "ProactiveInboxTests.testSnoozeDeclineReindexAndRestartDoNotResurfaceDismissedAdvice"),
    ("State", r"oldValue.rules.map(\.version) != automation.rules.map(\.version)", "false",
     "AutomationFlowTests.testDisableInvalidatesSuspendedEnableAndStalePreview"),
    ("MeetingComparison", "      stripDeadline()\n    } else if cancel || completed",
     "      // Leave the date in the task name\n    } else if cancel || completed",
     "CommitmentRegressionTests.testDatedClosureMatchesTaskBeforeOrAfterPredicateAndPreservesOtherWork"),
    ("AutomationEngine", "book.rules[i].mode = mode", "book.rules[i].mode = .active",
     "AutomationFlowTests.testPreviewStalePauseResumeDuplicateDeliveryDisableAndProjectBoundary"),
]


def matches_result(log, code, tests, expect_failure):
    # A watchdog error is a failed experiment, even if an assertion fired
    # before the guard noticed the filesystem change.
    if code != (1 if expect_failure else 0) or not log.rstrip().endswith(f"GOLOS_TEST_HOME_GUARD_OK exit={code}"):
        return False
    if interrupted(log) or log.count("GOLOS_TEST_HOME_GUARD_OK") != 1:
        return False
    # Match the XCTest target and its enclosing run, including exit counts.
    # A failed test case on its own can precede a crash in teardown.
    suite = r"(?m)^Test Suite 'WorkspaceKitTests\.xctest' (passed|failed) at .+\n\s*Executed (\d+) tests?, with (\d+) failures? \(0 unexpected\)"
    summaries = re.findall(suite, log)
    if len(summaries) != 1:
        return False
    state, count, failures = summaries[0]
    if (int(count) != len(tests) or (int(failures) > 0) != expect_failure or
            state != ("failed" if expect_failure else "passed")):
        return False
    started = "Test Suite 'WorkspaceKitTests.xctest' started at "
    ended = "Test Suite 'WorkspaceKitTests.xctest' " + state + " at "
    if log.count(started) != 1 or log.count(ended) != 1 or log.index(started) >= log.index(ended):
        return False
    before, after = log.split(ended)
    if "Test Suite 'Selected tests' " + state + " at " not in after or "Test Case '" in after:
        return False
    observed = re.findall(r"(?m)^Test Case '(-\[[^\]]+\])' (failed|passed|skipped) \(", log)
    expected = {(f"-[WorkspaceKitTests.{suite} {name}]", "failed" if expect_failure else "passed")
                for suite, name in (test.split(".") for test in tests)}
    if set(observed) != expected or len(observed) != len(tests):
        return False
    body = before.split(started)[1]
    for ident, status in expected:
        opening, closing = f"Test Case '{ident}' started.", f"Test Case '{ident}' {status} ("
        if body.count(opening) != 1 or closing not in body or body.index(opening) >= body.index(closing):
            return False
    return not expect_failure or all(
        any(ident in line and "error:" in line and re.search(r"\bXCT(Assert\w*|Fail|Unwrap)\b|\] : failed - ", line)
            for line in body.split(f"Test Case '{ident}' started.")[1].split(f"Test Case '{ident}' failed (")[0].splitlines())
        for ident, _ in expected
    )


def verify_detector():
    probe = ["ExampleTests.testExample"]
    failure = ("Test Suite 'WorkspaceKitTests.xctest' started at 10:00.\n"
               "Test Case '-[WorkspaceKitTests.ExampleTests testExample]' started.\n"
               "error: -[WorkspaceKitTests.ExampleTests testExample] : XCTAssertEqual failed\n"
               "Test Case '-[WorkspaceKitTests.ExampleTests testExample]' failed (0.01 seconds).\n")
    summary = ("Test Suite 'WorkspaceKitTests.xctest' failed at 10:01.\n"
               "  Executed 1 test, with 1 failure (0 unexpected) in 0.01 seconds\n"
               "Test Suite 'Selected tests' failed at 10:01.\n")
    guard = "GOLOS_TEST_HOME_GUARD_OK exit=1\n"
    complete = failure + summary + guard
    if not matches_result(complete, 1, probe, True):
        raise SystemExit("Проверка не распознала падение контрольного теста.")
    for log, code in [(failure, 1), (failure + "Ошибка изоляции\n", 1), (complete, 74),
                      (failure + guard, 1),
                      (failure + summary + "error: Exited with unexpected signal code 6\n" + guard, 1),
                      (failure + "*** Signal 11: crash ***\n" + summary + guard, 1),
                      (complete.replace("0 unexpected", "1 unexpected"), 1),
                      (complete.replace("Executed 1 test", "Executed 0 tests"), 1),
                      (complete.replace("XCTAssertEqual", "build"), 1),
                      (complete.replace(" failed (", " skipped ("), 1),
                      (complete + "Ошибка изоляции\n", 1)]:
        if matches_result(log, code, probe, True):
            raise SystemExit("Проверка приняла незавершённый контрольный запуск.")


def run(work, tests, expect_failure=False):
    selector = "|".join(t.replace(".", "/") + "$" for t in tests)
    result = subprocess.run([sys.executable, str(ROOT.parent / "Scripts/test-modules.py"),
                             "--package-path", str(work), "--filter", selector],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=400)
    log = result.stdout
    if not matches_result(log, result.returncode, tests, expect_failure):
        print(log[-4000:])
        raise SystemExit("Неподтверждённая проверка " + ", ".join(tests))
    print("Обнаружена ошибка" if expect_failure else "Контрольный запуск прошёл", ", ".join(tests), flush=True)


def main():
    verify_detector()
    with tempfile.TemporaryDirectory(prefix="golos-mutations-") as tmp:
        work = Path(tmp) / "Modules"
        work.mkdir()
        for name in ["Sources", "Tests", "Evaluations"]:
            shutil.copytree(ROOT / name, work / name)
        shutil.copyfile(ROOT / "Package.swift", work / "Package.swift")
        run(work, [test for *_, test in DEFECTS])
        for filename, old, new, test in DEFECTS:
            path = work / "Sources" / "WorkspaceKit" / (filename + ".swift")
            original = path.read_text()
            if original.count(old) != 1:
                raise SystemExit(f"Нужно обновить эксперимент для {filename}, изменился исходный код.")
            try:
                path.write_text(original.replace(old, new))
                run(work, [test], expect_failure=True)
            finally:
                path.write_text(original)
        run(work, [test for *_, test in DEFECTS])
    message = f"Тесты обнаружили {len(DEFECTS)} из {len(DEFECTS)} внесённых дефектов. До и после изменений все проверки прошли."
    print(message)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
            print("### Чувствительность тестов\n\n" + message, file=out)


if __name__ == "__main__":
    main()
