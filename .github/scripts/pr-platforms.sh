#!/usr/bin/env bash
set -eu

# 关闭重命名折叠，让移出平台目录的文件也参与判断。NUL 分隔支持任意文件名。
paths=$(mktemp)
trap 'rm -f "$paths"' EXIT
git diff --no-renames --name-only -z "$1...$2" > "$paths"
android=false
macos=false
windows=false
while IFS= read -r -d '' path; do
  case "$path" in
    pubspec.yaml|pubspec.lock|.github/workflows/check.yml|.github/scripts/*)
      android=true; macos=true; windows=true ;;
    lib/next/net_*|lib/next/session.dart|lib/next/web_fetch.dart|lib/next/security.dart|lib/next/fonts.dart|lib/next/export_book.dart|lib/next/reader/reader_tts.dart|lib/next/pages/login_webview_page.dart)
      android=true; macos=true; windows=true ;;
    lib/*|assets/*|android/*) android=true ;;
    macos/*) macos=true ;;
    windows/*) windows=true ;;
  esac
done < "$paths"
platforms=
if "$android"; then platforms+=android,; fi
if "$macos"; then platforms+=macos,; fi
if "$windows"; then platforms+=windows,; fi
echo "${platforms%,}"
