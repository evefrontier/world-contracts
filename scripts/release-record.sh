#!/usr/bin/env bash
# Which release each environment runs.
#
#   release-record.sh record <env> <world|currency> <tag> <mode> <commit> [url]
#       Write that component's entry in deployments/<env>/release.json.
#   release-record.sh table
#       Print a Markdown table of every environment's releases.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENVS=(dev test uat ptu live)

record() {
    local env="$1" component="$2" tag="$3" mode="$4" commit="$5" url="${6:-}"
    case "$component" in world|currency) ;; *) echo "record: unknown component '$component'" >&2; exit 1 ;; esac
    local file="$REPO_ROOT/deployments/$env/release.json"
    mkdir -p "$(dirname "$file")"
    [[ -f "$file" ]] || echo '{}' > "$file"
    local tmp
    tmp="$(mktemp)"
    jq --arg c "$component" --arg tag "$tag" --arg mode "$mode" --arg commit "$commit" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg url "$url" \
        '.[$c] = {tag: $tag, mode: $mode, commit: $commit, deployedAt: $at, url: (if $url == "" then null else $url end)}' \
        "$file" > "$tmp"
    mv "$tmp" "$file"
}

table() {
    echo "| Env | World | Currency | Core package | World deployed |"
    echo "| --- | --- | --- | --- | --- |"
    local env file world
    for env in "${ENVS[@]}"; do
        file="$REPO_ROOT/deployments/$env/release.json"
        world="$REPO_ROOT/deployments/$env/world.json"
        [[ -f "$file" ]] || file=/dev/null
        [[ -f "$world" ]] || world=/dev/null
        jq -rn --arg env "$env" --slurpfile r "$file" --slurpfile w "$world" '
            ($r[0] // {}) as $r | ($w[0] // {}) as $w
            | def rel($c): if $r[$c] then (if $r[$c].url then "[\($r[$c].tag)](\($r[$c].url))" else $r[$c].tag end) else "—" end;
            "| \($env) | \(rel("world")) | \(rel("currency")) | `\($w.packages.core.publishedAt // "—")` | \(($r.world.deployedAt // "—") | .[0:10]) |"'
    done
}

case "${1:-}" in
    record) shift; [[ $# -ge 5 ]] || { echo "usage: $0 record <env> <world|currency> <tag> <mode> <commit> [url]" >&2; exit 1; }; record "$@" ;;
    table) table ;;
    *) echo "usage: $0 record|table ..." >&2; exit 1 ;;
esac
