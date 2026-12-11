# 7. Access Control for Social Play

- **Status:** Proposed

## Motivation

Today a Creation (ship or structure) has one owner: the holder of its owner cap
(`AccessCap`). The cap sits on the owner's Character and is borrowed for every
owner action. That works for a single player, but sharing is hard:

- To let anyone else refuel, switch power or move cargo, the owner has to hand
the cap to a custom contract (a DAO or vault) that lends it out by its own
rules. Every group needs custom code.
- A cap sent to such a contract is stuck: only an Entity that has its own cap
can lend a parked cap today.
- Game actions check "is this the owner?" directly, so there is no way to say "these  
ten people may refuel, only I may change the rules".

This ADR adds **social play out of the box** (shared lists that a tribe/org can use  
on many Creations) while keeping the owner cap model, and lets builders extend  
the same rails with their own rules.

## Summary

Five ideas:

| Idea                              | In plain words                                                                                                                                                                              |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Owner**                         | The builder at first, then whoever claimed it. On chain: whoever holds the Creation's current owner cap. The owner can always do everything. An abandoned Creation has no owner until someone claims it. |
| **Manifest**                      | A shared object holding one list of characters, e.g. a tribe's *members*. Its author creates it and keeps it up to date, e.g. a tribe officer. It is not part of a Creation: one manifest can be used by many Creations, and a tribe makes one per role (*members*, *haulers*). |
| **Permission**                    | A name for a kind of action: switch the grid, run a module, refuel, move cargo, and so on. Actions ask for a permission instead of "the owner".                                             |
| **Policy**                        | Settings on each Creation: which manifest it follows (its main manifest), optional rules per permission or per action, an **open** switch that lets anyone do what has no rule (never claim). |
| **Rule**                          | What someone other than the owner must meet for a permission: by default "be on the main manifest"; it can also be another manifest, "anyone", or a builder's own check.        |

Who can do what by default:

| Action | Who |
|---|---|
| Refuel, switch power and modules, move cargo | The owner and everyone on the main manifest (or the manifest set for that action) |
| Edit a manifest | Whoever holds that manifest's cap (its author) |
| Delete a manifest | Its author or an admin |
| Choose the Creation's manifest, set rules, set open | Owner only |
| Dock at the Creation | The owner and everyone on the main manifest (or the manifest set for docking); anyone if open or Abandoned |
| Use a module with a modal (Refinery, Printer, Nursery, Nest...) through the docking clamp | The owner and everyone on the main manifest, action by action (or the manifest set for that action); anyone if open or Abandoned |
| Release, recall, abandon | Owner only, from the game client (sponsored) |
| Claim (become owner) | Released: a character on the main manifest (anyone, with no manifest attached). Abandoned: any character. Never through open. The game server checks this and claims as admin |
| Install, uninstall, destroy, merge, split, undock | The game server. It decides who may ask (e.g. merge only if you own both); the chain trusts it |

Key behaviours:

- **Ownership moves only through the owner.** The owner releases the Creation
so a character on the main manifest can claim it, or abandons it so any character
can. Nobody takes an Owned Creation.
- **Three states.** Owned, Released and Abandoned. An Owned or Released Creation
has an owner, who keeps the cap until a claim mints a new one to someone else.
- **Abandon drops the owner.** The owner cap stops working at once, so the old
owner has no rights left. Anyone may then use the Creation, whatever rules it
has; nothing switches it back, and any character can claim it.
- **The manifest stays.** Changing owner keeps the manifest and rules attached
until the owner replaces them.
- **The owner always wins.** Removing the owner from the manifest doesn't take
their Creation away.
- **One main manifest per Creation.** A Creation follows one main manifest; a
rule can point one permission or action at another manifest (e.g. *haulers* for
cargo). A new owner swaps the main manifest with one change.
- **Per-action rules win.** A rule for one action beats the permission's rule,
and both beat the Creation-wide settings (open and the main manifest). Only the
owner and an Abandoned Creation come first.
- **The chain records no Shell.** Shells still exist in game; only the owner's go
into a Creation's Command Modules, and the game server enforces that. The chain
records no Shell and no Command Module. Nothing shuts down when a player
leaves: modules run while fuel and power allow. Dark/Cold means no power.
- **Every Creation has a policy.** `entity::new` adds it to every entity, so
none can exist without one and it can't be uninstalled.

### End-to-end flows

**1. Build and share with a tribe**

```mermaid
sequenceDiagram
    participant Officer as Player (Officer)
    participant Builder as Player (Member)
    participant Game as Game server
    participant Chain as Creation (chain)
    participant List as Tribe manifests

    Officer->>List: create manifests: members, haulers
    Builder->>Game: build Creation
    Game->>Chain: build + policy (no manifest), owner cap to Player(Member)
    Builder->>Chain: attach members as main manifest (Member is on it or its author)
    Builder->>Chain: cargo -> haulers manifest
    Note over Chain,List: Creation now follows the tribe manifests
    Officer->>List: add or remove a member
    Note over Chain,List: applies at once to every Creation using the manifest
```

**2. A member turns the grid on**

```mermaid
sequenceDiagram
    participant Member
    participant Chain as Creation
    participant List as Manifest

    Member->>Chain: interact("operate_grid")
    Chain-->>Member: Request [sign SwitchGrid]
    Member->>Chain: resolve(policy)
    Chain-->>Member: Request [be on the main manifest]
    Member->>List: verify_character(member, character cap)
    Member->>Chain: complete request, grid on
```

The owner skips the list: they borrow the owner cap from their Character and
present it instead (`verify_owner`).

**3. Release and claim**

```mermaid
sequenceDiagram
    participant Owner
    participant Next as Another member
    participant Game as Game server
    participant Chain as Creation

    Owner->>Game: press "Release" (in game)
    Game->>Chain: access::release, owner cap, sponsored by game
    Note over Chain: Policy.status = Released
    Next->>Game: board or place a Shell (in game)
    Game->>Game: check status = Released and Next is a character on the main manifest
    Game->>Chain: one admin tx: mint_access to Next's Character (replaces the old cap), settle_claim
    Note over Chain: Next owner, can keep or replace the manifest
```

**4. Abandon and claim**

```mermaid
sequenceDiagram
    participant Owner
    participant Anyone
    participant Game as Game server
    participant Chain as Creation

    Owner->>Game: press "Abandon" and confirm (in game)
    Game->>Chain: access::abandon, owner cap, sponsored by game
    Note over Chain: Policy.status = Abandoned (anyone may use it), no owner: the old cap is stale
    Anyone->>Game: board or place a Shell (in game)
    Game->>Game: check status = Abandoned and Anyone is a character
    Game->>Chain: one admin tx: mint_access to Anyone's Character (replaces the old cap), settle_claim (status = Owned)
```

**5. Creation lifecycle**

```mermaid
stateDiagram-v2
    [*] --> Owned: build (owner cap to the builder)
    Owned --> Owned: hand over (cap transfer)
    Owned --> Released: release
    Released --> Owned: recall
    Owned --> Abandoned: abandon
    Released --> Abandoned: abandon
    Released --> Owned: claim by a manifest member (game server)
    Abandoned --> Owned: claim by anyone (game server)
```

**6. A tribe or DAO runs the manifest**

```mermaid
sequenceDiagram
    participant Officer
    participant QM as Quartermaster
    participant DAO as Tribe contract (holds both manifest caps)
    participant M as Tribe manifests (members, haulers)
    participant Bob as Bob (hauler)
    participant Game as Game client
    participant C as Member A's Creation

    Note over C,M: Creation follows the tribe manifests: main = members, cargo = haulers
    Officer->>DAO: add Alice to members
    DAO->>DAO: check: Officer may edit members
    DAO->>M: add Alice to members
    QM->>DAO: add Bob to haulers
    DAO->>DAO: check: Quartermaster may edit haulers
    DAO->>M: add Bob to haulers
    Bob->>Game: move cargo into Member A's Creation
    Game->>M: is Bob on haulers?
    M-->>Game: yes
    Game->>C: cargo moved
    Note over M,C: the same edits apply at once to every Creation following these manifests
```

The tribe contract holds each manifest's cap and decides who may edit which
one (here: officers edit *members*, the quartermaster edits *haulers*; it could
also be a vote). The game only checks the list. Each member chooses to follow
the tribe manifests on their own Creation, and can switch away. A group that
needs to control the Creation itself (so a member can't switch away) holds the
owner cap in its contract and lends it out by its own rules.

## Scope

**In scope:** owner cap kept as the ownership proof; shared manifests; named
permissions on power and inventory actions; per-Creation policy with rules and
the open switch; release, recall, hand-over, and claim by the game server; letting any
object hold and lend the owner cap; views and events.

**Out of scope (later):** builder rules on actions the game client builds
(refuel, game cargo); owner-only rules per action; a contract replacing the
owner cap entirely; private lists; time-limited and delegated access.

## On-chain design

All new code lives in `core`, which power, inventory and creation already
depend on.

### Data model

```move
// core::manifest — one shared list
public struct Manifest has key {     // shared, usable by many Creations
    id: UID,
    version: u64,
    cap_id: ID,
    name: String,                    // e.g. "members", "haulers"
    characters: Table<ID, bool>,     // character entity ids
    roster_version: u64,             // +1 on every remove_characters call
}
public struct ManifestCap has key, store { id: UID, manifest_id: ID }   // holder = author

// core::policy — on every entity, added by entity::new; core::access edits it
public struct Policy has store {
    version: u64,
    open: bool,                                      // anyone meets a permission that has no rule
    status: Status,                                  // Owned (default), Released or Abandoned
    manifest: Option<ID>,                            // the main manifest; none = owner only
    rules: VecMap<RuleKey, vector<Requirement>>,     // at most 100 keys; no access or Member requirements
}
public enum Status has copy, drop, store { Owned, Released, Abandoned }
public struct RuleKey has copy, drop, store {
    permission: ascii::String,                       // type name, with_original_ids
    action: Option<String>,                          // none = every action
}

// core::access — the permission requirement
public struct Access(TypeName) has drop;             // pushed by access::requirement<P>()
```

- **The manifest cap is the author's key.** An officer keeps it in their wallet;
handing the manifest over is a transfer; a DAO stores it inside its own object
and decides who may edit.
- **One list per manifest.** A tribe with roles makes one manifest per role.
- **Deleting a manifest.** Its author or an admin can delete it. Creations that
used it stop letting its members in: what it covered falls back to the owner
until the owner picks another manifest. An open Creation still lets everyone in,
except where an action was tied to the deleted manifest. Content encrypted for
its members can no longer be opened.
- **Roster version.** Each `remove_characters` call adds one to `roster_version`;
adding characters leaves it unchanged. An extension that encrypts with Seal can tie its
key id to `manifest_id || roster_version`, so removed characters cannot decrypt
anything encrypted after their removal.
- **A list rule** is `[Member(manifest_id)]`. It can name any manifest the owner
could attach (one they authored or are on), not only the main one.
- **Permission names** are stored as type-name strings, so `resolve` can look a
rule up from the popped requirement without knowing `P`.
- **Ownership state** is `Policy.status`: Owned (default), Released or
Abandoned. An Owned or Released Creation has an owner, the cap holder;
`abandon` clears the entity's current cap, so an Abandoned one has none.
Ownership otherwise changes only at a claim or a hand-over.
- `Request` gains `action: Option<String>` (set by `entity::interact`) so a
rule can target one named action.
- **Owner-only actions skip the policy.** Policy edits, `release` and `recall`
require the owner cap directly. .
- **A member proves who they are** with their Character's current cap, held in
their wallet or borrowed from a vault.

### Permissions

Each module defines its permission types; its handlers push the permission
instead of `owner_requirement()`.

| Permission | Guards | Built by |
|---|---|---|
| `SwitchGrid` | `set_power_grid` | any app |
| `OperateGenerator` | `set_generator`, `set_generator_fuel_type` | any app |
| `OperateFuelBay` | `set_fuel_bay` | any app |
| `OperateModule` | `set_desired_state`, `set_priority` | any app |
| `CargoIn` / `CargoOut` | `deposit*` / `withdraw*` between Creations | any app |
| `Refuel` | `deposit_fuel`, `deposit_fuel_item` | game client (sponsored) |
| `GameCargoIn` / `GameCargoOut` | moving items between the game and the Creation | game client (sponsored) |
| `Dock` | `docking::dock`, the "dock" action on the target | game client (sponsored) |

### How a check resolves

A handler pushes `Access(P)` and either the owner presents the owner cap (`verify_owner`), or
`access::resolve` replaces it with the rule:

```mermaid
flowchart TD
    A[Action needs permission P] --> O{Owner cap presented?}
    O -- yes --> Pass[Pass]
    O -- no --> Ab{Abandoned?}
    Ab -- yes --> Pass
    Ab -- no --> R1{Rule for P + this action?}
    R1 -- yes --> Use[Push that rule]
    R1 -- no --> R2{Rule for P?}
    R2 -- yes --> Use
    R2 -- no --> Open{Policy open?}
    Open -- yes --> Pass
    Open -- no --> M{Main manifest set?}
    M -- yes --> Mem[Push: be on the main manifest]
    M -- no --> Refuse[Refuse: owner only]
```

A rule always beats the Creation-wide settings: a rule for one action beats the
permission's rule, and both beat `open` and the main manifest. So an owner can
open a Creation and still keep one action to a list. Only the owner and an
Abandoned Creation come first: once abandoned, anyone may use it whatever rules
the old owner left.

A rule is pushed as it is, never skipped. The game client can only build "anyone"
(`[]`) or single-list (`[Member(manifest_id)]`) checks, so a builder rule on refuel
or game cargo leaves that action to the owner in game; it never widens access.
Open never covers claim or owner-only actions.

`Dock` is checked on the Creation being docked to. The game server registers a
"dock" admin action holding `docking::dock_requirement()` on each Creation; the
pilot signs, `docking::dock` records both sides and then requires `Dock` and the
game sponsor, which stands in for the docking side. The admin-signed
`entity::dock` stays as a game-server override, and `undock` needs no permission.
As with refuel, a builder rule on `Dock` leaves docking to the owner in game.

### Actions

| Who                               | Can                                                                                                                       |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| Owner                             | Choose the main manifest, point a permission or action at another manifest, set other rules, open the Creation to everyone|
| Owner + game server               | `release`, `recall`, `abandon` (built by the game client, game-sponsored)                                                 |
| Anyone `Dock` allows + game server | Dock through the "dock" action (game-sponsored)                                                                          |
| Manifest author (cap holder)      | Create a manifest, rename it, add or remove members, delete it                                                            |
| Member                            | Prove they are on a manifest with their Character's current cap                                                          |
| Game server (admin)               | Force a dock (`entity::dock`), undock, detach a section (fresh policy, no owner), merge, claim, delete a manifest |
| `entity::new`                     | Add the policy to every entity                                                                                            |

Attaching a manifest, as the main one or in a rule, needs its author (cap
holder) or a character on it. Replacing or detaching the main manifest changes
only the main manifest; rules that name a manifest stay until the owner clears
them, even after that manifest is deleted. Anyone in a request satisfies a permission with `access::verify_owner`
(owner cap) or `access::resolve` (the rule).

Every handler ships a `*_template` for PTB discovery (see
[0002](0002-modular-architecture.md)).

### Rules

**Access**

- The owner always passes; ownership comes from the cap, not a list.
- A rule is all-of; an empty rule means anyone. Rules and the manifest survive
a change of owner.
- The owner attaches a manifest, as the main one or in a rule, that they
authored or are on.
- A rule for one action beats the permission's rule, which beats `open` and the
main manifest. Only the owner and an Abandoned Creation come first.
- Modules keep running while fuel and power allow, and cargo moves while its inventory is online.

**Ownership**

- The owner is the holder of the current cap. It changes by hand-over (cap
transfer, status kept) or a claim; 
- Claim (game server, one admin transaction): Released → a character on the main
manifest (anyone with no manifest); Abandoned → any character;
first claim wins. `mint_access` to the claimant + `settle_claim` (status back to
Owned).

**Structure** (game server, admin)

- Detach: the new section starts with a fresh policy from `entity::new` and no
owner cap, whatever the source's owner or status (an Abandoned source too). It
stays ownerless, so no permission passes, until the game server claims it for
someone with `mint_access`; there is no status to settle.
- Detach and merge: a section moved into another Creation follows that
Creation's owner and policy.
- Merge: only Creations the owner owns, or one claimed in the merge. The absorbing
Creation keeps its owner and policy. The absorbed Creation is deleted, so its
cap can't be checked against it: the Character's owner deletes any parked cap
with `entity::destroy_parked_access`.
- `access::migrate` copies one entity's policy onto another. No flow uses it
yet; it is kept for one that should carry a policy across.

### Builder extensions

| Builders can | How |
|---|---|
| Hold the owner cap in a vault, DAO or multisig | Send it to their object; lend it with `access_cap::receive` and a return-only receipt; it must lend the cap for release, recall or abandon, so nobody takes the Creation without it |
| Add their own checks (roles, votes, tokens, limits) | Owner sets them as a permission's rule, for every action or one named action |
| Add permissions for their own components | Push `access::requirement<MyPerm>()`; the same policy governs it |
| Run manifests from a contract | Keep each manifest's cap in their object (one manifest per role); decide who may edit which; edit after a vote, role change or token check |
| Add owner-enabled actions | `entity::enable_action` with their own requirements |
| Follow Creations, not owners | Views and events for owner, manifest, rules, open switch and ownership state |

## Alternatives considered

| Option | Verdict | Why |
|---|---|---|
| One cap per action | Rejected | Only one holder per action, so many members can't share a right |
| Tribe holds the owner cap, members borrow it by role | Left to builders | Every borrow writes one shared object, and the borrower gets every owner right |
| Several named lists in one manifest | Later | One swap changes every list, but it needs list ids, a main-list pointer and rule clean-up on replace|
| Wallet addresses as manifest entries | Later | Only bots acting from an outside app use them, and a builder rule covers that; addable as a dynamic field |
| Author proves edits with their Character's cap | Rejected | Only the admin creates Entities, so a contract couldn't be an author |
| A list stored on each Creation | Rejected | A tribe edits every Creation on each join or leave |
| A contract replaces the owner cap | Later | Needs a game decision; a claim still resets it |
| Separate settings for game-client actions | Later | One rules map gives the same protection with fewer functions |

## Future direction

This ADR keeps the first version small. Later steps build on the same model:

- **Authorship with proof:** hand a manifest to a specific character, or to a
contract that agrees, instead of transferring the manifest cap.
- **Grouped lists:** several named lists in one manifest, so a new owner swaps
them all at once. Additive: lists as dynamic fields on `Manifest` and a new
requirement type for them.
- **Builder rules on game-client actions:** refuel, game cargo and docking run builder
checks through PTB templates and a sponsor allowlist.
- **A contract as owner:** a contract replaces the owner cap entirely, or keeps
custody when a released Creation is claimed (the new cap goes back to the
contract).

## Open questions

1. Builder rules on refuel, game cargo and docking: needs the game server to sponsor
   builder calls safely (templates plus an allowlist). 
2. Which in-game actions are shared and which are owner-only is game design's
   call. The chain only enforces sharing for actions that are on chain.

## Consequences

**Easier:** players share Creations without code; one tribe manifest serves many
Creations and updates everywhere at once; builders reuse the same policy for
their own rules, permissions and lists; the owner cap can live in any contract.

**Harder:** every owner-gated handler moves to a named permission; frequent removals need a transaction (a list is stale
until edited); the game server still checks what the chain can't see.
