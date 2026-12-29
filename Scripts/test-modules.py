#!/usr/bin/env python3
"""Run every SwiftPM test in a private, disposable macOS home.

Sandbox even the original code in negative controls. Do not let a regression
in the default library initializer access the developer's profile.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    with tempfile.TemporaryDirectory(prefix="golos-test-home-") as directory:
        home = Path(directory).resolve()
        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), GOLOS_TEST_HOME=str(home))
        # Fail closed if Foundation ignores the override on this SDK.
        check = subprocess.run(
            ["swift", "-e", "import Foundation; print(URL.applicationSupportDirectory.path)"],
            env=env, capture_output=True, text=True, check=True, timeout=90,
        )
        support = home / "Library/Application Support"
        if Path(check.stdout.strip()).resolve() != support:
            print("Foundation не использует временную домашнюю папку. Проверка остановлена.", file=sys.stderr)
            return 74
        marker = support / "Golos Workspace/Workspace.json"
        marker.parent.mkdir(parents=True)
        marker.write_bytes(b"synthetic profile guard")
        original = marker.stat()
        result = subprocess.run(["swift", "test", *sys.argv[1:]], env=env)
        if (not marker.is_file() or marker.is_symlink() or marker.read_bytes() != b"synthetic profile guard"
                or marker.stat().st_ino != original.st_ino or marker.stat().st_mtime_ns != original.st_mtime_ns
                or list(marker.parent.iterdir()) != [marker]):
            print("Тесты изменили стандартную папку профиля внутри изолированного запуска.", file=sys.stderr)
            return 74
        print(f"GOLOS_TEST_HOME_GUARD_OK exit={result.returncode}", flush=True)
        return result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
