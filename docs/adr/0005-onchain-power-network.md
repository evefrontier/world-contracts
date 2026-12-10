# 5. On-Chain Power Grid

- **Status:** Proposed

## Motivation

A Creation (ship, structure, anything a player builds) has to manage power: fit
generators, burn fuel, and make sure every module that needs power actually
gets it. Today that bookkeeping only happens inside the game client. Moving it
on-chain enables builders to:

- Automate power management across modules through contracts, instead of only
through the game client.
- Make fuel choice a real economic decision: track what is actually spent and
let better fuel last longer.
- Budget fittings arithmetically against a known power ceiling, instead of
guessing.
- Store which modules the owner wants online, and grant power only when the
grid can carry them.
- Write their own shed order, and catch an overload before it happens.

The chain owns module online state and the power rules; the game server follows
the chain. See [Scope](#scope).

## Summary

A Creation has one power grid. The grid is installed first. Installing a
generator, fuel bay, or module connects to it.

- **Fuel bays** each hold one stack of one fuel type: amount, impulse,
containment burden, volatility and thermal inefficiency. A bay locks to the type
of its first deposit until it runs dry. A bay is online or offline; an offline
bay keeps its fuel and feeds nothing.
- **Pools**: the online bays of one fuel type form that type's pool.
- **Generators** each list the fuels they can burn, in priority order, with a
fuel factor each. A generator burns its preferred fuel while it lasts, else the
next listed one with fuel. The game server sends output and factors; the chain
uses them as given.
- **Modules** draw power from the generators. Each has one online or offline
state. Leap runs on the capacitor; there are no fuel modules.

```mermaid
flowchart LR
    B1[Hydrogen bay, online] --> H[(Hydrogen pool)]
    B2[Hydrogen bay, online] --> H
    B3[Crude bay, online] --> C[(Crude pool)]
    B4[Bay, offline] -.keeps its fuel.-> H
    H --> Gen1[Hydrogen Generator]
    C --> Gen2[Emergency Generator: Crude]
    H --> Warp[Warp: one withdrawal]
    Gen1 --> Ceiling[Power limit]
    Gen2 --> Ceiling
    Ceiling --> Inventory[Inventory: 10 MW]
    Ceiling --> Turret[Turret: 15 MW]
```

A pool's bays burn together, each in proportion to what it holds, so they all
run dry at the same moment. A generator burns its load ÷ its fuel's factor.
Pools run dry at different moments.

The owner sets each power module's **desired state**. It is always stored and
never refused, even with no fuel. The grant is separate:

- **Firm:** every desired-online Firm module draws `power_req`, or none do.
If they don't fit, the grid **trips**: `on` goes false and nothing draws or
burns. Generator, bay and module switches are unchanged. There is no
built-in shed order.
- **Elastic:** takes what is left after Firm in connect order: the first ask
gets its full `power_req`, the next gets what is left, and so on.

A trip happens on an owner action that no longer fits (`regrant`) or when a
pool runs dry (the run-out step in `project`). It stays until the owner calls
`set_power_grid(true)`; refuelling never resets it.
Desired state survives a trip and Power Off, so Power On brings back every
module set to run.

Nothing is written when fuel runs out. Stored state can be out of date; every
view projects it to the current time, trip included. `settle` stores a trip a
run-out caused before the action changes anything, so fuel added in the same
action can't bring power back.

### End-to-end flow

```mermaid
sequenceDiagram
    participant Admin
    participant Owner
    participant Service
    participant Grid as PowerGrid

    Admin->>Grid: install grid, generator, fuel bay, modules
    Owner->>Grid: deposit_fuel(bay)
    Owner->>Grid: set_fuel_bay(online)
    Owner->>Grid: set_generator(online)
    Owner->>Grid: set_power_grid(on)
    Owner->>Grid: set_desired_state(Inventory, online)
    Grid-->>Owner: DrawChanged(Inventory, 10)

    Owner->>Grid: set_generator_fuel_type(Emergency, Crude)
    Note over Grid: preferred fuel, then the next listed one when it runs dry

    Service->>Grid: admin_set_generator_output_and_fuels(gen, output, fuels, factors)

    Service->>Grid: withdraw_fuel(type, bay?, warp cost)
    Note over Grid: one bay if given, else the pool. All or nothing: an abort means no warp

    Admin->>Grid: siphon(bay, quantity)
    Note over Grid: FuelSiphoned carries the stack's values
```

A consuming action checks a grant with `online_requirement`. The grid settles,
then aborts unless the module holds at least `draw` of `draw_kind`:

```move
public fun online_requirement(module_id: u64, draw: u64, draw_kind: DrawKind): Requirement {
    requirement::from_config(
        option::some(component_id()),
        OnlineRequirement { module_id, draw, draw_kind },
    )
}
```

## Scope

**In scope:**

- One `PowerGrid` per Creation, installed before any power component.
- Fuel bays with one fuel type each, their own fuel and online state; per-type
pools with proportional burn.
- Generators burning one fuel type at a time, at the output and factors the game server sends.
- Power modules (Firm, Elastic).
- Warp (and later jump) fuel as one all-or-nothing withdrawal from one pool.
- Power On/Off. Switching needs only the permission; a Creation keeps running
while fuel and power allow, with nobody aboard.
- A removed bay keeps its fuel until it is reinstalled.
- An owner pre-filter requirement that rejects a switch-on that would overload.
- Lazy settlement and projected views.

**Out of scope:**

- Cross-Creation power sharing.

## On-chain design

### Data model

#### `PowerGrid`

```move
public struct PowerGrid has store {
    on: bool,
    last_settled_ms: u64,
    generators: VecMap<u64, GeneratorState>,
    bays: VecMap<u64, FuelBayState>,
    stashed: VecMap<u64, Fuel>,      // fuel of uninstalled bays, by component id
    modules: VecMap<u64, ModuleState>,
}

public struct FuelBayState has copy, drop, store {
    capacity: u64,                      // volume, nano-m³
    containment_rating: u64,            // set at install; stored only
    online: bool,
    fuel: Fuel,
}

public struct Fuel has copy, drop, store {
    fuel_type: Option<u64>,             // None while empty
    quantity: u64,                      // in stored state: as of last_settled_ms, not live
    impulse: u64,
    containment_burden: u64,            // stored, not used in burn
    volatility: u64,
    thermal_inefficiency: u64,          // stored for siphon and off-chain heat
    unit_volume: u64,                   // m³ per kg (1 / density), blended by mass
}

public struct ModuleState has copy, drop, store {
    module_spec: ModulePowerSpec,
    desired_online: bool,
    active_draw_at_last_settled: u64,   // MW granted, at SCALE
}

public enum DrawKind has copy, drop, store { Firm, Elastic }
```

#### `Generator`

```move
public struct GeneratorState has copy, drop, store {
    fuel_type: u64,                     // preferred, one of its fuels
    selectable_fuel_types: vector<u64>, // fuels: [type, factor, type, factor, ...], priority order
    max_output_mw: u64,                 // at SCALE, so fractional MW fits
    impulse_limit: u64,                 // 0; states written before fuel factors only
    volatility_limit: u64,              // 0 marks the fuels encoding above
    online: bool,
}
```

Fuel factors shipped as a package upgrade, so the layout from before stays.
A state written since has `volatility_limit == 0` and its fuels packed in
`selectable_fuel_types`. An older state (`volatility_limit > 0`) reads as each
selectable type, or only `fuel_type`, at a factor of `impulse_limit`, until the
admin sets its fuels. Read the fuels through `generator_fuel_types` and
`generator_fuel_factors`. New entry points: `grid_generator::install_with_fuels`
and `admin_set_generator_output_and_fuels`. The old `install` and
`admin_set_generator_output` stay: the first installs every type at a factor of
`impulse_limit`, the second changes output only.



### Client & PTB discovery

There is no run-out event on chain; off chain services computes run-out from the views.

- `projected_snapshot`: the whole grid now in one read, from one projection:
  whether it is on, capacity and use, every pool, bay, module
  (state, status, draw) and Generator (state, status, output), and the stashed
  fuel of every uninstalled bay. Each view below
  runs the projection again, so reading them one by one costs one projection
  each.
- `projected_fuel`, `projected_bays`: fuel now, in total and per bay.
- `projected_pools`: each pool now, by type, with its run-out time if grants hold
  and its burn rate now. Every rate is constant until the earliest run-out or the
  next change to the grid, so a client can drain a gauge between reads without
  reading again. The rate is the one a settle at that moment would use, so it can
  move by a rounding unit between reads; it is rounded up, so the run-out time
  is the real end.
- `projected_module_states`: every module now, draws projected.
- `generator_burning_type`: the fuel type a Generator burns now, after any
  fall-back; the snapshot's `fuel_type` is only the preferred one.
- `projected_status`: power limit, `used_mw`, online module ids.
- `module_state`: one module as of the last settle.

Builders run their own shed order by reading these views (`capacity_mw`,
`desired_firm_mw`, each module's `power_req`, `draw_kind` and `priority`) and
switching modules in one owner PTB, for example granting Firm modules in
priority order and skipping any that no longer fit. 

## Consequences

**Harder / deferred:** stored state lags until the next mutating action. One  
Firm module that doesn't fit turns every power module off unless the owner adds  
the pre-filter. A generator moves to its next listed fuel by itself.

