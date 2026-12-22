import { writeFileSync } from 'node:fs'
import { bcs } from '@mysten/sui/bcs'
import { Transaction, type TransactionArgument } from '@mysten/sui/transactions'
import { describe, expect, it } from 'vitest'
import type { WorldClient } from '../client.js'
import type { WorldConfig } from '../config/types.js'
import { satisfyAccess } from '../packages/access.js'
import {
  completeRequest,
  deriveObjectId,
  enableAdminAction,
  interact,
  verifyAdmin,
  verifySponsor,
} from '../packages/core.js'
import {
  bridgeInRequirement,
  bridgeOutRequirement,
  chainItemToGame,
  createStorageUnit,
  gameItemToChain,
} from '../packages/inventory.js'
import {
  assertOnline,
  depositFuel,
  installFuelBay,
  installGenerator,
  POWER_SCALE,
} from '../packages/power.js'
import {
  deriveVariantId,
  MASS_UNIT,
  registerVariant,
  variantKey,
} from '../packages/variant.js'
import { bringInventoryOnline, INVENTORY_FUEL } from './bring-online.js'
import {
  expectSuccess,
  fuelVariant,
  loadLocalnetWorld,
  mintAccessCap,
  requirePackage,
  signer,
} from './helpers.js'

// Gas bench, not a regression test: compares N single bridge cycles in one PTB
// against one batched bridge on a grid shaped like a busy testnet storage unit
// (96 modules, 14 fuel bays, 3 generators), as in testnet tx B4vUf9oQ.
const MODULE_ID = 0x51n
const TENANT = 'gasbench-t1'
const QUANTITIES = [9n, 9n, 9n, 49n, 7n, 9n, 110n, 232n]
/** Item `i`'s quantity: the testnet tx's quantities, repeated. */
const qty = (i: number) => QUANTITIES[i % QUANTITIES.length]
/** Batch sizes to measure, e.g. `BENCH_SIZES=50,100,128`. */
const SIZES = (process.env.BENCH_SIZES ?? '1,2,3,4,5,6,7,8')
  .split(',')
  .map(Number)
const MAX_SIZE = Math.max(...SIZES)
const EXTRA_MODULES = 95
const EXTRA_BAYS = 13
const EXTRA_GENERATORS = 2
/** Setup txs run near the estimate's edge (the grid settles over more time on
 * execution), so give them room. */
const SETUP_BUDGET = 10_000_000_000n

interface Gas {
  computation: number
  storage: number
  rebate: number
}

async function simulateGas(client: WorldClient, tx: Transaction): Promise<Gas> {
  tx.setSender(signer)
  const res = await client.simulateTransaction({
    transaction: tx,
    include: { effects: true },
  })
  const t = res.Transaction ?? res.FailedTransaction
  if (res.FailedTransaction)
    throw new Error(`simulation failed: ${t?.status.error?.message ?? ''}`)
  const g = t.effects.gasUsed
  return {
    computation: Number(g.computationCost),
    storage: Number(g.storageCost),
    rebate: Number(g.storageRebate),
  }
}

/** N single `game_item_to_chain_inventory` cycles, the shape of tx B4vUf9oQ. */
function singlesIn(
  config: WorldConfig,
  entityId: string,
  capId: string,
  variants: string[],
): Transaction {
  const tx = new Transaction()
  const e = tx.object(entityId)
  const cap = tx.object(capId)
  variants.forEach((variant, i) => {
    const req = interact(tx, config, e, 'bridge_in')
    gameItemToChain(tx, config, e, req, cap, {
      variant,
      quantity: qty(i),
    })
    completeRequest(tx, config, e, req)
  })
  return tx
}

/** One `game_item_to_chain_inventory_batch` of the same items. */
function batchIn(
  config: WorldConfig,
  entityId: string,
  capId: string,
  variants: string[],
): Transaction {
  const inventory = requirePackage(config, 'inventory')
  const tx = new Transaction()
  const e = tx.object(entityId)
  const cap = tx.object(capId)
  const batch = tx.moveCall({
    target: `${inventory}::inventory::new_bridge_in_batch`,
  })
  variants.forEach((variant, i) => {
    tx.moveCall({
      target: `${inventory}::inventory::add_bridge_in`,
      arguments: [batch, tx.object(variant), tx.pure.u64(qty(i))],
    })
  })
  const req = interact(tx, config, e, 'bridge_in')
  tx.moveCall({
    target: `${inventory}::inventory::game_item_to_chain_inventory_batch`,
    arguments: [e, req, batch],
  })
  finishBridge(tx, config, e, req, cap)
  return tx
}

function singlesOut(
  config: WorldConfig,
  entityId: string,
  capId: string,
  typeIds: bigint[],
): Transaction {
  const tx = new Transaction()
  const e = tx.object(entityId)
  const cap = tx.object(capId)
  typeIds.forEach((typeId, i) => {
    const req = interact(tx, config, e, 'bridge_out')
    chainItemToGame(tx, config, e, req, cap, {
      key: { tenant: TENANT, typeId, variantId: 0n },
      quantity: qty(i),
    })
    completeRequest(tx, config, e, req)
  })
  return tx
}

function batchOut(
  config: WorldConfig,
  entityId: string,
  capId: string,
  typeIds: bigint[],
): Transaction {
  const inventory = requirePackage(config, 'inventory')
  const tx = new Transaction()
  const e = tx.object(entityId)
  const cap = tx.object(capId)
  const keys = typeIds.map((typeId) =>
    variantKey(tx, config, { tenant: TENANT, typeId, variantId: 0n }),
  )
  const keyVec = tx.makeMoveVec({
    type: `${requirePackage(config, 'variant')}::variant::VariantKey`,
    elements: keys,
  })
  const req = interact(tx, config, e, 'bridge_out')
  tx.moveCall({
    target: `${inventory}::inventory::chain_item_to_game_inventory_batch`,
    arguments: [
      e,
      req,
      keyVec,
      tx.pure.vector(
        'u64',
        typeIds.map((_, i) => qty(i)),
      ),
    ],
  })
  finishBridge(tx, config, e, req, cap)
  return tx
}

function finishBridge(
  tx: Transaction,
  config: WorldConfig,
  e: TransactionArgument,
  req: TransactionArgument,
  cap: TransactionArgument,
): void {
  verifySponsor(tx, config, req)
  assertOnline(tx, config, e, req)
  satisfyAccess(tx, config, e, req, cap)
  completeRequest(tx, config, e, req)
}

/** Units variants for `typeIds` in `TENANT`, registering the missing ones 32 per tx. */
async function itemVariants(
  client: WorldClient,
  config: WorldConfig,
  typeIds: bigint[],
): Promise<string[]> {
  const keys = typeIds.map((typeId) => ({
    tenant: TENANT,
    typeId,
    variantId: 0n,
  }))
  const ids = keys.map((key) => deriveVariantId(config, key))
  const exists = await Promise.all(
    ids.map((objectId) =>
      client
        .getObject({ objectId })
        .then(() => true)
        .catch(() => false),
    ),
  )
  const missing = keys.filter((_, i) => !exists[i])
  for (let start = 0; start < missing.length; start += 32) {
    const tx = new Transaction()
    for (const key of missing.slice(start, start + 32)) {
      registerVariant(tx, config, {
        key,
        kind: 'units',
        unitVolume: 1_000n,
        values: [],
      })
    }
    await expectSuccess(client, tx)
  }
  return ids
}

/** Grow the grid to the testnet unit's shape. The owner cap fuels the bays. */
async function scaleGrid(
  client: WorldClient,
  config: WorldConfig,
  entityId: string,
  capId: string,
): Promise<void> {
  // `install_batch` settles and regrants once per call; one `install` per
  // module would regrant a growing grid each time.
  const inventory = requirePackage(config, 'inventory')
  for (let start = 0; start < EXTRA_MODULES; start += 48) {
    const ids = Array.from(
      { length: Math.min(48, EXTRA_MODULES - start) },
      (_, i) => 0x1000n + BigInt(start + i),
    )
    const each = <T>(value: T) => ids.map(() => value)
    const tx = new Transaction()
    const e = tx.object(entityId)
    const request = tx.moveCall({
      target: `${inventory}::inventory::install_batch`,
      arguments: [
        e,
        tx.pure.vector('u64', ids),
        tx.pure.vector('u64', each(1n)),
        tx.pure(
          bcs.vector(bcs.option(bcs.string())).serialize(each(null)).toBytes(),
        ),
        tx.pure.vector('u64', each(1_000n)),
        tx.pure.vector('u64', each(0n)),
        tx.pure.vector('bool', each(true)),
        tx.pure.vector('u64', each(0n)),
        tx.pure.vector('u64', each(0n)),
        tx.pure.vector('bool', each(true)),
        tx.object.clock(),
      ],
    })
    verifyAdmin(tx, config, request)
    completeRequest(tx, config, e, request)
    tx.setGasBudget(SETUP_BUDGET)
    await expectSuccess(client, tx)
  }

  const tx = new Transaction()
  const e = tx.object(entityId)
  for (let i = 0; i < EXTRA_GENERATORS; i++) {
    installGenerator(tx, config, e, {
      componentId: 0x2000n + BigInt(i),
      maxOutputMw: 10n * POWER_SCALE,
      fuelType: INVENTORY_FUEL.fuelType,
      impulseLimit: 100n * POWER_SCALE,
      volatilityLimit: 1n,
      online: true,
    })
  }
  for (let i = 0; i < EXTRA_BAYS; i++) {
    installFuelBay(tx, config, e, {
      componentId: 0x3000n + BigInt(i),
      capacity: 1_000n * POWER_SCALE,
      online: true,
    })
  }
  tx.setGasBudget(SETUP_BUDGET)
  await expectSuccess(client, tx)

  const fuel = await fuelVariant(client, config, {
    tenant: TENANT,
    ...INVENTORY_FUEL,
  })
  const fuelTx = new Transaction()
  const fe = fuelTx.object(entityId)
  const cap = fuelTx.object(capId)
  for (let i = 0; i < EXTRA_BAYS; i++) {
    const req = interact(fuelTx, config, fe, 'deposit_fuel')
    depositFuel(fuelTx, config, fe, req, cap, {
      fuelBayId: 0x3000n + BigInt(i),
      variant: fuel,
      amount: 100n * MASS_UNIT,
    })
    completeRequest(fuelTx, config, fe, req)
  }
  fuelTx.setGasBudget(SETUP_BUDGET)
  await expectSuccess(client, fuelTx)
}

describe('bridge batch gas (localnet bench)', () => {
  const { config, client } = loadLocalnetWorld()

  it('compares single bridge cycles with one batch', async () => {
    // A new entity per run, so the bench can be rerun on one chain.
    const key = {
      id: 4800n + BigInt(Date.now() % 1_000_000_000),
      tenant: TENANT,
    }
    const entityId = deriveObjectId(config, key)

    const createTx = new Transaction()
    createStorageUnit(createTx, config, {
      inGameId: key.id,
      tenant: key.tenant,
      componentId: MODULE_ID,
      typeId: 1n,
      name: 'SU-BENCH',
      capacity: 1_000_000_000_000n,
    })
    await expectSuccess(client, createTx)
    const capId = await mintAccessCap(client, config, {
      entity: entityId,
      owner: signer,
      transferable: true,
    })
    const enableTx = new Transaction()
    const entity = enableTx.object(entityId)
    enableAdminAction(enableTx, config, entity, 'bridge_in', [
      bridgeInRequirement(enableTx, config, MODULE_ID, {}),
    ])
    enableAdminAction(enableTx, config, entity, 'bridge_out', [
      bridgeOutRequirement(enableTx, config, MODULE_ID, {}),
    ])
    await expectSuccess(client, enableTx)
    await bringInventoryOnline(
      client,
      config,
      entityId,
      TENANT,
      capId,
      MODULE_ID,
    )
    await scaleGrid(client, config, entityId, capId)

    // `held` stacks exist before measuring; `fresh` ones are created by it.
    const typesFrom = (base: bigint) =>
      Array.from({ length: MAX_SIZE }, (_, i) => base + BigInt(i))
    const heldTypes = typesFrom(98_000n)
    const freshTypes = typesFrom(99_000n)
    const held = await itemVariants(client, config, heldTypes)
    const fresh = await itemVariants(client, config, freshTypes)

    // Seed the held stacks with a real batch, which also proves it executes.
    const seedTx = batchIn(config, entityId, capId, held)
    seedTx.setGasBudget(SETUP_BUDGET)
    await expectSuccess(client, seedTx)

    const rows: Record<string, unknown>[] = []
    // Singles may run out of gas at large N, which is what the bench shows.
    // A batch must always simulate, or its row means nothing.
    const failedBatches: string[] = []
    const row = async (label: string, tx: Transaction, isBatch = false) => {
      try {
        const g = await simulateGas(client, tx)
        rows.push({
          label,
          computation: g.computation,
          storage: g.storage,
          rebate: g.rebate,
          total: g.computation + g.storage - g.rebate,
        })
      } catch (error) {
        rows.push({ label, error: String(error).slice(0, 200) })
        if (isBatch) failedBatches.push(label)
      }
    }
    for (const n of SIZES) {
      const ids = (list: string[]) => list.slice(0, n)
      const types = (list: bigint[]) => list.slice(0, n)
      await row(
        `in held singles x${n}`,
        singlesIn(config, entityId, capId, ids(held)),
      )
      await row(
        `in held batch x${n}`,
        batchIn(config, entityId, capId, ids(held)),
        true,
      )
      await row(
        `in fresh singles x${n}`,
        singlesIn(config, entityId, capId, ids(fresh)),
      )
      await row(
        `in fresh batch x${n}`,
        batchIn(config, entityId, capId, ids(fresh)),
        true,
      )
      await row(
        `out singles x${n}`,
        singlesOut(config, entityId, capId, types(heldTypes)),
      )
      await row(
        `out batch x${n}`,
        batchOut(config, entityId, capId, types(heldTypes)),
        true,
      )
    }
    console.table(rows)
    if (process.env.BENCH_OUT)
      writeFileSync(process.env.BENCH_OUT, JSON.stringify(rows))
    expect(failedBatches).toEqual([])

    // The bridge-out batch also executes for real.
    const outTx = batchOut(config, entityId, capId, heldTypes)
    outTx.setGasBudget(SETUP_BUDGET)
    await expectSuccess(client, outTx)
  }, 900_000)
})
