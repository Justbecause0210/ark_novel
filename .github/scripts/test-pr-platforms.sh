#!/usr/bin/env bash
set -eu

scripts=$(cd "$(dirname "$0")" && pwd)
selector="$scripts/pr-platforms.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"
git init -q
git config user.name fixture
git config user.email fixture@example.invalid
git config commit.gpgsign false
printf 'name: fixture\nversion: 1.0.0+1\n' > pubspec.yaml
git add .
git commit -qm base

expect_platforms() {
  git add .
  git commit -qm "$1"
  actual=$(bash "$selector" HEAD^ HEAD)
  docs_only=$(bash "$selector" HEAD^ HEAD --docs-only)
  if [[ "$docs_only" != "${3:-false}" ]]; then
    echo "FAIL $1 — docs-only: $docs_only" >&2
    exit 1
  fi
  if [[ "$actual" != "$2" ]]; then
    echo "FAIL $1 — expected [$2], got [$actual]" >&2
    exit 1
  fi
}

all=android,macos,windows
printf 'name: fixture\nversion: 1.0.1+2\n' > pubspec.yaml
expect_platforms version-only "$all"
printf 'flutter:\n  assets:\n    - assets/icon.png\n' >> pubspec.yaml
expect_platforms assets-manifest "$all"
printf 'changed\n' > pubspec.lock
expect_platforms dependency-lock "$all"
mkdir -p lib/next
touch lib/next/main.dart
expect_platforms app-code android
touch lib/next/session.dart
expect_platforms platform-adapter "$all"
mkdir -p lib/next/pages .github/workflows .github/scripts
touch lib/next/pages/login_webview_page.dart
expect_platforms login-webview "$all"
touch .github/workflows/check.yml
expect_platforms check-workflow "$all"
touch .github/scripts/pr-platforms.sh
expect_platforms platform-selector "$all"
# 即使合并后不再触发缓存预热，检查脚本的 PR 仍须验证三端。
touch .github/scripts/test-build.sh
expect_platforms check-script "$all"
mkdir -p android/app macos windows
touch android/app/build.gradle.kts
expect_platforms android-build android
touch macos/Podfile.lock
expect_platforms macos-pods macos
touch windows/CMakeLists.txt
expect_platforms windows-cmake windows
touch README.md
expect_platforms docs-only '' true
mkdir -p readme tool/release test
touch readme/phone.png CONTRIBUTING.md
expect_platforms screenshots '' true
touch .github/workflows/packages.yml
expect_platforms packages-workflow "$all"
touch tool/release/macos.sh
expect_platforms release-scripts "$all"
touch test/smoke_test.dart
echo text >> README.md
expect_platforms mixed-docs-tests ''
mkdir -p docs
git mv lib/next/session.dart docs/session.txt
expect_platforms moved-adapter "$all"
if bash "$scripts/require-release-commit.sh" HEAD^ HEAD > guard.log 2>&1; then
  echo "FAIL moving app code out of lib requires a release commit" >&2
  exit 1
fi
grep -q '^::error::' guard.log || { cat guard.log >&2; exit 1; }
git commit --amend -qm 'fix: move adapter'
bash "$scripts/require-release-commit.sh" HEAD^ HEAD
