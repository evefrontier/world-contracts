#!/usr/bin/env bash
# In-container deploy orchestration for .github/workflows/deploy.yml.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/ci-deploy-lib.sh"

: "${TARGET_ENV:?}" "${MODE:?}" "${NET:?}" "${COMMIT:?}" "${DEPLOYER_KEY:?}"

# Packages in dependency order, matching deploy-world.sh.
PACKAGES=(core character metadata creation variant power inventory generic_module killmail)

setup
ci_bootstrap_keys

if [[ "$MODE" == "deploy" ]]; then
    ci_require_appcaps "${PACKAGES[@]}"
    ci_clear_published "${PACKAGES[@]}"
fi

# Export the records on any exit. An upgrade rewrites each Published.toml as it
# goes and the next upgrade builds on them, so arm it first: a failed upgrade or
# admin seeding still exports what landed. A failed fresh deploy is rerun, so
# arm it only once deploy-world.sh succeeds, for a later MVR failure.
if [[ "$MODE" == "upgrade" ]]; then trap 'ci_export_artifacts "${PACKAGES[@]}"' EXIT; fi
run ./scripts/deploy-world.sh "$TARGET_ENV" "$MODE"
trap 'ci_export_artifacts "${PACKAGES[@]}"' EXIT

if [[ "$MODE" == "upgrade" ]]; then
    ci_mvr_git_versions "${PACKAGES[@]}"
    exit 0
fi

for pkg in "${PACKAGES[@]}"; do
    ci_mvr_deploy_pkg "$pkg"
done
