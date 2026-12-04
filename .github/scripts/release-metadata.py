"""Print true for a verified metadata-only release or false to request full CI."""
import re
import subprocess
import sys
from datetime import date

FILES = ("pubspec.yaml", ".release-please-manifest.json", "CHANGELOG.md")
NUMBER = rb"(?:0|[1-9][0-9]*)"
SEMVER = rb"\.".join([NUMBER] * 3)
VERSION = re.compile(rb"^version: (" + SEMVER + rb")\+(" + NUMBER + rb")$", re.MULTILINE)


def git(*args):
    return subprocess.check_output(["git", *args])


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verified_release(base, head):
    if git("merge-base", base, head).strip() != git("rev-parse", base).strip():
        return False
    paths = git("diff", "--name-only", "--no-renames", "-z", base, head).split(b"\0")[:-1]
    if set(paths) != {path.encode() for path in FILES}:
        return False
    for revision in (base, head):
        entries = git("ls-tree", revision, "--", *FILES).splitlines()
        if not all(entry.startswith(b"100644 blob ") for entry in entries):
            return False
        if len(entries) != len(FILES):
            return False

    def contents(path):
        return tuple(git("show", f"{rev}:{path}") for rev in (base, head))

    old_pubspec, new_pubspec = contents("pubspec.yaml")
    version_line = re.compile(rb"^version:.*$", re.MULTILINE)
    if version_line.sub(b"version:", old_pubspec) != version_line.sub(b"version:", new_pubspec):
        return False
    versions = [VERSION.findall(data) for data in (old_pubspec, new_pubspec)]
    require(all(len(matches) == 1 for matches in versions), "pubspec.yaml 必须恰有一个标准版本号")
    (old, old_build), (new, new_build) = [matches[0] for matches in versions]
    require(tuple(map(int, new.split(b"."))) > tuple(map(int, old.split(b"."))), "版本号必须递增")
    require(int(new_build) == int(old_build) + 1, "构建号必须加一")

    for manifest, version in zip(contents(".release-please-manifest.json"), (old, new)):
        require(re.fullmatch(rb'\s*\{\s*"\."\s*:\s*"' + re.escape(version) + rb'"\s*\}\s*', manifest),
                "发版清单版本与 pubspec.yaml 不一致")

    old_log, new_log = contents("CHANGELOG.md")
    prefix = b"# Changelog\n\n"
    require(old_log.startswith(prefix) and new_log.startswith(prefix), "更新日志缺少标题")
    history = old_log[len(prefix):]
    require(history.startswith(b"## [" + old + b"](") and new_log.endswith(history), "更新日志必须保留原有版本记录")
    section = new_log[len(prefix):-len(history)]
    tag = rb"https://github\.com/chenshi221/ark_novel/compare/ark_novel-v"
    link = tag + re.escape(old) + rb"\.\.\.ark_novel-v" + re.escape(new)
    heading = rb"## \[" + re.escape(new) + rb"\]\(" + link + rb"\) \((\d{4}-\d{2}-\d{2})\)\n"
    match = re.match(heading, section)
    require(match, "更新日志标题或比较链接的版本不正确")
    date.fromisoformat(match[1].decode())
    body = section[match.end():]
    require(re.search(rb"^\* \S", body, re.M) and not re.search(rb"^## ", body, re.M),
            "更新日志必须新增一个含条目的版本")
    return True


if __name__ == "__main__":
    try:
        print("true" if verified_release(*sys.argv[1:]) else "false")
    except ValueError as error:
        sys.exit(f"::error::{error}")
