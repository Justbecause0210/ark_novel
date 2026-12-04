#!/usr/bin/env bash
set -eu

if git diff --quiet --no-renames "$1...$2" -- lib android macos windows assets; then
  exit 0
else
  status=$?
  [[ "$status" == 1 ]] || exit "$status"
fi

subjects=$(git log --format=%s "$1..$2")
if ! grep -Eq '^(feat|fix)(\(.+\))?!?: ' <<<"$subjects"; then
  echo "::error::改了应用代码，至少要有一个 fix: 或 feat: 开头的提交" >&2
  exit 1
fi
