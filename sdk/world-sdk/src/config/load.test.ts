import { mkdtempSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { deriveObjectID } from '@mysten/sui/utils'
import { describe, expect, it } from 'vitest'
import { deriveObjectId } from '../packages/core.js'
import { eveCoinType } from '../packages/currency.js'
import { loadWorldConfig } from './load.js'

const ORIGINAL = `0x${'1'.repeat(64)}`
const UPGRADED = `0x${'2'.repeat(64)}`
const REGISTRY = `0x${'a'.repeat(64)}`

function writeManifest(packages: Record<string, unknown>): string {
  const path = join(mkdtempSync(join(tmpdir(), 'world-sdk-')), 'world.json')
  writeFileSync(
    path,
    JSON.stringify({
      chainId: 'abc',
      packages,
      sharedObjects: {
        objectRegistry: {
          id: REGISTRY,
          type: 'x::object_registry::ObjectRegistry',
        },
        adminAcl: { id: REGISTRY, type: 'x::admin_service::AdminACL' },
      },
    }),
  )
  return path
}

describe('loadWorldConfig after an upgrade', () => {
  const config = loadWorldConfig(
    writeManifest({
      core: { originalId: ORIGINAL, publishedAt: UPGRADED },
      currency: { originalId: ORIGINAL, publishedAt: UPGRADED },
    }),
  )

  it('calls the upgraded package but types use the original id', () => {
    expect(config.packageOverrides?.core).toBe(UPGRADED)
    expect(config.packageOriginalIds?.core).toBe(ORIGINAL)
    expect(eveCoinType(config)).toBe(`${ORIGINAL}::EVE::EVE`)
  })

  it('derives object ids from the original package id', () => {
    const id = deriveObjectId(config, { id: 7n, tenant: 't' })
    const other = deriveObjectId(
      { ...config, packageOriginalIds: { core: UPGRADED } },
      { id: 7n, tenant: 't' },
    )
    expect(id).not.toBe(other)
    expect(id).toBe(
      deriveObjectID(
        REGISTRY,
        `${ORIGINAL}::entity_key::EntityKey`,
        // EntityKey { id: u64 = 7, tenant: string = "t" }
        new Uint8Array([7, 0, 0, 0, 0, 0, 0, 0, 1, 116]),
      ),
    )
  })

  it('falls back to publishedAt when originalId is absent', () => {
    const legacy = loadWorldConfig(
      writeManifest({ core: { publishedAt: UPGRADED } }),
    )
    expect(legacy.packageOriginalIds?.core).toBe(UPGRADED)
  })
})
