#!/usr/bin/env python3
"""Verify positives from real test events. Do not accept a summary line alone."""
import argparse
import json
import re
from pathlib import Path

from test_log_checks import interrupted

REQUIRED = json.loads(Path(__file__).with_name("required-tests.json").read_text())


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify_argument_cases(log):
    # A green test method with one missing combination is still a regression.
    # Check the actual calls, independently of the argument arrays in Swift.
    required = {
        "aMeetingEditedTwiceDuringNavigationCanOnlyResumeAgainstTheCurrentHead": {
            f"retracted → {r}, deadline → {d}" for r in ("true", "false") for d in ("true", "false")
        },
        "legacy257CanRecoverByExplicitManualRetirementsWithoutDiscardingHistory": {
            'mode → "correction"', 'mode → "retraction"'
        },
        "errorsAndInsufficientEvidenceHaveExplicitStateAndRetryPreparesNewConsent": {
            f'type → "{t}"' for t in ("noKey", "network", "invalid", "invented", "empty", "insufficient")
        },
        "finalTransportGateRejectsChangesAfterConsent": {
            f'change → "{c}"' for c in ("policy", "policyABA", "owners", "ownersABA", "revision",
                                       "deleted", "file", "recreate", "model", "modelABA")
        },
        "durableQueueFenceRejectsLateTransportWithoutRelyingOnTaskCancellation": {
            f'kind → "{k}"' for k in ("cancel", "newRun", "modelABA", "ownerABA", "policyABA",
                                     "revision", "sourceABA", "parentManual")
        },
    }
    for name, cases in required.items():
        starts = re.findall(rf"(?m)^◇ Test case passing \d+ arguments? (.+?) to {name}\(.*\) started\.$", log)
        counts = re.findall(rf"(?m)^✔ Test {name}\(.*\) with (\d+) test cases passed after ", log)
        missing = cases - set(starts)
        require(not missing, name + " · пропущены условия " + ", ".join(sorted(missing)))
        require(counts == [str(len(starts))] and len(set(starts)) == len(starts),
                name + " · неполные или повторные варианты проверки.")


def verify_meeting_evidence(log):
    # Verify the grid independently of the Swift loop bounds. A repeated
    # easy case cannot stand in for an order, a missing card or a route.
    expected = {f"{topic}/{missing}/{order}/{route}"
                for topic in range(12) for missing in range(3)
                for order in range(4) for route in ("local", "scripted")}
    rows = re.findall(r"(?m)^AGENT_EVIDENCE (.+)$", log)
    require(len(rows) == 1 and sorted(rows[0].split()) == sorted(expected),
            "Не подтверждены все 288 вариантов проверки источника задачи.")


def verified(profile, raw):
    manifest = REQUIRED["modules" if profile == "modules" else "host"]
    log = re.sub(r"\x1b\[[0-9;]*m", "", raw).replace("\u200b", "")
    require(not interrupted(log) and not re.search(r"(?m)^(?:✘ (?:Test|Suite)|\*\* TEST FAILED)", log),
            "Обнаружен сбой или перезапуск тестов.")
    check = r"(?m)^[✔━] Test (\w+)\(.*? passed after "
    skipped = set(re.findall(r"(?m)^➜ Test (\w+)\(", log))
    if profile == "modules":
        if "** TEST SUCCEEDED **" in log:
            log = log.split("** TEST SUCCEEDED **", 1)[1]
            skipped = set(re.findall(r"(?m)^➜ Test (\w+)\(", log))
        events = re.findall(r"(?m)^Test Case '-\[(\w+\.\w+) (test\w+)\]' (passed|skipped|failed) \(", log)
        passed = set()
        for suite, fn, result in events:
            name = suite + "." + fn
            require(result != "failed", name)
            (skipped if result == "skipped" else passed).add(name)
        missing = {suite+"."+fn for suite, names in manifest["required"].items() for fn in names} - passed
        require(not missing, "Нет успешной проверки " + ", ".join(sorted(missing)))
        swift = set(re.findall(check, log))
        missing = set(manifest["swiftRequired"]) - swift
        require(not missing, "Нет успешной проверки " + ", ".join(sorted(missing)))
        require(re.findall(r"(?m)^GOLOS_TEST_HOME_GUARD_OK exit=(-?\d+)$", log) == ["0"], "Нет подтверждения проверки изоляции.")
        # Independent floors also catch accidental deletions from the
        # manifest. Extra tests in another suite cannot replace a missing name.
        require(len(passed) >= 327 and len(swift) >= 129, "Сократился набор тестов модулей.")
        verify_meeting_evidence(log)
        count = len(passed) + len(swift)
    else:
        require("** TEST SUCCEEDED **" in log, "Нет подтверждения завершения Xcode.")
        log = log.split("** TEST SUCCEEDED **", 1)[0]
        skipped = set(re.findall(r"(?m)^➜ Test (\w+)\(", log))
        # Run suites serially. Pin individual cases in high-risk suites and
        # require the full previously validated floor for every other suite.
        count = 0
        for suite, floor in manifest["minimumBySuite"].items():
            if profile == "ci-host" and suite in manifest["nativeSuites"]:
                continue
            start = f"◇ Suite {suite} started."
            end = f"Suite {suite} passed after "
            require(log.count(start) == 1 and log.count(end) == 1, f"Нет успешного набора {suite}.")
            section = log.split(start, 1)[1].split(end, 1)[0]
            passed = set(re.findall(check, section))
            missing = set(manifest["required"].get(suite, [])) - passed
            require(not missing, suite + " · отсутствуют " + ", ".join(sorted(missing)))
            require(len(passed) >= floor, f"Сократился набор {suite} · {len(passed)} из {floor}.")
            count += len(passed)
        verify_argument_cases(log)
        known = [line for line in log.splitlines() if " recorded a known issue" in line]
        require(len(known) == 12 and all("SQLiteFixtureScope.swift:" in line for line in known),
                "Изменились отрицательные проверки обработки ошибок SQLite.")
    other = skipped - set(manifest["optional"])
    require(not other, "Новый пропуск тестов " + ", ".join(sorted(other)))
    return count


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("profile", choices=["host", "ci-host", "modules"])
    parser.add_argument("log", type=Path)
    args = parser.parse_args()
    log = args.log.read_text(errors="replace")
    try:
        count = verified(args.profile, log)
    except ValueError as error:
        raise SystemExit(str(error))
    # The gate itself must detect a green summary with absent or skipped cases.
    is_module = args.profile == "modules"
    target = ("testThreeMeetingsEditCancelPersistAndRepeat" if is_module
              else "memoryAnswerValidatesCurrentHeadsRevisionsAndOwnershipBeforeReturningEvidence")
    controls = [
        log.replace("AGENT_EVIDENCE ", "UNRELATED_MATRIX "),
        log.replace("11/2/3/scripted", "11/2/3/local"),
        log.replace("0/0/0/local ", "", 1),
        log.replace("WorkspaceKitTests.DocumentHighlightTests", "WorkspaceKitTests.UnrelatedTests"),
        log.replace("aSingleCompleteInstallationIsUsedWithoutCopyingOrMixing", "differentPassingTest")
    ] if is_module else [
        log.replace("unchangedEditCannotCreateAnotherVersionOrManualPriority", "unrelatedCheck"),
        log.replace("retracted → true, deadline → true", "retracted → false, deadline → true"),
        log.replace('change → "ownersABA"', 'change → "owners"'),
        log.replace('kind → "policyABA"', 'kind → "modelABA"'),
        log.replace('mode → "retraction"', 'mode → "correction"'),
        log.replace('type → "noKey"', 'type → "network"')
    ]
    for broken in controls + ["✔ Test run with 1 test in 1 suite passed after 0.01 seconds.\n** TEST SUCCEEDED **",
                   log.replace(target, "unexpectedReplacement"),
                   log + "\nerror: Exited with unexpected signal code 6\n",
                   log + "\n➜ Test newlyDisabled() skipped.\n** TEST SUCCEEDED **" if is_module else
                   log.replace("** TEST SUCCEEDED **", "➜ Test newlyDisabled() skipped.\n** TEST SUCCEEDED **")]:
        try:
            verified(args.profile, broken)
        except ValueError:
            continue
        raise SystemExit("Проверка пропустила неполный прогон.")
    print(f"Проверено успешных тестов · {args.profile} · {count}")


if __name__ == "__main__":
    main()
