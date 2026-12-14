---
description: "Guidelines for building Sui Move contracts (modular Entity/Component/Action/Request/Requirement architecture)"
applyTo: "**/*.move"
---

# Sui Move Code Guidelines

**The authoritative conventions live in [`docs/move-conventions.md`](../../docs/move-conventions.md).**
Read it before writing or reviewing `.move` code. For the domain vocabulary see
[`CONTEXT.md`](../../CONTEXT.md); for the design rationale see
[`docs/adr/0002-modular-architecture.md`](../../docs/adr/0002-modular-architecture.md).

Non-negotiables (full detail in the doc above):

- Live code is `contracts/core/`.
- Every `assert!` uses a named `E` + PascalCase `u64` error constant; no bare `abort`.
- `// === Section ===` headers in the canonical order; objects-first, capabilities-second,
  `ctx`/`&Clock` last in signatures.
- Every non-exempt struct field has a getter named after it (no `get_` prefix).
- Authorization is type-driven via `internal::Permit<T>` — never gated on a string/id argument;
  the target component id is read off the requirement, never from handler arguments.
- Every persisted struct carries `version` and asserts `version == VERSION` on entry.
- `Request`/`Frame` are abilities-free hot potatoes minted/consumed only by `core::entity`.
- BCS requirement decode mirrors the encode field order exactly.

## Upgrade compatibility (PRs into `main`)

`main` is deployed with `mode: upgrade`, so every change must be a valid Sui package upgrade
of what is already published. On PRs targeting `main`, flag as **blocking**:

- A `public` function removed, renamed, or with changed parameters, return type, or type
  parameters/constraints. (`public(package)`, private and `entry`-only functions may change.)
- A struct removed, renamed, or with fields added, removed, reordered or retyped, or abilities
  changed. New behaviour needs a new struct or a dynamic field, not a layout change.
- Any change to an existing enum's variants (added, removed, renamed, reordered or retyped).
- A module removed or renamed, or a dependency downgraded.

Also flag, as must-fix:

- Logic that changes how existing objects are read or written without bumping the module's
  `VERSION`, or a `VERSION` bump with no migrate path (a function that moves existing objects
  from the old version, gated by an admin/permit) for objects already on chain.
- A dynamic-field key type or name changed for data already on chain (old entries become
  unreachable).
- Old-version entry points left callable after a bump (each must still assert
  `version == VERSION`).

Ignore these rules on PRs targeting `dev` or other branches: those are republished fresh.

Do **not** flag what tooling handles (`sui move fmt`, compiler warnings); focus on logic,
architecture, authorization, and invariants.
