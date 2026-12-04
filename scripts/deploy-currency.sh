#!/usr/bin/env bash
# No-op shim. The EVE currency moved to
# https://github.com/evefrontier/eve-currency-contracts and is no longer deployed here.
#
# Kept only because the integration image pinned in .github/workflows/pr.yml has an
# older docker/entrypoint-integration.sh baked in that still calls this script.
# Delete this file once pr.yml pins an integration image built from a main that
# includes the currency removal.
echo "deploy-currency.sh: EVE currency lives in eve-currency-contracts; nothing to deploy here."
