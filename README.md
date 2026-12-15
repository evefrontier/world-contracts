# World Contracts

Sui Move smart contracts for EVE Frontier, built on the modular **Entity / Component** architecture
([ADR 0002](docs/adr/0002-modular-architecture.md)).

| Path | What |
|---|---|
| [`contracts/`](contracts/) | Move packages (`core`, `character`, `inventory`, `power`, …, `currency`) |
| [`sdk/world-sdk/`](sdk/world-sdk/) | TypeScript SDK ([`README`](sdk/world-sdk/README.md)) |
| [`scripts/`](scripts/) | Deploy, MVR and CI helpers |
| [`docker/`](docker/) | Release, integration and localnet snapshot images ([`README`](docker/README.md)) |
| [`deployments/<env>/`](deployments/) | Deployment records per environment: `world.json`, and `release.json` for the release it runs ([which release is where](docs/releasing.md#which-release-runs-where)) |
| [`docs/`](docs/) | ADRs, [Move conventions](docs/move-conventions.md), [release process](docs/releasing.md) |

The v0 `world::` assembly model is no longer on `main`; its final state is tagged [`v0`](https://github.com/evefrontier/world-contracts/tree/v0).

## Contributing

`main` is the only long-lived branch. Branch off `main` and open your PR into `main`; PRs are
squash-merged. See [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/releasing.md](docs/releasing.md).

## Local development

Prerequisites: [Sui CLI](https://docs.sui.io/guides/developer/getting-started/sui-install) (see
`SUI_VERSION` in [`docker/Dockerfile`](docker/Dockerfile)), Node.js (version in [`.nvmrc`](.nvmrc))
and pnpm. Node 25+ no longer bundles Corepack, so install pnpm with `npm install -g pnpm`; inside
the repo it switches itself to the version pinned in `packageManager` in
[`package.json`](package.json).

```bash
pnpm install
pnpm run build          # build all Move packages
pnpm run test           # Move unit tests
pnpm run lint           # Move lint
pnpm run fmt:check      # Move formatting
pnpm run lint:ts:check  # TypeScript lint/format (biome)
```

SDK checks: `pnpm --filter @evefrontier/world-sdk typecheck` and `... test`.

### Deploy to a local node

Start a localnet and fund your active address, then deploy the world packages and the EVE currency:

```bash
sui start --with-faucet --force-regenesis
```

```bash
./scripts/deploy-world.sh localnet
```

The currency step also finalizes EVE through the SDK, which signs with `SUI_PRIVATE_KEY` (it does
not read the Sui CLI keystore). Export the active address's key first:

```bash
export SUI_PRIVATE_KEY="$(sui keytool export --key-identity "$(sui client active-address)" --json | jq -r .exportedPrivateKey)"
```

```bash
./scripts/deploy-currency.sh localnet
```

If the publish succeeded but finalizing failed, set the key and rerun only
`ENV=localnet pnpm --filter @evefrontier/world-sdk finalize:eve`.

The manifest is written to `deployments/localnet/world.json`.

### Integration tests

Integration tests run the SDK against a deterministic localnet in Docker. See
[`docker/README.md`](docker/README.md#integration-tests).

## Docker release image

The release image deploys the world packages to a network:

```bash
cp env.example .env   # set SUI_NETWORK and DEPLOYER_PRIVATE_KEY
docker build -t world-contracts:latest --target release-stage -f docker/Dockerfile .
docker run --rm \
  -v "$(pwd)/.env:/app/.env:ro" \
  -v "$(pwd)/deployments:/app/deployments" \
  world-contracts:latest
```

On failure, check `deployments/<env>/deploy.log`. Shared environments (`dev`, `test`, `uat`, `ptu`,
`live`) are deployed by the GitHub workflows, not by hand: see [docs/releasing.md](docs/releasing.md).

## Localnet snapshot image

A pre-baked localnet image (deployed contracts, indexer, object IDs for downstream tests) is
published to GHCR. See [`docker/README.md`](docker/README.md).
