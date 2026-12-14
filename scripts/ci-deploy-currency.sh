#!/usr/bin/env bash
# In-container currency deploy for .github/workflows/deploy-currency.yml.
# Independent of world redeploys: publish/upgrade currency + MVR only.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/ci-deploy-lib.sh"

: "${TARGET_ENV:?}" "${MODE:?}" "${NET:?}" "${COMMIT:?}" "${DEPLOYER_KEY:?}"

PKG=currency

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
