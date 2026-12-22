/// Power grid component: one per Creation, at a well-known slot. Owns the fuel
/// bays and their fuel, capacity, the connected modules and their grants.
/// Modules, generators and fuel bays connect when installed and disconnect when
/// uninstalled. Online bays burn together, each in proportion to what it holds.
/// Grants are derived from each module's desired state and the live capacity at
/// every settle. If desired Firm need exceeds capacity, the grid trips: `on`
/// goes false and stays false until the owner switches it on. Fuel bays live in `grid_fuel`, generator state in
/// `grid_generator`, and connect, disconnect and desired state in `grid_load`.
/// Burn math lives in `fuel_math`. Every mutating path settles before it changes
/// state. Power (MW), bay capacity, fuel quantity and fuel stats are fixed
/// point at `fuel_math::scale`, so a short settle still burns a fraction.
/// See `docs/adr/0005-onchain-power-network.md`.
module power::power_grid;

use core::{
    access,
    admin_service,
    component::{Self, Component},
    entity::Entity,
    request::{Request, Frame},
    requirement::{Self, Requirement}
};
use power::{fuel_math, generator};
use std::{internal::Permit, string::{Self, String}};
use sui::{bcs, clock::Clock, event, vec_map::{Self, VecMap}};

// === Errors ===

#[error(code = 0)]
const EWrongVersion: vector<u8> = b"PowerGrid component version does not match the package version";
#[error(code = 1)]
const EComponentMissing: vector<u8> = b"PowerGrid component is not installed on this entity";
#[error(code = 2)]
const EAlreadyOn: vector<u8> = b"Power grid is already on";
#[error(code = 3)]
const EAlreadyOff: vector<u8> = b"Power grid is already off";
#[error(code = 4)]
const EModulesConnected: vector<u8> = b"Power grid still has modules connected";
#[error(code = 5)]
const EPowerSourcesPresent: vector<u8> = b"Power grid still has generators or fuel bays";
#[error(code = 6)]
const EGridState: vector<u8> = b"Power grid on/off state does not match the requirement";
#[error(code = 7)]
const EFuelBelowMin: vector<u8> = b"Fuel quantity is below the requirement";
#[error(code = 8)]
const EImpulseBelowMin: vector<u8> = b"Fuel impulse is below the requirement";
#[error(code = 9)]
const ECapacityBelowMin: vector<u8> = b"Rated capacity is below the requirement";
#[error(code = 10)]
const EUsedAboveMax: vector<u8> = b"Used power is above the requirement";
#[error(code = 11)]
const EModuleNotConnected: vector<u8> = b"Module is not connected to this power grid";
#[error(code = 12)]
const EFuelBayNotConnected: vector<u8> = b"Fuel bay is not connected to this power grid";
#[error(code = 13)]
const EUnknownDrawKind: vector<u8> = b"Unknown draw kind";
#[error(code = 14)]
const EFuelStashed: vector<u8> = b"Power grid still holds stashed fuel of uninstalled bays";
#[error(code = 15)]
const EWouldOverload: vector<u8> =
    b"Desired Firm power would exceed the online generators' output and trip the grid";
#[error(code = 16)]
const EDuplicateModule: vector<u8> = b"Module is listed more than once";
#[error(code = 17)]
const ELengthMismatch: vector<u8> = b"Batch argument vectors differ in length";
#[error(code = 18)]
const EModuleSpecMismatch: vector<u8> = b"Module's power spec differs from the expected one";
#[error(code = 19)]
const EGeneratorOutputMismatch: vector<u8> =
    b"Generator's rated output differs from the expected one";
#[error(code = 20)]
const EGeneratorNotConnected: vector<u8> = b"Generator is not connected to this power grid";
#[error(code = 21)]
const EDuplicateGenerator: vector<u8> = b"Generator is listed more than once";

// === Constants ===

const VERSION: u64 = 1;
const NAME: vector<u8> = b"power_grid";
/// Above this many ids, `module_idxs` walks the grid once instead of looking
/// each id up. Measured on a 150-module grid, the walk is cheaper from about 14
/// ids; the crossover barely moves with the grid's size, since both grow with it.
const SMALL_BATCH: u64 = 14;
/// Cap on connected modules.
const MAX_CONNECTED: u64 = 200;
/// Cap on installed generators.
const MAX_GENERATORS: u64 = 100;
/// Cap on fuel bays fitted plus stashed on one grid. Uninstalling or refitting a
/// bay keeps the total, so only a new bay or an arriving stash can hit it.
const MAX_FUEL_BAYS: u64 = 100;

// === Structs ===

/// Permission to switch the grid on or off (ADR 0007).
public struct SwitchGrid() has drop;

/// Fuel bays, capacity, connected modules and installed generators.
public struct PowerGrid has store {
    /// Power On/Off as of `last_settled_ms`, not live: a trip since then shows only
    /// after the next settle. See `projected_on` for now.
    on_at_last_settled: bool,
    /// Timestamp the bays' fuel was last settled at.
    last_settled_ms: u64,
    /// Connected modules by component id.
    modules: VecMap<u64, ModuleState>,
    /// Installed Generators by component id. At most `MAX_GENERATORS`.
    generators: VecMap<u64, GeneratorState>,
    /// Installed fuel bays by component id. With `stashed`, at most `MAX_FUEL_BAYS`.
    bays: VecMap<u64, FuelBayState>,
    /// Exact fuel of uninstalled bays by component id, until the bay is refitted
    /// here or the service takes it out with `grid_fuel::take_stash`. Stashed
    /// fuel never burns. One entry per bay removed and not yet refitted.
    stashed: VecMap<u64, Fuel>,
}

/// A fuel bay's capacity, online state and fuel, held by the grid.
public struct FuelBayState has copy, drop, store {
    /// Volume in nano-m³ (m³ at `SCALE`). The fuel's volume, its mass times its
    /// blended `unit_volume`, never exceeds it.
    capacity: u64,
    /// At `SCALE`, set at install and fixed. Stored only; deposits are not
    /// checked against it yet.
    containment_rating: u64,
    /// Only online bays feed the grid. An offline bay keeps its fuel.
    online: bool,
    /// As of `last_settled_ms`, not live. See `projected_bays` for now.
    fuel: Fuel,
}

/// A quantity of fuel of one type and its stats, all at `SCALE`. Loading fuel
/// blends the stats by quantity-weighted average, except containment burden,
/// which takes the max. Inside a stored `FuelBayState`
/// the quantity is as of `last_settled_ms`, not live; `projected_bays` gives it now.
public struct Fuel has copy, drop, store {
    /// `None` while empty. Set by the first deposit, cleared when it runs dry.
    fuel_type: Option<u64>,
    quantity: u64,
    impulse: u64,
    /// Stored only; burn ignores it. Blends as the max, not an average.
    containment_burden: u64,
    volatility: u64,
    /// Stored for siphon and off-chain heat.
    thermal_inefficiency: u64,
    /// m³ per kg at `SCALE` (1 / density), from the variant. Blended by mass like
    /// the stats, which is exact because volumes add, and rounded up so the
    /// fuel's volume is never under-counted.
    unit_volume: u64,
}

/// A Generator's fuel type, limits and online state, held by the grid.
public struct GeneratorState has copy, drop, store {
    /// The preferred fuel type: burnt while its pool has fuel. Only
    /// `set_generator_fuel_type` changes it.
    fuel_type: u64,
    /// Types the owner may switch to, in priority order. Empty for a
    /// fixed-type Generator. When the preferred pool is empty it burns the first
    /// listed type whose pool has fuel (`burning_type`).
    selectable_fuel_types: vector<u64>,
    /// Rated output, MW at `SCALE`. The admin can change it with
    /// `grid_generator::admin_set_generator_output`.
    max_output_mw: u64,
    /// Most impulse it can use, at `SCALE`.
    impulse_limit: u64,
    /// Volatility that gives full rated output, at `SCALE`.
    volatility_limit: u64,
    online: bool,
}

/// A connected module: the spec it declared, plus desired state and last-settled grant.
public struct ModuleState has copy, drop, store {
    module_spec: ModulePowerSpec,
    /// Owner intent. Set with `set_desired_state`.
    desired_online: bool,
    /// MW granted at the last settle, at `SCALE`; zero means no grant.
    active_draw_at_last_settled: u64,
}

/// The power spec a module declares at install. Stored inside `ModuleState`;
/// the admin can change its draw later with `grid_load::admin_set_power_spec`.
public struct ModulePowerSpec has copy, drop, store {
    /// MW the module needs to operate, at `SCALE`.
    power_req: u64,
    draw_kind: DrawKind,
    /// Priority group. Stored only; grants ignore it in v1.
    priority: u64,
    /// Stored only; grants and fuel burn ignore it in v1.
    line_loss: u64,
}

/// How a module draws: Firm needs its full `power_req` or nothing, Elastic
/// takes what is left.
public enum DrawKind has copy, drop, store {
    Firm,
    Elastic,
}

/// One pool's burn inputs for a stretch of time with fixed grants: what it
/// holds, and each of its supplying Generators' usable impulse and output.
public struct PoolRate has copy, drop {
    fuel_type: u64,
    quantity: u64,
    impulses: vector<u64>,
    outputs: vector<u64>,
}

/// Why a module or generator is or isn't running now. Checked in this order:
/// `Off` (switched off), `NoFuel` (the pool it needs is empty: for a module,
/// every online Generator's pool), `BaysOffline` (that pool is empty only
/// because the bays holding its type are offline), `GridOff` (Power Off or a
/// trip), `NoPower` (an Elastic module the leftover can't carry), else `Online`.
/// A module with no `power_req` needs no grant or fuel: it reads `Online` while
/// desired online and the grid is on.
public enum PowerStatus has copy, drop, store {
    Online,
    Off,
    GridOff,
    NoPower,
    NoFuel,
    BaysOffline,
}

/// Running quantity-weighted sums of fuel stats, for blending bays. Containment
/// burden is the running max instead.
public struct FuelSums has copy, drop {
    quantity: u128,
    impulse: u128,
    containment_burden: u128,
    volatility: u128,
    thermal_inefficiency: u128,
    unit_volume: u128,
}

/// One fuel type's pool as `projected_pools` reads it: its fuel now, when it
/// runs dry if grants hold, stepping through the other pools' run-outs, and how
/// fast it burns now. `run_out_ms` is `None` while nothing burns it.
public struct PoolView has copy, drop, store {
    fuel: Fuel,
    run_out_ms: Option<u64>,
    /// Fuel burned per second now, at the scale of `fuel.quantity`, rounded up
    /// like the burn itself. 0 while nothing burns it. Holds until the earliest
    /// `run_out_ms` of any pool or the next change to the grid, whichever comes
    /// first. It is the rate a settle now would use, so between reads it can
    /// move by a rounding unit. Rounding up drains a gauge slightly early on a
    /// slow pool, so `run_out_ms` is the real end time.
    burn_rate: u64,
}

/// A connected module as `projected_snapshot` reads it: its state with the draw
/// projected to now, as `projected_module_states` gives it, and why it is or
/// isn't running, as `module_status` gives it.
public struct ModuleView has copy, drop, store {
    state: ModuleState,
    status: PowerStatus,
}

/// An installed Generator as `projected_snapshot` reads it: its state, why it is
/// or isn't supplying power, and what it sends out now, MW at `SCALE`.
public struct GeneratorView has copy, drop, store {
    state: GeneratorState,
    status: PowerStatus,
    output_mw: u64,
}

/// The whole grid now, from one projection: what the projected views each
/// return at the same clock. See `projected_snapshot`.
public struct GridSnapshot has copy, drop, store {
    /// Whether the grid is on now, a trip included. See `projected_on`.
    on: bool,
    /// Capacity grants can use now, MW at `SCALE`: 0 while off. See `projected_status`.
    capacity_mw: u64,
    /// MW granted now, the sum of the modules' draws.
    used_mw: u64,
    /// See `projected_pools`.
    pools: VecMap<u64, PoolView>,
    /// See `projected_bays`.
    bays: VecMap<u64, FuelBayState>,
    /// Every connected module, by module id.
    modules: VecMap<u64, ModuleView>,
    /// Every installed Generator, by component id.
    generators: VecMap<u64, GeneratorView>,
    /// The exact fuel of every uninstalled bay, by component id, as stored:
    /// stashed fuel never burns. See `stashed_fuel`.
    stashed: VecMap<u64, Fuel>,
}

/// Marker for the owner's grid operations: `set_power_grid`, `set_generator`,
/// `set_priority` and `set_desired_state`. Each also requires the owner in its
/// own frame.
public struct OperateGrid() has drop;

/// Marker for the service taking a stash out with `grid_fuel::take_stash` or
/// putting fuel back with `grid_fuel::stash_load`. The frame then requires the admin.
public struct ManageStash() has drop;

/// Marker for the service taking warp fuel with `grid_fuel::withdraw_fuel`.
/// The frame then requires the admin.
public struct WithdrawFuel() has drop;

/// Marker for the service siphoning fuel out of one bay with
/// `grid_fuel::siphon`. The frame then requires the admin.
public struct Siphon() has drop;

/// Marker for the service loading fuel into a bay with
/// `grid_fuel::admin_deposit_fuel`, without the owner. The frame then requires the admin.
public struct AdminDepositFuel() has drop;

/// Marker for the service changing a connected module's draw with
/// `grid_load::admin_set_power_spec`. The frame then requires the admin.
public struct AdminSetPowerSpec() has drop;

/// Marker for the service changing a Generator's rated output with
/// `grid_generator::admin_set_generator_output`. The frame then requires the admin.
public struct AdminSetGeneratorOutput() has drop;

/// The owner's overload pre-filter. Put after a grid operation in an action
/// (`set_desired_state`, `set_generator`, ...), it aborts the whole transaction
/// if the desired Firm load no longer fits, so the grid doesn't trip.
public struct Fits() has drop;

/// Minimum grid state an action can require. `None` skips a check.
public struct PowerGridRequirement has drop {
    on: bool,
    /// Minimum fuel in online bays, at `SCALE`, if set.
    fuel_quantity: Option<u64>,
    /// Minimum blended impulse of the online bays, at `SCALE`, if set.
    fuel_impulse: Option<u64>,
    /// Minimum rated `capacity_mw`.
    capacity_mw: u64,
    /// Maximum `used_mw`, if set.
    used_mw: Option<u64>,
}

// TODO: this is not very essential
/// Minimum state of one Generator. `None` skips a check.
public struct GeneratorRequirement has drop {
    generator_id: u64,
    online: bool,
    /// Minimum `max_output_mw`, if set.
    max_output_mw: Option<u64>,
}

/// The owner's rules for which fuel `deposit_fuel` accepts. Empty `fuel_types`
/// or `None` skips a check. Stats and amounts at `SCALE` (1e9).
public struct FuelRequirement has drop {
    /// Allowed fuel type ids; empty allows any.
    fuel_types: vector<u64>,
    min_impulse: Option<u64>,
    max_containment_burden: Option<u64>,
    min_amount: Option<u64>,
    max_amount: Option<u64>,
}

/// Requirement satisfied by `deposit_fuel`, carrying the owner's `FuelRequirement`.
public struct DepositFuel(FuelRequirement) has drop;

/// `module_id` holds a grant of `draw_kind` with at least `draw` MW.
public struct OnlineRequirement has drop {
    module_id: u64,
    draw: u64,
    draw_kind: DrawKind,
}

// === Events ===

public struct PowerGridInstalled has copy, drop {
    entity_id: ID,
    component_id: u64,
}

public struct PowerGridUninstalled has copy, drop {
    entity_id: ID,
    component_id: u64,
}

public struct PowerToggled has copy, drop {
    entity_id: ID,
    on: bool,
}

/// A module's granted draw changed at a settle.
public struct DrawChanged has copy, drop {
    entity_id: ID,
    module_id: u64,
    active_draw: u64,
}

// === Public Functions ===

/// Install the grid, empty, switched `on` or off. Admin-gated.
public fun install(entity: &mut Entity, on: bool, clock: &Clock, ctx: &mut TxContext): Request {
    let entity_id = entity.id();
    let grid = PowerGrid {
        on_at_last_settled: on,
        last_settled_ms: clock.timestamp_ms(),
        modules: vec_map::empty(),
        generators: vec_map::empty(),
        bays: vec_map::empty(),
        stashed: vec_map::empty(),
    };
    let req = entity.install(
        component_id(),
        option::some(component_label()),
        grid,
        VERSION,
        power_grid_permit(),
        ctx,
    );
    event::emit(PowerGridInstalled { entity_id, component_id: component_id() });
    if (on) event::emit(PowerToggled { entity_id, on });
    req
}

// TODO: this is only for admin ops while to clear the orphaned data during entity uninstall
/// Remove the grid. Aborts while any module, generator or fuel bay is installed.
public fun uninstall(entity: &mut Entity, ctx: &mut TxContext): Request {
    assert!(entity.has_component_with_type<PowerGrid>(component_id()), EComponentMissing);

    let (grid_component, req) = entity.uninstall<PowerGrid>(
        component_id(),
        power_grid_permit(),
        ctx,
    );
    assert!(component::version(&grid_component) == VERSION, EWrongVersion);
    let grid = grid_component.unwrap(power_grid_permit());
    assert!(grid.modules.is_empty(), EModulesConnected);
    assert!(grid.generators.is_empty() && grid.bays.is_empty(), EPowerSourcesPresent);
    assert!(grid.stashed.is_empty(), EFuelStashed);
    let PowerGrid { .. } = grid;
    event::emit(PowerGridUninstalled { entity_id: entity.id(), component_id: component_id() });
    req
}

/// Switch the grid on or off. Settles at the old state first, so a trip since
/// the last settle counts as off, then regrants.
public fun set_power_grid(entity: &mut Entity, req: &mut Request, on: bool, clock: &Clock) {
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = take_grid(entity, req, operate_grid_permit());
    grid.settle(clock);
    if (on) assert!(!grid.on_at_last_settled, EAlreadyOn)
    else assert!(grid.on_at_last_settled, EAlreadyOff);
    grid.on_at_last_settled = on;
    event::emit(PowerToggled { entity_id, on });
    grid.regrant(entity_id);
    frame.require(access::requirement<SwitchGrid>());
    req.enqueue(frame);
}

/// Abort with `EWouldOverload` unless the desired Firm load fits the online
/// generators' output, as the action's earlier operations left it. Resolves a
/// `fits_requirement`. It can't catch fuel running out, which happens over time.
public fun assert_fits(entity: &mut Entity, req: &mut Request) {
    let (_requirement, frame, grid) = take_grid(entity, req, fits_permit());
    assert!(grid.desired_firm_mw() <= grid.capacity_mw(), EWouldOverload);
    frame.destroy_empty_frame();
}

/// The overload pre-filter. Add it after the grid operation in an owner
/// action; see `assert_fits`.
public fun fits_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), Fits())
}

/// Requirement satisfied by `grid_fuel::withdraw_fuel`; one per call.
public fun withdraw_fuel_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), WithdrawFuel())
}

/// Requirement satisfied by `grid_fuel::siphon`; one per call.
public fun siphon_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), Siphon())
}

/// Requirement satisfied by `grid_fuel::admin_deposit_fuel`; one per call.
public fun admin_deposit_fuel_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), AdminDepositFuel())
}

/// Requirement satisfied by `grid_load::admin_set_power_spec`; one per call.
public fun admin_set_power_spec_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), AdminSetPowerSpec())
}

/// Requirement satisfied by `grid_generator::admin_set_generator_output`; one per call.
public fun admin_set_generator_output_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), AdminSetGeneratorOutput())
}

public fun manage_stash_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), ManageStash())
}

/// Requirement satisfied by the owner's grid operations; one per call.
public fun operate_grid_requirement(): Requirement {
    requirement::from_config(option::some(component_id()), OperateGrid())
}

/// Abort unless the grid meets the next `PowerGridRequirement`.
/// Settles first, so burned fuel counts before the check.
public fun assert_power_grid(entity: &mut Entity, req: &mut Request, clock: &Clock) {
    let entity_id = entity.id();
    let (requirement, frame, grid) = take_grid(entity, req, power_grid_requirement_permit());
    grid.refresh(entity_id, clock);
    enforce_power_grid(&requirement, grid);
    frame.destroy_empty_frame();
}

/// Build a `PowerGridRequirement`.
public fun power_grid_requirement(
    on: bool,
    fuel_quantity: Option<u64>,
    fuel_impulse: Option<u64>,
    capacity_mw: u64,
    used_mw: Option<u64>,
): Requirement {
    requirement::from_config(
        option::some(component_id()),
        PowerGridRequirement { on, fuel_quantity, fuel_impulse, capacity_mw, used_mw },
    )
}

/// Build a `GeneratorRequirement`.
public fun generator_requirement(
    generator_id: u64,
    online: bool,
    max_output_mw: Option<u64>,
): Requirement {
    requirement::from_config(
        option::some(component_id()),
        GeneratorRequirement { generator_id, online, max_output_mw },
    )
}

/// Build an `OnlineRequirement` for `module_id`.
public fun online_requirement(module_id: u64, draw: u64, draw_kind: DrawKind): Requirement {
    requirement::from_config(
        option::some(component_id()),
        OnlineRequirement { module_id, draw, draw_kind },
    )
}

/// Build a `DepositFuel` requirement with the owner's fuel rules.
public fun deposit_fuel_requirement(
    fuel_types: vector<u64>,
    min_impulse: Option<u64>,
    max_containment_burden: Option<u64>,
    min_amount: Option<u64>,
    max_amount: Option<u64>,
): Requirement {
    requirement::from_config(
        option::some(component_id()),
        DepositFuel(FuelRequirement {
            fuel_types,
            min_impulse,
            max_containment_burden,
            min_amount,
            max_amount,
        }),
    )
}

/// A module's power spec, as passed to `grid_load::connect` at install.
public fun module_power_spec(
    power_req: u64,
    draw_kind: DrawKind,
    priority: u64,
    line_loss: u64,
): ModulePowerSpec {
    ModulePowerSpec { power_req, draw_kind, priority, line_loss }
}

/// Firm: all or nothing.
public fun firm(): DrawKind { DrawKind::Firm }

/// Elastic: up to the ask, from what is left.
public fun elastic(): DrawKind { DrawKind::Elastic }

/// `Firm` if `firm`, else `Elastic`: lets a PTB pass draw kinds as plain bools.
public fun draw_kind_of(firm: bool): DrawKind {
    if (firm) DrawKind::Firm else DrawKind::Elastic
}

// === View Functions ===

/// Borrow the installed grid. Aborts if missing.
public fun power_grid(entity: &Entity): &PowerGrid {
    assert!(entity.has_component_with_type<PowerGrid>(component_id()), EComponentMissing);
    let grid_component: &Component<PowerGrid> = entity.component_ref(
        component_id(),
        power_grid_permit(),
    );
    assert!(component::version(grid_component) == VERSION, EWrongVersion);
    grid_component.inner()
}

/// Abort unless each of `module_ids` needs `power_reqs[i]` and is Firm exactly
/// when `firms[i]`: one call to check what a caller read before it writes.
public fun assert_module_specs(
    entity: &Entity,
    module_ids: vector<u64>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
) {
    let count = module_ids.length();
    assert!(power_reqs.length() == count && firms.length() == count, ELengthMismatch);
    let grid = power_grid(entity);
    let idxs = grid.module_idxs(&module_ids);
    count.do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx(idxs[i]);
        let spec = &state.module_spec;
        let firm = spec.draw_kind == DrawKind::Firm;
        assert!(spec.power_req == power_reqs[i] && firm == firms[i], EModuleSpecMismatch);
    });
}

/// Abort unless each of `generator_ids` is rated `max_outputs[i]`.
public fun assert_generator_outputs(
    entity: &Entity,
    generator_ids: vector<u64>,
    max_outputs: vector<u64>,
) {
    assert!(max_outputs.length() == generator_ids.length(), ELengthMismatch);
    let grid = power_grid(entity);
    generator_ids.length().do!(|i| {
        let id = &generator_ids[i];
        assert!(grid.generators.contains(id), EGeneratorNotConnected);
        assert!(grid.generators[id].max_output_mw == max_outputs[i], EGeneratorOutputMismatch);
    });
}

/// An installed Generator's state.
public fun generator_state(entity: &Entity, generator_id: u64): GeneratorState {
    assert!(is_generator_connected(entity, generator_id), EComponentMissing);
    *power_grid(entity).generators.get(&generator_id)
}

/// True if the Generator is installed with an installed grid.
public fun is_generator_connected(entity: &Entity, generator_id: u64): bool {
    entity.has_component_with_type<PowerGrid>(component_id())
        && power_grid(entity).generators.contains(&generator_id)
}

/// True if the fuel bay is installed with an installed grid.
public fun is_fuel_bay_connected(entity: &Entity, fuel_bay_id: u64): bool {
    entity.has_component_with_type<PowerGrid>(component_id())
        && power_grid(entity).bays.contains(&fuel_bay_id)
}

/// An installed fuel bay's state as of the last settle, not live. See
/// `projected_bays` for its fuel now.
public fun fuel_bay_state(entity: &Entity, fuel_bay_id: u64): FuelBayState {
    assert!(is_fuel_bay_connected(entity, fuel_bay_id), EFuelBayNotConnected);
    power_grid(entity).bays[&fuel_bay_id]
}

/// Stashed fuel of uninstalled bay `fuel_bay_id`, if this grid holds any. A
/// stash never burns, so this is its quantity now.
public fun stashed_fuel(entity: &Entity, fuel_bay_id: u64): Option<Fuel> {
    let stashed = &power_grid(entity).stashed;
    if (stashed.contains(&fuel_bay_id)) option::some(stashed[&fuel_bay_id]) else option::none()
}

/// Capacity available to grants, as of the last settle: 0 while off.
public fun effective_capacity_mw(grid: &PowerGrid): u64 {
    if (grid.on_at_last_settled) grid.capacity_mw() else 0
}

/// Every pool now, by fuel type: the types held in online bays and those
/// online Generators burn. Each with its fuel, its run-out time if grants
/// hold, and its burn rate now.
public fun projected_pools(entity: &Entity, clock: &Clock): VecMap<u64, PoolView> {
    let grid = power_grid(entity);
    let now_ms = clock.timestamp_ms();
    let (bays, on, capacity, draws) = grid.project(now_ms);
    grid.pool_views(&bays, &pools_of(&bays), on, capacity, &draws, now_ms)
}

/// Fuel in online bays now, with the burn since the last settle applied.
public fun projected_fuel(entity: &Entity, clock: &Clock): u64 {
    power_grid(entity).fuel_left(clock)
}

/// Every installed bay now, with the burn since the last settle taken from the
/// online ones, stepping through each pool's run-out.
public fun projected_bays(entity: &Entity, clock: &Clock): VecMap<u64, FuelBayState> {
    let (bays, _, _, _) = power_grid(entity).project(clock.timestamp_ms());
    bays
}

/// Fuel in online bays as of the last settle, not live, with its
/// quantity-weighted stats. Spans every type, so `fuel_type` is `None`. Empty
/// when no online bay holds fuel. See `projected_fuel` for the quantity now.
public fun online_fuel(grid: &PowerGrid): Fuel {
    blend_bays(&grid.bays, option::none())
}

/// Whether any online bay held fuel as of the last settle, not live: `online_fuel`
/// has a quantity, without blending its stats.
public fun has_online_fuel(grid: &PowerGrid): bool {
    let mut found = false;
    let mut i = 0;
    while (!found && i < grid.bays.length()) {
        let (_, bay) = grid.bays.get_entry_by_idx(i);
        found = bay.online && bay.fuel.quantity > 0;
        i = i + 1;
    };
    found
}

/// The pool of `fuel_type`: its online bays as of the last settle, not live,
/// with their quantity-weighted stats. Empty when none of them holds fuel.
public fun pool_fuel(grid: &PowerGrid, fuel_type: u64): Fuel {
    blend_bays(&grid.bays, option::some(fuel_type))
}

/// `(effective capacity, used MW, online module ids)` now, stepping through each
/// pool's run-out since the last settle.
public fun projected_status(entity: &Entity, clock: &Clock): (u64, u64, vector<u64>) {
    let grid = power_grid(entity);
    let (_, on, capacity, draws) = grid.project(clock.timestamp_ms());
    let mut used = 0;
    let mut online = vector[];
    grid.modules.length().do!(|i| {
        let (module_id, state) = grid.modules.get_entry_by_idx(i);
        used = used + draws[i];
        if (on && state.desired_online && is_powered(state, draws[i])) online.push_back(*module_id);
    });
    (capacity, used, online)
}

/// Whether the grid is on now, with any trip since the last settle applied.
public fun projected_on(entity: &Entity, clock: &Clock): bool {
    let (_, on, _, _) = power_grid(entity).project(clock.timestamp_ms());
    on
}

/// Power limit now, MW at `SCALE`: `capacity_mw` with the burn since the last settle
/// applied, so 0 once every supplying pool runs dry. Ignores On/Off.
public fun projected_capacity_mw(entity: &Entity, clock: &Clock): u64 {
    let grid = power_grid(entity);
    let (bays, _, _, _) = grid.project(clock.timestamp_ms());
    grid.capacity_of(&bays)
}

/// What Generator `generator_id` sends out now, MW at `SCALE`: `output_mw` with the
/// burn since the last settle applied, so 0 once none of its fuels' pools holds fuel.
public fun projected_output_mw(entity: &Entity, generator_id: u64, clock: &Clock): u64 {
    let grid = power_grid(entity);
    assert!(grid.generators.contains(&generator_id), EComponentMissing);
    let (bays, _, _, _) = grid.project(clock.timestamp_ms());
    output_from(&pools_of(&bays), &grid.generators[&generator_id])
}

/// The fuel type Generator `generator_id` burns from now: its preferred type
/// while that pool has fuel, else the first of its selectable types whose pool
/// does. `None` while it is offline or none of its fuels' pools holds fuel.
public fun generator_burning_type(entity: &Entity, generator_id: u64, clock: &Clock): Option<u64> {
    let grid = power_grid(entity);
    assert!(grid.generators.contains(&generator_id), EGeneratorNotConnected);
    let state = &grid.generators[&generator_id];
    if (!state.online) return option::none();
    let (bays, _, _, _) = grid.project(clock.timestamp_ms());
    burning_type(&pools_of(&bays), state)
}

/// `generator_burning_type` for many Generators, projecting the grid once:
/// entry `i` is Generator `generator_ids[i]`'s type.
public fun generator_burning_types(
    entity: &Entity,
    generator_ids: vector<u64>,
    clock: &Clock,
): vector<Option<u64>> {
    let grid = power_grid(entity);
    generator_ids.do_ref!(|id| assert!(grid.generators.contains(id), EGeneratorNotConnected));
    let (bays, _, _, _) = grid.project(clock.timestamp_ms());
    let pools = pools_of(&bays);
    generator_ids.map_ref!(|id| {
        let state = &grid.generators[id];
        if (state.online) burning_type(&pools, state) else option::none()
    })
}

/// A connected module's live draw now.
public fun module_draw(entity: &Entity, module_id: u64, clock: &Clock): u64 {
    let grid = power_grid(entity);
    assert!(grid.modules.contains(&module_id), EModuleNotConnected);
    let (_, _, _, draws) = grid.project(clock.timestamp_ms());
    draws[grid.modules.get_idx(&module_id)]
}

/// Why connected module `module_id` is or isn't running now.
public fun module_status(entity: &Entity, module_id: u64, clock: &Clock): PowerStatus {
    let grid = power_grid(entity);
    assert!(grid.modules.contains(&module_id), EModuleNotConnected);
    let (bays, on, _, draws) = grid.project(clock.timestamp_ms());
    let fuel_short = grid.fuel_short(&pools_of(&bays), &offline_types(&bays));
    let idx = grid.modules.get_idx(&module_id);
    status_of(&grid.modules[&module_id], on, draws[idx], fuel_short)
}

/// Every connected module's status now, by module id.
public fun module_statuses(entity: &Entity, clock: &Clock): VecMap<u64, PowerStatus> {
    let grid = power_grid(entity);
    let (bays, on, _, draws) = grid.project(clock.timestamp_ms());
    let fuel_short = grid.fuel_short(&pools_of(&bays), &offline_types(&bays));
    let mut statuses = vec_map::empty();
    grid.modules.length().do!(|i| {
        let (module_id, state) = grid.modules.get_entry_by_idx(i);
        statuses.insert(*module_id, status_of(state, on, draws[i], fuel_short));
    });
    statuses
}

/// Why Generator `generator_id` is or isn't supplying power now. A Generator
/// none of whose fuels' pools holds fuel stays online and reads `NoFuel` or
/// `BaysOffline`; it supplies again once one of its fuels reaches an online bay
/// and the grid is on.
public fun generator_status(entity: &Entity, generator_id: u64, clock: &Clock): PowerStatus {
    let grid = power_grid(entity);
    assert!(grid.generators.contains(&generator_id), EComponentMissing);
    let state = &grid.generators[&generator_id];
    if (!state.online) return PowerStatus::Off;
    let (bays, on, _, _) = grid.project(clock.timestamp_ms());
    generator_status_of(state, &pools_of(&bays), &offline_types(&bays), on)
}

/// Every connected module now, its draw projected through each pool's run-out.
public fun projected_module_states(entity: &Entity, clock: &Clock): VecMap<u64, ModuleState> {
    let grid = power_grid(entity);
    let (_, _, _, draws) = grid.project(clock.timestamp_ms());
    let mut states = vec_map::empty();
    grid.modules.length().do!(|i| {
        let (module_id, state) = grid.modules.get_entry_by_idx(i);
        let mut current = *state;
        current.active_draw_at_last_settled = draws[i];
        states.insert(*module_id, current);
    });
    states
}

/// The whole grid now from one projection: what `projected_on`,
/// `projected_status`, `projected_pools`, `projected_bays`,
/// `projected_module_states`, `module_statuses`, `generator_status` and
/// `projected_output_mw` return at `clock`, at the cost of one of them.
public fun projected_snapshot(entity: &Entity, clock: &Clock): GridSnapshot {
    let grid = power_grid(entity);
    let now_ms = clock.timestamp_ms();
    let (bays, on, capacity, draws) = grid.project(now_ms);
    let pools_now = pools_of(&bays);
    let offline_held = offline_types(&bays);
    let pools = grid.pool_views(&bays, &pools_now, on, capacity, &draws, now_ms);
    let fuel_short = grid.fuel_short(&pools_now, &offline_held);
    let mut used_mw = 0;
    let mut modules = vec_map::empty();
    grid.modules.length().do!(|i| {
        let (module_id, state) = grid.modules.get_entry_by_idx(i);
        let mut current = *state;
        current.active_draw_at_last_settled = draws[i];
        used_mw = used_mw + draws[i];
        let status = status_of(state, on, draws[i], fuel_short);
        modules.insert(*module_id, ModuleView { state: current, status });
    });
    let mut generators = vec_map::empty();
    grid.generators.length().do!(|i| {
        let (generator_id, state) = grid.generators.get_entry_by_idx(i);
        let view = GeneratorView {
            state: *state,
            status: generator_status_of(state, &pools_now, &offline_held, on),
            output_mw: output_from(&pools_now, state),
        };
        generators.insert(*generator_id, view);
    });
    GridSnapshot {
        on,
        capacity_mw: capacity,
        used_mw,
        pools,
        bays,
        modules,
        generators,
        stashed: grid.stashed,
    }
}

public fun snapshot_on(snapshot: &GridSnapshot): bool {
    snapshot.on
}

public fun snapshot_capacity_mw(snapshot: &GridSnapshot): u64 {
    snapshot.capacity_mw
}

public fun snapshot_used_mw(snapshot: &GridSnapshot): u64 {
    snapshot.used_mw
}

public fun snapshot_pools(snapshot: &GridSnapshot): &VecMap<u64, PoolView> {
    &snapshot.pools
}

public fun snapshot_bays(snapshot: &GridSnapshot): &VecMap<u64, FuelBayState> {
    &snapshot.bays
}

public fun snapshot_modules(snapshot: &GridSnapshot): &VecMap<u64, ModuleView> {
    &snapshot.modules
}

public fun snapshot_generators(snapshot: &GridSnapshot): &VecMap<u64, GeneratorView> {
    &snapshot.generators
}

public fun snapshot_stashed(snapshot: &GridSnapshot): &VecMap<u64, Fuel> {
    &snapshot.stashed
}

public fun module_view_state(view: &ModuleView): ModuleState {
    view.state
}

public fun module_view_status(view: &ModuleView): PowerStatus {
    view.status
}

public fun generator_view_state(view: &GeneratorView): GeneratorState {
    view.state
}

public fun generator_view_status(view: &GeneratorView): PowerStatus {
    view.status
}

public fun generator_view_output_mw(view: &GeneratorView): u64 {
    view.output_mw
}

/// MW in use at the last settle: the sum of modules' grants.
public fun used_mw(grid: &PowerGrid): u64 {
    let mut total = 0;
    grid.modules.length().do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        total = total + state.active_draw_at_last_settled;
    });
    total
}

public fun scale(): u64 {
    fuel_math::scale()
}

public fun max_connected(): u64 {
    MAX_CONNECTED
}

public fun max_generators(): u64 {
    MAX_GENERATORS
}

public fun max_fuel_bays(): u64 {
    MAX_FUEL_BAYS
}

/// Cap on the fuel one bay holds, a mass at `SCALE` (about 184 million kg):
/// `u64::MAX ÷ MAX_FUEL_BAYS`, so the fuel of every bay fits a u64 even when a
/// dense fuel packs a lot of mass into the bay's volume.
public fun max_fuel_bay_quantity(): u64 {
    std::u64::max_value!() / MAX_FUEL_BAYS
}

public fun component_id(): u64 {
    component::id_from_name(NAME)
}

/// Whether the grid is on as of the last settle. False after Power Off or a trip;
/// a `PowerToggled` in the same transaction means Power Off. See
/// `projected_on` for now.
public fun on_at_last_settled(grid: &PowerGrid): bool {
    grid.on_at_last_settled
}

/// Power limit as of the last settle, not live: the sum of `output_mw` over the
/// Generators, MW at `SCALE`. `effective_capacity_mw` is what grants use. See
/// `projected_capacity_mw` for now.
public fun capacity_mw(grid: &PowerGrid): u64 {
    grid.capacity_of(&grid.bays)
}

/// What a Generator sends out as of the last settle, MW at `SCALE`: its rated output
/// scaled by its pool's volatility, or 0 while offline or its pool is empty. See
/// `projected_output_mw` for now.
public fun output_mw(grid: &PowerGrid, state: &GeneratorState): u64 {
    output_from(&pools_of(&grid.bays), state)
}

public fun last_settled_ms(grid: &PowerGrid): u64 {
    grid.last_settled_ms
}

public fun modules(grid: &PowerGrid): &VecMap<u64, ModuleState> {
    &grid.modules
}

public fun is_module_connected(grid: &PowerGrid, module_id: u64): bool {
    grid.modules.contains(&module_id)
}

/// A connected module's state, as of the last settle.
public fun module_state(grid: &PowerGrid, module_id: u64): ModuleState {
    let idx = grid.modules.get_idx_opt(&module_id);
    assert!(idx.is_some(), EModuleNotConnected);
    let (_, state) = grid.modules.get_entry_by_idx(idx.destroy_some());
    *state
}

public fun generators(grid: &PowerGrid): &VecMap<u64, GeneratorState> {
    &grid.generators
}

public fun stashed(grid: &PowerGrid): &VecMap<u64, Fuel> {
    &grid.stashed
}

public fun bays(grid: &PowerGrid): &VecMap<u64, FuelBayState> {
    &grid.bays
}

/// An installed fuel bay's state as of the last settle, not live.
public fun bay_state(grid: &PowerGrid, fuel_bay_id: u64): FuelBayState {
    assert!(grid.bays.contains(&fuel_bay_id), EFuelBayNotConnected);
    grid.bays[&fuel_bay_id]
}

public fun capacity(state: &FuelBayState): u64 {
    state.capacity
}

public fun containment_rating(state: &FuelBayState): u64 {
    state.containment_rating
}

public fun bay_online(state: &FuelBayState): bool {
    state.online
}

public fun fuel(state: &FuelBayState): Fuel {
    state.fuel
}

/// `None` while empty.
public fun fuel_type(fuel: &Fuel): Option<u64> {
    fuel.fuel_type
}

/// Not live when read from stored state; see `Fuel`.
public fun quantity(fuel: &Fuel): u64 {
    fuel.quantity
}

public fun impulse(fuel: &Fuel): u64 {
    fuel.impulse
}

public fun containment_burden(fuel: &Fuel): u64 {
    fuel.containment_burden
}

public fun volatility(fuel: &Fuel): u64 {
    fuel.volatility
}

public fun thermal_inefficiency(fuel: &Fuel): u64 {
    fuel.thermal_inefficiency
}

/// m³ per kg at `SCALE` (1 / density).
public fun unit_volume(fuel: &Fuel): u64 {
    fuel.unit_volume
}

/// The fuel's volume in nano-m³, rounded up.
public fun fuel_volume(fuel: &Fuel): u128 {
    fuel_math::volume(fuel.quantity, fuel.unit_volume)
}

public fun pool_view_fuel(view: &PoolView): Fuel {
    view.fuel
}

/// When the pool runs dry if grants hold; `None` while nothing burns it.
public fun run_out_ms(view: &PoolView): Option<u64> {
    view.run_out_ms
}

/// Fuel the pool burns per second now, at the scale of its fuel quantity.
public fun burn_rate(view: &PoolView): u64 {
    view.burn_rate
}

public fun max_output_mw(state: &GeneratorState): u64 {
    state.max_output_mw
}

/// The preferred fuel type; `generator_burning_type` gives the one it burns now.
public fun generator_fuel_type(state: &GeneratorState): u64 {
    state.fuel_type
}

public fun selectable_fuel_types(state: &GeneratorState): vector<u64> {
    state.selectable_fuel_types
}

public fun impulse_limit(state: &GeneratorState): u64 {
    state.impulse_limit
}

public fun volatility_limit(state: &GeneratorState): u64 {
    state.volatility_limit
}

public fun online(state: &GeneratorState): bool {
    state.online
}

public fun power_req(state: &ModuleState): u64 {
    state.module_spec.power_req
}

public fun draw_kind(state: &ModuleState): DrawKind {
    state.module_spec.draw_kind
}

public fun line_loss(state: &ModuleState): u64 {
    state.module_spec.line_loss
}

public fun priority(state: &ModuleState): u64 {
    state.module_spec.priority
}

public fun desired_online(state: &ModuleState): bool {
    state.desired_online
}

public fun active_draw_at_last_settled(state: &ModuleState): u64 {
    state.active_draw_at_last_settled
}

public fun spec_power_req(module_spec: &ModulePowerSpec): u64 {
    module_spec.power_req
}

public fun spec_draw_kind(module_spec: &ModulePowerSpec): DrawKind {
    module_spec.draw_kind
}

public fun spec_priority(module_spec: &ModulePowerSpec): u64 {
    module_spec.priority
}

public fun spec_line_loss(module_spec: &ModulePowerSpec): u64 {
    module_spec.line_loss
}

public fun required_on(rule: &PowerGridRequirement): bool {
    rule.on
}

public fun required_fuel_quantity(rule: &PowerGridRequirement): Option<u64> {
    rule.fuel_quantity
}

public fun required_fuel_impulse(rule: &PowerGridRequirement): Option<u64> {
    rule.fuel_impulse
}

public fun required_capacity_mw(rule: &PowerGridRequirement): u64 {
    rule.capacity_mw
}

public fun required_used_mw(rule: &PowerGridRequirement): Option<u64> {
    rule.used_mw
}

public fun required_generator_id(rule: &GeneratorRequirement): u64 {
    rule.generator_id
}

public fun required_generator_online(rule: &GeneratorRequirement): bool {
    rule.online
}

public fun required_max_output_mw(rule: &GeneratorRequirement): Option<u64> {
    rule.max_output_mw
}

public fun module_id(rule: &OnlineRequirement): u64 {
    rule.module_id
}

public fun required_draw(rule: &OnlineRequirement): u64 {
    rule.draw
}

public fun required_draw_kind(rule: &OnlineRequirement): DrawKind {
    rule.draw_kind
}

public fun fuel_types(rule: &FuelRequirement): &vector<u64> {
    &rule.fuel_types
}

public fun min_impulse(rule: &FuelRequirement): Option<u64> {
    rule.min_impulse
}

public fun max_containment_burden(rule: &FuelRequirement): Option<u64> {
    rule.max_containment_burden
}

public fun min_amount(rule: &FuelRequirement): Option<u64> {
    rule.min_amount
}

public fun max_amount(rule: &FuelRequirement): Option<u64> {
    rule.max_amount
}

/// Firm MW the desired-online modules need. Above `capacity_mw` it
/// trips the grid.
public fun desired_firm_mw(grid: &PowerGrid): u64 {
    let mut total = 0u64;
    grid.modules.length().do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        if (state.desired_online && state.module_spec.draw_kind == DrawKind::Firm) {
            total = total.saturating_add(state.module_spec.power_req);
        };
    });
    total
}

public fun online_status(): PowerStatus { PowerStatus::Online }

public fun off_status(): PowerStatus { PowerStatus::Off }

public fun grid_off_status(): PowerStatus { PowerStatus::GridOff }

public fun no_power_status(): PowerStatus { PowerStatus::NoPower }

public fun no_fuel_status(): PowerStatus { PowerStatus::NoFuel }

public fun bays_offline_status(): PowerStatus { PowerStatus::BaysOffline }

public fun is_firm(kind: &DrawKind): bool {
    match (kind) {
        DrawKind::Firm => true,
        DrawKind::Elastic => false,
    }
}

// === Package Functions ===

/// Borrow the grid mid-interaction and pop the next requirement.
public(package) fun take_grid<T: drop>(
    entity: &mut Entity,
    req: &mut Request,
    permit: Permit<T>,
): (Requirement, Frame, &mut PowerGrid) {
    let grid_component: &mut Component<PowerGrid> = entity.component_mut(
        req,
        power_grid_permit(),
    );
    assert!(component::version(grid_component) == VERSION, EWrongVersion);
    let grid = grid_component.inner_mut();
    let (requirement, frame) = req.take_next(permit);
    (requirement, frame, grid)
}

/// Mutable grid for install and uninstall hooks. The entity must be locked.
public(package) fun grid_mut(entity: &mut Entity): &mut PowerGrid {
    assert!(entity.has_component_with_type<PowerGrid>(component_id()), EComponentMissing);
    let grid_component: &mut Component<PowerGrid> = entity.component_mut_locked(
        component_id(),
        power_grid_permit(),
    );
    assert!(component::version(grid_component) == VERSION, EWrongVersion);
    grid_component.inner_mut()
}

/// Burn the fuel used since the last settle from the online bays, stepping
/// through each pool's run-out (see `project`). Stores a trip a run-out caused,
/// so fuel added after it can't bring power back. Stored grants stay as they
/// were: the caller regrants once after its change, which emits `DrawChanged`
/// for every net move, including a run-out's.
public(package) fun settle(grid: &mut PowerGrid, clock: &Clock) {
    let now_ms = clock.timestamp_ms();
    // Nothing burns without elapsed time, so a second settle in the same
    // transaction is a no-op; skip its walk over every module.
    if (now_ms <= grid.last_settled_ms) return;
    let (bays, on, _, _) = grid.project_with(now_ms, false);
    grid.bays = bays;
    grid.last_settled_ms = now_ms.max(grid.last_settled_ms);
    if (!on) grid.on_at_last_settled = false;
}

/// Recompute every module's grant from desired state and effective capacity.
/// If the grid is on and desired Firm need exceeds capacity, trip it first:
/// nothing draws until the owner switches it on. Otherwise Firm modules each
/// draw their `power_req`, and desired Elastic modules take the leftover in
/// connect order, each its `power_req` or whatever is left. Emits
/// `DrawChanged` for each module whose grant moved. Walks the map by index, so
/// it costs O(n).
public(package) fun regrant(grid: &mut PowerGrid, entity_id: ID) {
    // As `draws_at(effective_capacity_mw())` after the trip check, with capacity
    // computed once and the grants set in the same walk. Off, the trip check
    // can't change anything, so capacity is not needed.
    let firm_cost = grid.desired_firm_mw();
    let mut capacity = 0;
    if (grid.on_at_last_settled) {
        capacity = grid.capacity_mw();
        if (firm_cost > capacity) {
            grid.on_at_last_settled = false;
            capacity = 0;
        };
    };
    let firm_fits = firm_cost <= capacity;
    let mut leftover = if (firm_fits) capacity - firm_cost else 0;
    grid.modules.length().do!(|i| {
        let (module_id, state) = grid.modules.get_entry_by_idx_mut(i);
        let draw = grant_of(state, firm_fits, &mut leftover);
        if (state.active_draw_at_last_settled != draw) {
            state.active_draw_at_last_settled = draw;
            event::emit(DrawChanged { entity_id, module_id: *module_id, active_draw: draw });
        };
    });
}

/// Bring the grid up to now for a check that changes nothing: `settle`, then
/// `regrant`. Every change that can move a grant regrants before its call ends, so
/// a grid already settled at this time holds the grants a regrant would give, and
/// both are skipped. A new grid change must keep that rule.
public(package) fun refresh(grid: &mut PowerGrid, entity_id: ID, clock: &Clock) {
    if (clock.timestamp_ms() <= grid.last_settled_ms) return;
    grid.settle(clock);
    grid.regrant(entity_id);
}

/// Connect a fuel bay holding `fuel`, offline.
public(package) fun connect_fuel_bay(
    grid: &mut PowerGrid,
    fuel_bay_id: u64,
    capacity: u64,
    containment_rating: u64,
    fuel: Fuel,
) {
    grid
        .bays
        .insert(
            fuel_bay_id,
            FuelBayState { capacity, containment_rating, online: false, fuel },
        );
}

/// Disconnect a fuel bay and return its fuel. Caller settles first.
public(package) fun disconnect_fuel_bay(grid: &mut PowerGrid, fuel_bay_id: u64): Fuel {
    let (_, FuelBayState { fuel, .. }) = grid.bays.remove(&fuel_bay_id);
    fuel
}

public(package) fun set_bay_online(grid: &mut PowerGrid, fuel_bay_id: u64, online: bool) {
    grid.bays[&fuel_bay_id].online = online;
}

/// Load fuel into one bay, blending its stats by quantity-weighted average and
/// its containment burden by max. The bay takes the added type; the caller
/// checks it matches a non-empty bay.
public(package) fun blend_into_bay(grid: &mut PowerGrid, fuel_bay_id: u64, added: Fuel) {
    let fuel = &mut grid.bays[&fuel_bay_id].fuel;
    let held = fuel.quantity;
    fuel.fuel_type = added.fuel_type;
    fuel.impulse = fuel_math::blend(fuel.impulse, held, added.impulse, added.quantity);
    fuel.containment_burden = if (held == 0) added.containment_burden
    else fuel.containment_burden.max(added.containment_burden);
    fuel.volatility = fuel_math::blend(fuel.volatility, held, added.volatility, added.quantity);
    fuel.thermal_inefficiency =
        fuel_math::blend(
            fuel.thermal_inefficiency,
            held,
            added.thermal_inefficiency,
            added.quantity,
        );
    fuel.unit_volume =
        fuel_math::blend_up(fuel.unit_volume, held, added.unit_volume, added.quantity);
    fuel.quantity = held + added.quantity;
}

public(package) fun new_fuel(
    fuel_type: u64,
    quantity: u64,
    impulse: u64,
    containment_burden: u64,
    volatility: u64,
    thermal_inefficiency: u64,
    unit_volume: u64,
): Fuel {
    Fuel {
        fuel_type: option::some(fuel_type),
        quantity,
        impulse,
        containment_burden,
        volatility,
        thermal_inefficiency,
        unit_volume,
    }
}

/// Take `quantity` from the pool of `fuel_type`, its online bays giving in
/// proportion to what each holds. Caller settles first and checks the pool
/// holds enough.
public(package) fun take_from_pool(grid: &mut PowerGrid, fuel_type: u64, quantity: u64) {
    take_from_online_bays(&mut grid.bays, option::some(fuel_type), quantity);
}

/// Take `quantity` out of one bay, online or not, and return it with the bay's
/// type and stats. The bay goes back to empty, type cleared, if that was all.
/// Caller settles first and checks the bay holds enough.
public(package) fun take_from_bay(grid: &mut PowerGrid, fuel_bay_id: u64, quantity: u64): Fuel {
    let fuel = &mut grid.bays[&fuel_bay_id].fuel;
    let mut taken = *fuel;
    taken.quantity = quantity;
    fuel.quantity = fuel.quantity - quantity;
    if (fuel.quantity == 0) *fuel = empty_fuel();
    taken
}

fun fits_permit(): Permit<Fits> {
    internal::permit<Fits>()
}

public(package) fun withdraw_fuel_permit(): Permit<WithdrawFuel> {
    internal::permit<WithdrawFuel>()
}

public(package) fun siphon_permit(): Permit<Siphon> {
    internal::permit<Siphon>()
}

public(package) fun admin_deposit_fuel_permit(): Permit<AdminDepositFuel> {
    internal::permit<AdminDepositFuel>()
}

public(package) fun admin_set_power_spec_permit(): Permit<AdminSetPowerSpec> {
    internal::permit<AdminSetPowerSpec>()
}

public(package) fun admin_set_generator_output_permit(): Permit<AdminSetGeneratorOutput> {
    internal::permit<AdminSetGeneratorOutput>()
}

public(package) fun stash_fuel(grid: &mut PowerGrid, fuel_bay_id: u64, fuel: Fuel) {
    grid.stashed.insert(fuel_bay_id, fuel);
}

/// Remove and return a bay's stashed fuel, if any.
public(package) fun take_stash(grid: &mut PowerGrid, fuel_bay_id: u64): Option<Fuel> {
    if (!grid.stashed.contains(&fuel_bay_id)) return option::none();
    let (_, fuel) = grid.stashed.remove(&fuel_bay_id);
    option::some(fuel)
}

public(package) fun empty_fuel(): Fuel {
    Fuel {
        fuel_type: option::none(),
        quantity: 0,
        impulse: 0,
        containment_burden: 0,
        volatility: 0,
        thermal_inefficiency: 0,
        unit_volume: 0,
    }
}

public(package) fun connect_generator(
    grid: &mut PowerGrid,
    generator_id: u64,
    fuel_type: u64,
    selectable_fuel_types: vector<u64>,
    max_output_mw: u64,
    impulse_limit: u64,
    volatility_limit: u64,
) {
    grid
        .generators
        .insert(
            generator_id,
            GeneratorState {
                fuel_type,
                selectable_fuel_types,
                max_output_mw,
                impulse_limit,
                volatility_limit,
                online: false,
            },
        );
}

/// Remove a Generator. An online Generator's output leaves `capacity_mw`.
/// Caller settles first, so burn still includes this Generator.
public(package) fun disconnect_generator(grid: &mut PowerGrid, generator_id: u64) {
    grid.generators.remove(&generator_id);
}

/// Set online state; `capacity_mw` follows from it.
public(package) fun set_generator_online(grid: &mut PowerGrid, generator_id: u64, online: bool) {
    grid.generators.get_mut(&generator_id).online = online;
}

public(package) fun set_generator_max_output(
    grid: &mut PowerGrid,
    generator_id: u64,
    max_output_mw: u64,
) {
    grid.generators.get_mut(&generator_id).max_output_mw = max_output_mw;
}

public(package) fun set_generator_fuel_type(
    grid: &mut PowerGrid,
    generator_id: u64,
    fuel_type: u64,
) {
    grid.generators.get_mut(&generator_id).fuel_type = fuel_type;
}

public(package) fun connect_module(
    grid: &mut PowerGrid,
    module_id: u64,
    module_spec: ModulePowerSpec,
) {
    grid
        .modules
        .insert(
            module_id,
            ModuleState { module_spec, desired_online: false, active_draw_at_last_settled: 0 },
        );
}

/// Connect a module moved from another grid, keeping its spec and desired
/// state. It draws nothing until the caller regrants.
public(package) fun reconnect_module(grid: &mut PowerGrid, module_id: u64, state: ModuleState) {
    let ModuleState { module_spec, desired_online, .. } = state;
    grid
        .modules
        .insert(
            module_id,
            ModuleState { module_spec, desired_online, active_draw_at_last_settled: 0 },
        );
}

/// Connect each of `module_ids` with its spec, desired `onlines[i]`. Caller
/// checks the connected cap, settles first and regrants after.
public(package) fun connect_modules(
    grid: &mut PowerGrid,
    module_ids: &vector<u64>,
    module_specs: &vector<ModulePowerSpec>,
    onlines: &vector<bool>,
) {
    let count = module_ids.length();
    assert!(module_specs.length() == count && onlines.length() == count, ELengthMismatch);
    count.do!(|i| {
        grid
            .modules
            .insert(
                module_ids[i],
                ModuleState {
                    module_spec: module_specs[i],
                    desired_online: onlines[i],
                    active_draw_at_last_settled: 0,
                },
            );
    });
}

public(package) fun disconnect_module(grid: &mut PowerGrid, module_id: u64) {
    grid.modules.remove(&module_id);
}

/// Disconnect every module in `module_ids` and return their states in the same
/// order. Finds them as `module_idxs` does, then removes by index from the back
/// so earlier indexes stay valid. Caller settles first and regrants after.
public(package) fun disconnect_modules(
    grid: &mut PowerGrid,
    module_ids: &vector<u64>,
): vector<ModuleState> {
    let count = module_ids.length();
    let idxs = grid.module_idxs(module_ids);
    let mut order = vector::tabulate!(count, |i| i);
    order.merge_sort_by!(|a, b| idxs[*a] >= idxs[*b]);
    let mut states = vector::tabulate!(count, |_| option::none<ModuleState>());
    order.do!(|pos| {
        let (_, state) = grid.modules.remove_entry_by_idx(idxs[pos]);
        states[pos].fill(state);
    });
    states.map!(|state| state.destroy_some())
}

public(package) fun set_module_priority(grid: &mut PowerGrid, module_id: u64, priority: u64) {
    grid.modules[&module_id].module_spec.priority = priority;
}

public(package) fun set_module_power(
    grid: &mut PowerGrid,
    module_id: u64,
    power_req: u64,
    draw_kind: DrawKind,
) {
    let module_spec = &mut grid.modules[&module_id].module_spec;
    module_spec.power_req = power_req;
    module_spec.draw_kind = draw_kind;
}

public(package) fun set_module_desired_online(grid: &mut PowerGrid, module_id: u64, online: bool) {
    grid.modules[&module_id].desired_online = online;
}

/// Set the desired state of every module in `module_ids`. See `module_idxs`.
public(package) fun set_modules_desired_online(
    grid: &mut PowerGrid,
    module_ids: &vector<u64>,
    online: bool,
) {
    grid.module_idxs(module_ids).do!(|idx| {
        let (_, state) = grid.modules.get_entry_by_idx_mut(idx);
        state.desired_online = online;
    });
}

/// Set `power_reqs[i]` and `draw_kinds[i]` on `module_ids[i]`. See `module_idxs`.
public(package) fun set_modules_power(
    grid: &mut PowerGrid,
    module_ids: &vector<u64>,
    power_reqs: &vector<u64>,
    firms: &vector<bool>,
) {
    let count = module_ids.length();
    assert!(power_reqs.length() == count && firms.length() == count, ELengthMismatch);
    let idxs = grid.module_idxs(module_ids);
    count.do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx_mut(idxs[i]);
        state.module_spec.power_req = power_reqs[i];
        state.module_spec.draw_kind = draw_kind_of(firms[i]);
    });
}

/// Set `max_outputs[i]` on `generator_ids[i]`. A grid has few Generators, so
/// each is looked up on its own. Aborts if an id is listed twice.
public(package) fun set_generators_max_output(
    grid: &mut PowerGrid,
    generator_ids: &vector<u64>,
    max_outputs: &vector<u64>,
) {
    assert!(max_outputs.length() == generator_ids.length(), ELengthMismatch);
    generator_ids.length().do!(|i| {
        i.do!(|j| assert!(generator_ids[j] != generator_ids[i], EDuplicateGenerator));
        let idx = grid
            .generators
            .get_idx_opt(&generator_ids[i])
            .destroy_or!(abort EGeneratorNotConnected);
        let (_, state) = grid.generators.get_entry_by_idx_mut(idx);
        state.max_output_mw = max_outputs[i];
    });
}

/// `assert_module_specs` then `set_modules_power` with one lookup: abort
/// unless each of `module_ids` needs `expected_power_reqs[i]` and is Firm
/// exactly when `expected_firms[i]`, then set `power_reqs[i]` and `firms[i]`.
public(package) fun set_modules_power_checked(
    grid: &mut PowerGrid,
    module_ids: &vector<u64>,
    expected_power_reqs: &vector<u64>,
    expected_firms: &vector<bool>,
    power_reqs: &vector<u64>,
    firms: &vector<bool>,
) {
    let count = module_ids.length();
    assert!(
        expected_power_reqs.length() == count && expected_firms.length() == count
            && power_reqs.length() == count && firms.length() == count,
        ELengthMismatch,
    );
    let idxs = grid.module_idxs(module_ids);
    count.do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx_mut(idxs[i]);
        let spec = &mut state.module_spec;
        let firm = spec.draw_kind == DrawKind::Firm;
        assert!(
            spec.power_req == expected_power_reqs[i] && firm == expected_firms[i],
            EModuleSpecMismatch,
        );
        spec.power_req = power_reqs[i];
        spec.draw_kind = draw_kind_of(firms[i]);
    });
}

/// `assert_generator_outputs` then `set_generators_max_output` with one
/// lookup per Generator: abort unless each of `generator_ids` is rated
/// `expected_outputs[i]`, then rate it `max_outputs[i]`. Aborts if an id is
/// listed twice.
public(package) fun set_generators_max_output_checked(
    grid: &mut PowerGrid,
    generator_ids: &vector<u64>,
    expected_outputs: &vector<u64>,
    max_outputs: &vector<u64>,
) {
    let count = generator_ids.length();
    assert!(expected_outputs.length() == count && max_outputs.length() == count, ELengthMismatch);
    count.do!(|i| {
        i.do!(|j| assert!(generator_ids[j] != generator_ids[i], EDuplicateGenerator));
        let idx = grid
            .generators
            .get_idx_opt(&generator_ids[i])
            .destroy_or!(abort EGeneratorNotConnected);
        let (_, state) = grid.generators.get_entry_by_idx_mut(idx);
        assert!(state.max_output_mw == expected_outputs[i], EGeneratorOutputMismatch);
        state.max_output_mw = max_outputs[i];
    });
}

public(package) fun manage_stash_permit(): Permit<ManageStash> {
    internal::permit<ManageStash>()
}

public(package) fun operate_grid_permit(): Permit<OperateGrid> {
    internal::permit<OperateGrid>()
}

public(package) fun online_permit(): Permit<OnlineRequirement> {
    internal::permit<OnlineRequirement>()
}

public(package) fun generator_requirement_permit(): Permit<GeneratorRequirement> {
    internal::permit<GeneratorRequirement>()
}

public(package) fun deposit_fuel_permit(): Permit<DepositFuel> {
    internal::permit<DepositFuel>()
}

public(package) fun assert_impulse_at_least(impulse: u64, min_impulse: u64) {
    assert!(impulse >= min_impulse, EImpulseBelowMin);
}

public(package) fun assert_module_connected(grid: &PowerGrid, module_id: u64) {
    assert!(grid.modules.contains(&module_id), EModuleNotConnected);
}

public(package) fun assert_fuel_bay_connected(grid: &PowerGrid, fuel_bay_id: u64) {
    assert!(grid.bays.contains(&fuel_bay_id), EFuelBayNotConnected);
}

/// Decode a `DrawKind` from its BCS enum tag.
public(package) fun draw_kind_from_tag(tag: u32): DrawKind {
    match (tag) {
        0 => DrawKind::Firm,
        1 => DrawKind::Elastic,
        _ => abort EUnknownDrawKind,
    }
}

// === Private Functions ===

/// Each module's grant at `capacity`, by index into `modules`. Desired Firm
/// modules gate the grid: if their costs fit, each draws its `power_req`; if
/// not, nothing draws. Desired Elastic modules then take the leftover in
/// connect order, each its full `power_req` or whatever is left.
fun draws_at(grid: &PowerGrid, capacity: u64): vector<u64> {
    let mut firm_cost = 0u64;
    grid.modules.length().do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        if (state.desired_online && state.module_spec.draw_kind == DrawKind::Firm) {
            firm_cost = firm_cost.saturating_add(state.module_spec.power_req);
        };
    });
    let firm_fits = firm_cost <= capacity;
    let mut leftover = if (firm_fits) capacity - firm_cost else 0;
    vector::tabulate!(grid.modules.length(), |i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        grant_of(state, firm_fits, &mut leftover)
    })
}

/// A module's grant in a `draws_at` walk: its `power_req` if desired Firm and
/// the Firm need fits, else for desired Elastic its `power_req` or what is
/// `leftover`, taken from it. 0 while desired offline.
fun grant_of(state: &ModuleState, firm_fits: bool, leftover: &mut u64): u64 {
    if (!state.desired_online) return 0;
    let power_req = state.module_spec.power_req;
    if (state.module_spec.draw_kind == DrawKind::Firm) {
        if (firm_fits) power_req else 0
    } else {
        let grant = power_req.min(*leftover);
        *leftover = *leftover - grant;
        grant
    }
}

/// Desired Firm need, as `desired_firm_mw`, and desired Elastic need, both
/// saturating, in one walk.
fun desired_need(grid: &PowerGrid): (u64, u64) {
    let mut firm = 0u64;
    let mut elastic = 0u64;
    grid.modules.length().do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        if (state.desired_online) {
            let power_req = state.module_spec.power_req;
            if (state.module_spec.draw_kind == DrawKind::Firm) firm = firm.saturating_add(power_req)
            else elastic = elastic.saturating_add(power_req);
        };
    });
    (firm, elastic)
}

/// Abort if the grid is short of a `PowerGridRequirement`.
fun enforce_power_grid(requirement: &Requirement, grid: &PowerGrid) {
    let mut encoded = bcs::new(requirement.data());
    let on = encoded.peel_bool();
    let fuel_quantity = encoded.peel_option_u64();
    let fuel_impulse = encoded.peel_option_u64();
    let capacity_mw = encoded.peel_u64();
    let used_mw = encoded.peel_option_u64();
    assert!(grid.on_at_last_settled == on, EGridState);
    let fuel = grid.online_fuel();
    fuel_quantity.do!(|min_fuel| assert!(fuel.quantity >= min_fuel, EFuelBelowMin));
    fuel_impulse.do!(|min_impulse| assert!(fuel.impulse >= min_impulse, EImpulseBelowMin));
    assert!(grid.capacity_mw() >= capacity_mw, ECapacityBelowMin);
    used_mw.do!(|max_used| assert!(grid.used_mw() <= max_used, EUsedAboveMax));
}

/// A Generator's status given `pools` from `pools_of`, `offline_held` from
/// `offline_types` and `on` from `project`; see `generator_status`.
fun generator_status_of(
    state: &GeneratorState,
    pools: &VecMap<u64, Fuel>,
    offline_held: &vector<u64>,
    on: bool,
): PowerStatus {
    if (!state.online) return PowerStatus::Off;
    if (burning_type(pools, state).is_none()) {
        return if (lists_any(state, offline_held)) PowerStatus::BaysOffline else PowerStatus::NoFuel
    };
    if (!on) PowerStatus::GridOff else PowerStatus::Online
}

/// A module's status given its draw now and `fuel_short` from `fuel_short`.
fun status_of(
    state: &ModuleState,
    on: bool,
    draw: u64,
    fuel_short: Option<PowerStatus>,
): PowerStatus {
    if (!state.desired_online) return PowerStatus::Off;
    if (state.module_spec.power_req == 0) {
        return if (on) PowerStatus::Online else PowerStatus::GridOff
    };
    if (fuel_short.is_some()) return fuel_short.destroy_some();
    if (!on) return PowerStatus::GridOff;
    if (!is_powered(state, draw)) return PowerStatus::NoPower;
    PowerStatus::Online
}

/// Whether `draw` covers the module: it is granted power, or needs none.
fun is_powered(state: &ModuleState, draw: u64): bool {
    draw > 0 || state.module_spec.power_req == 0
}

/// Why modules lack fuel, given `pools` from `pools_of` and `offline_held` from
/// `offline_types`, if they do: when Generators are online but none of their
/// pools holds fuel, `BaysOffline` if an offline bay holds one of their types,
/// else `NoFuel`. `None` when an online Generator's pool holds fuel, or no
/// Generator is online.
fun fuel_short(
    grid: &PowerGrid,
    pools: &VecMap<u64, Fuel>,
    offline_held: &vector<u64>,
): Option<PowerStatus> {
    let mut any_online = false;
    let mut supplied = false;
    let mut offline = false;
    grid.generators.length().do!(|i| {
        let (_, state) = grid.generators.get_entry_by_idx(i);
        if (state.online) {
            any_online = true;
            if (burning_type(pools, state).is_some()) supplied = true
            else if (lists_any(state, offline_held)) offline = true;
        };
    });
    if (!any_online || supplied) option::none()
    else if (offline) option::some(PowerStatus::BaysOffline)
    else option::some(PowerStatus::NoFuel)
}

/// Fuel types held by an offline bay, each once. One pass over the bays.
fun offline_types(bays: &VecMap<u64, FuelBayState>): vector<u64> {
    let mut types = vector[];
    bays.length().do!(|i| {
        let (_, bay) = bays.get_entry_by_idx(i);
        if (!bay.online && bay.fuel.quantity > 0) {
            bay.fuel.fuel_type.do_ref!(|t| if (!types.contains(t)) types.push_back(*t));
        };
    });
    types
}

fun fuel_left(grid: &PowerGrid, clock: &Clock): u64 {
    let (bays, _, _, _) = grid.project(clock.timestamp_ms());
    blend_bays(&bays, option::none()).quantity
}

/// Position of `value` in ascending `sorted`, by binary search.
fun find_sorted(sorted: &vector<u64>, value: u64): Option<u64> {
    let mut low = 0;
    let mut high = sorted.length();
    while (low < high) {
        let mid = (low + high) / 2;
        let at = sorted[mid];
        if (at == value) return option::some(mid);
        if (at < value) low = mid + 1 else high = mid;
    };
    option::none()
}

/// The grid index of each of `module_ids`, in the same order. Up to
/// `SMALL_BATCH` ids, each is looked up on its own; above that, one walk over
/// the grid with a binary search per module, O(n log k) for n connected modules
/// and k ids instead of O(n k). Aborts if an id is listed twice or is not
/// connected.
fun module_idxs(grid: &PowerGrid, module_ids: &vector<u64>): vector<u64> {
    let count = module_ids.length();
    // Positions of `module_ids`, ordered by id.
    let mut order = vector::tabulate!(count, |i| i);
    order.merge_sort_by!(|a, b| module_ids[*a] <= module_ids[*b]);
    let sorted = order.map_ref!(|pos| module_ids[*pos]);
    if (count > 1) (count - 1).do!(|i| assert!(sorted[i] < sorted[i + 1], EDuplicateModule));
    if (count <= SMALL_BATCH) {
        return module_ids.map_ref!(|module_id| {
            grid.modules.get_idx_opt(module_id).destroy_or!(abort EModuleNotConnected)
        })
    };
    let mut idxs = vector::tabulate!(count, |_| 0);
    let mut matched = 0;
    grid.modules.length().do!(|i| {
        let (module_id, _) = grid.modules.get_entry_by_idx(i);
        find_sorted(&sorted, *module_id).do!(|at| {
            *&mut idxs[order[at]] = i;
            matched = matched + 1;
        });
    });
    assert!(matched == count, EModuleNotConnected);
    idxs
}

/// The grid at `now_ms`: its bays, whether it is on, effective capacity and each
/// module's draw (by index into `modules`). Starts from the last settle and
/// steps through each pool's run-out: burn every pool up to the earliest
/// run-out, recompute capacity, trip if desired Firm need no longer fits, and
/// regrant; repeat until `now_ms`. Once tripped nothing burns. Grants between
/// steps are never stored, so a read matches a settle at any time. At most one
/// step per pool in use.
fun project(grid: &PowerGrid, now_ms: u64): (VecMap<u64, FuelBayState>, bool, u64, vector<u64>) {
    grid.project_with(now_ms, true)
}

/// `project`, but the draws come back empty unless `with_draws`, which saves
/// building them for callers that only need the bays.
fun project_with(
    grid: &PowerGrid,
    now_ms: u64,
    with_draws: bool,
): (VecMap<u64, FuelBayState>, bool, u64, vector<u64>) {
    let mut used = 0;
    let mut draws = vector[];
    grid.modules.length().do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        used = used + state.active_draw_at_last_settled;
        if (with_draws) draws.push_back(state.active_draw_at_last_settled);
    });
    // `effective_capacity_of` and the first step's burn inputs from one blend.
    let (rates, capacity) = if (grid.on_at_last_settled) {
        let (rates, capacity) = grid.rates_and_capacity(&pools_of(&grid.bays));
        (option::some(rates), capacity)
    } else (option::none(), 0);
    let (bays, on, capacity, stepped, _) = grid.step(
        grid.bays,
        grid.on_at_last_settled,
        capacity,
        used.min(capacity),
        rates,
        grid.last_settled_ms,
        now_ms,
    );
    if (stepped && with_draws) draws = grid.draws_at(capacity);
    (bays, on, capacity, draws)
}

/// Step `bays` from `from_ms` to `until_ms` at `on`, `capacity` and `load`
/// (`load_of` the draws), through each pool's run-out (see `project`). `rates`
/// are the burn inputs of `bays` if the caller has them. After each step the
/// grants are `draws_at(capacity)`, so only their load is tracked: Firm need if
/// it fits plus Elastic need, capped at capacity. Returns the bays, on,
/// capacity, whether any step ran (else the draws are unchanged), and when
/// each pool that ran dry did, by fuel type.
fun step(
    grid: &PowerGrid,
    mut bays: VecMap<u64, FuelBayState>,
    mut on: bool,
    mut capacity: u64,
    mut load: u64,
    mut rates: Option<vector<PoolRate>>,
    from_ms: u64,
    until_ms: u64,
): (VecMap<u64, FuelBayState>, bool, u64, bool, VecMap<u64, u64>) {
    let mut run_outs = vec_map::empty();
    let mut at = from_ms;
    let mut stepped = false;
    let mut firm = 0;
    let mut elastic = 0;
    while (until_ms > at) {
        if (load == 0) break;
        if (!stepped) (firm, elastic) = grid.desired_need();
        let step_rates = if (rates.is_some()) rates.extract()
        else grid.pool_rates(&pools_of(&bays));
        let step = first_run_out(&step_rates, capacity, load, until_ms - at);
        at = at + step;
        step_rates.do_ref!(|rate| {
            let burn = rate_burn(rate, capacity, load, step);
            if (burn >= (rate.quantity as u128)) run_outs.insert(rate.fuel_type, at);
            let burn = burn.min(rate.quantity as u128) as u64;
            take_from_online_bays(&mut bays, option::some(rate.fuel_type), burn);
        });
        let (next_rates, next_capacity) = grid.rates_and_capacity(&pools_of(&bays));
        capacity = next_capacity;
        if (firm > capacity) {
            on = false;
            capacity = 0;
        };
        load = if (firm <= capacity) firm.saturating_add(elastic).min(capacity) else 0;
        rates.fill(next_rates);
        stepped = true;
    };
    (bays, on, capacity, stepped, run_outs)
}

/// Every pool with `bays`, `on`, `capacity` and `draws` as `project` returns
/// them at `now_ms`, and `pools` from `pools_of(bays)`; see `projected_pools`.
fun pool_views(
    grid: &PowerGrid,
    bays: &VecMap<u64, FuelBayState>,
    pools: &VecMap<u64, Fuel>,
    on: bool,
    capacity: u64,
    draws: &vector<u64>,
    now_ms: u64,
): VecMap<u64, PoolView> {
    let burn_rates = grid.burn_rates(pools, capacity, draws);
    let (_, _, _, _, run_outs) = grid.step(
        *bays,
        on,
        capacity,
        load_of(draws, capacity),
        option::none(),
        now_ms,
        std::u64::max_value!(),
    );
    let mut types = vector[];
    bays.length().do!(|i| {
        let (_, bay) = bays.get_entry_by_idx(i);
        if (bay.online) bay.fuel.fuel_type.do!(|t| if (!types.contains(&t)) types.push_back(t));
    });
    grid.generators.length().do!(|i| {
        let (_, state) = grid.generators.get_entry_by_idx(i);
        if (state.online) {
            let t = burning_type(pools, state).destroy_or!(state.fuel_type);
            if (!types.contains(&t)) types.push_back(t);
        };
    });
    let mut views = vec_map::empty();
    types.do!(|t| {
        let run_out_ms = if (run_outs.contains(&t)) option::some(run_outs[&t]) else option::none();
        let burn_rate = if (burn_rates.contains(&t)) burn_rates[&t] else 0;
        views.insert(
            t,
            PoolView { fuel: blend_bays(bays, option::some(t)), run_out_ms, burn_rate },
        );
    });
    views
}

/// Fuel each burning pool burns per second with `pools` from `pools_of`, and
/// `capacity` and `draws` as `project` returns them, by fuel type: `rate_burn`
/// over one second, so it rounds up like a settle does. Pools that don't burn
/// are left out.
fun burn_rates(
    grid: &PowerGrid,
    pools: &VecMap<u64, Fuel>,
    capacity: u64,
    draws: &vector<u64>,
): VecMap<u64, u64> {
    let mut rates = vec_map::empty();
    let load = load_of(draws, capacity);
    if (load == 0) return rates;
    grid.pool_rates(pools).do_ref!(|rate| {
        let burn = rate_burn(rate, capacity, load, fuel_math::ms_per_second());
        rates.insert(rate.fuel_type, burn.min(std::u64::max_value!() as u128) as u64);
    });
    rates
}

/// MW actually burned: the sum of `draws`, capped at `capacity`.
fun load_of(draws: &vector<u64>, capacity: u64): u64 {
    let mut used = 0;
    draws.do_ref!(|draw| used = used + *draw);
    used.min(capacity)
}

/// Burn inputs of each pool that has a supplying Generator, given `pools`.
fun pool_rates(grid: &PowerGrid, pools: &VecMap<u64, Fuel>): vector<PoolRate> {
    let (rates, _) = grid.rates_and_capacity(pools);
    rates
}

/// `pool_rates` and the capacity the same `pools` give (`capacity_of` their
/// bays), in one walk over the Generators.
fun rates_and_capacity(grid: &PowerGrid, pools: &VecMap<u64, Fuel>): (vector<PoolRate>, u64) {
    let mut rates = vector<PoolRate>[];
    let mut capacity = 0u64;
    grid.generators.length().do!(|i| {
        let (_, state) = grid.generators.get_entry_by_idx(i);
        let output = output_from(pools, state);
        capacity = capacity.saturating_add(output);
        if (output > 0) {
            let fuel_type = burning_type(pools, state).destroy_some();
            let pool = &pools[&fuel_type];
            let idx = rates.find_index!(|rate| rate.fuel_type == fuel_type);
            if (idx.is_none()) {
                rates.push_back(PoolRate {
                    fuel_type: copy fuel_type,
                    quantity: pool.quantity,
                    impulses: vector[],
                    outputs: vector[],
                });
            };
            let last = rates.length() - 1;
            let rate = &mut rates[idx.destroy_or!(last)];
            rate.impulses.push_back(fuel_math::usable_impulse(pool.impulse, state.impulse_limit));
            rate.outputs.push_back(output);
        };
    });
    (rates, capacity)
}

/// A pool's burn over `elapsed_ms` at `load` of `capacity`, uncapped.
fun rate_burn(rate: &PoolRate, capacity: u64, load: u64, elapsed_ms: u64): u128 {
    let mut burn = 0u128;
    rate.impulses.length().do!(|i| {
        burn =
            burn + fuel_math::generator_burn(
                rate.impulses[i],
                capacity,
                rate.outputs[i],
                load as u128,
                elapsed_ms as u128,
            );
    });
    burn
}

/// Milliseconds until the first pool runs dry, or `remaining` if none does
/// within it. Binary search, since rounding up makes a closed form inexact.
fun first_run_out(rates: &vector<PoolRate>, capacity: u64, load: u64, remaining: u64): u64 {
    let mut first = remaining;
    rates.do_ref!(|rate| {
        let quantity = rate.quantity as u128;
        if (rate_burn(rate, capacity, load, first) >= quantity) {
            let mut low = 1;
            let mut high = first;
            while (low < high) {
                let mid = low + (high - low) / 2;
                if (rate_burn(rate, capacity, load, mid) >= quantity) high = mid else low = mid + 1;
            };
            first = low;
        };
    });
    first
}

/// The grid's capacity with `bays`: the sum of each Generator's output. Blends
/// the pools once, so it costs O(bays + generators).
fun capacity_of(grid: &PowerGrid, bays: &VecMap<u64, FuelBayState>): u64 {
    let pools = pools_of(bays);
    let mut total = 0u64;
    grid.generators.length().do!(|i| {
        let (_, state) = grid.generators.get_entry_by_idx(i);
        total = total.saturating_add(output_from(&pools, state));
    });
    total
}

/// A Generator's output with `pools` from `pools_of`, MW at `SCALE`: rated output
/// scaled by the volatility of the pool it burns, or 0 while offline or none of
/// its fuels' pools holds fuel.
fun output_from(pools: &VecMap<u64, Fuel>, state: &GeneratorState): u64 {
    if (!state.online) return 0;
    let fuel_type = burning_type(pools, state);
    if (fuel_type.is_none()) return 0;
    let pool = &pools[fuel_type.borrow()];
    let share = fuel_math::volatility_share(pool.volatility, state.volatility_limit);
    fuel_math::generator_output(state.max_output_mw, share)
}

/// The fuel type a Generator burns given `pools` from `pools_of`: its
/// preferred `fuel_type` while that pool has fuel, else the first of
/// `selectable_fuel_types` in order whose pool does. `None` when none does.
fun burning_type(pools: &VecMap<u64, Fuel>, state: &GeneratorState): Option<u64> {
    if (pools.contains(&state.fuel_type)) return option::some(state.fuel_type);
    let types = &state.selectable_fuel_types;
    types.find_index!(|t| pools.contains(t)).map!(|i| types[i])
}

/// Whether the Generator's preferred or any selectable fuel type is in `types`.
fun lists_any(state: &GeneratorState, types: &vector<u64>): bool {
    types.contains(&state.fuel_type) || state.selectable_fuel_types.any!(|t| types.contains(t))
}

/// Quantity-weighted blend of the online bays holding `fuel_type`, or of every
/// online bay when `None`. The blend's own type is the filter.
fun blend_bays(bays: &VecMap<u64, FuelBayState>, fuel_type: Option<u64>): Fuel {
    let mut sums = empty_sums();
    bays.length().do!(|i| {
        let (_, state) = bays.get_entry_by_idx(i);
        if (feeds(state, &fuel_type)) add_fuel(&mut sums, &state.fuel);
    });
    sums_to_fuel(&sums, fuel_type)
}

/// Every pool with `bays`, by fuel type: the blend of its online bays, as
/// `blend_bays` gives for that type. One pass over the bays. A type with no
/// fuel in an online bay is left out.
fun pools_of(bays: &VecMap<u64, FuelBayState>): VecMap<u64, Fuel> {
    let mut types = vector<u64>[];
    let mut sums = vector<FuelSums>[];
    bays.length().do!(|i| {
        let (_, state) = bays.get_entry_by_idx(i);
        if (state.online && state.fuel.quantity > 0) {
            state.fuel.fuel_type.do_ref!(|t| {
                let idx = types.find_index!(|known| known == t);
                if (idx.is_none()) {
                    types.push_back(*t);
                    sums.push_back(empty_sums());
                };
                let last = types.length() - 1;
                add_fuel(&mut sums[idx.destroy_or!(last)], &state.fuel);
            });
        };
    });
    let mut pools = vec_map::empty();
    types.length().do!(|i| pools.insert(types[i], sums_to_fuel(&sums[i], option::some(types[i]))));
    pools
}

fun empty_sums(): FuelSums {
    FuelSums {
        quantity: 0,
        impulse: 0,
        containment_burden: 0,
        volatility: 0,
        thermal_inefficiency: 0,
        unit_volume: 0,
    }
}

/// Add `fuel` to `sums`, weighted by its quantity; its containment burden counts
/// toward the max only while it holds fuel.
fun add_fuel(sums: &mut FuelSums, fuel: &Fuel) {
    let held = fuel.quantity as u128;
    sums.quantity = sums.quantity + held;
    sums.impulse = sums.impulse + held * (fuel.impulse as u128);
    if (held > 0)
        sums.containment_burden = sums.containment_burden.max(fuel.containment_burden as u128);
    sums.volatility = sums.volatility + held * (fuel.volatility as u128);
    sums.thermal_inefficiency =
        sums.thermal_inefficiency + held * (fuel.thermal_inefficiency as u128);
    sums.unit_volume = sums.unit_volume + held * (fuel.unit_volume as u128);
}

/// The blend `sums` add up to, typed `fuel_type`. Empty when it holds nothing.
/// The quantity fits a u64 because `max_fuel_bay_quantity` caps every bay.
fun sums_to_fuel(sums: &FuelSums, fuel_type: Option<u64>): Fuel {
    let quantity = sums.quantity;
    if (quantity == 0) return empty_fuel();
    Fuel {
        fuel_type,
        quantity: quantity as u64,
        impulse: (sums.impulse / quantity) as u64,
        containment_burden: sums.containment_burden as u64,
        volatility: (sums.volatility / quantity) as u64,
        thermal_inefficiency: (sums.thermal_inefficiency / quantity) as u64,
        unit_volume: sums.unit_volume.div_ceil(quantity) as u64,
    }
}

/// Whether a bay feeds the pool of `fuel_type` (any online bay when `None`).
fun feeds(state: &FuelBayState, fuel_type: &Option<u64>): bool {
    state.online && (fuel_type.is_none() || &state.fuel.fuel_type == fuel_type)
}

/// Take `amount` from the online bays of `fuel_type` (every online bay when
/// `None`), each in proportion to what it holds, so they run dry at the same moment. The rounding remainder comes off the
/// largest online bay, then off the others in install order if that one runs
/// short. A bay that runs dry goes back to empty, type cleared. `amount` must
/// not exceed those bays' total.
fun take_from_online_bays(
    bays: &mut VecMap<u64, FuelBayState>,
    fuel_type: Option<u64>,
    amount: u64,
) {
    if (amount == 0) return;
    let mut total = 0u128;
    bays.length().do!(|i| {
        let (_, state) = bays.get_entry_by_idx(i);
        if (feeds(state, &fuel_type)) total = total + (state.fuel.quantity as u128);
    });
    let mut taken = 0;
    let mut largest_idx = 0;
    let mut largest_amount = 0;
    bays.length().do!(|i| {
        let (_, state) = bays.get_entry_by_idx_mut(i);
        if (feeds(state, &fuel_type) && state.fuel.quantity > 0) {
            if (state.fuel.quantity > largest_amount) {
                largest_amount = state.fuel.quantity;
                largest_idx = i;
            };
            let share = ((state.fuel.quantity as u128) * (amount as u128) / total) as u64;
            state.fuel.quantity = state.fuel.quantity - share;
            taken = taken + share;
        };
    });
    let mut remainder = amount - taken;
    remainder = take_up_to(bays, &fuel_type, largest_idx, remainder);
    bays.length().do!(|i| remainder = take_up_to(bays, &fuel_type, i, remainder));
    bays.length().do!(|i| {
        let (_, state) = bays.get_entry_by_idx_mut(i);
        if (state.fuel.quantity == 0) state.fuel = empty_fuel();
    });
}

/// Take up to `remainder` from the bay at `idx` if it feeds `fuel_type`'s pool.
/// Returns what is still to take.
fun take_up_to(
    bays: &mut VecMap<u64, FuelBayState>,
    fuel_type: &Option<u64>,
    idx: u64,
    remainder: u64,
): u64 {
    if (remainder == 0) return 0;
    let (_, state) = bays.get_entry_by_idx_mut(idx);
    if (!feeds(state, fuel_type)) return remainder;
    let take = remainder.min(state.fuel.quantity);
    state.fuel.quantity = state.fuel.quantity - take;
    remainder - take
}

fun component_label(): String {
    string::utf8(NAME)
}

fun power_grid_permit(): Permit<PowerGrid> {
    internal::permit<PowerGrid>()
}

fun power_grid_requirement_permit(): Permit<PowerGridRequirement> {
    internal::permit<PowerGridRequirement>()
}

// === Test Functions ===

/// `(entity_id, component_id)`.
#[test_only]
public fun installed_fields(installed: &PowerGridInstalled): (ID, u64) {
    (installed.entity_id, installed.component_id)
}

/// `(entity_id, on)`.
#[test_only]
public fun toggled_fields(toggled: &PowerToggled): (ID, bool) {
    (toggled.entity_id, toggled.on)
}

/// `(entity_id, module_id, active_draw)`.
#[test_only]
public fun draw_changed_fields(draw_changed: &DrawChanged): (ID, u64, u64) {
    (draw_changed.entity_id, draw_changed.module_id, draw_changed.active_draw)
}

/// A grid built from parts, for tests that compare settles and regrants.
#[test_only]
public fun new_for_testing(
    on: bool,
    last_settled_ms: u64,
    modules: VecMap<u64, ModuleState>,
    generators: VecMap<u64, GeneratorState>,
    bays: VecMap<u64, FuelBayState>,
): PowerGrid {
    PowerGrid {
        on_at_last_settled: on,
        last_settled_ms,
        modules,
        generators,
        bays,
        stashed: vec_map::empty(),
    }
}

#[test_only]
public fun module_state_for_testing(
    module_spec: ModulePowerSpec,
    desired_online: bool,
    active_draw: u64,
): ModuleState {
    ModuleState { module_spec, desired_online, active_draw_at_last_settled: active_draw }
}

#[test_only]
public fun generator_state_for_testing(
    fuel_type: u64,
    selectable_fuel_types: vector<u64>,
    max_output_mw: u64,
    impulse_limit: u64,
    volatility_limit: u64,
    online: bool,
): GeneratorState {
    GeneratorState {
        fuel_type,
        selectable_fuel_types,
        max_output_mw,
        impulse_limit,
        volatility_limit,
        online,
    }
}

#[test_only]
public fun bay_state_for_testing(capacity: u64, online: bool, fuel: Fuel): FuelBayState {
    FuelBayState { capacity, containment_rating: 0, online, fuel }
}

#[test_only]
public fun copy_for_testing(grid: &PowerGrid): PowerGrid {
    PowerGrid {
        on_at_last_settled: grid.on_at_last_settled,
        last_settled_ms: grid.last_settled_ms,
        modules: grid.modules,
        generators: grid.generators,
        bays: grid.bays,
        stashed: grid.stashed,
    }
}

#[test_only]
public fun destroy_for_testing(grid: PowerGrid) {
    let PowerGrid { .. } = grid;
}

/// Abort unless the two grids hold the same state.
#[test_only]
public fun assert_same_for_testing(a: &PowerGrid, b: &PowerGrid) {
    assert!(a.on_at_last_settled == b.on_at_last_settled);
    assert!(a.last_settled_ms == b.last_settled_ms);
    assert!(a.modules == b.modules);
    assert!(a.generators == b.generators);
    assert!(a.bays == b.bays);
    assert!(a.stashed == b.stashed);
}

/// `project` as a test sees it.
#[test_only]
public fun project_for_testing(
    grid: &PowerGrid,
    now_ms: u64,
): (VecMap<u64, FuelBayState>, bool, u64, vector<u64>) {
    grid.project(now_ms)
}

/// Run-outs `projected_pools` reports, from `project` at `now_ms`.
#[test_only]
public fun pool_views_for_testing(grid: &PowerGrid, now_ms: u64): VecMap<u64, PoolView> {
    let (bays, on, capacity, draws) = grid.project(now_ms);
    grid.pool_views(&bays, &pools_of(&bays), on, capacity, &draws, now_ms)
}

/// `module_idxs` as a test sees it.
#[test_only]
public fun module_idxs_for_testing(grid: &PowerGrid, module_ids: &vector<u64>): vector<u64> {
    grid.module_idxs(module_ids)
}

// The settle and regrant before the walks were merged, kept as the reference
// the merged ones must match exactly.

#[test_only]
public fun settle_reference(grid: &mut PowerGrid, now_ms: u64) {
    if (now_ms <= grid.last_settled_ms) return;
    let (bays, on, _, _) = grid.project_reference(now_ms);
    grid.bays = bays;
    grid.last_settled_ms = now_ms.max(grid.last_settled_ms);
    if (!on) grid.on_at_last_settled = false;
}

#[test_only]
public fun regrant_reference(grid: &mut PowerGrid, entity_id: ID) {
    if (grid.desired_firm_mw() > grid.capacity_mw()) grid.on_at_last_settled = false;
    let draws = grid.draws_at_reference(grid.effective_capacity_mw());
    grid.modules.length().do!(|i| {
        let (module_id, state) = grid.modules.get_entry_by_idx_mut(i);
        let draw = draws[i];
        if (state.active_draw_at_last_settled != draw) {
            state.active_draw_at_last_settled = draw;
            event::emit(DrawChanged { entity_id, module_id: *module_id, active_draw: draw });
        };
    });
}

#[test_only]
public fun project_reference(
    grid: &PowerGrid,
    now_ms: u64,
): (VecMap<u64, FuelBayState>, bool, u64, vector<u64>) {
    let draws = vector::tabulate!(grid.modules.length(), |i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        state.active_draw_at_last_settled
    });
    let capacity = if (grid.on_at_last_settled) grid.capacity_of(&grid.bays) else 0;
    let (bays, on, capacity, draws, _) = grid.step_reference(
        grid.bays,
        grid.on_at_last_settled,
        capacity,
        draws,
        grid.last_settled_ms,
        now_ms,
    );
    (bays, on, capacity, draws)
}

/// Run-outs from the reference step, as `pool_views` finds them.
#[test_only]
public fun run_outs_reference(grid: &PowerGrid, now_ms: u64): VecMap<u64, u64> {
    let (bays, on, capacity, draws) = grid.project_reference(now_ms);
    let (_, _, _, _, run_outs) = grid.step_reference(
        bays,
        on,
        capacity,
        draws,
        now_ms,
        std::u64::max_value!(),
    );
    run_outs
}

#[test_only]
fun step_reference(
    grid: &PowerGrid,
    mut bays: VecMap<u64, FuelBayState>,
    mut on: bool,
    mut capacity: u64,
    mut draws: vector<u64>,
    from_ms: u64,
    until_ms: u64,
): (VecMap<u64, FuelBayState>, bool, u64, vector<u64>, VecMap<u64, u64>) {
    let mut run_outs = vec_map::empty();
    let mut at = from_ms;
    while (until_ms > at) {
        let load = load_of(&draws, capacity);
        if (load == 0) break;
        let rates = grid.pool_rates_reference(&pools_of(&bays));
        let step = first_run_out(&rates, capacity, load, until_ms - at);
        at = at + step;
        rates.do_ref!(|rate| {
            let burn = rate_burn(rate, capacity, load, step);
            if (burn >= (rate.quantity as u128)) run_outs.insert(rate.fuel_type, at);
            let burn = burn.min(rate.quantity as u128) as u64;
            take_from_online_bays(&mut bays, option::some(rate.fuel_type), burn);
        });
        capacity = grid.capacity_of(&bays);
        if (grid.desired_firm_mw() > capacity) {
            on = false;
            capacity = 0;
        };
        draws = grid.draws_at_reference(capacity);
    };
    (bays, on, capacity, draws, run_outs)
}

#[test_only]
fun draws_at_reference(grid: &PowerGrid, capacity: u64): vector<u64> {
    let mut firm_cost = 0u64;
    grid.modules.length().do!(|i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        if (state.desired_online && state.module_spec.draw_kind == DrawKind::Firm) {
            firm_cost = firm_cost.saturating_add(state.module_spec.power_req);
        };
    });
    let firm_fits = firm_cost <= capacity;
    let mut leftover = if (firm_fits) capacity - firm_cost else 0;
    vector::tabulate!(grid.modules.length(), |i| {
        let (_, state) = grid.modules.get_entry_by_idx(i);
        let module_spec = state.module_spec;
        if (!state.desired_online) 0
        else if (module_spec.draw_kind == DrawKind::Firm) {
            if (firm_fits) module_spec.power_req else 0
        } else {
            let grant = module_spec.power_req.min(leftover);
            leftover = leftover - grant;
            grant
        }
    })
}

#[test_only]
fun pool_rates_reference(grid: &PowerGrid, pools: &VecMap<u64, Fuel>): vector<PoolRate> {
    let mut rates = vector<PoolRate>[];
    grid.generators.length().do!(|i| {
        let (_, state) = grid.generators.get_entry_by_idx(i);
        let output = output_from(pools, state);
        if (output > 0) {
            let fuel_type = burning_type(pools, state).destroy_some();
            let pool = &pools[&fuel_type];
            let idx = rates.find_index!(|rate| rate.fuel_type == fuel_type);
            if (idx.is_none()) {
                rates.push_back(PoolRate {
                    fuel_type: copy fuel_type,
                    quantity: pool.quantity,
                    impulses: vector[],
                    outputs: vector[],
                });
            };
            let last = rates.length() - 1;
            let rate = &mut rates[idx.destroy_or!(last)];
            rate.impulses.push_back(fuel_math::usable_impulse(pool.impulse, state.impulse_limit));
            rate.outputs.push_back(output);
        };
    });
    rates
}

/// `module_idxs` with each id looked up on its own, whatever the batch size.
#[test_only]
public fun module_idxs_reference(grid: &PowerGrid, module_ids: &vector<u64>): vector<u64> {
    let count = module_ids.length();
    let mut sorted = *module_ids;
    sorted.insertion_sort_by!(|a, b| *a <= *b);
    if (count > 1) (count - 1).do!(|i| assert!(sorted[i] < sorted[i + 1], EDuplicateModule));
    module_ids.map_ref!(|module_id| {
        grid.modules.get_idx_opt(module_id).destroy_or!(abort EModuleNotConnected)
    })
}
