# @evefrontier/world-sdk

A thin, builder-style TypeScript SDK for the EVE Frontier `world-contracts`

## Install

```sh
npm install @evefrontier/world-sdk @mysten/sui
```

`@mysten/sui` (v3) is a peer dependency.

## Usage

```ts
import { Transaction } from "@mysten/sui/transactions";
import { createWorldClient, createCharacter, getWorldConfig } from "@evefrontier/world-sdk";

const config = getWorldConfig("live");
const client = createWorldClient({ config });

const tx = new Transaction();
createCharacter(tx, config, {
    inGameId: 42n,
    tenant: "my-tenant",
    tribeId: 1,
    owner: "0x...",
});

// sign + execute `tx` with your keypair / wallet
```

### Local / CI

On `local`, load config from a generated `world.json` manifest:

```ts
import { loadWorldConfig, deriveObjectId } from "@evefrontier/world-sdk";

const config = loadWorldConfig("deployments/localnet/world.json");
const id = deriveObjectId(config, { id: 7n, tenant: "my-tenant" });
```

## Versioning

The SDK version follows the `world-contracts` release tag: `vX.Y.Z` publishes
`X.Y.Z` (see [releasing](../../docs/releasing.md#publishing-the-sdk)). A breaking
Move ABI change is a breaking SDK release.

## License

MIT
