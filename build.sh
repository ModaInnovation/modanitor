#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

export MODA_BUILD_MODE="${MODA_BUILD_MODE:-swiftpm}"
infra_ref="${MODA_INFRA_REF:-3007776386777de278ef464d6ec704589088439d}"
infra_repo="${MODA_INFRA_REPO:-https://github.com/ModaInnovation/.github.git}"
cache_key=$(printf '%s' "$infra_ref" | tr -c 'A-Za-z0-9._-' '_')
cache_dir="$PWD/.build/moda-infra-${cache_key}"

find_infra() {
    local candidate
    for candidate in "${MODA_INFRA_DIR:-}" "$PWD/_moda-infra"; do
        if [[ -n "$candidate" && -f "$candidate/scripts/macos/build.sh" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    if [[ -f "$PWD/../.github/scripts/macos/build.sh" ]] && \
        [[ "$(git -C "$PWD/../.github" rev-parse HEAD 2>/dev/null || true)" == "$infra_ref" ]]; then
        printf '%s\n' "$PWD/../.github"
        return 0
    fi
    if [[ -f "$cache_dir/scripts/macos/build.sh" ]]; then
        printf '%s\n' "$cache_dir"
        return 0
    fi
    return 1
}

if ! infra=$(find_infra); then
    mkdir -p .build
    temp=$(mktemp -d .build/moda-infra.XXXXXX)
    trap 'rm -rf "$temp"' EXIT
    git init -q "$temp"
    git -C "$temp" remote add origin "$infra_repo"
    git -C "$temp" sparse-checkout set scripts/macos
    git -C "$temp" fetch --depth 1 --filter=blob:none origin "$infra_ref"
    git -C "$temp" checkout -q FETCH_HEAD
    if [[ ! -d "$cache_dir" ]]; then
        mv "$temp" "$cache_dir"
        trap - EXIT
    fi
    infra="$cache_dir"
fi

exec bash "$infra/scripts/macos/build.sh" "$@"
