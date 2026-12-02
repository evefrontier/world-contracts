import { Transaction } from '@mysten/sui/transactions'
import { describe, expect, it } from 'vitest'
import {
  addSponsors,
  completeRequest,
  deriveObjectId,
  enableAdminAction,
  interact,
  ownerRequirement,
  verifyOwner,
} from '../packages/core.js'
import {
  bridgeInRequirement,
  createStorageUnit,
  deposit,
  depositRequirement,
  gameItemToChain,
  withdraw,
  withdrawRequirement,
} from '../packages/inventory.js'
import { bringInventoryOnline } from './bring-online.js'
import {
  expectSuccess,
  itemVariant,
  loadLocalnetWorld,
  mintAccessCap,
  readBalance,
  signer,
} from './helpers.js'

// Exercise the inventory bindings in isolation. Create a storage-unit entity,
// mint the owner cap to a plain address, have an admin expose deposit/withdraw/
// bridge, then round-trip a balance: bridge_in seeds it, withdraw yields an
// Item, deposit puts it back.
const MODULE_ID = 0x51n
const UNIT = 'SU-01'
const FUEL = 88834n
const VOL = 2n

describe('inventory owner round-trip (localnet)', () => {
  const { config, client } = loadLocalnetWorld()

  it('bridges in, withdraws, and deposits back on the inventory', async () => {
    const key = { id: 4200n, tenant: 'inventory-t1' }
    const entityId = deriveObjectId(config, key)

    // tx1: create + install + share the storage unit.
    const createTx = new Transaction()
    createStorageUnit(createTx, config, {
      inGameId: key.id,
      tenant: key.tenant,
      componentId: MODULE_ID,
      typeId: 1n,
      name: UNIT,
      capacity: 1000n,
    })
    await expectSuccess(client, createTx)

    // tx2: mint the (transferable) owner cap to a plain address — here the signer.
    const capId = await mintAccessCap(client, config, {
      entity: entityId,
      owner: signer,
      transferable: true,
    })

    // tx3: admin exposes the actions before the owner uses them.
    const enableTx = new Transaction()
    const entity = enableTx.object(entityId)

    enableAdminAction(enableTx, config, entity, 'bridge_in', [
      ownerRequirement(enableTx, config),
      bridgeInRequirement(enableTx, config, MODULE_ID, {}),
    ])
    enableAdminAction(enableTx, config, entity, 'withdraw', [
      ownerRequirement(enableTx, config),
      withdrawRequirement(enableTx, config, MODULE_ID, {}),
    ])
    enableAdminAction(enableTx, config, entity, 'deposit', [
      ownerRequirement(enableTx, config),
      depositRequirement(enableTx, config, MODULE_ID, {}),
    ])
    await expectSuccess(client, enableTx)
    await bringInventoryOnline(
      client,
      config,
      entityId,
      key.tenant,
      capId,
      MODULE_ID,
    )

    const itemKey = { tenant: key.tenant, typeId: FUEL, variantId: 0n }
    const variant = await itemVariant(client, config, {
      tenant: key.tenant,
      typeId: FUEL,
      unitVolume: VOL,
    })

    // tx4: bridge_in 100 -> withdraw 20 -> deposit the Item back, one signer.
    const runTx = new Transaction()
    addSponsors(runTx, config, [signer])
    const e = runTx.object(entityId)
    const c = runTx.object(capId)

    const bridgeRequest = interact(runTx, config, e, 'bridge_in')
    verifyOwner(runTx, config, e, bridgeRequest, c)
    gameItemToChain(runTx, config, e, bridgeRequest, c, {
      variant,
      quantity: 100n,
    })
    completeRequest(runTx, config, e, bridgeRequest)

    const withdrawRequest = interact(runTx, config, e, 'withdraw')
    verifyOwner(runTx, config, e, withdrawRequest, c)
    const item = withdraw(runTx, config, e, withdrawRequest, c, {
      key: itemKey,
      quantity: 20n,
    })
    completeRequest(runTx, config, e, withdrawRequest)

    const depositRequest = interact(runTx, config, e, 'deposit')
    verifyOwner(runTx, config, e, depositRequest, c)
    deposit(runTx, config, e, depositRequest, c, item)
    completeRequest(runTx, config, e, depositRequest)

    await expectSuccess(client, runTx)

    // Net balance: 100 in, 20 out, 20 back = 100.
    const balance = await readBalance(client, config, {
      entity: entityId,
      componentId: MODULE_ID,
      key: itemKey,
    })
    expect(balance).toBe(100n)
  })
})
