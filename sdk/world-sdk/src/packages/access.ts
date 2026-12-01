import type {
  Transaction,
  TransactionArgument,
  TransactionObjectArgument,
  TransactionResult,
} from '@mysten/sui/transactions'
import { mvrName, typePackageId } from '../config/env.js'
import type { WorldConfig } from '../config/types.js'
import {
  completeRequest,
  verifyAdmin,
  verifyOwner,
  verifySponsor,
} from './core.js'
import { verifyCharacter } from './manifest.js'

// Named permissions checked against a Creation's policy (ADR 0007).

/** A permission type defined by a world package. */
export type Permission =
  | 'SwitchGrid'
  | 'OperateGenerator'
  | 'OperateFuelBay'
  | 'OperateModule'
  | 'Refuel'
  | 'CargoIn'
  | 'CargoOut'
  | 'GameCargoIn'
  | 'GameCargoOut'

const PERMISSION_HOME: Record<Permission, [string, string]> = {
  SwitchGrid: ['power', 'power_grid'],
  OperateGenerator: ['power', 'grid_generator'],
  OperateFuelBay: ['power', 'grid_fuel'],
  OperateModule: ['power', 'grid_load'],
  Refuel: ['power', 'grid_fuel'],
  CargoIn: ['inventory', 'inventory'],
  CargoOut: ['inventory', 'inventory'],
  GameCargoIn: ['inventory', 'inventory'],
  GameCargoOut: ['inventory', 'inventory'],
}

/** Full Move type of a world permission, or pass a builder's own type string. */
export function permissionType(
  config: WorldConfig,
  permission: Permission | string,
): string {
  if (permission.includes('::')) return permission
  const [pkg, module] = PERMISSION_HOME[permission as Permission]
  const prefix = typePackageId(config, pkg) ?? mvrName(config.env, pkg)
  return `${prefix}::${module}::${permission}`
}

/**
 * How a caller meets a permission: the owner cap (`string` or argument), the
 * policy alone (open, Abandoned or an empty rule), or a manifest membership.
 */
export type AccessProof =
  | string
  | TransactionArgument
  | { accessBy: 'policy' }
  | {
      accessBy: 'member'
      manifest: string | TransactionArgument
      character: string | TransactionArgument
      characterCap: string | TransactionArgument
    }

function target(config: WorldConfig, fn: string): string {
  return `${mvrName(config.env, 'core')}::access::${fn}`
}

function obj(tx: Transaction, arg: string | TransactionArgument) {
  return typeof arg === 'string' ? tx.object(arg) : arg
}

function isPolicyProof(
  proof: AccessProof,
): proof is Exclude<AccessProof, string | TransactionArgument> {
  return typeof proof === 'object' && proof !== null && 'accessBy' in proof
}

/** Meet the next permission as the owner. */
export function verifyAccessOwner(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  ownerCap: string | TransactionArgument,
): void {
  tx.moveCall({
    target: target(config, 'verify_owner'),
    arguments: [entity, request, obj(tx, ownerCap)],
  })
}

/** Replace the next permission with the policy's rule for it. */
export function resolveAccess(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
): void {
  tx.moveCall({
    target: target(config, 'resolve'),
    arguments: [entity, request],
  })
}

/** Meet the next permission with `proof`. A builder rule needs its own calls after `resolveAccess`. */
export function satisfyAccess(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  request: TransactionArgument,
  proof: AccessProof,
): void {
  if (!isPolicyProof(proof)) {
    verifyAccessOwner(tx, config, entity, request, proof)
    return
  }
  resolveAccess(tx, config, entity, request)
  if (proof.accessBy === 'member') {
    verifyCharacter(
      tx,
      config,
      proof.manifest,
      request,
      proof.character,
      proof.characterCap,
    )
  }
}

/** Requirement for `permission` on the request's target entity. */
export function accessRequirement(
  tx: Transaction,
  config: WorldConfig,
  permission: Permission | string,
): TransactionResult {
  return tx.moveCall({
    target: target(config, 'requirement'),
    typeArguments: [permissionType(config, permission)],
  })
}

function ownerEdit(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  request: TransactionResult,
): void {
  verifyOwner(tx, config, entity, request, ownerCap)
  completeRequest(tx, config, entity, request)
}

/** Turn the open switch on or off. Owner only. */
export function setOpen(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  open: boolean,
): void {
  const request = tx.moveCall({
    target: target(config, 'set_open'),
    arguments: [entity, tx.pure.bool(open)],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

/** Follow `manifest` as the main manifest, proven by its cap. Owner only. */
export function attachManifest(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  manifest: string | TransactionArgument,
  manifestCap: string | TransactionArgument,
): void {
  const request = tx.moveCall({
    target: target(config, 'attach_manifest'),
    arguments: [entity, obj(tx, manifest), obj(tx, manifestCap)],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

/** Follow `manifest` as the main manifest, proven by a listed character. Owner only. */
export function attachListedManifest(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  manifest: string | TransactionArgument,
  character: string | TransactionArgument,
  characterCap: string | TransactionArgument,
): void {
  const request = tx.moveCall({
    target: target(config, 'attach_listed_manifest'),
    arguments: [
      entity,
      obj(tx, manifest),
      obj(tx, character),
      obj(tx, characterCap),
    ],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

/** Stop following the main manifest; rules are kept. Owner only. */
export function detachManifest(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
): void {
  const request = tx.moveCall({
    target: target(config, 'detach_manifest'),
    arguments: [entity],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

/** Set a builder rule for `permission`, or for it on one `action`. Owner only. */
export function setRule(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  permission: Permission | string,
  action: string | null,
  rule: TransactionObjectArgument[],
): void {
  const core = typePackageId(config, 'core') ?? mvrName(config.env, 'core')
  const request = tx.moveCall({
    target: target(config, 'set_rule'),
    typeArguments: [permissionType(config, permission)],
    arguments: [
      entity,
      tx.pure.option('string', action),
      tx.makeMoveVec({
        type: `${core}::requirement::Requirement`,
        elements: rule,
      }),
    ],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

/** Point `permission` (or one action) at `manifest`, proven by its cap. Owner only. */
export function setListRule(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  permission: Permission | string,
  action: string | null,
  manifest: string | TransactionArgument,
  manifestCap: string | TransactionArgument,
): void {
  const request = tx.moveCall({
    target: target(config, 'set_list_rule'),
    typeArguments: [permissionType(config, permission)],
    arguments: [
      entity,
      tx.pure.option('string', action),
      obj(tx, manifest),
      obj(tx, manifestCap),
    ],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

/** Point `permission` (or one action) at `manifest`, proven by a listed character. Owner only. */
export function setListedRule(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  permission: Permission | string,
  action: string | null,
  manifest: string | TransactionArgument,
  character: string | TransactionArgument,
  characterCap: string | TransactionArgument,
): void {
  const request = tx.moveCall({
    target: target(config, 'set_listed_rule'),
    typeArguments: [permissionType(config, permission)],
    arguments: [
      entity,
      tx.pure.option('string', action),
      obj(tx, manifest),
      obj(tx, character),
      obj(tx, characterCap),
    ],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

/** Remove the rule for `permission` (or one action). Owner only. */
export function clearRule(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  permission: Permission | string,
  action: string | null,
): void {
  const request = tx.moveCall({
    target: target(config, 'clear_rule'),
    typeArguments: [permissionType(config, permission)],
    arguments: [entity, tx.pure.option('string', action)],
  })
  ownerEdit(tx, config, entity, ownerCap, request)
}

export type OwnershipChange = 'release' | 'recall' | 'abandon'

/**
 * Release, recall or abandon. Owner cap; the gas sponsor must be on `AdminACL`.
 * Abandon checks the cap itself and drops it: the entity is left with no owner.
 */
export function changeOwnership(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
  ownerCap: string | TransactionArgument,
  change: OwnershipChange,
): void {
  const abandon = change === 'abandon'
  const request = tx.moveCall({
    target: target(config, change),
    arguments: abandon ? [entity, obj(tx, ownerCap)] : [entity],
  })
  verifySponsor(tx, config, request)
  if (!abandon) verifyOwner(tx, config, entity, request, ownerCap)
  completeRequest(tx, config, entity, request)
}

/** Mark a Released or Abandoned entity Owned after minting the claimant's cap. Admin only. */
export function settleClaim(
  tx: Transaction,
  config: WorldConfig,
  entity: TransactionArgument,
): void {
  const request = tx.moveCall({
    target: target(config, 'settle_claim'),
    arguments: [entity],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, entity, request)
}

/** Copy `from`'s policy onto `to`, a section split off from it. Admin only. */
export function migratePolicy(
  tx: Transaction,
  config: WorldConfig,
  from: TransactionArgument,
  to: TransactionArgument,
): void {
  const request = tx.moveCall({
    target: target(config, 'migrate'),
    arguments: [from, to],
  })
  verifyAdmin(tx, config, request)
  completeRequest(tx, config, to, request)
}

/** Delete a cap parked on a Character once it no longer opens `creation`. */
export function destroyStaleAccess(
  tx: Transaction,
  config: WorldConfig,
  character: TransactionArgument,
  characterCap: string | TransactionArgument,
  creation: TransactionArgument,
  staleCap: string | TransactionArgument,
): void {
  tx.moveCall({
    target: `${mvrName(config.env, 'core')}::entity::destroy_stale_access`,
    arguments: [character, obj(tx, characterCap), creation, obj(tx, staleCap)],
  })
}
