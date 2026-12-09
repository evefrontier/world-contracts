#!/usr/bin/env bash
# Shared deploy helpers.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

setup() {
    cd "$REPO_ROOT"
    if [ -z "${WORLD_IGNORE_DOTENV:-}" ] && [ -f .env ]; then
        # SUI_KMS_KEY_ID overrides every signer, so it must be set per command, not in .env.
        local kms_set=${SUI_KMS_KEY_ID+1} kms=${SUI_KMS_KEY_ID:-}
        set -a
        source .env
        set +a
        if [[ -n "$kms_set" ]]; then SUI_KMS_KEY_ID=$kms; else unset SUI_KMS_KEY_ID; fi
    fi
}

get_env() {
    local env="${1:-${DEPLOY_ENV:-${SUI_NETWORK:-localnet}}}"
    [[ "$env" == "local" ]] && env="localnet"
    case "$env" in
        localnet|dev|test|uat|ptu|live) echo "$env" ;;
        *) echo "get_env: unknown env '$env' (want localnet|dev|test|uat|ptu|live)" >&2; exit 1 ;;
    esac
}

get_network() {
    case "$1" in
        localnet)         echo "localnet" ;;
        dev|test|uat|ptu) echo "testnet" ;;
        live)             echo "mainnet" ;;
        *) echo "get_network: unknown env '$1'" >&2; exit 1 ;;
    esac
}

get_rpc() {
    case "$1" in
        localnet)         echo "http://127.0.0.1:9000" ;;
        dev|test|uat|ptu) echo "https://fullnode.testnet.sui.io:443" ;;
        live)             echo "https://fullnode.mainnet.sui.io:443" ;;
        *) echo "get_rpc: unknown env '$1'" >&2; exit 1 ;;
    esac
}

# Publish owns creating the env dir. No-op if it already exists.
ensure_deploy_dir() {
    local dir="deployments/$1"
    [[ -d "$dir" ]] || mkdir -p "$dir"
}

# MVR / bootstrap never create the env; they only patch world.json.
require_world_json() {
    local world="deployments/$1/world.json"
    [[ -f "$world" ]] || {
        echo "ERROR: $world missing — publish the env first" >&2
        exit 1
    }
}

# Create an empty Sui client config if none exists, so keytool/client can write.
# Needed when running without the image entrypoint (which does its own init).
sui_init_config() {
    local env=$1 rpc=$2 cfg="$HOME/.sui/sui_config"
    [[ -f "$cfg/client.yaml" ]] && return 0
    mkdir -p "$cfg"
    cat > "$cfg/client.yaml" <<EOF
---
keystore:
  File: $cfg/sui.keystore
envs:
  - alias: $env
    rpc: "$rpc"
    ws: ~
    basic_auth: ~
active_env: $env
active_address: ~
EOF
    echo "[]" > "$cfg/sui.keystore"
}

# Import a private key into the keystore (idempotent), print its address.
import_key() {
    local key=$1 out rc
    [[ -z "$key" ]] && return 0
    set +e
    out=$(sui keytool import "$key" "${KEY_SCHEME:-ed25519}" 2>&1)
    rc=$?
    set -e
    if [[ $rc -ne 0 ]] && ! grep -qi "already exists" <<<"$out"; then
        echo "import_key: $out" >&2
        return 1
    fi
    grep -oE '0x[a-fA-F0-9]{64}' <<<"$out" | head -1
}

# publish builds for the active client env and writes [published.<active-env>],
# so the client env name must equal the Move env name (dev/test/uat/ptu).
ensure_client_env() {
    local env=$1 rpc=$2
    sui client switch --env "$env" >/dev/null 2>&1 \
        || sui client new-env --alias "$env" --rpc "$rpc" >/dev/null
    sui client switch --env "$env" >/dev/null
}

# Hex chain id of the active client env (e.g. 4c78adac). Newer CLIs print
# "Base58: …" and "Hex: …" lines; older ones print the hex alone.
chain_id() {
    local out id
    out=$(sui client chain-identifier) || return 1
    id=$(awk '/^Hex:/ { print $2; exit }' <<<"$out")
    [[ -n "$id" ]] || id=$(tr -d '[:space:]' <<<"$out")
    [[ "$id" =~ ^[0-9a-f]{8}$ ]] || {
        echo "ERROR: unexpected chain id from 'sui client chain-identifier': $out" >&2
        return 1
    }
    echo "$id"
}

# Start logging to deployments/$env/deploy.log. Call after get_env and mkdir.
start_logging() {
    local env=$1
    local name=$2
    LOG="deployments/$env/deploy.log"
    {
        echo ""
        echo "=== $(date -Iseconds 2>/dev/null || date) $name $env ==="
    } >> "$LOG"
    exec 1> >(tee -a "$LOG") 2>&1
}

kms_signer() {
    "$REPO_ROOT/node_modules/.bin/tsx" "$REPO_ROOT/ts-scripts/kms-signer.ts" "$@"
}

# Run a tx-building `sui client <cmd...>` and print its --json result.
# With SUI_KMS_KEY_ID set, the CLI only builds the tx; AWS KMS signs it.
sui_tx() {
    if [[ -z "${SUI_KMS_KEY_ID:-}" ]]; then
        sui client "$@" --json
        return
    fi
    local sender tx sig res
    sender=$(kms_signer address "$SUI_KMS_KEY_ID") || return 1
    [[ "$1" == "ptb" ]] && sender="@$sender"
    # The CLI won't build a tx without a managed address, even for an external --sender.
    sui client active-address 2>/dev/null | grep -q '^0x' || sui client new-address ed25519 >/dev/null
    tx=$(sui client "$@" --sender "$sender" --serialize-unsigned-transaction) \
        || { echo "$tx" >&2; return 1; }
    sig=$(kms_signer sign "$SUI_KMS_KEY_ID" "$tx") || return 1
    res=$(sui client execute-signed-tx --tx-bytes "$tx" --signatures "$sig" --json) \
        || { echo "$res" >&2; return 1; }
    # execute-signed-tx exits 0 when the tx aborts on chain; the CLI-signed path does not.
    [[ "$(jq -r '.effects.status.status // empty' <<<"$res")" == "success" ]] || {
        echo "ERROR: tx failed on chain: $(jq -c '{digest, status: .effects.status}' <<<"$res")" >&2
        return 1
    }
    echo "$res"
}

# The CLI only writes Published.toml when it signs itself; record it for KMS txs.
record_published() {
    local pkg=$1 env=$2 out_file=$3
    if [[ -n "${SUI_KMS_KEY_ID:-}" ]]; then
        "$REPO_ROOT/node_modules/.bin/tsx" "$REPO_ROOT/ts-scripts/record-published.ts" \
            "contracts/$pkg" "$env" "$(chain_id)" "$out_file"
    fi
}

# Run a tx command from contracts/$pkg, capture output, fail on non-JSON.
# Args: pkg env action out_file cmd...
_run_pkg_cmd() {
    local pkg=$1 env=$2 action=$3 out_file=$4
    shift 4
    local tmp tmp_err
    tmp=$(mktemp)
    tmp_err=$(mktemp)

    (cd "contracts/$pkg" && "$@") > "$tmp" 2> "$tmp_err" || true

    {
        echo ""
        echo "--- $action $pkg output ---"
        cat "$tmp"
        if [[ -s "$tmp_err" ]]; then
            echo "--- $action $pkg stderr ---"
            cat "$tmp_err"
        fi
    } >> "${LOG:-deployments/$env/deploy.log}"

    # On dependency/build errors sui prints a plain message to stdout, not JSON.
    if [[ "$(head -c1 "$tmp")" != "{" ]]; then
        echo "ERROR: $action '$pkg' failed:" >&2
        cat "$tmp" "$tmp_err" >&2
        rm -f -- "$tmp" "$tmp_err"
        exit 1
    fi

    cp "$tmp" "$out_file"
    rm -f -- "$tmp" "$tmp_err"
    echo "$action $pkg -> $out_file"
}

# localnet test-publishes into the shared ephemeral $pubfile; named envs publish
# against the active client env, maintaining the committed Published.toml.
publish() {
    local pkg=$1 env=$2 pubfile=$3 out_file=$4
    if [[ "$env" == "localnet" ]]; then
        _run_pkg_cmd "$pkg" "$env" "Publish" "$out_file" \
            sui client test-publish --build-env testnet --pubfile-path "$pubfile" --json
    else
        _run_pkg_cmd "$pkg" "$env" "Publish" "$out_file" sui_tx publish
        record_published "$pkg" "$env" "$out_file"
    fi
}

# Upgrade reuses the UpgradeCap recorded in the committed Published.toml.
upgrade() {
    local pkg=$1 env=$2 out_file=$3
    if [[ "$env" == "localnet" ]]; then
        echo "ERROR: upgrade is not supported for localnet (ephemeral test-publish)." >&2
        exit 1
    fi
    _run_pkg_cmd "$pkg" "$env" "Upgrade" "$out_file" sui_tx upgrade
    record_published "$pkg" "$env" "$out_file"
}
