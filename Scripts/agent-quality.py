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
    rows = report.get("cases", [])
    require([row["id"] for row in rows] == [item["id"] for item in samples], "Пропущен или подменён сценарий.")
    failed = []
    for row, sample in zip(rows, samples):
        refs = sample["evidence"]
        times = sum("@" in ref and ":" in ref for ref in refs)
        if not (row["passed"] and row["correctFacts"] and row["exact"] and row["exactTools"]
                and row["unsupported"] == 0 and row["hit"] == row["found"] == row["wanted"] == len(refs)
                and row["timecodes"] == row["timecodesExpected"] == times
                and row.get("action") is (True if "action" in sample else None)
                and row.get("commitments") == (baseline["commitmentsCorrect"] if sample.get("action") == "compare" else None)):
            failed.append(row["id"])
    require(not failed, "Регрессия в сценариях " + ", ".join(failed))
    for key in ("passed", "precision", "recall", "exactCitations", "correctTimecodes",
                "commitmentsCorrect", "actionsPassed", "unsupportedFacts"):
        require(report.get(key) == baseline[key], f"Отклонение по {key}.")
    for numerator, total in (("correctTimecodes", "expectedTimecodes"), ("commitmentsCorrect", "commitmentsExpected"),
                             ("actionsPassed", "actionsTotal")):
        require(report[total] == report[numerator], f"Пропущена часть измерений {total}.")
    return metrics(rows)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("reports", type=Path, nargs="+")
    args = parser.parse_args()
    base = read(DATA / "agent-baseline-v1.json")
    path = DATA / (base["dataset"] + ".json")
    require(hashlib.sha256(path.read_bytes()).hexdigest() == base["sha256"],
            "Состав или ожидаемые ответы набора изменились. Проверьте версию и базу сравнения.")
    for path_report in args.reports:
        report = read(path_report)
        observed = validate(report, base, read(path), args.offline)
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
