# Branching, releasing and deploying

## Branching

`main` is the only long-lived branch.

1. Branch off `main`: `git switch -c feat/my-change origin/main`.
2. Open a PR into `main`. To merge it needs:
   - the three checks: **Contracts (format, lint, test)**, **SDK (format, typecheck, test)**,
     **Integration tests (localnet)**;
   - one approval from a code owner (`@evefrontier/smart-contract-services`);
   - every review thread resolved.
3. Squash-merge. `main` requires linear history, so merge commits are not allowed.

Environments are chosen by **tag** and **deploy input**, not by branch.

## Releasing an image

A release is a git tag on `main`. Pushing it runs the **Release** workflow
([`release.yml`](../.github/workflows/release.yml)): full Move CI in Docker, then the multi-arch
release image and localnet snapshot image are pushed to GHCR.

| Tag | Use | Image tags pushed |
|---|---|---|
| `dev-vX.Y.Z` | dev builds | `dev-vX.Y.Z` only |
| `vX.Y.Z` | stable releases (test, uat, ptu, live) | `X.Y.Z`, `X.Y`, `X`, `latest` |

```bash
git fetch --tags origin
git tag -l 'dev-v*' --sort=-v:refname | head -1   # latest dev tag; pick the next number
git tag dev-v1.2.0 origin/main
git push origin dev-v1.2.0
```

Wait for the **Release** run for that tag to go green before deploying.

## Publishing the SDK

The same stable tag publishes [`@evefrontier/world-sdk`](../sdk/world-sdk) to npm: tag `vX.Y.Z`
publishes version `X.Y.Z`. **Publish SDK** ([`publish-sdk.yml`](../.github/workflows/publish-sdk.yml))
checks that the tag is on `main`, waits for approval in the `npm` environment, then publishes with
npm trusted publishing (OIDC) and provenance. There is no npm token.

`dev-vX.Y.Z` tags and PRs that touch the SDK only run a dry run (`npm publish --dry-run`).

The SDK bundles `deployments/<env>/world.json` as presets (chain id and shared objects; package ids
resolve by MVR name at runtime). A tag cut before an env's first deploy ships without that env's
preset until the next release.

## Deploying

Deploys are manual: **Actions → Deploy/Upgrade World** ([`deploy.yml`](../.github/workflows/deploy.yml))
or **Deploy/Upgrade Currency** ([`deploy-currency.yml`](../.github/workflows/deploy-currency.yml)).
Run them **from `main`**.

| Input | Meaning |
|---|---|
| `image_tag` | The released image to deploy, e.g. `dev-v1.2.0`, or `1.2.0` for stable tag `v1.2.0` (stable images drop the `v`) |
| `env` | `dev`, `test`, `uat`, `ptu` or `live` (all on testnet; `live` moves to mainnet at launch, see `LIVE_NETWORK` in [`scripts/lib.sh`](../scripts/lib.sh)) |
| `mode` | `upgrade`: new version of the existing packages. `deploy`: fresh publish plus MVR `set_network` |

Each GitHub environment holds its own keys and rules:

| Environment | Approval | Can run from |
|---|---|---|
| `dev` | none | `main` |
| `test` | none | `main` |
| `uat` | `smart-contract-services` | `main` |
| `ptu` | `smart-contract-services` | `main` |
| `live` | `smart-contract-services`, not the person who started it | `main` |
| `suins` | `smart-contract-services`, not the person who started it | `main` |
| `npm` | `smart-contract-services`, not the person who started it | `v*.*.*` tags |

After the deploy, the workflow opens a **`deploy(<env>): <image_tag>`** PR into `main` with the
updated `contracts/*/Published.toml` and `deployments/<env>/world.json`. Review and merge it: those
files are the record of what is on chain, and the next upgrade and the SDK presets read them.

### Which release runs where

The repo's **Deployments** section (and its environments page) shows each environment's latest release:
the deployment's ref is the release tag, and its description sums up every package, e.g.
`world 1.1.30 (core 1.1.31) · currency 1.1.27`.

The record behind it is `packages.<pkg>.release` in `deployments/<env>/world.json`: tag, mode, commit,
time and run link. A deploy stamps it on each package whose on-chain version changed, so a single-package
upgrade, or one that stopped partway, is recorded per package. To print every environment:

```bash
scripts/release-record.sh table
```

### Typical flows

- **Dev:** merge PRs → tag `dev-vX.Y.Z` → Release → Deploy/Upgrade World (`env: dev`, `mode: upgrade`) →
  merge the records PR.
- **Stable:** tag `vX.Y.Z` → Release → Deploy/Upgrade World (`image_tag: X.Y.Z`) to `test`, then `uat` and `ptu`,
  then `live`, approving each → merge each records PR.
- **Currency:** same, with **Deploy/Upgrade Currency**. Its `mode` defaults to `deploy`; use `upgrade` for an
  existing currency package. After a `deploy`, the deployer's 10M EVE allocation is sent to the
  environment's `EXCHANGE_ADDRESS` variable (Settings → Environments → `<env>` → Variables). If it
  is unset, the EVE stays with the deployer and the run logs a warning.
- **EVE from the treasury:** **Transfer EVE From Treasury**
  ([`transfer-eve-treasury.yml`](../.github/workflows/transfer-eve-treasury.yml)) sends `amount` whole
  EVE to the environment's `EXCHANGE_ADDRESS` variable, or to `recipient` if given. It signs with the
  env's deployer key, which holds the `AdminCap`. `dry_run` is on by default: it shows the treasury
  balance and stops. Locally:
  `ENV=<env> RECIPIENT=0x… AMOUNT=<eve> pnpm --filter @evefrontier/world-sdk transfer:eve-treasury`.

### First deploy to an environment

`upgrade` needs the environment in each `contracts/*/Published.toml`; today only `dev` is recorded,
so the first v1 deploy to `test`, `uat`, `ptu` or `live` must use `mode: deploy`, `version: 1`.

`deploy` checks that `deployments/<env>/world.json` has an MVR `appCap` for every world package.
Every env has them all today. For a new package or env, register the missing ones (in local
with the `@evefrontier` mainnet key active) and merge the updated `world.json` into `main`. The
scripts show the recipient and ask before registering:

```bash
./scripts/mvr.sh bootstrap-missing <env> <recipient>
./scripts/mvr.sh bootstrap-appcap <env> <pkg> <recipient>
```

If the AppCap already exists, record it with `./scripts/mvr.sh set-appcap <env> <pkg> <appCapId>`.

## Other workflows

- **Pull Request Validation** ([`pr.yml`](../.github/workflows/pr.yml)) runs on every PR into `main`.
- **Publish SDK** ([`publish-sdk.yml`](../.github/workflows/publish-sdk.yml)) publishes the SDK to
  npm on `vX.Y.Z` tags; see [Publishing the SDK](#publishing-the-sdk).
- **Publish Integration Image** ([`publish-integration-image.yml`](../.github/workflows/publish-integration-image.yml))
  rebuilds the integration image when its Dockerfile, entrypoints, genesis files or `.nvmrc` change
  on `main`, or on demand.

## History

Until the v1 release (#316) work landed on a `dev` branch and was merged to `main` in batches.
`dev` is frozen; its last commit is tagged `dev-final`. The v0 `world::` model's final state on
`main` is tagged `v0`.
