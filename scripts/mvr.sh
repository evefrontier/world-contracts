#!/usr/bin/env bash
# MVR (Move Registry) operations, per package per env.
#
#   mvr.sh package-info      <env> <pkg>
#   mvr.sh set-network       <env> <pkg>
#   mvr.sh git-version       <env> <pkg> <ver> <commit>
#   mvr.sh set-appcap        <env> <pkg> <appCapId>
#   mvr.sh bootstrap-appcap  <env> <pkg> <recipient>
#   mvr.sh bootstrap-missing <env> <recipient>
#
# bootstrap-* are one-time, manual steps per new (pkg, env) pair, run locally
# with the @evefrontier SuiNS-owning mainnet key active, never in CI. Each mints
# a permanent SuiNS subname and sends its AppCap to <recipient>, which must be
# the app key's address (MVR_APPCAP_HOLDER in mvr-lib.sh). Both ask first.
#
# Object ids are read from / written to the committed deployments/<env>/world.json.
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/mvr-lib.sh"

GIT_REPO="https://github.com/evefrontier/world-contracts"

usage() {
    echo "Usage: $0 <package-info|set-network|git-version|set-appcap|bootstrap-appcap> <env> <pkg> [args]" >&2
    echo "       $0 bootstrap-missing <env> <recipient>" >&2
    exit 1
}

# Read packages.<pkg>.<field> from the env's world.json (written by build-manifest.ts
# during deploy-world.sh, before any mvr.sh call). Fields: publishedAt, upgradeCap, ...
pkg_field() {
    jq -r --arg p "$2" --arg f "$3" '.packages[$p][$f] // empty' "deployments/$1/world.json"
}

# Read/write mvr.<pkg>.<field> in the env's world.json (read-modify-write, preserves the rest).
mvr_get() {
    jq -r --arg p "$2" --arg f "$3" '.mvr[$p][$f] // empty' "deployments/$1/world.json"
}

mvr_set() {
    local world="deployments/$1/world.json" pkg=$2 field=$3 value=$4
    local tmp
    tmp=$(mktemp)
    jq --arg p "$pkg" --arg f "$field" --arg v "$value" \
        '.mvr[$p] = (.mvr[$p] // {}) + {($f): $v}' "$world" > "$tmp" && mv "$tmp" "$world"
}

# Run a sui client ptb, capture --json, fail on non-JSON; writes to $out.
run_ptb() {
    local label=$1 out=$2
    shift 2
    local tmp
    tmp=$(mktemp)
    sui client ptb "$@" --json > "$tmp" 2>&1 || true
    if [[ "$(head -c1 "$tmp")" != "{" && "$(head -c1 "$tmp")" != "[" ]]; then
        echo "ERROR: $label failed:" >&2
        cat "$tmp" >&2
        rm -f -- "$tmp"
        exit 1
    fi
    mv "$tmp" "$out"
    echo "$label -> $out"
}

# Create the PackageInfo on the target network (owned by deployer); record its id.
cmd_package_info() {
    local env=$1 pkg=$2
    local meta name cap out
    meta=$(mvr_metadata_pkg "$env")
    name=$(mvr_name "$pkg" "$env")
    cap=$(pkg_field "$env" "$pkg" upgradeCap)
    out="deployments/$env/$pkg.package-info.json"

    ensure_client_env "$env" "$(get_rpc "$env")"
    run_ptb "PackageInfo $pkg" "$out" \
        --move-call "$meta::package_info::new" "@$cap" --assign pi \
        --move-call "$meta::display::default" "\"$pkg-$env\"" --assign display \
        --move-call "$meta::package_info::set_display" pi display \
        --move-call "$meta::package_info::set_metadata" pi "\"default\"" "\"$name\"" \
        --move-call sui::tx_context::sender --assign sender \
        --move-call "$meta::package_info::transfer" pi sender

    local pi_id
    pi_id=$(jq -r '.objectChanges[] | select(.type=="created" and (.objectType|endswith("::package_info::PackageInfo"))) | .objectId' "$out" | head -1)
    [[ -z "$pi_id" ]] && { echo "ERROR: no PackageInfo created in $out" >&2; exit 1; }

    mvr_set "$env" "$pkg" name "$name"
    mvr_set "$env" "$pkg" packageInfo "$pi_id"
    echo "PackageInfo $pkg ($name) = $pi_id"
}

# Repoint the mainnet name's testnet entry at the env's PackageInfo + address.
# AppCap key, MAINNET. Deploy mode only (new lineage).
cmd_set_network() {
    local env=$1 pkg=$2
    local pi_id pkg_addr app_cap
    pi_id=$(mvr_get "$env" "$pkg" packageInfo)
    pkg_addr=$(pkg_field "$env" "$pkg" publishedAt)
    app_cap=$(mvr_get "$env" "$pkg" appCap)
    [[ -z "$pi_id"   ]] && { echo "ERROR: no packageInfo for $pkg/$env — run package-info first" >&2; exit 1; }
    [[ -z "$app_cap" ]] && { echo "ERROR: no appCap for $pkg/$env — run set-appcap (manual bootstrap)" >&2; exit 1; }
    # set_network maps a non-mainnet chain; a mainnet package is set with a different call.
    [[ "$(get_network "$env")" == "testnet" ]] || {
        echo "ERROR: set-network for $env on $(get_network "$env") is not supported yet (testnet only)" >&2
        exit 1
    }

    ensure_client_env mainnet "$MAINNET_RPC"

    sui client ptb \
        --move-call "$MVR_CORE_MAINNET::move_registry::unset_network" \
            "@$MVR_REGISTRY" "@$app_cap" "\"$MVR_TESTNET_CHAIN_ID\"" \
        || echo "unset_network: no existing mapping for $pkg (first deploy)"
    sui client ptb \
        --move-call 0x1::option::some "<0x2::object::ID>" "@$pi_id" --assign pinfo \
        --move-call 0x1::option::some "<address>" "@$pkg_addr" --assign pid \
        --move-call 0x1::option::none "<0x2::object::ID>" --assign null \
        --move-call "$MVR_CORE_MAINNET::app_info::new" pinfo pid null --assign appinfo \
        --move-call "$MVR_CORE_MAINNET::move_registry::set_network" \
            "@$MVR_REGISTRY" "@$app_cap" "\"$MVR_TESTNET_CHAIN_ID\"" appinfo
    echo "set_network $pkg -> packageInfo $pi_id @ $MVR_TESTNET_CHAIN_ID"
}

# Record source metadata for a version on the target network. Optional, repeatable.
cmd_git_version() {
    local env=$1 pkg=$2 version=$3 commit=$4
    local meta pi_id
    [[ -z "$version" || -z "$commit" ]] && usage
    meta=$(mvr_metadata_pkg "$env")
    pi_id=$(mvr_get "$env" "$pkg" packageInfo)
    [[ -z "$pi_id" ]] && { echo "ERROR: no packageInfo for $pkg/$env — run package-info first" >&2; exit 1; }

    ensure_client_env "$env" "$(get_rpc "$env")"
    sui client ptb \
        --move-call "$meta::git::new" "\"$GIT_REPO\"" "\"contracts/$pkg\"" "\"$commit\"" --assign git \
        --move-call "$meta::package_info::set_git_versioning" "@$pi_id" "$version" git
    echo "set_git_versioning $pkg v$version @ $commit"
}

# Every package with an MVR name: the world packages plus currency.
MVR_PACKAGES=(core character metadata creation variant power inventory generic_module killmail currency)

# AppCap recipient: must be given, and must be the app key's address.
recipient_addr() {
    [[ "${1:-}" == "$MVR_APPCAP_HOLDER" ]] || {
        echo "ERROR: recipient must be the app key's address $MVR_APPCAP_HOLDER (got '${1:-}')" >&2
        exit 1
    }
    echo "$1"
}

# Ask before a mainnet registration; YES=1 skips the prompt.
confirm() {
    local reply
    [[ "${YES:-}" == "1" ]] && return 0
    read -r -p "Proceed? [y/N] " reply
    [[ "$reply" =~ ^[yY]$ ]] || { echo "Aborted."; exit 1; }
}

# One-time bootstrap: register world-<pkg>-<env> on MAINNET and send its AppCap to the recipient.
cmd_bootstrap_appcap() {
    local env=$1 pkg=$2
    local name label out app_cap recipient
    [[ "$env" == "localnet" ]] && {
        echo "ERROR: bootstrap-appcap is mainnet-only — not for localnet" >&2
        exit 1
    }
    recipient=$(recipient_addr "${3:-}")
    app_cap=$(mvr_get "$env" "$pkg" appCap)
    [[ -n "$app_cap" ]] && {
        echo "ERROR: $pkg/$env already has appCap $app_cap" >&2
        exit 1
    }
    name=$(mvr_name "$pkg" "$env")
    # register() takes the app label only; the @evefrontier parent is MVR_SUINS_PARENT.
    label="${name#*/}"
    out="deployments/$env/$pkg.appcap.json"

    ensure_client_env mainnet "$MAINNET_RPC"
    run_ptb "register $name" "$out" \
        --move-call "$MVR_CORE_MAINNET::move_registry::register" \
            "@$MVR_REGISTRY" "@$MVR_SUINS_PARENT" "\"$label\"" "@0x6" --assign appcap \
        --transfer-objects "[appcap]" "@$recipient"

    app_cap=$(jq -r '.objectChanges[] | select(.type=="created" and (.objectType|contains("AppCap"))) | .objectId' "$out" | head -1)
    [[ -z "$app_cap" ]] && { echo "ERROR: no AppCap created in $out" >&2; exit 1; }

    mvr_set "$env" "$pkg" appCap "$app_cap"
    echo "bootstrap-appcap $pkg/$env: registered '$name', appCap = $app_cap -> $recipient"
}

# Bootstrap every package of <env> that has no appCap yet. Lists them and asks
# first (YES=1 skips the prompt). Each AppCap is saved to world.json as it lands,
# so a failed run can simply be re-run.
cmd_bootstrap_missing() {
    local env=$1 recipient pkg missing=()
    recipient=$(recipient_addr "${2:-}")
    for pkg in "${MVR_PACKAGES[@]}"; do
        [[ -z "$(mvr_get "$env" "$pkg" appCap)" ]] && missing+=("$pkg")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        echo "$env: every package has an appCap"
        return 0
    fi
    echo "$env: will register on MAINNET and send each AppCap to $recipient:"
    for pkg in "${missing[@]}"; do echo "  $(mvr_name "$pkg" "$env")"; done
    confirm
    for pkg in "${missing[@]}"; do
        cmd_bootstrap_appcap "$env" "$pkg" "$recipient"
    done
}

setup
if [[ "${1:-}" == "bootstrap-missing" ]]; then
    [[ $# -lt 3 ]] && usage
    ENV=$(get_env "$2")
    require_world_json "$ENV"
    cmd_bootstrap_missing "$ENV" "$3"
    exit 0
fi
[[ $# -lt 3 ]] && usage
SUB=$1
ENV=$(get_env "$2")
PKG=$3
shift 3
require_world_json "$ENV"

case "$SUB" in
    package-info) cmd_package_info "$ENV" "$PKG" ;;
    set-network)  cmd_set_network  "$ENV" "$PKG" ;;
    git-version)  cmd_git_version  "$ENV" "$PKG" "${1:-}" "${2:-}" ;;
    set-appcap)      [[ -z "${1:-}" ]] && usage; mvr_set "$ENV" "$PKG" appCap "$1"; echo "appCap $PKG/$ENV = $1" ;;
    bootstrap-appcap)
        recipient_addr "${1:-}" >/dev/null
        echo "$ENV: will register $(mvr_name "$PKG" "$ENV") on MAINNET and send its AppCap to $1"
        confirm
        cmd_bootstrap_appcap "$ENV" "$PKG" "$1" ;;
    *) usage ;;
esac
