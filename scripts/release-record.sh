#!/usr/bin/env bash
# Which release each package runs, kept as packages.<pkg>.release in
# deployments/<env>/world.json.
#
#   release-record.sh record <env> <before.json> <tag> <mode> <commit> [url]
#       Stamp the release on every package whose version or publishedAt differs
#       from <before.json> (the env's world.json before the run). Prints them.
#   release-record.sh summary <env>
#       One line, e.g. "world 1.1.30 · currency 1.1.27".
#   release-record.sh table
#       Markdown table of every environment.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENVS=(dev test uat ptu live)

world_json() { echo "$REPO_ROOT/deployments/$1/world.json"; }

record() {
    local env="$1" before="$2" tag="$3" mode="$4" commit="$5" url="${6:-}"
    local file tmp
    file="$(world_json "$env")"
    tmp="$(mktemp)"
    jq --slurpfile b "$before" --arg tag "$tag" --arg mode "$mode" --arg commit "$commit" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg url "$url" '
        ($b[0].packages // {}) as $old
        | .packages |= with_entries(
            if ($old[.key].publishedAt != .value.publishedAt) or ($old[.key].version != .value.version)
            then .value.release = {tag: $tag, mode: $mode, commit: $commit, deployedAt: $at,
                                   url: (if $url == "" then null else $url end)}
            else . end)' "$file" > "$tmp"
    mv "$tmp" "$file"
    jq -rn --slurpfile b "$before" --slurpfile a "$file" '
        ($b[0].packages // {}) as $old | $a[0].packages | to_entries[]
        | select(($old[.key].publishedAt != .value.publishedAt) or ($old[.key].version != .value.version)) | .key'
}

summary() {
    local file
    file="$(world_json "$1")"
    [[ -f "$file" ]] || { echo "—"; return; }
    jq -r '
        def part($label; $pkgs):
            # The most common tag, then the packages that differ from it.
            ($pkgs | map(.value.release.tag // "unknown")) as $tags
            | ($tags | group_by(.) | max_by(length) | .[0]) as $main
            | ($pkgs | map(select((.value.release.tag // "unknown") != $main)
                           | "\(.key) \(.value.release.tag // "unknown")")) as $odd
            | if ($pkgs | length) == 0 then empty
              elif ($odd | length) == 0 then "\($label) \($main)"
              else "\($label) \($main) (\($odd | join(", ")))"
              end;
        (.packages | to_entries) as $all
        | [part("world"; $all | map(select(.key != "currency"))),
           part("currency"; $all | map(select(.key == "currency")))]
        | join(" · ")' "$file"
}

table() {
    echo "| Env | Releases | Core package |"
    echo "| --- | --- | --- |"
    local env file
    for env in "${ENVS[@]}"; do
        file="$(world_json "$env")"
        [[ -f "$file" ]] || continue
        echo "| $env | $(summary "$env") | \`$(jq -r '.packages.core.publishedAt // "—"' "$file")\` |"
    done
}

case "${1:-}" in
    record) shift; [[ $# -ge 5 ]] || { echo "usage: $0 record <env> <before.json> <tag> <mode> <commit> [url]" >&2; exit 1; }; record "$@" ;;
    summary) shift; summary "$1" ;;
    table) table ;;
    *) echo "usage: $0 record|summary|table ..." >&2; exit 1 ;;
esac
