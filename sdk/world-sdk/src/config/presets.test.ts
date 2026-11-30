import { beforeEach, describe, expect, it, vi } from 'vitest'

const readFileSync = vi.fn()
vi.mock('node:fs', () => ({ readFileSync }))

const { getWorldConfig } = await import('./presets.js')

const ref = { id: '0x1', type: 'x::m::S' }

describe('getWorldConfig', () => {
  beforeEach(() => readFileSync.mockReset())

  it('rejects a manifest with only MVR records', () => {
    readFileSync.mockReturnValue(JSON.stringify({ mvr: {} }))
    expect(() => getWorldConfig('live')).toThrow(/not deployed yet/)
  })

  it('rejects a manifest missing a core shared object', () => {
    readFileSync.mockReturnValue(
      JSON.stringify({ chainId: 'c', sharedObjects: { objectRegistry: ref } }),
    )
    expect(() => getWorldConfig('uat')).toThrow(/sharedObjects.adminAcl/)
  })

  it('returns a complete manifest', () => {
    readFileSync.mockReturnValue(
      JSON.stringify({
        chainId: 'c',
        sharedObjects: { objectRegistry: ref, adminAcl: ref },
      }),
    )
    expect(getWorldConfig('dev')).toMatchObject({ env: 'dev', chainId: 'c' })
  })
})
