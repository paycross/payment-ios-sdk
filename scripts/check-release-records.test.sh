#!/usr/bin/env bash
set -u
set -o pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
check="$repo/scripts/check-release-records.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cl="$work/CHANGELOG.md"
sw="$work/PayCrossAPI.swift"
fails=0
out=""
err=""
code=0

fail() {
  echo "FAIL: $1: $2" >&2
  fails=$((fails + 1))
}

base() {
  cat <<'EOF'
# Changelog

## [Unreleased]

## [0.9.0] - 2026-12-15

### Added

- x

## [0.8.1] - 2026-11-12

## [0.8.0] - 2026-09-10

[Unreleased]: https://github.com/paycross/payment-ios-sdk/compare/v0.9.0...HEAD
[0.9.0]: https://github.com/paycross/payment-ios-sdk/releases/tag/v0.9.0
[0.8.1]: https://github.com/paycross/payment-ios-sdk/releases/tag/v0.8.1
[0.8.0]: https://github.com/paycross/payment-ios-sdk/compare/v0.7.3...v0.8.0
EOF
}

api() {
  printf '%s\n' 'public enum PayCrossAPI {' "    public static let version = \"$1\"" '}' > "$sw"
}

to_crlf() {
  awk '{printf "%s\r\n", $0}' "$1" > "$1.crlf" && mv "$1.crlf" "$1"
}

run_check() {
  # WHY: bash 3.2 rejects an empty "$@" under set -u
  out="$(bash "$check" ${1+"$@"} 2>"$work/err")"
  code=$?
  err="$(cat "$work/err")"
}

expect() {
  if [ "$code" -ne "$2" ]; then
    fail "$1" "exit $code, want $2"
  fi
  if [ "$2" -eq 0 ]; then
    if [ -n "$err" ]; then fail "$1" "stderr is not empty: $err"; fi
  elif [ -n "$out" ]; then
    fail "$1" "stdout is not empty: $out"
  fi
  if [ -n "$3" ] && [[ $out != *"$3"* ]]; then fail "$1" "stdout lacks: $3"; fi
  if [ -n "$4" ] && [[ $err != *"$4"* ]]; then fail "$1" "stderr lacks: $4"; fi
}

no_link_findings() {
  local name="$1" removed="$2" kept="$3" v
  expect "$name" 1 "" ""
  for v in $removed; do
    if [[ $err != *"heading [$v] has no link line"* ]]; then fail "$name" "no link line named for $v"; fi
  done
  for v in $kept; do
    if [[ $err == *"heading [$v] has no link line"* ]]; then fail "$name" "link line named for kept $v"; fi
  done
}

run_check
repo_n="$(grep -c -E '^## \[[0-9]+\.[0-9]+\.[0-9]+\]' "$repo/CHANGELOG.md")"
repo_v="$(grep -E '^## \[[0-9]+\.[0-9]+\.[0-9]+\]' "$repo/CHANGELOG.md" | head -n 1 | sed -E 's/^## \[([^]]+)\].*/\1/')"
swift_v="$(sed -n -E 's/^[[:space:]]*public static let version = "([^"]+)"[[:space:]]*$/\1/p' "$repo/Sources/PayCross/PayCrossAPI.swift")"
expect "row 1 repository records" 0 "ok: $repo_n version headings, newest $repo_v" ""
if [ "$repo_v" != "$swift_v" ]; then fail "row 1 repository records" "PayCrossAPI.version differs from the newest CHANGELOG heading"; fi

base > "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 1 clean LF fixture" 0 "ok: 3 version headings, newest 0.9.0" ""

base > "$cl"
to_crlf "$cl"
api 0.9.0
to_crlf "$sw"
run_check "$cl" "$sw"
expect "row 1 clean CRLF fixture" 0 "ok: 3 version headings, newest 0.9.0" ""

for v in 0.8.1 0.9.1; do
  base > "$cl"
  api "$v"
  run_check "$cl" "$sw"
  expect "row 2 constant $v" 1 "" "::error::$cl: newest heading [0.9.0] differs from PayCrossAPI.version $v"
  if [[ $err == *"has no link line"* ]]; then fail "row 2 constant $v" "stderr has a no-link finding"; fi
done

base | grep -vF '[0.9.0]: ' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
no_link_findings "row 3 link of 0.9.0 removed" "0.9.0" "0.8.1 0.8.0"

base | grep -vF '[0.8.0]: ' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
no_link_findings "row 3 link of 0.8.0 removed" "0.8.0" "0.9.0 0.8.1"

base | grep -vF -e '[0.9.0]: ' -e '[0.8.1]: ' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
no_link_findings "row 3 links of 0.9.0 and 0.8.1 removed" "0.9.0 0.8.1" "0.8.0"

base | sed 's|^\[0\.8\.1\]: .*|[0.8.1]: https://github.com/paycross/payment-ios-sdk/releases/tag/v0.8.0|' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 4 0.8.1 link at another tag" 1 "" "link [0.8.1] must end at v0.8.1: https://github.com/paycross/payment-ios-sdk/releases/tag/v0.8.0"

base | sed 's|^\[0\.9\.0\]: .*|[0.9.0]: https://github.com/paycross/payment-ios-sdk/compare/v0.8.1...v0.9.1|' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 4 0.9.0 link at v0.9.1" 1 "" "link [0.9.0] must end at v0.9.0: https://github.com/paycross/payment-ios-sdk/compare/v0.8.1...v0.9.1"

base | sed 's|^\[0\.9\.0\]: .*|[0.9.0]: http://github.com/paycross/payment-ios-sdk/releases/tag/v0.9.0|' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 4 0.9.0 link over http" 1 "" "link [0.9.0] must end at v0.9.0: http://github.com/paycross/payment-ios-sdk/releases/tag/v0.9.0"

base > "$cl"
printf '%s\n' '[0.9.0]: https://github.com/paycross/payment-ios-sdk/releases/tag/v0.0.1' >> "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 4 first link line wins" 0 "ok: 3 version headings, newest 0.9.0" ""

base | sed 's|^\[Unreleased\]: .*|[Unreleased]: https://github.com/paycross/payment-ios-sdk/compare/v0.8.1...HEAD|' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 5 Unreleased compares 0.8.1" 1 "" "[Unreleased] must be <url>/compare/v0.9.0...HEAD, found: https://github.com/paycross/payment-ios-sdk/compare/v0.8.1...HEAD"

base | sed 's|^\[Unreleased\]: .*|[Unreleased]: https://github.com/paycross/payment-ios-sdk/compare/v0.9.0...main|' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 5 Unreleased compares main" 1 "" "[Unreleased] must be <url>/compare/v0.9.0...HEAD, found: https://github.com/paycross/payment-ios-sdk/compare/v0.9.0...main"

base | grep -vF '[Unreleased]: ' > "$cl"
api 0.9.0
run_check "$cl" "$sw"
expect "row 5 Unreleased link removed" 1 "" "no [Unreleased] link line"

base > "$cl"
api 0.9.0
run_check "$cl" "$sw" extra
expect "row 6 three arguments" 2 "" "usage: check-release-records.sh [CHANGELOG.md [PayCrossAPI.swift]]"

run_check "$work/missing.md" "$sw"
expect "row 6 missing CHANGELOG" 2 "" "not found: $work/missing.md"

run_check "$cl" "$work/missing.swift"
expect "row 6 missing Swift file" 2 "" "not found: $work/missing.swift"

{ base; printf '%s\n' '## [0.9] - 2026-12-15'; } > "$cl"
run_check "$cl" "$sw"
expect "row 6 heading neither Unreleased nor a version" 2 "" "heading [0.9] is neither Unreleased nor MAJOR.MINOR.PATCH"

printf '%s\n' '# Changelog' > "$cl"
run_check "$cl" "$sw"
expect "row 6 no version heading" 2 "" "no version heading found"

base > "$cl"
printf '%s\n' 'public enum PayCrossAPI {' '}' > "$sw"
run_check "$cl" "$sw"
expect "row 6 no version constant" 2 "" "expected exactly one public static let version in $sw, found 0"

printf '%s\n' 'public enum PayCrossAPI {' '    public static let version = "0.9.0"' '    public static let version = "0.9.0"' '}' > "$sw"
run_check "$cl" "$sw"
expect "row 6 two version constants" 2 "" "expected exactly one public static let version in $sw, found 2"

if [ "$fails" -gt 0 ]; then
  echo "$fails check(s) failed" >&2
  exit 1
fi
echo ok
