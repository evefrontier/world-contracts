/**
 * Transfer EVE from the EveTreasury to a recipient, signed by the AdminCap holder (SUI_PRIVATE_KEY).
 *
 * Usage:
 *   ENV=dev RECIPIENT=0x... AMOUNT=1000 pnpm --filter @evefrontier/world-sdk transfer:eve-treasury
 * AMOUNT is whole EVE tokens (9 decimals). DRY_RUN=1 checks everything and stops before sending.
 */
import { Transaction } from '@mysten/sui/transactions'
import { isValidSuiAddress, normalizeSuiAddress } from '@mysten/sui/utils'
import 'dotenv/config'
import { signAndExecute } from '../src/client.js'
import {
  eveAdminCapType,
  eveTreasuryType,
  transferFromTreasury,
} from '../src/packages/currency.js'
import { loadScriptContext } from './context.js'

const SCALE = 10n ** 9n

function fail(message: string): never {
  console.error(message)
  process.exit(1)
}

async function main(): Promise<void> {
  const recipientIn = process.env.RECIPIENT?.trim() ?? ''
  const amountStr = process.env.AMOUNT?.trim() ?? ''
  const dryRun = process.env.DRY_RUN === '1'

  if (!isValidSuiAddress(recipientIn)) fail('RECIPIENT must be a Sui address.')
  const recipient = normalizeSuiAddress(recipientIn)
  if (!/^\d+$/.test(amountStr) || BigInt(amountStr) <= 0n) {
    fail('AMOUNT must be a positive whole number of EVE tokens.')
  }
  const amountRaw = BigInt(amountStr) * SCALE

  const { deployEnv, config, client, keypair } = loadScriptContext()
  const sender = keypair.getPublicKey().toSuiAddress()

  const owned = async (type: string): Promise<string> => {
    const res = await client.listOwnedObjects({ owner: sender, type, limit: 2 })
    if (res.objects.length !== 1) {
      fail(
        `Expected one ${type} owned by ${sender}, found ${res.objects.length}.`,
      )
    }
    return res.objects[0].objectId
  }
  const treasury = await owned(eveTreasuryType(config))
  const adminCap = await owned(eveAdminCapType(config))

  // EveTreasury BCS: id (32-byte UID) then balance (u64, little-endian).
  const { object } = await client.getObject({
    objectId: treasury,
    include: { content: true },
  })
  const content = object.content
  if (!content || content.length < 40) fail('Could not read treasury content.')
  const balance = new DataView(
    content.buffer,
    content.byteOffset + 32,
    8,
  ).getBigUint64(0, true)
  console.log(`Env:       ${deployEnv}`)
  console.log(`Treasury:  ${treasury} (${balance / SCALE} EVE)`)
  console.log(`AdminCap:  ${adminCap}`)
  console.log(`Transfer:  ${amountStr} EVE -> ${recipient}`)
  if (balance < amountRaw) fail('Insufficient treasury balance.')

  if (dryRun) {
    console.log('DRY_RUN=1: not sent.')
    return
  }

  const tx = new Transaction()
  transferFromTreasury(tx, config, { treasury, adminCap, amountRaw, recipient })
  const result = await signAndExecute(client, {
    signer: keypair,
    transaction: tx,
  })
  console.log('Digest:', result.digest)
}

main().catch((e) => {
  console.error(e)
  process.exit(1)
})
