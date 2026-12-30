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

# Defect, test, and the expected XCTest diagnostic for that specific contract.
DEFECTS = [
    ("Assistant", 'return words + "…"', "return words",
     "TaskWorkflowTests.testShortenedChatTitlesAlwaysSignalOmittedText",
     "Заголовок потерял признак сокращения на границе слов"),
    ("ConstancePanel", '"Проверить отправку из «Голоса»"', '"Проверить отправку"',
     "ConstanceSyncTests.testChoosingMacAfterConflictComparesWithLiveBoardBeforeSending",
     "В конфликте не указана версия для отправки"),
    ("ConstanceSync", "try await syncBoard(using: service ?? boardAPI(), sendApproved: sendApproved)",
     'try await syncBoard(using: service ?? boardAPI(), sendApproved: sendApproved)\n'
     '      let remaining = try constance?.reviews(for: work).filter { $0.reason != .new }.count ?? 0\n'
     '      syncMessage = remaining == 0 ? "Сверка завершена" : "Требуют внимания · \\(remaining)"',
     "ConstanceSyncTests.testResolvingOneOfTwoConflictsNeverLeavesAnOldBadge",
     "Сохранился старый счётчик после выбора версии Constance"),
    ("ConstancePanel", "switch local.write(to: peer) {", "switch local.write(to: nil) {",
     "ConstanceSyncTests.testStatusOnlyPreviewAndWriteKeepCardContentsLocal",
     "Перенос показан как отправка содержимого"),
    ("ConstanceSync", "value.write(to: currentFields) == .move", "value.write(to: currentFields) != .move",
     "ConstanceSyncTests.testStatusOnlyPreviewAndWriteKeepCardContentsLocal",
     "Вместе со статусом повторно отправлено описание"),
    ("ConstancePanel", "local.write(to: peer)", "local.write(to: record?.base)",
     "ConstanceSyncTests.testChoosingMacAfterConflictComparesWithLiveBoardBeforeSending",
     "При конфликте подтверждение скрыло замену срока на доске"),
    ("MeetingComparison", 'else if verb.hasSuffix("т"), name(at: i - 1) {',
     'else if i > 0, original[i - 1].first?.isUppercase == true {',
     "ProactiveInboxTests.testCollectiveDecisionKeepsTheTaskUnassignedFromInboxThroughReopen",
     "Коллективное решение приняли за имя исполнителя"),
    ("InboxActivity", "fresh.rows.contains(row), owner.canCite(row.links)", "owner.canCite(row.links)",
     "ProactiveInboxTests.testMemoryWithdrawalDuringReadInvalidatesTheOldQuoteAndDoesNotMarkItRead",
     "Из входящих открыли отозванный фрагмент"),
    ("InboxActivity", "(offer == nil || snapshot.memoryRevision == fresh.memoryRevision)",
     "snapshot.memoryRevision == fresh.memoryRevision",
     "ProactiveInboxTests.testFirstClickDuringSlowMemoryRefreshChecksTheExactLiveQuote",
     "Первый переход к неизменённой реплике отклонён"),
    ("ConstanceReplica", "peer == nil, boundIDs.contains(ack.id)", "peer == nil, !boundIDs.contains(ack.id)",
     "ConstanceSyncTests.testRestoringALateMarkerCannotClaimAnAlreadyImportedRemoteIDTwice",
     "Возврат метки не должен блокировать сверку"),
    ("InsightScan", "guard host?.m.inbox == true, linked, let snapshot = insights,",
     "guard host?.m.inbox == false, linked, let snapshot = insights,",
     "ProactiveInboxTests.testReopeningInboxAfterAnotherProjectEditedMemoryRevalidatesBeforeFirstClick",
     "После перехода во входящие нужна актуальная версия памяти"),
    ("Library", "    url = location\n    #if UITEST", "    url = location ?? WorkspaceStorage.defaultFile\n    #if UITEST",
     "WorkspaceDurabilityTests.testImplicitWorkspaceNeverLoadsOrSavesAnyProfile",
     "An implicit workspace opened a disk profile"),
    ("ProjectBrief", "rows.first(where: { link.includesPassage($0.source) })", "rows.first",
     "ProjectBriefTests.testBriefHonorsOnlyThePinnedTranscriptLineAndLocalFileParagraph",
     "Обе ссылки должны вести к выбранным фрагментам"),
    ("Generation", "passages: passages,", "passages: [],",
     "GenerationTests.testServerQuestionRetainsSelectedDocumentAndTranscriptPassage",
     "В запрос к модели должны попасть только указанные фрагменты"),
    ("Recordings", "required: topic, selected: turn.targets.first", "required: topic, selected: nil",
     "ProjectBriefTests.testDirectPhraseLookupCannotQuoteTheRecordingLineNextToThePin",
     "Нельзя цитировать соседнюю реплику вне выделения"),
    ("Assistant", "previous.citations.isEmpty ? previousScope : previous.citations", "previous.citations.isEmpty ? previous.files : previous.citations",
     "ProjectBriefTests.testEmptySecondAnswerCannotWidenTheNextFollowUp",
     "Пустой ответ не должен расширять область следующего вопроса"),
    ("TranscriptMatches", "text: excerpt ?? line.text", "text: line.text",
     "ProjectBriefTests.testOnlyTheSelectedSubrangeCanReachTheBriefSearchAndAgent",
     "Фрагмент за пределами выделения попал в сводку"),
    ("ProjectBrief", "next.count <= 12", "next.count <= 13",
     "ProjectBriefTests.testTwelveSourceBoundaryIsAtomicForACitationPairAndInitialConflict",
     "Пара ссылок не должна выходить за общий лимит"),
    ("ConstanceMCP", '"create_task", args', '"create_task_bad", args',
     "ConstanceTransportTests.testBoardCreateUpdateMoveAndDeleteFollowTheSixToolContract",
     "Неверная команда Constance при создании задачи"),
    ("ConstanceMCP", 'response["id"] as? String == id', 'response["id"] is String',
     "ConstanceTransportTests.testRejectStaleMalformedAndUnexpectedRepliesEvenWithValidPayload",
     "Accepted stale"),
    ("AnalysisCheckpoint", "try inputs.digest(access: permission, memory: revision) == run.inputDigest",
     "run.inputDigest != nil",
     "AutomationFlowTests.testDurableComparisonCannotPublishAfterEditAndCanBeRefreshedOnce",
     "Результат устаревшего шага опубликован"),
    ("AgentScope", "guard !used, let access,", "guard let access,",
     "ProjectBriefTests.testPermitRejectsExtraMissingAndReplayedConsent",
     "Разрешение на отправку можно использовать только один раз"),
    ("LocalAnswer", "поищи поищите", "поищите",
     "AgentExecutionTests.testQuestionFramingPreservesLiteralAndTopic",
     "В память отправили глагол поиска"),
    ("QuestionSources", "let marked = transcript ||", "let marked =",
     "AgentExecutionTests.testQuestionFramingPreservesLiteralAndTopic",
     "Описание выбранного источника стало предметом поиска"),
    ("TaskDraft", r"(?:с|под)\s+названием", r"под\s+названием",
     "AgentExecutionTests.testNamedDraftDoesNotConsumeQuotedScopeOrDeadline",
     "В заголовок задачи попала служебная фраза"),
    ("ProjectAgent", 'filter.hasPrefix("не") || ', "",
     "AgentExecutionTests.testLastMeetingDoesNotDropFiltersOrReadUnrelatedCards",
     "Утеряна связь с последней встречей"),
    ("AgentPlanning", "if AgentScope.requestedMeetingCount(query) != nil {", "if false {",
     "AgentExecutionTests.testLastMeetingDoesNotDropFiltersOrReadUnrelatedCards",
     "Планировщику разрешили показать все карточки вместо части"),
    ("QuestionSources", "transcript || recent ||", "transcript ||",
     "AgentExecutionTests.testLastMeetingDoesNotDropFiltersOrReadUnrelatedCards",
     "Встреча ошибочно стала предметом поиска"),
    ("TaskAnswer", "split[1].allSatisfy { $0.isASCII && $0.isNumber }", "Int(split[1]) != nil",
     "AgentFlowTests.testMarkDoneRequiresUnambiguousPositiveRequestAndApproval",
     "Посторонний номер задачи не должен выбирать вложенную карточку"),
    ("AgentScope", '"не завел", "не заведен"', '"не зав", "не заведен"',
     "AgentFlowTests.testRecentMeetingTaskListsCannotProposeNewWork",
     "Вопрос о статусе запустил создание поручений"),
    ("ProjectAgent", "meetings.contains { task.linked", "meetings.prefix(1).contains { task.linked",
     "AgentFlowTests.testRecentMeetingTaskListsCannotProposeNewWork",
     "Нарушены границы выбранных встреч"),
    ("AgentScope", '"предложи план", "составь план"', '"предложи план", "составь план", "поручен"',
     "AgentFlowTests.testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools",
     "Запрос своих задач позволил запустить сверку"),
    ("ProjectAgent", 'if mine && task.who != "Я" { return false }', "",
     "AgentFlowTests.testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools",
     "Список моих задач потерял исполнителя"),
    ("AgentPlanning", "if hasCode, query.literal == nil,", "if !hasCode, query.literal == nil,",
     "AgentFlowTests.testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools",
     "Поиск номера карточки разрешил запрос к постороннему источнику"),
    ("AgentPlanning", "if hasCode && query.taskMention != nil {", "if false {",
     "AgentFlowTests.testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools",
     "Вместо упоминаний в материалах предложено открыть задачу"),
    ("AgentReading", "argument.isEmpty ? turn.query.taskMention : argument", "argument.isEmpty ? nil : argument",
     "AgentFlowTests.testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools",
     "Поиск упоминаний потерял точный номер"),
    ("ProjectAgent", "if mine {", "if false {",
     "AgentFlowTests.testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools",
     "Пустой ответ потерял фильтр исполнителя"),
    ("AgentChanges", "AgentScope.marksDone(turn.query) || ", "",
     "AgentFlowTests.testMarkDoneRequiresUnambiguousPositiveRequestAndApproval",
     "Для явного завершения задачи не создан черновик"),
    ("AgentChanges", "try recent?.check(model)", "// Ignore newer cancellations",
     "AgentFlowTests.testReviewRequiresTheSameRecentMeetingWindow",
     "Изменился набор последних встреч, задачи должны остаться прежними"),
    ("AgentChanges", "model.work == before, let (i,j)", "let (i,j)",
     "AgentFlowTests.testUpdatedPermissionsEditedCardsAndSelectionInvalidateReview",
     "Нельзя менять статус карточки, отредактированной после просмотра"),
    ("ConstanceGrant", "!rows.contains(where: { $0.policy == .denied })", "true",
     "ConstanceSyncTests.testQuotedCardRequiresAllSourceOwnersOnPreviewAndAgainBeforeEveryWrite",
     "Запрет второго владельца должен блокировать предпросмотр отправки"),
    ("ConstanceSync", "keyOwner?.reserveCatalogWrite() != false", "true",
     "ConstanceTransportTests.testStaleWindowCannotRestoreOrEvenBrieflyRewriteARevokedCredential",
     "Устаревшее окно записало ключ после отзыва"),
    ("ConstanceReplica", "row.needsIdentification && (present || !ignored.contains(id))", "row.needsIdentification",
     "ConstanceSyncTests.testDeletingAnExcludedUnknownTaskUnblocksImportsAndKeepsItsLateReceipt",
     "Удалённая задача заблокировала получение новых карточек"),
    ("ConstanceReplica", "if let marker, let ack = byMarker[marker]", "if marker == nil, let marker, let ack = byMarker[marker]",
     "ConstanceSyncTests.testOfflineApprovalAndLostCreateSurviveDiskRestartExactlyOnce",
     "Ответ на потерянное создание должен привязаться к исходной задаче"),
    ("MeetingComparison", "!TaskDeadline.bareDecimal(tail)", "true",
     "CommitmentRegressionTests.testReleaseNumbersRemainSeparateFromEachOtherAndFromExplicitDeadlines",
     "Номер версии нельзя интерпретировать как срок или отбросить"),
    ("MeetingComparison", "outcome == .proposed && !truncated", "outcome == .proposed",
     "CommitmentRegressionTests.testLastLineCanCancelAnEarlierCommitmentEvenBeyondTheReadingLimit",
     "Последняя строка отменяет поручение за границей окна чтения"),
    ("InsightActions", "inboxSettings.snoozed?[id] = date", "inboxSettings.snoozed?[id] = nil",
     "ProactiveInboxTests.testSnoozeDeclineReindexAndRestartDoNotResurfaceDismissedAdvice",
     "Отложенное уведомление вернулось раньше срока после перезапуска"),
    ("State", r"oldValue.rules.map(\.version) != automation.rules.map(\.version)", "false",
     "AutomationFlowTests.testDisableInvalidatesSuspendedEnableAndStalePreview",
     "Старое согласие повторно включило правило"),
    ("MeetingComparison", "      stripDeadline()\n    } else if cancel || completed",
     "      // Leave the date in the task name\n    } else if cancel || completed",
     "CommitmentRegressionTests.testDatedClosureMatchesTaskBeforeOrAfterPredicateAndPreservesOtherWork",
     "Закрытое поручение с датой не должно возвращаться во входящие"),
    ("AutomationEngine", "book.rules[i].mode = mode", "book.rules[i].mode = .active",
     "AutomationFlowTests.testPreviewStalePauseResumeDuplicateDeliveryDisableAndProjectBoundary",
     "Во время паузы встреча не должна запускать сценарий"),
    # The first meeting happens to be the right one in 72 of 288 cases.
    # Changing its ID alone preserves both the displayed name and timecode.
    ("AgentChanges", "task.stage = edit.stage",
     "task.stage = edit.stage\n        if task.links?.isEmpty == false { task.links?[0].meetingID = model.meetings.first?.id }",
     "AgentEvidenceTests.testSameTitleAndTimecodePreserveTheActualMeeting",
     "Сохранённая задача ссылается на другую одноимённую встречу · 216"),
]


def matches_result(log, code, tests, reason=None):
    expect_failure = reason is not None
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
    if not expect_failure:
        return True
    # A test often contains many assertions, including setup checks. Only
    # count the failure of the contract named by this particular experiment.
    if len(expected) != 1:
        return False
    ident, _ = next(iter(expected))
    output = body.split(f"Test Case '{ident}' started.")[1].split(f"Test Case '{ident}' failed (")[0]
    diagnostic = re.compile(r"(?m)^.*?\.swift:\d+(?::\d+)?: error: " + re.escape(ident) +
                            r" : (?:XCT(?:Assert\w*|Fail|Unwrap) )?failed(?:[: ].*?)? - " +
                            re.escape(reason) + r"(?:[: ·].*)?$")
    return diagnostic.search(output) is not None


def verify_detector():
    probe = ["ExampleTests.testExample"]
    failure = ("Test Suite 'WorkspaceKitTests.xctest' started at 10:00.\n"
               "Test Case '-[WorkspaceKitTests.ExampleTests testExample]' started.\n"
               "ExampleTests.swift:25: error: -[WorkspaceKitTests.ExampleTests testExample] : XCTAssertEqual failed: (\"3\") is not equal to (\"2\") - wrong count\n"
               "Test Case '-[WorkspaceKitTests.ExampleTests testExample]' failed (0.01 seconds).\n")
    summary = ("Test Suite 'WorkspaceKitTests.xctest' failed at 10:01.\n"
               "  Executed 1 test, with 1 failure (0 unexpected) in 0.01 seconds\n"
               "Test Suite 'Selected tests' failed at 10:01.\n")
    guard = "GOLOS_TEST_HOME_GUARD_OK exit=1\n"
    complete = failure + summary + guard
    if not matches_result(complete, 1, probe, "wrong count"):
        raise SystemExit("Проверка не распознала падение контрольного теста.")
    for log, code in [(failure, 1), (failure + "Ошибка изоляции\n", 1), (complete, 74),
                      (failure + guard, 1),
                      (failure + summary + "error: Exited with unexpected signal code 6\n" + guard, 1),
                      (failure + "*** Signal 11: crash ***\n" + summary + guard, 1),
                      (complete.replace("0 unexpected", "1 unexpected"), 1),
                      (complete.replace("Executed 1 test", "Executed 0 tests"), 1),
                      (complete.replace("XCTAssertEqual", "build"), 1),
                      (complete.replace("wrong count", "unrelated assertion"), 1),
                      (complete.replace("wrong count", "unrelated assertion\nwrong count"), 1),
                      (complete.replace("wrong count", "wrong counter"), 1),
                      (complete.replace("ExampleTests.swift:25: ", ""), 1),
                      (complete.replace(" failed (", " skipped ("), 1),
                      (complete + "Ошибка изоляции\n", 1)]:
        if matches_result(log, code, probe, "wrong count"):
            raise SystemExit("Проверка приняла незавершённый контрольный запуск.")


def run(work, tests, reason=None):
    selector = "|".join(t.replace(".", "/") + "$" for t in tests)
    result = subprocess.run([sys.executable, str(ROOT.parent / "Scripts/test-modules.py"),
                             "--package-path", str(work), "--filter", selector],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=400)
    log = result.stdout
    if not matches_result(log, result.returncode, tests, reason):
        print(log[-4000:])
        raise SystemExit("Неподтверждённая проверка " + ", ".join(tests))
    if reason:
        print("Обнаружена ошибка", tests[0], "·", reason, flush=True)
    else:
        print("Контрольный запуск прошёл", ", ".join(tests), flush=True)


def main():
    verify_detector()
    if len({(file, old) for file, old, *_ in DEFECTS}) < 51 or len({d[4] for d in DEFECTS}) != len(DEFECTS):
        raise SystemExit("Часть контрольных дефектов потеряна или их диагностика неоднозначна.")
    with tempfile.TemporaryDirectory(prefix="golos-mutations-") as tmp:
        work = Path(tmp) / "Modules"
        work.mkdir()
        for name in ["Sources", "Tests", "Evaluations"]:
            shutil.copytree(ROOT / name, work / name)
        shutil.copyfile(ROOT / "Package.swift", work / "Package.swift")
        # Several failures can target different assertions in the same
        # scenario. XCTest runs each selected control case only once.
        controls = list(dict.fromkeys(test for *_, test, _ in DEFECTS))
        run(work, controls)
        for filename, old, new, test, reason in DEFECTS:
            path = work / "Sources" / "WorkspaceKit" / (filename + ".swift")
            original = path.read_text()
            if original.count(old) != 1:
                raise SystemExit(f"Нужно обновить эксперимент для {filename}, изменился исходный код.")
            try:
                path.write_text(original.replace(old, new))
                run(work, [test], reason)
            finally:
                path.write_text(original)
        run(work, controls)
    message = f"Тесты обнаружили {len(DEFECTS)} из {len(DEFECTS)} внесённых дефектов. До и после изменений все проверки прошли."
    print(message)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
            print("### Чувствительность тестов\n\n" + message, file=out)


if __name__ == "__main__":
    main()
