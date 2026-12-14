#!/usr/bin/env bash
# In-container currency deploy for .github/workflows/deploy-currency.yml.
# Independent of world redeploys: publish/upgrade currency + MVR only.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/ci-deploy-lib.sh"

: "${TARGET_ENV:?}" "${MODE:?}" "${NET:?}" "${COMMIT:?}" "${DEPLOYER_KEY:?}"

PKG=currency
EXCHANGE_EVE_AMOUNT="${EXCHANGE_EVE_AMOUNT:-10000000}" # deployer allocation from EVE::init

# Send the deployer's EVE allocation to EXCHANGE_ADDRESS (fresh publish only).
ci_transfer_exchange_allocation() {
    if [[ -z "${EXCHANGE_ADDRESS:-}" ]]; then
        echo "::warning::EXCHANGE_ADDRESS not set; the ${EXCHANGE_EVE_AMOUNT} EVE allocation stays with the deployer."
        return 0
    fi
    echo "Transferring ${EXCHANGE_EVE_AMOUNT} EVE to exchange ${EXCHANGE_ADDRESS} ..."
    # Don't fail the run: the package is already published and its records must still be exported.
    ENV="$TARGET_ENV" RECIPIENT="$EXCHANGE_ADDRESS" AMOUNT="$EXCHANGE_EVE_AMOUNT" \
        run pnpm --filter @evefrontier/world-sdk transfer:eve ||
        echo "::error::EVE transfer to ${EXCHANGE_ADDRESS} failed; send it by hand with transfer:eve."
}

# Check the address before publishing, so a typo can't strand the allocation mid-run.
if [[ -n "${EXCHANGE_ADDRESS:-}" && ! "$EXCHANGE_ADDRESS" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
    echo "ERROR: EXCHANGE_ADDRESS '$EXCHANGE_ADDRESS' is not a Sui address" >&2
    exit 1
fi

setup
ci_bootstrap_keys

if [[ "$MODE" == "deploy" ]]; then
    ci_require_appcaps "$PKG"
    ci_clear_published "$PKG"
fi

# Export the records on any exit. An upgrade rewrites Published.toml and the
# next upgrade builds on it, so arm it first: a failed upgrade still exports
# what landed. A failed fresh deploy is rerun, so arm it only once
# deploy-currency.sh succeeds, for a later MVR failure.
if [[ "$MODE" == "upgrade" ]]; then trap 'ci_export_artifacts "$PKG"' EXIT; fi
run ./scripts/deploy-currency.sh "$TARGET_ENV" "$MODE"
trap 'ci_export_artifacts "$PKG"' EXIT

if [[ "$MODE" == "upgrade" ]]; then
    ci_mvr_git_versions "$PKG"
    exit 0
fi

ci_mvr_deploy_pkg "$PKG"
ci_transfer_exchange_allocation
