import { bcs } from '@mysten/sui/bcs'
import type {
  Transaction,
  TransactionArgument,
  TransactionResult,
} from '@mysten/sui/transactions'
import { mvrName } from '../config/env.js'
import type { WorldConfig } from '../config/types.js'
import { type AccessProof, satisfyAccess } from './access.js'
import {
  completeRequest,
  interact,
  verifyAdmin,
  verifySponsor,
} from './core.js'

// Every power (MW), fuel amount, capacity, stat, limit and rate is fixed point
// at `POWER_SCALE` (1e9, the proto's nanos), the same units as `VALUE_SCALE`
// and `MASS_UNIT`, so nothing is converted.
export const POWER_SCALE = 1_000_000_000n

const POWER_PACKAGE = 'power'

function pkg(config: WorldConfig): string {
  return mvrName(config.env, POWER_PACKAGE)
}

type PowerModule = 'power_grid' | 'grid_fuel' | 'grid_generator' | 'grid_load'

function moveCallTarget(
  config: WorldConfig,
  moduleName: PowerModule,
  functionName: string,
): `${string}::${string}::${string}` {
  return `${pkg(config)}::${moduleName}::${functionName}`
}

function grid(
  config: WorldConfig,
  functionName: string,
): `${string}::${string}::${string}` {
  return moveCallTarget(config, 'power_grid', functionName)
}

export type DrawKind = 'firm' | 'elastic'

function drawKindCall(
  tx: Transaction,
  config: WorldConfig,
  drawKind: DrawKind,
): TransactionResult {
  return tx.moveCall({ target: grid(config, drawKind) })
}

export interface ModulePowerSpec {
  /** MW the module needs, at `POWER_SCALE`. */
  powerReq: bigint
  drawKind?: DrawKind
  priority?: bigint
  lineLoss?: bigint
}

/** A module that connects to the grid but stays desired-offline until the owner turns it on. */
export const DESIRED_OFFLINE_MODULE: ModulePowerSpec = {
  powerReq: POWER_SCALE,
  drawKind: 'firm',
  priority: 0n,
  lineLoss: 0n,
}

export function modulePowerArguments(
  tx: Transaction,
  config: WorldConfig,
  spec: ModulePowerSpec,
): TransactionArgument[] {
  return [
    tx.pure.u64(spec.powerReq),
    drawKindCall(tx, config, spec.drawKind ?? 'firm'),
    tx.pure.u64(spec.priority ?? 0n),
    tx.pure.u64(spec.lineLoss ?? 0n),
  ]
}

// === Install ===

/** Install the power grid, empty and switched `on` (default off), and close its admin-gated request. */
export function installPowerGrid(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  on = false,
): void {
  const request = tx.moveCall({
    target: grid(config, 'install'),
    arguments: [entity, tx.pure.bool(on), tx.object.clock()],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/** Remove the grid. Aborts while a module, generator, or fuel bay is still connected. */
export function uninstallPowerGrid(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
): void {
  const request = tx.moveCall({
    target: grid(config, 'uninstall'),
    arguments: [entity],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/** A fuel a Generator can burn and its fuel factor. */
export interface GeneratorFuel {
  fuelType: bigint
  /** MW per kg/s burned, at `POWER_SCALE`, above 0: burn = load ÷ factor. */
  fuelFactor: bigint
}

export interface InstallGeneratorArgs {
  componentId: bigint
  name?: string | null
  /** The preferred fuel type, one of `fuels`: burnt while its pool has fuel. */
  fuelType: bigint
  /** Every fuel it can burn with its factor, in priority order, from the game server: 1 to 100, no type twice. */
  fuels: GeneratorFuel[]
  /** Output while it burns, MW at `POWER_SCALE`; 0 supplies nothing. */
  maxOutputMw: bigint
  /** Start online; defaults to offline. */
  online?: boolean
}

/** Install a Generator and connect it to the grid, online or offline (default). Admin-gated. */
export function installGenerator(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  args: InstallGeneratorArgs,
): void {
  const request = tx.moveCall({
    target: moveCallTarget(config, 'grid_generator', 'install_with_fuels'),
    arguments: [
      entity,
      tx.pure.u64(args.componentId),
      tx.pure.option('string', args.name ?? null),
      tx.pure.u64(args.fuelType),
      tx.pure.vector(
        'u64',
        args.fuels.map((fuel) => fuel.fuelType),
      ),
      tx.pure.vector(
        'u64',
        args.fuels.map((fuel) => fuel.fuelFactor),
      ),
      tx.pure.u64(args.maxOutputMw),
      tx.pure.bool(args.online ?? false),
      tx.object.clock(),
    ],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

export interface InstallFuelBayArgs {
  componentId: bigint
  name?: string | null
  /** Volume in nano-m³ (m³ at `POWER_SCALE`). The fuel's mass × its `unitVolume` must fit. */
  capacity: bigint
  /** At `POWER_SCALE`; defaults to `0n`. Stored only; deposits are not checked against it yet. */
  containmentRating?: bigint
  /** Start online; defaults to offline. */
  online?: boolean
}

/** Install an empty fuel bay, online or offline (default). Admin-gated. */
export function installFuelBay(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  args: InstallFuelBayArgs,
): void {
  const request = tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'install'),
    arguments: [
      entity,
      tx.pure.u64(args.componentId),
      tx.pure.option('string', args.name ?? null),
      tx.pure.u64(args.capacity),
      tx.pure.u64(args.containmentRating ?? 0n),
      tx.pure.bool(args.online ?? false),
      tx.object.clock(),
    ],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/** Remove a Generator and its output from the grid. Admin-gated. */
export function uninstallGenerator(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  componentId: bigint,
): void {
  const request = tx.moveCall({
    target: moveCallTarget(config, 'grid_generator', 'uninstall'),
    arguments: [entity, tx.pure.u64(componentId), tx.object.clock()],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/**
 * Remove a fuel bay. Its exact fuel stays on the grid as a stash until the bay
 * is refitted here with `installFuelBay` or taken out with `takeStash`. Admin-gated.
 */
export function uninstallFuelBay(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  componentId: bigint,
): void {
  const request = tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'uninstall'),
    arguments: [entity, tx.pure.u64(componentId), tx.object.clock()],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/**
 * Take an uninstalled bay's stash out of `entity` as a `FuelLoad`. Use the load
 * in the same transaction: `installFuelBayWithLoad`, `stashLoad` or
 * `destroyFuelLoad`. Needs the `take_stash` admin action (`manageStashRequirement`).
 * Admin-gated.
 */
export function takeStash(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  fuelBayId: bigint,
): TransactionArgument {
  const request = interact(tx, config, entity, 'take_stash')
  const load = tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'take_stash'),
    arguments: [entity, request, tx.pure.u64(fuelBayId)],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
  return load
}

/**
 * Stash `load` on `entity`, for a bay item that arrives there uninstalled.
 * Needs the `stash_load` admin action (`manageStashRequirement`). Admin-gated.
 */
export function stashLoad(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  load: TransactionArgument,
): void {
  const request = interact(tx, config, entity, 'stash_load')
  tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'stash_load'),
    arguments: [entity, request, load],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/** Move an uninstalled bay's stash from `from` to `to`: `takeStash` then `stashLoad`. */
export function moveStash(
  tx: Transaction,
  config: WorldConfig,
  from: TransactionArgument,
  to: TransactionArgument,
  fuelBayId: bigint,
): void {
  stashLoad(tx, config, to, takeStash(tx, config, from, fuelBayId))
}

/** Install a fuel bay holding `load`, its own fuel from `takeStash`, online or offline (default). Admin-gated. */
export function installFuelBayWithLoad(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  args: InstallFuelBayArgs,
  load: TransactionArgument,
): void {
  const request = tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'install_with_fuel'),
    arguments: [
      entity,
      tx.pure.u64(args.componentId),
      tx.pure.option('string', args.name ?? null),
      tx.pure.u64(args.capacity),
      tx.pure.u64(args.containmentRating ?? 0n),
      load,
      tx.pure.bool(args.online ?? false),
      tx.object.clock(),
    ],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/** Destroy a fuel load whose bay item no longer exists. */
export function destroyFuelLoad(
  tx: Transaction,
  config: WorldConfig,
  load: TransactionArgument,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'destroy_fuel_load'),
    arguments: [load],
  })
}

/** Move a Generator to `to` with its stats and online state. Admin-gated. */
export function migrateGenerator(
  tx: Transaction,
  config: WorldConfig,
  from: TransactionArgument,
  to: TransactionArgument,
  componentId: bigint,
): void {
  migrateWith(
    tx,
    config,
    moveCallTarget(config, 'grid_generator', 'migrate'),
    from,
    to,
    componentId,
  )
}

/** Move a fuel bay to `to` with its exact fuel, keeping its online state. Admin-gated. */
export function migrateFuelBay(
  tx: Transaction,
  config: WorldConfig,
  from: TransactionArgument,
  to: TransactionArgument,
  componentId: bigint,
): void {
  migrateWith(
    tx,
    config,
    moveCallTarget(config, 'grid_fuel', 'migrate'),
    from,
    to,
    componentId,
  )
}

/**
 * Call a `migrate(from, to, component_id, clock, ctx): (Request, Request)` and
 * close both admin-gated requests.
 */
export function migrateWith(
  tx: Transaction,
  config: WorldConfig,
  target: `${string}::${string}::${string}`,
  from: TransactionArgument,
  to: TransactionArgument,
  componentId: bigint,
): void {
  const [fromRequest, toRequest] = tx.moveCall({
    target,
    arguments: [from, to, tx.pure.u64(componentId), tx.object.clock()],
  })
  verifyAdmin(tx, config, fromRequest)
  completeRequest(tx, config, from, fromRequest)
  verifyAdmin(tx, config, toRequest)
  completeRequest(tx, config, to, toRequest)
}

// === Requirements ===

/**
 * The owner's overload pre-filter. Add it after `operateGridRequirement` in a
 * power action; satisfy it with `assertFits` after the operation.
 */
export function fitsRequirement(
  tx: Transaction,
  config: WorldConfig,
): TransactionResult {
  return tx.moveCall({ target: grid(config, 'fits_requirement') })
}

/**
 * Abort with `EWouldOverload` unless the desired Firm load fits the online
 * generators' output. Resolves `fitsRequirement`.
 */
export function assertFits(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
): void {
  tx.moveCall({
    target: grid(config, 'assert_fits'),
    arguments: [entity, request],
  })
}

/** Satisfied by `withdrawFuel`; add it as the `withdraw_fuel` admin action. */
export function withdrawFuelRequirement(
  tx: Transaction,
  config: WorldConfig,
): TransactionResult {
  return tx.moveCall({ target: grid(config, 'withdraw_fuel_requirement') })
}

/** Satisfied by `siphon`; add it as the `siphon` admin action. */
export function siphonRequirement(
  tx: Transaction,
  config: WorldConfig,
): TransactionResult {
  return tx.moveCall({ target: grid(config, 'siphon_requirement') })
}

/**
 * Satisfied by `takeStash` and `stashLoad`; add it as the `take_stash` and
 * `stash_load` admin actions on each creation that handles stashes.
 */
export function manageStashRequirement(
  tx: Transaction,
  config: WorldConfig,
): TransactionResult {
  return tx.moveCall({ target: grid(config, 'manage_stash_requirement') })
}

/** Stashed fuel of uninstalled bay `fuelBayId` as `Option<Fuel>`; parse with `parseStashedFuel`. */
export function stashedFuel(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  fuelBayId: bigint,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'stashed_fuel'),
    arguments: [entity, tx.pure.u64(fuelBayId)],
  })
}

/**
 * Satisfied by `setPowerGrid`, `setGenerator`, `setFuelBay`, `setPriority` and
 * `setDesiredState`. Each handler also takes the owner's cap.
 */
export function operateGridRequirement(
  tx: Transaction,
  config: WorldConfig,
): TransactionResult {
  return tx.moveCall({ target: grid(config, 'operate_grid_requirement') })
}

/** The owner's rules for `depositFuel`. Omitted fields skip a check. Stats and amounts at `POWER_SCALE`. */
export interface FuelRule {
  fuelTypes?: bigint[]
  minImpulse?: bigint | null
  maxContainmentBurden?: bigint | null
  minAmount?: bigint | null
  maxAmount?: bigint | null
}

/** Satisfied by `depositFuel` when the deposit meets `rule`. */
export function depositFuelRequirement(
  tx: Transaction,
  config: WorldConfig,
  rule: FuelRule = {},
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'deposit_fuel_requirement'),
    arguments: [
      tx.pure.vector('u64', rule.fuelTypes ?? []),
      tx.pure.option('u64', rule.minImpulse ?? null),
      tx.pure.option('u64', rule.maxContainmentBurden ?? null),
      tx.pure.option('u64', rule.minAmount ?? null),
      tx.pure.option('u64', rule.maxAmount ?? null),
    ],
  })
}

/** Assertion: `moduleId` holds a grant of `drawKind` with at least `draw` MW. */
export function onlineRequirement(
  tx: Transaction,
  config: WorldConfig,
  moduleId: bigint,
  draw: bigint,
  drawKind: DrawKind,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'online_requirement'),
    arguments: [
      tx.pure.u64(moduleId),
      tx.pure.u64(draw),
      drawKindCall(tx, config, drawKind),
    ],
  })
}

// === Handlers (satisfy the next requirement on `request`) ===

/** Fuel to load into one bay: a registered fuel `Variant` and an amount of it. */
export interface DepositFuelArgs {
  fuelBayId: bigint
  /** The fuel variant's object ID (see `deriveVariantId`); type and stats come from it. */
  variant: string | TransactionArgument
  /** Base units (`MASS_UNIT` per kg), a whole multiple of 0.0001 kg. */
  amount: bigint
}

/**
 * Load fuel into one bay; its stats blend by amount, its containment burden by max. An empty bay locks to
 * the variant's type until it runs dry; another type or zero impulse aborts. `access` meets `Refuel`,
 * and the gas sponsor must be on `AdminACL`.
 */
export function depositFuel(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  access: AccessProof,
  args: DepositFuelArgs,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'deposit_fuel'),
    arguments: [
      entity,
      request,
      tx.pure.u64(args.fuelBayId),
      typeof args.variant === 'string' ? tx.object(args.variant) : args.variant,
      tx.pure.u64(args.amount),
      tx.object.clock(),
    ],
  })
  satisfyAccess(tx, config, entity, request, access)
  verifySponsor(tx, config, request)
}

/**
 * Switch the grid on or off. Needs its permission (owner cap or policy). Switching on after a trip is the
 * only way back; if the desired Firm load still doesn't fit, it trips again.
 */
export function setPowerGrid(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  access: AccessProof,
  on: boolean,
): void {
  tx.moveCall({
    target: grid(config, 'set_power_grid'),
    arguments: [entity, request, tx.pure.bool(on), tx.object.clock()],
  })
  satisfyAccess(tx, config, entity, request, access)
}

/**
 * Switch an offline Generator to burn `fuelType`, one of its fuels.
 * It changes nothing until the Generator comes back online. Needs its permission (owner cap or policy).
 */
export function setGeneratorFuelType(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  access: AccessProof,
  generatorId: bigint,
  fuelType: bigint,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_generator', 'set_generator_fuel_type'),
    arguments: [
      entity,
      request,
      tx.pure.u64(generatorId),
      tx.pure.u64(fuelType),
    ],
  })
  satisfyAccess(tx, config, entity, request, access)
}

/** Bring a Generator online or offline. Needs its permission (owner cap or policy). */
export function setGenerator(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  access: AccessProof,
  generatorId: bigint,
  online: boolean,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_generator', 'set_generator'),
    arguments: [
      entity,
      request,
      tx.pure.u64(generatorId),
      tx.pure.bool(online),
      tx.object.clock(),
    ],
  })
  satisfyAccess(tx, config, entity, request, access)
}

/** Bring a fuel bay online or offline. An offline bay keeps its fuel. Needs its permission (owner cap or policy). */
export function setFuelBay(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  access: AccessProof,
  fuelBayId: bigint,
  online: boolean,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'set_fuel_bay'),
    arguments: [
      entity,
      request,
      tx.pure.u64(fuelBayId),
      tx.pure.bool(online),
      tx.object.clock(),
    ],
  })
  satisfyAccess(tx, config, entity, request, access)
}

/**
 * Take `quantity` of `fuelType` (at `POWER_SCALE`, `MASS_UNIT` per kg) for a warp, all or
 * nothing; an abort means no warp. With `opts.fuelBayId`, only that online bay gives; without,
 * the pool of online bays does. Needs the `withdraw_fuel` admin action
 * (`withdrawFuelRequirement`). Admin-gated.
 */
export function withdrawFuel(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  fuelType: bigint,
  quantity: bigint,
  opts: { fuelBayId?: bigint } = {},
): void {
  const request = interact(tx, config, entity, 'withdraw_fuel')
  tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'withdraw_fuel'),
    arguments: [
      entity,
      request,
      tx.pure.u64(fuelType),
      tx.pure.option('u64', opts.fuelBayId ?? null),
      tx.pure.u64(quantity),
      tx.object.clock(),
    ],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/**
 * Siphon `quantity` (at `POWER_SCALE`, `MASS_UNIT` per kg; whole 0.0001 kg) out of bay
 * `fuelBayId`, online or not. The `FuelSiphoned` event carries the tenant, the
 * quantity and the bay's values (all at `POWER_SCALE`) for minting the stack.
 * Needs the `siphon` admin action (`siphonRequirement`). Admin-gated.
 */
export function siphon(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  fuelBayId: bigint,
  quantity: bigint,
): void {
  const request = interact(tx, config, entity, 'siphon')
  tx.moveCall({
    target: moveCallTarget(config, 'grid_fuel', 'siphon'),
    arguments: [
      entity,
      request,
      tx.pure.u64(fuelBayId),
      tx.pure.u64(quantity),
      tx.object.clock(),
    ],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/** Move a connected module into priority group `priority`. Grants ignore it in v1. Needs its permission (owner cap or policy). */
export function setPriority(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  access: AccessProof,
  moduleId: bigint,
  priority: bigint,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_load', 'set_priority'),
    arguments: [
      entity,
      request,
      tx.pure.u64(moduleId),
      tx.pure.u64(priority),
      tx.object.clock(),
    ],
  })
  satisfyAccess(tx, config, entity, request, access)
}

/** Set a connected module's desired state. The grid regrants. Needs its permission (owner cap or policy). */
export function setDesiredState(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  access: AccessProof,
  moduleId: bigint,
  online: boolean,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_load', 'set_desired_state'),
    arguments: [
      entity,
      request,
      tx.pure.u64(moduleId),
      tx.pure.bool(online),
      tx.object.clock(),
    ],
  })
  satisfyAccess(tx, config, entity, request, access)
}

/** Fuel in online bays now, with burn since the last settle applied. */
export function projectedFuel(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'projected_fuel'),
    arguments: [entity, tx.object.clock()],
  })
}

/**
 * Every installed bay now, as a `VecMap<u64, FuelBayState>`; parse it with
 * `parseProjectedBays`.
 */
export function projectedBays(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'projected_bays'),
    arguments: [entity, tx.object.clock()],
  })
}

const FuelBcs = bcs.struct('Fuel', {
  fuel_type: bcs.option(bcs.u64()),
  quantity: bcs.u64(),
  impulse: bcs.u64(),
  containment_burden: bcs.u64(),
  volatility: bcs.u64(),
  thermal_inefficiency: bcs.u64(),
  unit_volume: bcs.u64(),
})

function fuelAmount(fuel: typeof FuelBcs.$inferType): FuelAmount {
  return {
    fuelType: fuel.fuel_type == null ? null : BigInt(fuel.fuel_type),
    quantity: BigInt(fuel.quantity),
    impulse: BigInt(fuel.impulse),
    containmentBurden: BigInt(fuel.containment_burden),
    volatility: BigInt(fuel.volatility),
    thermalInefficiency: BigInt(fuel.thermal_inefficiency),
    unitVolume: BigInt(fuel.unit_volume),
  }
}

const FuelBayStateBcs = bcs.struct('FuelBayState', {
  capacity: bcs.u64(),
  containment_rating: bcs.u64(),
  online: bcs.bool(),
  fuel: FuelBcs,
})

const BaysBcs = bcs.struct('VecMap', {
  contents: bcs.vector(
    bcs.struct('Entry', { key: bcs.u64(), value: FuelBayStateBcs }),
  ),
})

/** A fuel bay as `projectedBays` returns it. Quantity and stats at `POWER_SCALE`. */
export interface ProjectedBay extends FuelAmount {
  fuelBayId: bigint
  /** Volume in nano-m³. */
  capacity: bigint
  /** At `POWER_SCALE`. Stored only; deposits are not checked against it yet. */
  containmentRating: bigint
  online: boolean
}

/** Decode the BCS return value of `projectedBays`. */
export function parseProjectedBays(bytes: Uint8Array): ProjectedBay[] {
  return BaysBcs.parse(bytes).contents.map(toProjectedBay)
}

function toProjectedBay({
  key,
  value,
}: (typeof BaysBcs.$inferType)['contents'][number]): ProjectedBay {
  return {
    fuelBayId: BigInt(key),
    capacity: BigInt(value.capacity),
    containmentRating: BigInt(value.containment_rating),
    online: value.online,
    ...fuelAmount(value.fuel),
  }
}

/** Fuel quantity and its stats, all at `POWER_SCALE`. `fuelType` is `null` while empty. */
export interface FuelAmount {
  fuelType: bigint | null
  quantity: bigint
  impulse: bigint
  /** Blends as the max, not by amount. */
  containmentBurden: bigint
  volatility: bigint
  thermalInefficiency: bigint
  /** m³ per kg at `POWER_SCALE` (1 / density), blended by mass and rounded up. */
  unitVolume: bigint
}

/**
 * Every pool now, by fuel type, with run-out times if grants hold and burn
 * rates now. Decode the result with `parseProjectedPools`.
 */
export function projectedPools(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'projected_pools'),
    arguments: [entity, tx.object.clock()],
  })
}

const PoolsBcs = bcs.struct('VecMap', {
  contents: bcs.vector(
    bcs.struct('Entry', {
      key: bcs.u64(),
      value: bcs.struct('PoolView', {
        fuel: FuelBcs,
        run_out_ms: bcs.option(bcs.u64()),
        burn_rate: bcs.u64(),
      }),
    }),
  ),
})

/**
 * One fuel type's pool now. `runOutMs` is `null` while nothing burns it.
 * `burnRate` is the fuel burned per second now, at the scale of the fuel
 * quantity: 0 while nothing burns it, constant until the earliest `runOutMs` or
 * the next change to the grid, whichever comes first, give or take a rounding
 * unit between reads. It is rounded up, so a gauge drained at `burnRate`
 * empties slightly early on a slow pool: `runOutMs` is the real end time.
 */
export interface ProjectedPool extends FuelAmount {
  poolFuelType: bigint
  runOutMs: bigint | null
  burnRate: bigint
}

/** Decode the BCS return value of `projectedPools`. */
export function parseProjectedPools(bytes: Uint8Array): ProjectedPool[] {
  return PoolsBcs.parse(bytes).contents.map(toProjectedPool)
}

function toProjectedPool({
  key,
  value,
}: (typeof PoolsBcs.$inferType)['contents'][number]): ProjectedPool {
  return {
    ...fuelAmount(value.fuel),
    poolFuelType: BigInt(key),
    runOutMs: value.run_out_ms == null ? null : BigInt(value.run_out_ms),
    burnRate: BigInt(value.burn_rate),
  }
}

/** Decode the BCS return value of `stashedFuel`: `null` when no stash. */
export function parseStashedFuel(bytes: Uint8Array): FuelAmount | null {
  const fuel = bcs.option(FuelBcs).parse(bytes)
  return fuel ? fuelAmount(fuel) : null
}

/** Why a module or generator is or isn't running now. */
export type PowerStatus =
  | 'online'
  | 'off'
  | 'gridOff'
  | 'noPower'
  | 'noFuel'
  | 'baysOffline'

// BCS variant order of `power_grid::PowerStatus`.
const POWER_STATUSES: PowerStatus[] = [
  'online',
  'off',
  'gridOff',
  'noPower',
  'noFuel',
  'baysOffline',
]

/** A module's `PowerStatus` now; parse it with `parsePowerStatus`. */
export function moduleStatus(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  moduleId: bigint,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'module_status'),
    arguments: [entity, tx.pure.u64(moduleId), tx.object.clock()],
  })
}

/** A generator's `PowerStatus` now; parse it with `parsePowerStatus`. */
export function generatorStatus(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  generatorId: bigint,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'generator_status'),
    arguments: [entity, tx.pure.u64(generatorId), tx.object.clock()],
  })
}

/**
 * The fuel type a Generator burns now: its preferred type while that pool has
 * fuel, else the first of its fuels whose pool does. None while it is offline
 * or none of its fuels has fuel. Decode with `parseGeneratorBurningType`.
 */
export function generatorBurningType(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  generatorId: bigint,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'generator_burning_type'),
    arguments: [entity, tx.pure.u64(generatorId), tx.object.clock()],
  })
}

/** Decode the BCS return value of `generatorBurningType`. */
export function parseGeneratorBurningType(bytes: Uint8Array): bigint | null {
  const fuelType = bcs.option(bcs.u64()).parse(bytes)
  return fuelType === null ? null : BigInt(fuelType)
}

/**
 * A stored Generator's fuels. The chain keeps the layout it had before fuel
 * factors, for the package upgrade: a state written since has
 * `volatility_limit` 0 and `selectable_fuel_types` as `[type, factor, ...]`;
 * an older one reads as each selectable type (or only `fuel_type`) at a
 * factor of `impulse_limit`.
 */
function decodeGeneratorFuels(state: {
  fuel_type: string
  selectable_fuel_types: string[]
  impulse_limit: string
  volatility_limit: string
}): GeneratorFuel[] {
  const raw = state.selectable_fuel_types.map((n) => BigInt(n))
  if (BigInt(state.volatility_limit) !== 0n) {
    const types = raw.length === 0 ? [BigInt(state.fuel_type)] : raw
    const fuelFactor = BigInt(state.impulse_limit)
    return types.map((fuelType) => ({ fuelType, fuelFactor }))
  }
  const fuels: GeneratorFuel[] = []
  for (let i = 0; i + 1 < raw.length; i += 2) {
    fuels.push({ fuelType: raw[i], fuelFactor: raw[i + 1] })
  }
  return fuels
}

/** Decode the BCS return value of `moduleStatus` or `generatorStatus`. */
export function parsePowerStatus(bytes: Uint8Array): PowerStatus {
  const status = POWER_STATUSES[bytes[0]]
  if (!status) throw new Error(`unknown power status tag ${bytes[0]}`)
  return status
}

/**
 * The whole grid now from one projection: what `projectedPools`,
 * `projectedBays`, `projectedStatus`, `moduleStatus`, `generatorStatus` and
 * the other projected views return at the same clock, at the cost of one of
 * them. Decode the result with `parseProjectedSnapshot`.
 */
export function projectedSnapshot(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'projected_snapshot'),
    arguments: [entity, tx.object.clock()],
  })
}

const PowerStatusBcs = bcs.enum('PowerStatus', {
  Online: null,
  Off: null,
  GridOff: null,
  NoPower: null,
  NoFuel: null,
  BaysOffline: null,
})

const DrawKindBcs = bcs.enum('DrawKind', { Firm: null, Elastic: null })

const ModuleViewBcs = bcs.struct('ModuleView', {
  state: bcs.struct('ModuleState', {
    module_spec: bcs.struct('ModulePowerSpec', {
      power_req: bcs.u64(),
      draw_kind: DrawKindBcs,
      priority: bcs.u64(),
      line_loss: bcs.u64(),
    }),
    desired_online: bcs.bool(),
    active_draw_at_last_settled: bcs.u64(),
  }),
  status: PowerStatusBcs,
})

const GeneratorViewBcs = bcs.struct('GeneratorView', {
  state: bcs.struct('GeneratorState', {
    fuel_type: bcs.u64(),
    // Holds the fuels: see `decodeGeneratorFuels`.
    selectable_fuel_types: bcs.vector(bcs.u64()),
    max_output_mw: bcs.u64(),
    impulse_limit: bcs.u64(),
    volatility_limit: bcs.u64(),
    online: bcs.bool(),
  }),
  status: PowerStatusBcs,
  output_mw: bcs.u64(),
})

const SnapshotBcs = bcs.struct('GridSnapshot', {
  on: bcs.bool(),
  capacity_mw: bcs.u64(),
  used_mw: bcs.u64(),
  pools: PoolsBcs,
  bays: BaysBcs,
  modules: bcs.struct('VecMap', {
    contents: bcs.vector(
      bcs.struct('Entry', { key: bcs.u64(), value: ModuleViewBcs }),
    ),
  }),
  generators: bcs.struct('VecMap', {
    contents: bcs.vector(
      bcs.struct('Entry', { key: bcs.u64(), value: GeneratorViewBcs }),
    ),
  }),
  stashed: bcs.struct('VecMap', {
    contents: bcs.vector(
      bcs.struct('Entry', { key: bcs.u64(), value: FuelBcs }),
    ),
  }),
})

/** The fuel of an uninstalled bay, as stored: stashed fuel never burns. */
export interface StashedBay extends FuelAmount {
  fuelBayId: bigint
}

/** A connected module now: its spec, the owner's intent, its draw now and its status. */
export interface ModuleSnapshot {
  moduleId: bigint
  powerReq: bigint
  drawKind: DrawKind
  priority: bigint
  lineLoss: bigint
  desiredOnline: boolean
  /** MW drawn now, plain. */
  drawMw: bigint
  status: PowerStatus
}

/** An installed generator now: its state, its status and what it sends out now. */
export interface GeneratorSnapshot {
  generatorId: bigint
  /**
   * The preferred fuel type. Not always the one it burns: while this pool is
   * empty it burns the first of `fuels` whose pool has fuel, at that fuel's factor.
   */
  fuelType: bigint
  /** Every fuel it can burn with its factor, in priority order. */
  fuels: GeneratorFuel[]
  /** Output while it burns, at `POWER_SCALE`. */
  maxOutputMw: bigint
  online: boolean
  status: PowerStatus
  /** MW sent out now, plain. */
  outputMw: bigint
}

/** The whole grid now, as `projectedSnapshot` returns it. */
export interface ProjectedSnapshot {
  /** Whether the grid is on now, a trip included. */
  on: boolean
  /** Capacity grants can use now, plain MW: 0 while off. */
  capacityMw: bigint
  /** MW granted now. */
  usedMw: bigint
  pools: ProjectedPool[]
  bays: ProjectedBay[]
  modules: ModuleSnapshot[]
  generators: GeneratorSnapshot[]
  /** The fuel of every uninstalled bay. */
  stashed: StashedBay[]
}

/** Decode the BCS return value of `projectedSnapshot`. */
export function parseProjectedSnapshot(bytes: Uint8Array): ProjectedSnapshot {
  const snapshot = SnapshotBcs.parse(bytes)
  return {
    on: snapshot.on,
    capacityMw: BigInt(snapshot.capacity_mw),
    usedMw: BigInt(snapshot.used_mw),
    pools: snapshot.pools.contents.map(toProjectedPool),
    bays: snapshot.bays.contents.map(toProjectedBay),
    modules: snapshot.modules.contents.map(({ key, value }) => ({
      moduleId: BigInt(key),
      powerReq: BigInt(value.state.module_spec.power_req),
      drawKind:
        value.state.module_spec.draw_kind.$kind === 'Firm' ? 'firm' : 'elastic',
      priority: BigInt(value.state.module_spec.priority),
      lineLoss: BigInt(value.state.module_spec.line_loss),
      desiredOnline: value.state.desired_online,
      drawMw: BigInt(value.state.active_draw_at_last_settled),
      status: toPowerStatus(value.status),
    })),
    generators: snapshot.generators.contents.map(({ key, value }) => ({
      generatorId: BigInt(key),
      fuelType: BigInt(value.state.fuel_type),
      fuels: decodeGeneratorFuels(value.state),
      maxOutputMw: BigInt(value.state.max_output_mw),
      online: value.state.online,
      status: toPowerStatus(value.status),
      outputMw: BigInt(value.output_mw),
    })),
    stashed: snapshot.stashed.contents.map(({ key, value }) => ({
      fuelBayId: BigInt(key),
      ...fuelAmount(value),
    })),
  }
}

const POWER_STATUS_BY_KIND: Record<
  (typeof PowerStatusBcs.$inferType)['$kind'],
  PowerStatus
> = {
  Online: 'online',
  Off: 'off',
  GridOff: 'gridOff',
  NoPower: 'noPower',
  NoFuel: 'noFuel',
  BaysOffline: 'baysOffline',
}

function toPowerStatus(status: typeof PowerStatusBcs.$inferType): PowerStatus {
  return POWER_STATUS_BY_KIND[status.$kind]
}

/** `(effective capacity, used MW, online module ids)` now. Fuel at zero reads as all zeros. */
export function projectedStatus(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'projected_status'),
    arguments: [entity, tx.object.clock()],
  })
}

/** Live draw for one module now. Zero once the fuel has run out. */
export function moduleDraw(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  moduleId: bigint,
): TransactionResult {
  return tx.moveCall({
    target: grid(config, 'module_draw'),
    arguments: [entity, tx.pure.u64(moduleId), tx.object.clock()],
  })
}

/** Abort unless the module in the next `OnlineRequirement` holds its grant. */
export function assertOnline(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
): void {
  tx.moveCall({
    target: moveCallTarget(config, 'grid_load', 'assert_online'),
    arguments: [entity, request, tx.object.clock()],
  })
}
