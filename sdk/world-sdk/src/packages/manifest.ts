import type {
  Transaction,
  TransactionArgument,
  TransactionResult,
} from '@mysten/sui/transactions'
import { mvrName } from '../config/env.js'
import type { WorldConfig } from '../config/types.js'

// Shared lists of characters a Creation can follow for access (ADR 0007).

function target(config: WorldConfig, fn: string): string {
  return `${mvrName(config.env, 'core')}::manifest::${fn}`
}

function obj(tx: Transaction, arg: string | TransactionArgument) {
  return typeof arg === 'string' ? tx.object(arg) : arg
}

/** Share a new empty manifest; returns its `ManifestCap` (transfer or store it). */
export function newManifest(
  tx: Transaction,
  config: WorldConfig,
  name: string,
): TransactionResult {
  return tx.moveCall({
    target: target(config, 'new'),
    arguments: [tx.pure.string(name)],
  })
}

/** Rename a manifest. Needs its `ManifestCap`. */
export function renameManifest(
  tx: Transaction,
  config: WorldConfig,
  manifest: string | TransactionArgument,
  manifestCap: string | TransactionArgument,
  name: string,
): void {
  tx.moveCall({
    target: target(config, 'rename'),
    arguments: [obj(tx, manifest), obj(tx, manifestCap), tx.pure.string(name)],
  })
}

/** Add characters (entity ids). Needs the `ManifestCap`. */
export function addCharacters(
  tx: Transaction,
  config: WorldConfig,
  manifest: string | TransactionArgument,
  manifestCap: string | TransactionArgument,
  characterIds: string[],
): void {
  tx.moveCall({
    target: target(config, 'add_characters'),
    arguments: [
      obj(tx, manifest),
      obj(tx, manifestCap),
      tx.pure.vector('id', characterIds),
    ],
  })
}

/** Remove characters (entity ids). Needs the `ManifestCap`. */
export function removeCharacters(
  tx: Transaction,
  config: WorldConfig,
  manifest: string | TransactionArgument,
  manifestCap: string | TransactionArgument,
  characterIds: string[],
): void {
  tx.moveCall({
    target: target(config, 'remove_characters'),
    arguments: [
      obj(tx, manifest),
      obj(tx, manifestCap),
      tx.pure.vector('id', characterIds),
    ],
  })
}

/** Requirement: the caller's character is on `manifestId`. */
export function memberRequirement(
  tx: Transaction,
  config: WorldConfig,
  manifestId: string,
): TransactionResult {
  return tx.moveCall({
    target: target(config, 'member_requirement'),
    arguments: [tx.pure.id(manifestId)],
  })
}

/** Meet the next `Member` requirement with a listed character's current cap. */
export function verifyCharacter(
  tx: Transaction,
  config: WorldConfig,
  manifest: string | TransactionArgument,
  request: TransactionArgument,
  character: string | TransactionArgument,
  characterCap: string | TransactionArgument,
): void {
  tx.moveCall({
    target: target(config, 'verify_character'),
    arguments: [
      obj(tx, manifest),
      request,
      obj(tx, character),
      obj(tx, characterCap),
    ],
  })
}
