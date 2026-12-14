import type {
  Transaction,
  TransactionObjectArgument,
} from '@mysten/sui/transactions'
import { mvrName, typePackageId } from '../config/env.js'
import type { WorldConfig } from '../config/types.js'

const CURRENCY_PACKAGE = 'currency'

export function currencyPackage(config: WorldConfig): string {
  return (
    config.packageOverrides?.[CURRENCY_PACKAGE] ??
    mvrName(config.env, CURRENCY_PACKAGE)
  )
}

/** `EVE` coin type; uses the original package id, which the type keeps across upgrades. */
export function eveCoinType(config: WorldConfig): string {
  const pkg =
    typePackageId(config, CURRENCY_PACKAGE) ??
    mvrName(config.env, CURRENCY_PACKAGE)
  return `${pkg}::EVE::EVE`
}

export interface TransferEveArgs {
  coin: string | TransactionObjectArgument
  amountRaw: bigint | number | string
  recipient: string
}

/** Split `amountRaw` from an EVE coin and transfer it to `recipient`. */
export function transferEve(tx: Transaction, args: TransferEveArgs): void {
  const coin = typeof args.coin === 'string' ? tx.object(args.coin) : args.coin
  const [toSend] = tx.splitCoins(coin, [args.amountRaw])
  tx.transferObjects([toSend], args.recipient)
}

/** `EveTreasury` type (original package id). */
export function eveTreasuryType(config: WorldConfig): string {
  return eveCoinType(config).replace(/::EVE$/, '::EveTreasury')
}

/** `AdminCap` type (original package id). */
export function eveAdminCapType(config: WorldConfig): string {
  return eveCoinType(config).replace(/::EVE$/, '::AdminCap')
}

export interface TransferFromTreasuryArgs {
  treasury: string
  adminCap: string
  amountRaw: bigint | number | string
  recipient: string
}

/** Admin: move `amountRaw` EVE from the treasury to `recipient`. */
export function transferFromTreasury(
  tx: Transaction,
  config: WorldConfig,
  args: TransferFromTreasuryArgs,
): void {
  tx.moveCall({
    target: `${currencyPackage(config)}::EVE::transfer_from_treasury`,
    arguments: [
      tx.object(args.treasury),
      tx.object(args.adminCap),
      tx.pure.u64(args.amountRaw),
      tx.pure.address(args.recipient),
    ],
  })
}
