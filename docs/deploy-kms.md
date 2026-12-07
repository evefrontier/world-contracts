# Signing deploys with AWS KMS

Deploy, upgrade and MVR transactions can be signed by an AWS KMS key instead of a private key.
The key never leaves KMS. With no KMS settings, the scripts use the private keys as before.

## Keys

| Key | Signs | Where |
|---|---|---|
| Deployer, one per env (dev, test, uat, ptu, live) | publish, upgrade, every MVR step, `configure-admins`, currency | GitHub environment of that env |
| SuiNS owner (mainnet, owns `@evefrontier`) | one-time MVR name registration per package and env | GitHub environment `suins` |

## GitHub setup

Add these **variables** (not secrets; they are identifiers) to each GitHub environment:

| Environment | Variables |
|---|---|
| `dev`, `test`, `uat`, `ptu`, `live` | `AWS_DEPLOY_ROLE_ARN`, `AWS_REGION`, `SUI_DEPLOYER_KMS_KEY_ID` |
| `suins` (add required reviewers) | `AWS_DEPLOY_ROLE_ARN`, `AWS_REGION`, `SUI_SUINS_KMS_KEY_ID` |

When `AWS_DEPLOY_ROLE_ARN` is set, the workflow gets AWS access through GitHub OIDC and the KMS
key takes precedence over the `DEPLOYER_KEY` secret. Remove the secret once KMS deploys work.

Records PRs, including the one **Bootstrap AppCap** opens, are opened as the records GitHub App
(`RECORDS_APP_CLIENT_ID` variable, `RECORDS_APP_PRIVATE_KEY` secret) so their checks run. Set them
at repo level, or also on `suins`.

## Local setup

```bash
aws configure sso                # permission set: kms-signing
aws sso login --profile <profile>
export AWS_PROFILE=<profile> AWS_REGION=<region>
pnpm install
```

Print a key's Sui address:

```bash
pnpm tsx ts-scripts/kms-signer.ts address <key ARN>
```

Any script that sends a transaction signs with KMS when `SUI_KMS_KEY_ID` is set, overriding every
private key. Set it on the command line for one run; the scripts ignore it in `.env`.

## Moving an env to KMS

Do this once per env, starting with dev.

1. Get the deployer address with `kms-signer.ts address`.
2. Fund it: testnet faucet for dev, test, uat, ptu; SUI for live (a full world deploy costs ~10.5 SUI).
   Every env's deployer also needs a little **mainnet** SUI: a fresh deploy runs MVR
   `set-network` on mainnet, signed by the same key.
3. If the env is already deployed, hand the old deployer's rights to the KMS address before
   switching signers. The old key signs all of this. Otherwise an upgrade succeeds on chain but
   the run fails afterwards, before the records PR.
   - **Caps and PackageInfo objects**, on the env's own network:
     ```bash
     jq -r '.packages[].upgradeCap, .mvr[].packageInfo' deployments/<env>/world.json
     sui client transfer --to <kms address> --object-id <id>   # for each
     ```
   - **AppCaps**, on mainnet:
     ```bash
     jq -r '.mvr[].appCap' deployments/<env>/world.json
     sui client transfer --to <kms address> --object-id <id>   # for each
     ```
     A fresh deploy checks that the deployer owns every AppCap and stops before publishing if not.
   - **Admin access**: `configure-admins` must be signed by an admin, so add the KMS address:
     ```bash
     ENV=<env> SUI_PRIVATE_KEY=<old key> ADMIN_ADDRESSES=<kms address> \
       pnpm --filter @evefrontier/world-sdk configure:admins
     ```
   Also check `sui client objects <old address>` for other caps the deployer holds.
4. For a new package or env with no AppCap yet, run **Bootstrap AppCap** (below) first.

## Testing every flow

Test in this order on **dev** (testnet) first. Each step lists how to check it worked.

| # | Flow | How to run | Check |
|---|---|---|---|
| 1 | Address | `kms-signer.ts address` locally, with the GitHub role and with SSO | Same address both ways |
| 2 | Local sign | `SUI_KMS_KEY_ID=<dev ARN> ./scripts/mvr.sh git-version dev core <ver> <commit>` | Tx succeeds; sender is the KMS address |
| 3 | Upgrade | **Deploy** workflow, env `dev`, mode `upgrade` | Every package's `version` goes up by 1 in the records PR; same `originalId` and `upgradeCap` |
| 4 | Fresh deploy | **Deploy** workflow, env `dev`, mode `deploy` | New package ids, `Published.toml` written, MVR `package-info`, `set-network`, `git-version` succeed |
| 5 | Admins | Part of steps 3 and 4 (`configure-admins`) | Admin addresses in the `adminAcl` |
| 6 | Currency | **Deploy currency** workflow, env `dev` | `finalize-eve-currency` succeeds |
| 7 | Bootstrap AppCap | **Bootstrap AppCap** workflow (after merge), env `dev`, one new package | AppCap owned by the dev deployer address; records PR opened |
| 8 | Fallback | Unset `AWS_DEPLOY_ROLE_ARN` on dev and run step 3 | Signs with `DEPLOYER_KEY` as before |
| 9 | Isolation | From the `dev` environment, try the `live` or SuiNS key | AWS denies it |

Then repeat steps 3 and 4 on test and uat. Run live only after a stable release.

To check each signature, look in AWS CloudTrail for `kms:Sign` events from the GitHub role or
your SSO session.

### Testing before merge

The **Deploy** workflow runs an image, so the image must contain the KMS code:

```bash
git tag dev-vX.Y.Z <commit on this branch> && git push origin dev-vX.Y.Z
gh workflow run deploy.yml --ref <branch> -f env=dev -f mode=upgrade -f image_tag=dev-vX.Y.Z -f version=<n>
```

**Bootstrap AppCap** is a new workflow, so GitHub can only run it after it is on `main`.
Before then, test the same step locally:

```bash
SUI_KMS_KEY_ID=<suins ARN> ./scripts/mvr.sh bootstrap-appcap dev <pkg> <dev deployer address>
```

### Dry run on localnet

Localnet always signs with local keys, so KMS is not used there. To check the scripts without
spending gas, set `DRY_RUN=1`: the CI scripts print each command instead of running it.
