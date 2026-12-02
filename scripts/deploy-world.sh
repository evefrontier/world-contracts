#!/usr/bin/env bash
# Deploy the world Move packages (core, then the rest in dependency order) to a deployment env.
# The EVE currency is deployed from the eve-currency-contracts repo.
# Assumes the target node is already running (for localnet, start it separately).
#
# Usage: ./scripts/deploy-world.sh [localnet|dev|test|uat|live] [deploy|publish|upgrade]
source "$(dirname "$0")/lib.sh"

# Packages in dependency order. creation and variant depend on core; power on core and creation;
# inventory and generic_module on core and power; killmail on core and character.
PACKAGES=(core character metadata creation variant power inventory generic_module killmail)

setup
ENV=$(get_env "${1:-}")
MODE="${2:-publish}"
NETWORK=$(get_network "$ENV")
DEPLOY_DIR="deployments/$ENV"
ensure_deploy_dir "$ENV"
start_logging "$ENV" "deploy-world ($MODE)"

# `deploy` (workflow term for a new lineage) is a synonym for `publish`.
case "$MODE" in
    deploy|publish) MODE="publish" ;;
    upgrade) ;;
    *) echo "Usage: $0 [localnet|dev|test|uat|live] [deploy|publish|upgrade]" >&2; exit 1 ;;
esac

ensure_client_env "$ENV" "$(get_rpc "$ENV")"

# localnet test-publishes into a shared ephemeral pubfile; named envs use the
# committed Published.toml maintained by sui.
PUBFILE=""
if [[ "$ENV" == "localnet" ]]; then
    PUBFILE="$REPO_ROOT/$DEPLOY_DIR/Pub.$ENV.toml"
    rm -f "$PUBFILE" "$REPO_ROOT"/contracts/*/Pub."$ENV".toml
fi

echo "Running '$MODE' for [${PACKAGES[*]}] to $ENV (network: $NETWORK) ..."
for pkg in "${PACKAGES[@]}"; do
    if [[ "$MODE" == "upgrade" ]]; then
        upgrade "$pkg" "$ENV" "$DEPLOY_DIR/$pkg.publish.json"
    else
        publish "$pkg" "$ENV" "$PUBFILE" "$DEPLOY_DIR/$pkg.publish.json"
    fi
done

CHAIN_ID=$(sui client chain-identifier)
pnpm exec tsx ts-scripts/build-manifest.ts "$DEPLOY_DIR" "$ENV" "$CHAIN_ID" "${PACKAGES[@]}"

# Seed the AdminACL from ADMIN_ADDRESSES / SPONSOR_ADDRESSES in the env
echo "Configuring admins/sponsors for $ENV ..."
ENV="$ENV" pnpm --filter @evefrontier/world-sdk configure:admins

echo "Done ('$MODE') world to $ENV."
echo "  Manifest: $DEPLOY_DIR/world.json"
echo "  Log:      $DEPLOY_DIR/deploy.log"
