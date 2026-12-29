"""Prepare a draft and separately publish it to the original public repository."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REPO = "marcusaure1ius/golos-app"
REPO_ID = 1515321137
APP = "com.golos.golos-meet"
ZIP = "golos-app-macOS-arm64.zip"
LIMITS = {ZIP: 192 * 1024**2, ZIP + ".sig": 128 * 1024}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def version(tag):
    require(re.fullmatch(r"v(?:0|[1-9][0-9]{0,5})(?:\.(?:0|[1-9][0-9]{0,5})){2}", tag),
            "Укажите стабильный тег vA.B.C.")
    return tuple(map(int, tag[1:].split(".")))


def run(*args):
    env = {k: v for k, v in os.environ.items() if k not in ("GH_DEBUG", "GH_REPO")}
    env.update(GH_HOST="github.com", GH_PROMPT_DISABLED="1", GH_PAGER="cat")
    return subprocess.check_output(args, cwd=ROOT, env=env, text=True, timeout=120).strip()


def verify_remote(info, tag, sha, files, notes, draft, preview):
    require(info["tagName"] == tag and info["targetCommitish"] == sha and
            info["isDraft"] is draft and info["isPrerelease"] is preview, "Проверьте тег, коммит и статус релиза.")
    require(info["body"].replace("\r\n", "\n").strip() == notes, "Описание не совпало с файлом релиза.")
    assets = info["assets"]
    require(len(assets) == 2 and {a["name"] for a in assets} == LIMITS.keys(),
            "Для обновления нужны только архив и его подпись.")
    for asset in assets:
        size, digest = files[asset["name"]]
        require(asset["state"] == "uploaded" and asset["size"] == size and asset.get("digest") == digest,
                "Загрузка не завершена или контрольная сумма отличается.")


def check_repository():
    info = json.loads(run("gh", "api", f"repos/{REPO}"))
    require(info.get("id") == REPO_ID and info.get("full_name") == REPO
            and info.get("visibility") == "public" and info.get("private") is False
            and all(info.get(k) is False for k in ("fork", "archived", "disabled")),
            "Проверьте адрес и доступность исходного публичного репозитория golos-app.")


def check_ci(runs, sha):
    # GitHub returns newest first. Do not fall back to an older success during a retry.
    latest = next((r for r in runs if r.get("path") == ".github/workflows/ci.yml"
                   and r.get("event") == "push" and r.get("head_sha") == sha), None)
    require(latest and latest.get("status") == "completed" and latest.get("conclusion") == "success"
            and all((latest.get(k) or {}).get("id") == REPO_ID for k in ("repository", "head_repository")),
            "Дождитесь успешного Golos CI на этом коммите в golos-app.")


def release(tag, action):
    expected = version(tag)
    spec = json.loads((ROOT / "Release.json").read_text())
    preview = spec["preview"]
    require(type(preview) is bool and tag == "v" + spec["version"], "Проверьте канал и версию.")
    folder = ROOT / "dist/releases" / tag
    info = plistlib.loads((folder / "Голос.app/Contents/Info.plist").read_bytes())
    require(info["CFBundleVersion"] == str(spec["build"]) and info["GolosPreviewUpdates"] is preview,
            "Сборка или канал отличаются от Release.json.")
    require("v" + info["CFBundleShortVersionString"] == tag and info["CFBundleIdentifier"] == APP,
            "Тег не совпадает с приложением.")
    sha = run("git", "rev-parse", "HEAD")
    require(not run("git", "status", "--porcelain") and (folder / "commit.txt").read_text().strip() == sha,
            "Проверьте чистоту дерева и коммит подготовленной сборки.")
    receipt = ROOT / ".build/verified-release"
    require(receipt.is_file() and receipt.read_text().strip() == sha,
            "Запустите bash Scripts/check-release.sh на Mac для текущего коммита.")
    changelog = ROOT / "Docs/Releases" / (tag + ".md")
    notes = changelog.read_text().strip()
    require(0 < len(notes) <= 1200, "Сократите описание до 1200 символов.")
    files = {}
    for name, maximum in LIMITS.items():
        path = folder / name
        require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= maximum,
                "Проверьте файлы сборки и их размеры.")
        data = path.read_bytes()
        files[name] = len(data), "sha256:" + hashlib.sha256(data).hexdigest()
    run("/usr/bin/codesign", "--verify", "--strict", "--detached", str(folder / (ZIP+".sig")),
        "-R=identifier \"" + APP + ".update." + tag[1:] + "\" and anchor apple generic", str(folder / ZIP))

    # ditto decodes the macOS filename of the app just like the installer.
    with tempfile.TemporaryDirectory() as tmp:
        run("/usr/bin/ditto", "-x", "-k", str(folder / ZIP), tmp)
        app = Path(tmp) / "Голос.app"
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", str(app))
        inside = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        require(inside == info and inside.get("GolosCommit") == sha,
                "Архив не соответствует сборке или коммиту.")

    check_repository()
    commit = run("gh", "api", f"repos/{REPO}/commits/{sha}", "--jq", ".sha")
    require(commit == sha, "Отправьте коммит в golos-app.")
    runs = json.loads(run("gh", "api", f"repos/{REPO}/actions/runs?head_sha={sha}&event=push"))["workflow_runs"]
    check_ci(runs, sha)
    releases = json.loads(run("gh", "api", f"repos/{REPO}/releases?per_page=100"))
    require(all(version(r["tag_name"]) < expected for r in releases if not r["draft"]),
            "Номер релиза уже использован или устарел.")
    published = [r for r in releases if not r["draft"]]
    if published:
        previous = max(published, key=lambda r: version(r["tag_name"]))["tag_name"]
        last = json.loads(run("gh", "api", "-H", "Accept: application/vnd.github.raw+json",
                              f"repos/{REPO}/contents/Release.json?ref={previous}"))
        require(spec["build"] > last["build"], "Увеличьте номер сборки в Release.json.")
    # Never reuse an existing tag, including a previously withdrawn release.
    ref = "refs/tags/" + tag
    tags = json.loads(run("gh", "api", f"repos/{REPO}/git/matching-refs/tags/{tag}"))
    require(not any(entry["ref"] == ref for entry in tags), "Тег уже существует.")
    common = [tag, "--repo", REPO]
    if action == "draft":
        check_repository()
        run("gh", "release", "create", *common, str(folder / ZIP), str(folder / (ZIP + ".sig")),
            "--target", sha, "--draft", "--prerelease=" + str(preview).lower(), "--title", "Голос " + tag[1:] + (" · тестовая версия" if preview else ""), "--notes-file", str(changelog))

    def verify(draft):
        remote = json.loads(run("gh", "release", "view", *common, "--json",
                                "tagName,targetCommitish,isDraft,isPrerelease,body,assets"))
        verify_remote(remote, tag, sha, files, notes, draft, preview)

    verify(True)
    print("Проверены черновик, описание и обе контрольные суммы", tag, sha, flush=True)
    if action == "publish":
        check_repository()
        run("gh", "release", "edit", *common, "--draft=false", "--latest=" + str(not preview).lower())
        verify(False)
        if not preview:
            current = run("gh", "api", f"repos/{REPO}/releases/latest", "--jq", ".tag_name")
            require(current == tag, "Проверьте последний релиз в GitHub.")
        target = run("gh", "api", f"repos/{REPO}/commits/{tag}", "--jq", ".sha")
        require(target == sha, "Тег указывает на другой коммит.")
        print(f"https://github.com/{REPO}/releases/tag/{tag}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["draft", "check", "publish"])
    parser.add_argument("tag")
    args = parser.parse_args()
    try:
        release(args.tag, args.action)
    except (ValueError, OSError, subprocess.SubprocessError, KeyError) as e:
        parser.error(str(e))
