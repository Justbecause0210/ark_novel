#!/usr/bin/env bash
set -eu

scripts=$(cd "$(dirname "$0")" && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"
git init -q
git config user.name fixture
git config user.email fixture@example.invalid
git config commit.gpgsign false

printf 'name: fixture\nversion: 1.9.2+50\n' > pubspec.yaml
printf '{\n  ".": "1.9.2"\n}\n' > .release-please-manifest.json
printf '# Changelog\n\n## [1.9.2](old) (2026-11-29)\n\n* Old entry\n' > CHANGELOG.md
git add .
git commit -qm base
base=$(git rev-parse HEAD)
printf 'name: fixture\nversion: 1.10.0+51\n' > pubspec.yaml
printf '{\n  ".": "1.10.0"\n}\n' > .release-please-manifest.json
{
  head -n 2 CHANGELOG.md
  echo '## [1.10.0](https://github.com/chenshi221/ark_novel/compare/ark_novel-v1.9.2...ark_novel-v1.10.0) (2026-12-01)'
  printf '\n\n### Bug Fixes\n\n* New entry\n\n'
  tail -n +3 CHANGELOG.md
} > updated
mv updated CHANGELOG.md
git add .
git commit -qm release
release=$(git rev-parse HEAD)
check() { python3 "$scripts/release-metadata.py" "$base" HEAD; }
expect() {
  git add .
  git diff --cached --quiet || git commit -qm fixture
  actual=$(check)
  [[ "$actual" = "$1" ]] || { echo "Expected $1, got $actual" >&2; exit 1; }
  git reset --hard -q "$release"
}
reject() {
  git commit -qam fixture
  if check > validation.log 2>&1; then echo "Invalid metadata accepted" >&2; exit 1; fi
  grep -q '^::error::' validation.log || { cat validation.log >&2; exit 1; }
  rm validation.log
  git reset --hard -q "$release"
}
expect true
echo 'dependencies: {}' >> pubspec.yaml
expect false
touch README.md
expect false
printf 'name: fixture\nversion: 1.10.0+52\n' > pubspec.yaml
reject
printf 'name: fixture\nversion: 1.10.0+abc\n' > pubspec.yaml
reject
printf '{"." : "1.10.1"}\n' > .release-please-manifest.json
reject
echo 'changed older release notes' >> CHANGELOG.md
reject
sed 's/## \[1.10.0\]/## [1.10.1]/' CHANGELOG.md > updated
mv updated CHANGELOG.md
reject
