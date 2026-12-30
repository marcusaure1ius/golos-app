#!/usr/bin/env python3
"""Validate raw agent measurements independently of XCTest's exit status."""
import argparse
import hashlib
import json
import math
import os
import statistics
from pathlib import Path

DATA = Path(__file__).resolve().parents[1] / "Modules" / "Evaluations"


def require(condition, message):
    if not condition:
        raise SystemExit("Оценка агента прервана. " + message)


def read(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        raise SystemExit(f"Нет корректного отчёта {path.name}.")


def integer(value):
    # Python's bool subclasses int. True is not a valid count or duration.
    return type(value) is int and value >= 0


def exact_counts(row, expected, context):
    for name, count in expected.items():
        value = row.get(name)
        require(integer(value) and value == count, f"Ошибочное значение {context}.{name}.")


def exact_totals(report, totals):
    exact_counts(report, totals, "report")
    for name in ("precision", "recall"):
        require(type(report.get(name)) in (int, float) and report[name] == 1, f"Отклонение по {name}.")


def matching_rows(report, samples):
    ids = [item["id"] for item in samples]
    rows = report.get("cases")
    require(ids and len(set(ids)) == len(ids) and type(rows) is list
            and all(type(row) is dict for row in rows) and [row.get("id") for row in rows] == ids,
            "Пропущен, продублирован или подменён сценарий.")
    return rows


def validate_links(report, samples):
    require(report.get("dataset") == "linked-tasks-v1", "Неверный набор связанных задач.")
    rows = matching_rows(report, samples)
    for row, sample in zip(rows, samples):
        n = len(sample["tasks"])
        refs = [f"T-{v}" for v in sample["tasks"]]
        if "meeting" in sample:
            refs.append(sample["meeting"])
        exact_counts(row, {"correct": n, "found": n, "expected": n}, sample["id"])
        require(row.get("passed") is True and row.get("citationsExact") is True
                and type(row.get("evidence")) is list and all(type(r) is str for r in row["evidence"])
                and sorted(row["evidence"]) == sorted(refs)
                and type(row.get("codes")) is list and all(integer(v) for v in row["codes"])
                and sorted(row["codes"]) == sorted(sample["tasks"]), "Ошибочная привязка " + sample["id"])
    exact_totals(report, {"passed": len(samples), "exactCitations": len(samples)})


def reject_corrupt_links(report, samples):
    from copy import deepcopy
    mutations = [
        lambda r: r.update(dataset="dummy"),
        lambda r: r.update(cases=r["cases"][:1], passed=1, exactCitations=1),
        lambda r: r["cases"].__setitem__(-1, r["cases"][0]),
        lambda r: r.update(precision=2),
        lambda r: r.update(recall=True),
        lambda r: r["cases"][2].update(correct=True),
        lambda r: r["cases"][0].update(passed="false"),
        lambda r: r["cases"][0].update(citationsExact=False),
        lambda r: r["cases"][0].update(codes=[1, 4]),
        lambda r: r["cases"][0].update(evidence=["T-1", "T-3", "old"]),
        lambda r: r["cases"][-1].update(evidence=["foreign"]),
    ]
    for mutate in mutations:
        bad = deepcopy(report)
        mutate(bad)
        try:
            validate_links(bad, samples)
        except SystemExit:
            continue
        raise SystemExit("Проверка приняла подменённый отчёт о задачах.")
    print("Отклонены подмены отчёта о задачах ·", len(mutations))


def metrics(rows):
    result = {}
    for key in ("firstTokenMS", "elapsedMS", "inputTokens", "outputTokens", "costUSD"):
        values = [row.get(key, row["usage"].get(key)) for row in rows]
        known = all(v is not None for v in values)
        require(all(v is None or (type(v) in (int, float) and math.isfinite(v) and v >= 0) for v in values),
                f"Некорректная метрика {key}.")
        if key.endswith("MS"):
            result[key[:-2] + "MedianMS"] = statistics.median(values) if known else None
            result[key[:-2] + "P95MS"] = sorted(values)[math.ceil(len(values) * .95) - 1] if known else None
        else:
            result[key] = sum(values) if known else None
    return result


def validate(report, baseline, samples, offline):
    require(report.get("dataset") == baseline["dataset"], "Изменился набор.")
    if offline:
        require((report.get("provider"), report.get("model")) == ("offline", "scripted-tools"),
                "Для CI требуется автономный прогон.")
    else:
        require(report.get("provider") in ("loopback", "openrouter") and report.get("model"),
                "Реальный провайдер не указан.")
    rows = matching_rows(report, samples)
    failed = []
    for row, sample in zip(rows, samples):
        require(row.get("question") == sample["question"], "Подменён вопрос " + sample["id"])
        if report.get("provider") == "openrouter":
            usage = row.get("usage", {})
            require(all(type(usage.get(k)) is int and usage[k] >= 0 for k in ("inputTokens", "outputTokens"))
                    and type(usage.get("costUSD")) in (int, float) and 0 <= usage["costUSD"] <= 0.04,
                    "Платный запрос без подтверждённой стоимости и токенов или превышен резерв.")
        refs = sample["evidence"]
        times = sum("@" in ref and ":" in ref for ref in refs)
        usage = row.get("usage")
        require(integer(row.get("elapsedMS")) and isinstance(usage, dict)
                and all(k not in usage or integer(usage[k]) for k in ("firstTokenMS", "inputTokens", "outputTokens"))
                and usage.get("firstTokenMS", 0) <= row["elapsedMS"] + 1, "Ошибочные измерения " + sample["id"])
        exact_counts(row, {"calls": 1, "hit": len(refs), "wanted": len(refs), "found": len(refs),
                           "timecodes": times, "timecodesExpected": times, "unsupported": 0}, sample["id"])
        if sample.get("action") == "compare":
            exact_counts(row, {"commitments": baseline["commitmentsCorrect"]}, sample["id"])
        if not (all(row.get(key) is True for key in ("passed", "correctFacts", "exact", "exactTools", "untouchedBeforeApproval"))
                and type(row.get("evidence")) is list and all(type(r) is str for r in row["evidence"])
                and sorted(row["evidence"]) == sorted(refs)
                and row.get("tools") == [item.partition(".")[0] for item in sample["script"]]
                and row.get("action") is (True if "action" in sample else None)
                and row.get("commitments") == (baseline["commitmentsCorrect"] if sample.get("action") == "compare" else None)):
            failed.append(row["id"])
    require(not failed, "Регрессия в сценариях " + ", ".join(failed))
    totals = {key: baseline[key] for key in ("passed", "exactCitations", "correctTimecodes",
                                             "commitmentsCorrect", "actionsPassed", "unsupportedFacts")}
    totals.update(expectedTimecodes=sum(row["timecodes"] for row in rows),
                  commitmentsExpected=sum(row.get("commitments", 0) for row in rows),
                  actionsTotal=sum("action" in sample for sample in samples))
    exact_totals(report, totals)
    return metrics(rows)


def check_regressions(report, baseline, samples):
    """Fail CI if the gate ever trusts a plausible but inconsistent report."""
    from copy import deepcopy
    mutations = [
        ("missing case", lambda rows: rows.pop()),
        ("duplicate case", lambda rows: rows.append(rows[0])),
        ("wrong references", lambda rows: rows[0].update(hit=0, found=0, wanted=0)),
        ("fabricated facts", lambda rows: rows[0].update(unsupported=1)),
        ("wrong tool", lambda rows: rows[0].update(exactTools=False)),
        ("substituted prompt", lambda rows: rows[0].update(question=rows[1]["question"])),
        ("invalid flag", lambda rows: rows[0].update(passed="false")),
        ("wrong timestamp", lambda rows: next(r for r in rows if r["timecodes"]).update(timecodes=0)),
        ("missing action", lambda rows: next(r for r in rows if r.get("action")).pop("action")),
        ("negative duration", lambda rows: rows[0].update(elapsedMS=-1)),
        ("missing duration", lambda rows: rows[0].pop("elapsedMS")),
        ("boolean count", lambda rows: rows[0].update(hit=True)),
        ("changed evidence", lambda rows: rows[0].update(evidence=["T-999"])),
        ("different tools", lambda rows: rows[0].update(tools=["read_meeting"])),
        ("multiple plans", lambda rows: rows[0].update(calls=2)),
        ("premature write", lambda rows: rows[-1].update(untouchedBeforeApproval=False)),
    ]
    for name, mutate in mutations:
        wrong = deepcopy(report)
        mutate(wrong["cases"])
        try:
            validate(wrong, baseline, samples, offline=True)
        except SystemExit:
            continue
        raise SystemExit(f"Проверка пропустила регрессию {name}.")

    # One incomplete or over-budget result at the end invalidates the run.
    paid = deepcopy(report)
    paid.update(provider="openrouter", model="synthetic")
    for row in paid["cases"]:
        row["usage"] = dict(costUSD=.01, inputTokens=15, outputTokens=10)
    validate(paid, baseline, samples, offline=False)
    for cost in (None, .041):
        paid["cases"][-1]["usage"]["costUSD"] = cost
        try:
            validate(paid, baseline, samples, offline=False)
        except SystemExit:
            continue
        raise SystemExit("Проверка пропустила ошибку расчёта стоимости.")
    print(f"Проверено отклонение некорректных отчётов · {len(mutations) + 2}.")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--alternate", action="store_true")
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--links", type=Path)
    args = parser.parse_args()
    if args.links:
        path = DATA / "linked-tasks-v1.json"
        require(hashlib.sha256(path.read_bytes()).hexdigest() ==
                "7f87592c48fc429b43cdccac37fafdb45f8600b5fffb9c58f93d27743ea4a3c9", "Изменён набор связанных задач.")
        links, samples = read(args.links), read(path)
        validate_links(links, samples)
        reject_corrupt_links(links, samples)
        summary = f"### Связанные задачи · {len(samples)}/{len(samples)}\n\nВсе коды и ссылки совпадают с эталоном.\n"
        print(summary)
        if os.getenv("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as out:
                out.write(summary)
    base = read(DATA / "agent-baseline-v1.json")
    path = DATA / (base["dataset"] + ".json")
    require(hashlib.sha256(path.read_bytes()).hexdigest() == base["sha256"],
            "Состав или ожидаемые ответы набора изменились. Проверьте версию и базу сравнения.")
    samples = read(path)
    if args.alternate:
        path = DATA / "project-agent-alternate-v1.json"
        require(hashlib.sha256(path.read_bytes()).hexdigest() ==
                "a458d4e352f79cd6c43ebfc46e824ae1bf784699fa8c2874c54192daf74a7126",
                "Изменился контрольный набор переформулировок.")
        questions = read(path)
        require(set(questions) == {item["id"] for item in samples}
                and len(set(questions.values())) == len(samples)
                and all(questions[item["id"]].strip() and questions[item["id"]] != item["question"] for item in samples),
                "Набор переформулировок неполный или содержит повторы.")
        samples = [{**item, "question": questions[item["id"]]} for item in samples]
        # The original timing references are only for the original prompts.
        base = {**base, "dataset": path.stem, "references": []}
    for path_report in args.reports:
        report = read(path_report)
        if args.alternate and not args.offline:
            require(report.get("provider") == "loopback", "Переформулировки проверяем только локально.")
        observed = validate(report, base, samples, args.offline)
        if args.offline:
            check_regressions(report, base, samples)
        summary = (f"### Агент · {base['dataset']} · {report['model']}\n\n"
                   f"Пройдено {report['passed']} из {len(report['cases'])}. "
                   f"Точность {report['precision']:.1%}, полнота {report['recall']:.1%}. "
                   f"Точные ссылки в {report['exactCitations']} сценариях. "
                   f"Таймкоды {report['correctTimecodes']}/{report['expectedTimecodes']}, "
                   f"поручения {report['commitmentsCorrect']}/{report['commitmentsExpected']}, "
                   f"действия {report['actionsPassed']}/{report['actionsTotal']}. "
                   f"Неподтверждённых фактов по контрольным правилам {report['unsupportedFacts']}.\n")
        print(summary)
        if args.offline and os.getenv("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as out:
                out.write(summary)
        if not args.offline:
            print(json.dumps(observed, sort_keys=True))
            for ref in base["references"]:
                diff = {key: round(val - ref[key], 6) if val is not None and ref[key] is not None else None
                        for key, val in observed.items()}
                print(f"Разница с {ref['model']} · {json.dumps(diff, sort_keys=True)}")


if __name__ == "__main__":
    main()
