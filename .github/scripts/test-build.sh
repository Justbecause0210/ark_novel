#!/usr/bin/env bash
set -euo pipefail

build="$(cd "$(dirname "$0")/../.." && pwd)/tool/build.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"
mkdir -p test/next .dart_tool
touch pubspec.yaml pubspec.lock test/a_test.dart 'test/next/b c_test.dart' test/helper.dart

# 记录每个参数的边界，不启动 Flutter 或访问网络。
export FLUTTER_BIN="$fixture/flutter stub"
cat > "$FLUTTER_BIN" <<'EOF'
#!/usr/bin/env bash
printf '<%s>' "$@" >> calls
printf '\n' >> calls
if [[ "$1" == "${FAIL_ON:-}" ]]; then exit 42; fi
if [[ "$1" == pub ]]; then echo '{}' > .dart_tool/package_config.json; fi
EOF
chmod +x "$FLUTTER_BIN"

expect_status() {
  local expected=$1 actual=0
  shift
  : > calls
  bash "$build" "$@" 2> error.log || actual=$?
  if [[ "$actual" != "$expected" ]]; then
    cat error.log >&2
    echo "FAIL $* — expected exit $expected, got $actual" >&2
    exit 1
  fi
}

expect_status 0 test test/a_test.dart 'test/next/b c_test.dart'
diff -u - calls <<'EOF'
<pub><get><--enforce-lockfile>
<test><--no-pub><--fail-fast><--reporter=failures-only><test/a_test.dart><test/next/b c_test.dart>
EOF

FAIL_ON=test expect_status 42 test test/a_test.dart
diff -u - calls <<'EOF'
<test><--no-pub><--fail-fast><--reporter=failures-only><test/a_test.dart>
EOF

for manifest in pubspec.yaml pubspec.lock pubspec_overrides.yaml; do
  touch -t 200001010000 pubspec.yaml pubspec.lock pubspec_overrides.yaml
  touch -t 200101010000 .dart_tool/package_config.json
  touch -t 200201010000 "$manifest"
  FAIL_ON=pub expect_status 42 test test/a_test.dart
  diff -u - calls <<'EOF'
<pub><get><--enforce-lockfile>
EOF
done

touch outside_test.dart
for invalid in '' test/helper.dart test/missing_test.dart test/../outside_test.dart --help; do
  expect_status 2 test test/a_test.dart "$invalid"
  [[ ! -s calls ]]
done
expect_status 2 test
[[ ! -s calls ]]
expect_status 2 check test/a_test.dart
[[ ! -s calls ]]

expect_status 0 check
diff -u - calls <<'EOF'
<analyze>
<test><--no-pub>
EOF
FAIL_ON=analyze expect_status 42 check
diff -u - calls <<'EOF'
<analyze>
EOF
