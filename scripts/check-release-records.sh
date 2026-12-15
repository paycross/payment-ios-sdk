#!/usr/bin/env bash
set -u
set -o pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)

if [ "$#" -gt 2 ]; then
    echo "usage: check-release-records.sh [CHANGELOG.md [PayCrossAPI.swift]]" >&2
    exit 2
fi

changelog=${1:-$repo/CHANGELOG.md}
swift=${2:-$repo/Sources/PayCross/PayCrossAPI.swift}

if [ ! -f "$changelog" ]; then
    echo "not found: $changelog" >&2
    exit 2
fi
if [ ! -f "$swift" ]; then
    echo "not found: $swift" >&2
    exit 2
fi

heading_re='^## \[([^]]+)\]'
link_re='^\[([^]]+)\]: (.+)$'
semver_re='^[0-9]+\.[0-9]+\.[0-9]+$'
const_re='^[[:space:]]*public static let version = "([^"]+)"[[:space:]]*$'

versions=()
link_names=()
link_targets=()

target_of() {
    local i
    for ((i = 0; i < ${#link_names[@]}; i++)); do
        if [ "${link_names[$i]}" = "$1" ]; then
            target=${link_targets[$i]}
            return 0
        fi
    done
    return 1
}

while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    if [[ $line =~ $heading_re ]]; then
        name=${BASH_REMATCH[1]}
        if [ "$name" != "Unreleased" ]; then
            if [[ ! $name =~ $semver_re ]]; then
                echo "heading [$name] is neither Unreleased nor MAJOR.MINOR.PATCH" >&2
                exit 2
            fi
            versions+=("$name")
        fi
    elif [[ $line =~ $link_re ]]; then
        link_names+=("${BASH_REMATCH[1]}")
        link_targets+=("${BASH_REMATCH[2]}")
    fi
done < "$changelog"

if [ "${#versions[@]}" -eq 0 ]; then
    echo "no version heading found" >&2
    exit 2
fi

count=0
version=
while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    if [[ $line =~ $const_re ]]; then
        count=$((count + 1))
        version=${BASH_REMATCH[1]}
    fi
done < "$swift"

if [ "$count" -ne 1 ]; then
    echo "expected exactly one public static let version in $swift, found $count" >&2
    exit 2
fi

newest=${versions[0]}
findings=()

if [ "$newest" != "$version" ]; then
    findings+=("::error::$changelog: newest heading [$newest] differs from PayCrossAPI.version $version")
fi

for ((i = 0; i < ${#versions[@]}; i++)); do
    h=${versions[$i]}
    if ! target_of "$h"; then
        findings+=("::error::$changelog: heading [$h] has no link line")
        continue
    fi
    if [[ $target == https://*/v$h || $target == https://*...v$h ]]; then
        continue
    fi
    findings+=("::error::$changelog: link [$h] must end at v$h: $target")
done

if target_of "Unreleased"; then
    if [[ $target != https://*/compare/v$newest...HEAD ]]; then
        findings+=("::error::$changelog: [Unreleased] must be <url>/compare/v$newest...HEAD, found: $target")
    fi
else
    findings+=("::error::$changelog: no [Unreleased] link line")
fi

if [ "${#findings[@]}" -gt 0 ]; then
    printf '%s\n' "${findings[@]}" >&2
    exit 1
fi

printf 'ok: %s version headings, newest %s\n' "${#versions[@]}" "$newest"
