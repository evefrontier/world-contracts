import { bcs } from '@mysten/sui/bcs'
import { Transaction, type TransactionArgument } from '@mysten/sui/transactions'
import { describe, expect, it } from 'vitest'
import type { WorldClient } from '../client.js'
import type { WorldConfig } from '../config/types.js'
import {
  addSponsors,
  completeRequest,
  deriveObjectId,
  enableAdminAction,
  entityNew,
  interact,
  shareEntity,
  verifyAdmin,
} from '../packages/core.js'
import { installGenericModule } from '../packages/generic-module.js'
import { installInventory } from '../packages/inventory.js'
import {
  depositFuel,
  depositFuelRequirement,
  installFuelBay,
  installGenerator,
  installPowerGrid,
  moduleDraw,
  operateGridRequirement,
  POWER_SCALE,
  projectedFuel,
  projectedStatus,
  setDesiredState,
  setFuelBay,
  setGenerator,
  setPowerGrid,
} from '../packages/power.js'
import { MASS_UNIT } from '../packages/variant.js'
import {
  expectSuccess,
  fuelVariant,
  loadLocalnetWorld,
  mintAccessCap,
  signer,
} from './helpers.js'

const INVENTORY_ID = 0x81n
const GENERATOR_ID = 0x82n
const FUEL_ID = 0x83n
const GENERIC_ID = 0x84n
const ITEM = 88834n

// 20 MW generator. 10 MW inventory + 5 MW thruster, both firm, so both fit.
const OUTPUT = 20n * POWER_SCALE
const INVENTORY_DRAW = 10n * POWER_SCALE
const GENERIC_DRAW = 5n * POWER_SCALE
const USED = INVENTORY_DRAW + GENERIC_DRAW
// Fuel factor 15 (at POWER_SCALE): 15 MW burns 1 fuel unit per second, so 25
// units last ~25s. The fuel's own impulse plays no part in the burn.
const FUEL_FACTOR = 15n * POWER_SCALE
const FUEL_IMPULSE = 15n * POWER_SCALE
const FUEL_AMOUNT = 25n
const FUEL_CAPACITY = 1_000n

const OUT_OF_FUEL_WAIT_MS = 70_000
const POLL_MS = 2_000

interface GridNow {
  fuel: bigint
  capacity: bigint
  used: bigint
  online: bigint[]
  inventoryDraw: bigint
  genericDraw: bigint
}

describe('power grid fuel burn (localnet)', () => {
  const { config, client } = loadLocalnetWorld()

  it('trips once fuel runs out, stays tripped on refuel, and regrants on Power On', async () => {
    const key = { id: 4800n, tenant: 'power-burn' }
    const entityId = deriveObjectId(config, key)

    const createTx = new Transaction()
    const [creation, claim] = entityNew(createTx, config, {
      inGameId: key.id,
      tenant: key.tenant,
    })
    verifyAdmin(createTx, config, claim)
    completeRequest(createTx, config, creation, claim)
    installPowerGrid(createTx, config, creation)
    installGenerator(createTx, config, creation, {
      componentId: GENERATOR_ID,
      name: 'generator',
      maxOutputMw: OUTPUT,
      fuelType: ITEM,
      fuels: [{ fuelType: ITEM, fuelFactor: FUEL_FACTOR }],
    })
    installFuelBay(createTx, config, creation, {
      componentId: FUEL_ID,
      name: 'fuel bay',
      capacity: FUEL_CAPACITY * POWER_SCALE,
    })
    installInventory(createTx, config, creation, {
      componentId: INVENTORY_ID,
      typeId: 1n,
      name: 'inventory',
      capacity: 1000n,
      power: { powerReq: INVENTORY_DRAW, drawKind: 'firm' },
    })
    installGenericModule(createTx, config, creation, {
      componentId: GENERIC_ID,
      typeId: 9n,
      name: 'thruster',
      data: [1],
      power: { powerReq: GENERIC_DRAW, drawKind: 'firm' },
    })
    shareEntity(createTx, config, creation)
    await expectSuccess(client, createTx)

    const capId = await mintAccessCap(client, config, {
      entity: entityId,
      owner: signer,
      transferable: true,
    })

    const enableTx = new Transaction()
    const enabled = enableTx.object(entityId)
    enableAdminAction(enableTx, config, enabled, 'set_power_grid', [
      operateGridRequirement(enableTx, config),
    ])
    enableAdminAction(enableTx, config, enabled, 'set_generator', [
      operateGridRequirement(enableTx, config),
    ])
    enableAdminAction(enableTx, config, enabled, 'set_fuel_bay', [
      operateGridRequirement(enableTx, config),
    ])
    enableAdminAction(enableTx, config, enabled, 'set_desired_state', [
      operateGridRequirement(enableTx, config),
    ])
    enableAdminAction(enableTx, config, enabled, 'deposit_fuel', [
      depositFuelRequirement(enableTx, config),
    ])
    await expectSuccess(client, enableTx)
    const variant = await fuelVariant(client, config, {
      tenant: key.tenant,
      fuelType: ITEM,
      impulse: FUEL_IMPULSE,
      containmentBurden: 0n,
      volatility: 1n * POWER_SCALE,
    })

    // Fuel in, bay online, grid on, generator on, then desired-online. That
    // last step grants both modules and starts the burn.
    const onlineTx = new Transaction()
    addSponsors(onlineTx, config, [signer])
    const onlineEntity = onlineTx.object(entityId)
    const ownerCap = onlineTx.object(capId)
    deposit(onlineTx, config, onlineEntity, ownerCap, variant, FUEL_AMOUNT)
    const bayRequest = interact(onlineTx, config, onlineEntity, 'set_fuel_bay')
    setFuelBay(
      onlineTx,
      config,
      onlineEntity,
      bayRequest,
      ownerCap,
      FUEL_ID,
      true,
    )
    completeRequest(onlineTx, config, onlineEntity, bayRequest)
    const powerRequest = interact(
      onlineTx,
      config,
      onlineEntity,
      'set_power_grid',
    )
    setPowerGrid(onlineTx, config, onlineEntity, powerRequest, ownerCap, true)
    completeRequest(onlineTx, config, onlineEntity, powerRequest)
    const generatorRequest = interact(
      onlineTx,
      config,
      onlineEntity,
      'set_generator',
    )
    setGenerator(
      onlineTx,
      config,
      onlineEntity,
      generatorRequest,
      ownerCap,
      GENERATOR_ID,
      true,
    )
    completeRequest(onlineTx, config, onlineEntity, generatorRequest)
    setDesiredOnline(onlineTx, config, onlineEntity, ownerCap, INVENTORY_ID)
    setDesiredOnline(onlineTx, config, onlineEntity, ownerCap, GENERIC_ID)
    await expectSuccess(client, onlineTx)

    let grid = await readGrid(client, config, entityId)
    expectOnline(grid)

    const deadline = Date.now() + OUT_OF_FUEL_WAIT_MS
    while (grid.fuel > 0n && Date.now() < deadline) {
      const fuelBefore = grid.fuel
      await sleep(POLL_MS)
      grid = await readGrid(client, config, entityId)
      expect(grid.fuel).toBeLessThanOrEqual(fuelBefore)
      if (grid.fuel > 0n) expectOnline(grid)
    }

    expectOutOfFuel(grid)

    const refuelTx = new Transaction()
    addSponsors(refuelTx, config, [signer])
    const refuelEntity = refuelTx.object(entityId)
    deposit(
      refuelTx,
      config,
      refuelEntity,
      refuelTx.object(capId),
      variant,
      FUEL_AMOUNT,
    )
    await expectSuccess(client, refuelTx)

    const tripped = await readGrid(client, config, entityId)
    expect(tripped.fuel).toBe(FUEL_AMOUNT * POWER_SCALE)
    expect(tripped.capacity).toBe(0n)
    expect(tripped.online).toEqual([])

    const powerOnTx = new Transaction()
    const powerOnEntity = powerOnTx.object(entityId)
    const powerOnRequest = interact(
      powerOnTx,
      config,
      powerOnEntity,
      'set_power_grid',
    )
    setPowerGrid(
      powerOnTx,
      config,
      powerOnEntity,
      powerOnRequest,
      powerOnTx.object(capId),
      true,
    )
    completeRequest(powerOnTx, config, powerOnEntity, powerOnRequest)
    await expectSuccess(client, powerOnTx)

    expectOnline(await readGrid(client, config, entityId))
  })
})

function deposit(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: TransactionArgument,
  variant: string,
  amount: bigint,
): void {
  const request = interact(tx, config, entity, 'deposit_fuel')
  depositFuel(tx, config, entity, request, ownerCap, {
    fuelBayId: FUEL_ID,
    variant,
    amount: amount * MASS_UNIT,
  })
  completeRequest(tx, config, entity, request)
}

function setDesiredOnline(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: TransactionArgument,
  moduleId: bigint,
): void {
  const request = interact(tx, config, entity, 'set_desired_state')
  setDesiredState(tx, config, entity, request, ownerCap, moduleId, true)
  completeRequest(tx, config, entity, request)
}

function expectOnline(now: GridNow): void {
  expect(now.fuel).toBeGreaterThan(0n)
  expect(now.fuel).toBeLessThanOrEqual(FUEL_AMOUNT * POWER_SCALE)
  expect(now.capacity).toBe(OUTPUT)
  expect(now.used).toBe(USED)
  expect(now.online).toEqual([INVENTORY_ID, GENERIC_ID])
  expect(now.inventoryDraw).toBe(INVENTORY_DRAW)
  expect(now.genericDraw).toBe(GENERIC_DRAW)
}

function expectOutOfFuel(now: GridNow): void {
  expect(now.fuel).toBe(0n)
  expect(now.capacity).toBe(0n)
  expect(now.used).toBe(0n)
  expect(now.online).toEqual([])
  expect(now.inventoryDraw).toBe(0n)
  expect(now.genericDraw).toBe(0n)
}

async function readGrid(
  client: WorldClient,
  config: WorldConfig,
  entityId: string,
): Promise<GridNow> {
  const tx = new Transaction()
  tx.setSender(signer)
  const entity = tx.object(entityId)
  projectedFuel(tx, config, entity)
  projectedStatus(tx, config, entity)
  moduleDraw(tx, config, entity, INVENTORY_ID)
  moduleDraw(tx, config, entity, GENERIC_ID)

  const res = await client.simulateTransaction({
    transaction: tx,
    include: { commandResults: true },
  })
  if (res.FailedTransaction) {
    throw new Error(
      res.FailedTransaction.status.error?.message ??
        'projected power read failed',
    )
  }
  const commands = res.commandResults
  if (!commands || commands.length !== 4) {
    throw new Error('projected power read returned no values')
  }

  const [fuel, status, inventory, generic] = commands
  return {
    fuel: u64(fuel.returnValues[0].bcs),
    capacity: u64(status.returnValues[0].bcs),
    used: u64(status.returnValues[1].bcs),
    online: [...bcs.vector(bcs.u64()).parse(status.returnValues[2].bcs)].map(
      (moduleId) => BigInt(moduleId),
    ),
    inventoryDraw: u64(inventory.returnValues[0].bcs),
    genericDraw: u64(generic.returnValues[0].bcs),
  }
}

function u64(bytes: Uint8Array): bigint {
  return BigInt(bcs.u64().parse(bytes))
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => {
    setTimeout(resolve, ms)
  })
}
