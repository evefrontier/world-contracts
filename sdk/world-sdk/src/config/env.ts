import type { Env, Network, WorldConfig } from './types.js'

export const MVR_ORG = '@evefrontier'

export type MvrMode = 'overrides' | 'registry'

export interface EnvProfile {
  network: Network
  mvrMode: MvrMode
  suffix: string
}

// Record keyed by Env: a new env variant fails to compile until added here.
const ENV_PROFILES: Record<Env, EnvProfile> = {
  local: { network: 'localnet', mvrMode: 'overrides', suffix: '' },
  dev: { network: 'testnet', mvrMode: 'registry', suffix: '-dev' },
  uat: { network: 'testnet', mvrMode: 'registry', suffix: '-uat' },
  ptu: { network: 'testnet', mvrMode: 'registry', suffix: '-ptu' },
  test: { network: 'testnet', mvrMode: 'registry', suffix: '-test' },
  // testnet until mainnet launch; keep in step with LIVE_NETWORK in scripts/lib.sh.
  live: { network: 'testnet', mvrMode: 'registry', suffix: '' },
}

export function envProfile(env: Env): EnvProfile {
  return ENV_PROFILES[env]
}

// e.g. mvrName("dev", "core") -> "@evefrontier/world-core-dev"
// currency is special-cased: mvrName("dev", "currency") -> "@evefrontier/currency-dev"
// An MVR name cannot contain `_`, so underscores in the package name become hyphens.
export function mvrName(env: Env, pkg: string): string {
  if (pkg === 'currency') {
    return `${MVR_ORG}/currency${envProfile(env).suffix}`
  }
  const slug = pkg.replace(/_/g, '-')
  return `${MVR_ORG}/world-${slug}${envProfile(env).suffix}`
}

/** Package id for type tags and derived ids: the original id if known, else the override. */
export function typePackageId(
  config: WorldConfig,
  pkg: string,
): string | undefined {
  return config.packageOriginalIds?.[pkg] ?? config.packageOverrides?.[pkg]
}
