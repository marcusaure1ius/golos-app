#!/usr/bin/env python3
"""Verify the synthetic panel and prove missing/incorrect captures are rejected."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def check(executable, root, rejection=None):
    result = subprocess.run([str(executable), "--memory", str(root)],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=120)
    if rejection is None:
        if result.returncode or result.stdout.strip() != "UI_MEMORY checked=50 themes=2 editorRestored=true":
            raise SystemExit("Не прошла проверка панели памяти.\n" + result.stdout)
        print(result.stdout.strip(), flush=True)
    elif result.returncode != 1 or "UI_REVIEW error — " + rejection not in result.stdout:
        raise SystemExit("Не обнаружена подмена снимка «" + rejection + "».\n" + result.stdout)


def main(executable, root):
    check(executable, root)
    with tempfile.TemporaryDirectory(prefix="golos-render-check-") as tmp:
        copy = Path(tmp)
        for path in [*root.glob("*.png"), *root.glob("*manifest.json")]:
            shutil.copyfile(path, copy / path.name)
        for src, dst, reason in [
            ("owner-denied-light.png", "owner-denied-dark.png", "Темы совпали"),
            ("manual-unchanged-dark.png", "manual-return-dark.png", "Возврат изменил видимый черновик"),
            ("partial-consent-light.png", "working-light.png", "При отправке остался запрос согласия"),
            ("network-error-dark.png", "working-dark.png", "Во время отправки нужна одна видимая активная отмена")
        ]:
            manifest = copy / ("queue-render-manifest.json" if dst.startswith("working-") else "render-manifest.json")
            saved = manifest.read_text()
            # A valid manifest alone is not proof that the right screen rendered.
            data = (copy / src).read_bytes()
            (copy / dst).write_bytes(data)
            records = json.loads(saved)
            next(r for r in records if r["file"] == dst)["sha256"] = hashlib.sha256(data).hexdigest()
            manifest.write_text(json.dumps(records))
            check(executable, copy, reason)
            shutil.copyfile(root / dst, copy / dst)
            manifest.write_text(saved)
        manifest = copy / "render-manifest.json"
        manifest.write_text(json.dumps(json.loads(manifest.read_text())[1:]))
        check(executable, copy, "Неполный список снимков")
    print("Проверены пять ошибочных комплектов снимков памяти.")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
