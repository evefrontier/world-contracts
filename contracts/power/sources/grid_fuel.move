/// Fuel bay install, uninstall, online state and deposits. A fuel bay connects
/// to the grid inside its install, offline and holding its own fuel. An
/// uninstalled bay's fuel stays on the grid as a stash until the bay is refitted
/// here or the service takes it out as a `FuelLoad`, to refit on another
/// Creation, stash elsewhere, or destroy. Borrows the grid and asks `power_grid` to
/// write the bay.
module power::grid_fuel;

use core::{access, admin_service, entity::Entity, request::Request, requirement::Requirement};
use power::{fuel_bay, fuel_properties, power_grid::{Self, Fuel, PowerGrid}};
use std::string::String;
use sui::{bcs, clock::Clock, event};
use variant::variant::Variant;

// === Errors ===

#[error(code = 0)]
const EFuelOverCapacity: vector<u8> = b"Fuel volume would exceed the fuel bay's capacity";
#[error(code = 1)]
const EZeroFuel: vector<u8> = b"Fuel amount must be greater than zero";
#[error(code = 2)]
const EFuelTypeNotAllowed: vector<u8> = b"Fuel type is not allowed by the requirement";
#[error(code = 3)]
const EBurdenAboveMax: vector<u8> = b"Fuel containment burden is above the requirement";
#[error(code = 4)]
const EFuelAmountBelowMin: vector<u8> = b"Fuel amount is below the requirement";
#[error(code = 5)]
const EFuelAmountAboveMax: vector<u8> = b"Fuel amount is above the requirement";
#[error(code = 6)]
const EFuelBayNotConnected: vector<u8> = b"Fuel bay is not connected to this power grid";
#[error(code = 7)]
const EWrongTenant: vector<u8> = b"Fuel bays can only move between entities of the same tenant";
#[error(code = 8)]
const EFuelBayAlreadyOnline: vector<u8> = b"Fuel bay is already online";
#[error(code = 9)]
const EFuelBayAlreadyOffline: vector<u8> = b"Fuel bay is already offline";
#[error(code = 10)]
const EStashMissing: vector<u8> = b"No stashed fuel for this fuel bay on this power grid";
#[error(code = 11)]
const EStashExists: vector<u8> = b"Fuel bay is already connected or stashed on this power grid";
#[error(code = 12)]
const EWrongFuelBay: vector<u8> = b"Fuel load belongs to another fuel bay";
#[error(code = 13)]
const EFuelShort: vector<u8> = b"The fuel pool holds less fuel than the withdrawal";
#[error(code = 14)]
const ETooManyFuelBays: vector<u8> =
    b"Power grid has reached its maximum fitted and stashed fuel bays";
#[error(code = 16)]
const EZeroImpulse: vector<u8> = b"Fuel with zero impulse holds no energy";
#[error(code = 17)]
const EFuelTypeMismatch: vector<u8> = b"Fuel bay holds another fuel type";
#[error(code = 18)]
const EBayShort: vector<u8> = b"Fuel bay holds less fuel than the siphon";
#[error(code = 19)]
const EZeroVolatility: vector<u8> = b"Fuel with zero volatility gives no output";
#[error(code = 20)]
const EVariantWrongTenant: vector<u8> = b"Fuel variant belongs to another tenant";
#[error(code = 21)]
const EFuelBayOffline: vector<u8> = b"Fuel bay is offline";
#[error(code = 22)]
const EFuelBayTooHeavy: vector<u8> = b"Fuel mass would exceed the cap on one fuel bay";
#[error(code = 23)]
const ENoFuelBays: vector<u8> = b"No fuel bays given";
#[error(code = 24)]
const ELengthMismatch: vector<u8> = b"Fuel bay arguments differ in length";

// === Structs ===

/// Permission to switch a fuel bay on or off (ADR 0007).
public struct OperateFuelBay() has drop;

/// Permission to load fuel into a bay; built by the game client (ADR 0007).
public struct Refuel() has drop;

/// A fuel bay's exact fuel taken out of a grid by `take_stash`. It has no
/// abilities, so the same transaction must refit it with `install_with_fuel`,
/// stash it on a grid with `stash_load`, or destroy it with `destroy_fuel_load`.
public struct FuelLoad {
    tenant: String,
    entity_id: ID,
    fuel_bay_id: u64,
    fuel: Fuel,
}

// === Events ===

public struct FuelBayAttached has copy, drop {
    entity_id: ID,
    fuel_bay_id: u64,
    capacity: u64,
    containment_rating: u64,
}

public struct FuelBayDetached has copy, drop {
    entity_id: ID,
    fuel_bay_id: u64,
}

/// A fuel load was destroyed; its fuel is gone.
public struct FuelLoadDestroyed has copy, drop {
    entity_id: ID,
    fuel_bay_id: u64,
    fuel_type: Option<u64>,
    quantity: u64,
    impulse: u64,
    containment_burden: u64,
    volatility: u64,
    thermal_inefficiency: u64,
    unit_volume: u64,
}

public struct FuelBayToggled has copy, drop {
    entity_id: ID,
    fuel_bay_id: u64,
    online: bool,
}

/// The service took `quantity` (at `SCALE`, 1e-9 kg) of `fuel_type` for a warp, from
/// bay `fuel_bay_id` if set, else from the pool. `remaining` is what the pool
/// holds after.
public struct FuelWithdrawn has copy, drop {
    entity_id: ID,
    fuel_type: u64,
    fuel_bay_id: Option<u64>,
    quantity: u64,
    remaining: u64,
}

/// The admin siphoned `quantity` (at `SCALE`, 1e-9 kg) out of one bay, with the
/// bay's values (at `SCALE`) at that moment. The service asks the game which
/// variant that fuel is and mints the stack from it in `tenant`.
public struct FuelSiphoned has copy, drop {
    tenant: String,
    entity_id: ID,
    fuel_bay_id: u64,
    fuel_type: u64,
    quantity: u64,
    impulse: u64,
    volatility: u64,
    containment_burden: u64,
    thermal_inefficiency: u64,
    /// m³ per kg at `SCALE` (1 / density) of the bay's blend.
    unit_volume: u64,
}

/// Fuel was loaded into a bay; the `resulting_*` values are that bay after blending.
/// Every amount and stat is at `SCALE` (1e9), as deposited.
public struct FuelAdded has copy, drop {
    entity_id: ID,
    fuel_bay_id: u64,
    fuel_type: u64,
    amount: u64,
    resulting_amount: u64,
    resulting_impulse: u64,
    resulting_containment_burden: u64,
    resulting_volatility: u64,
    resulting_thermal_inefficiency: u64,
    /// m³ per kg at `SCALE` (1 / density) of the blend.
    resulting_unit_volume: u64,
}

// === Public Functions ===

/// Install a fuel bay of `capacity` (volume, nano-m³) and `containment_rating`
/// (at `SCALE`), `online` or offline. It takes back its stashed fuel if this grid holds any for
/// `component_id`, else starts empty. Admin-gated. Aborts if the stash exceeds
/// `capacity`.
public fun install(
    entity: &mut Entity,
    component_id: u64,
    name: Option<String>,
    capacity: u64,
    containment_rating: u64,
    online: bool,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    connect(
        entity,
        component_id,
        name,
        capacity,
        containment_rating,
        option::none(),
        online,
        clock,
        ctx,
    )
}

/// Install a fuel bay holding `load`, `online` or offline. `load` must be this bay's fuel
/// from the same tenant. Admin-gated. Aborts if the load exceeds `capacity`.
public fun install_with_fuel(
    entity: &mut Entity,
    fuel_bay_id: u64,
    name: Option<String>,
    capacity: u64,
    containment_rating: u64,
    load: FuelLoad,
    online: bool,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let fuel = unpack_for(entity, fuel_bay_id, load);
    connect(
        entity,
        fuel_bay_id,
        name,
        capacity,
        containment_rating,
        option::some(fuel),
        online,
        clock,
        ctx,
    )
}

/// Uninstall a fuel bay. Its exact fuel stays on this grid as a stash, which
/// never burns, until `install` refits it here or `take_stash` takes it out.
/// Admin-gated.
public fun uninstall(
    entity: &mut Entity,
    fuel_bay_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let (req, fuel) = detach(entity, fuel_bay_id, clock, ctx);
    power_grid::grid_mut(entity).stash_fuel(fuel_bay_id, fuel);
    req
}

/// Move fuel bay `fuel_bay_id` from `from` to `to` with its exact fuel, keeping
/// its online state, like `grid_generator::migrate`. Admin-gated: returns
/// `from`'s request, then `to`'s.
public fun migrate(
    from: &mut Entity,
    to: &mut Entity,
    fuel_bay_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, Request) {
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    let state = power_grid::fuel_bay_state(from, fuel_bay_id);
    let name = fuel_bay::name(from, fuel_bay_id);
    // The fuel goes straight across: it is never stashed on `from`.
    let (from_req, fuel) = detach(from, fuel_bay_id, clock, ctx);
    let to_req = connect(
        to,
        fuel_bay_id,
        name,
        state.capacity(),
        state.containment_rating(),
        option::some(fuel),
        state.bay_online(),
        clock,
        ctx,
    );
    (from_req, to_req)
}

/// `install` for many fuel bays under one lock and one admin request: entry `i`
/// of each vector describes bay `component_ids[i]`, which takes back its stash
/// if this grid holds one. The grid settles and regrants once for the batch.
public fun install_batch(
    entity: &mut Entity,
    component_ids: vector<u64>,
    names: vector<Option<String>>,
    capacities: vector<u64>,
    containment_ratings: vector<u64>,
    onlines: vector<bool>,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let count = component_ids.length();
    assert!(count > 0, ENoFuelBays);
    assert!(
        names.length() == count && capacities.length() == count
            && containment_ratings.length() == count && onlines.length() == count,
        ELengthMismatch,
    );
    connect_batch(
        entity,
        component_ids,
        names,
        capacities,
        containment_ratings,
        vector::tabulate!(count, |_| option::none()),
        onlines,
        clock,
        ctx,
    )
}

/// `uninstall` for many fuel bays under one lock and one admin request: each
/// bay's fuel stays on this grid as its stash. The grid settles and regrants
/// once for the batch.
public fun uninstall_batch(
    entity: &mut Entity,
    fuel_bay_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let (req, fuels) = detach_batch(entity, fuel_bay_ids, clock, ctx);
    let grid = power_grid::grid_mut(entity);
    fuel_bay_ids.length().do!(|i| grid.stash_fuel(fuel_bay_ids[i], fuels[i]));
    req
}

/// `migrate` for many fuel bays under one request per entity, each with its
/// exact fuel and online state. Each grid settles and regrants once for the
/// batch. Returns `from`'s request, then `to`'s.
public fun migrate_batch(
    from: &mut Entity,
    to: &mut Entity,
    fuel_bay_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, Request) {
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    assert!(!fuel_bay_ids.is_empty(), ENoFuelBays);
    fuel_bay_ids.do_ref!(
        |id| assert!(power_grid::is_fuel_bay_connected(from, *id), EFuelBayNotConnected),
    );
    let states = fuel_bay_ids.map_ref!(|id| power_grid::fuel_bay_state(from, *id));
    let names = fuel_bay_ids.map_ref!(|id| fuel_bay::name(from, *id));
    // The fuel goes straight across: it is never stashed on `from`.
    let (from_req, fuels) = detach_batch(from, fuel_bay_ids, clock, ctx);
    let to_req = connect_batch(
        to,
        fuel_bay_ids,
        names,
        states.map_ref!(|s| s.capacity()),
        states.map_ref!(|s| s.containment_rating()),
        fuels.map!(|fuel| option::some(fuel)),
        states.map_ref!(|s| s.bay_online()),
        clock,
        ctx,
    );
    (from_req, to_req)
}

/// Take bay `fuel_bay_id`'s stash out of the grid as a `FuelLoad`, when the
/// service moves or destroys the uninstalled bay item. The request needs a
/// `manage_stash_requirement`, and the frame then requires the admin.
public fun take_stash(entity: &mut Entity, req: &mut Request, fuel_bay_id: u64): FuelLoad {
    let tenant = entity.key().tenant();
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::manage_stash_permit(),
    );
    let fuel = grid.take_stash(fuel_bay_id).destroy_or!(abort EStashMissing);
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
    FuelLoad { tenant, entity_id, fuel_bay_id, fuel }
}

/// Stash `load` on this grid, for a bay item that arrives here uninstalled.
/// Same tenant only. The request needs a `manage_stash_requirement`, and the
/// frame then requires the admin.
public fun stash_load(entity: &mut Entity, req: &mut Request, load: FuelLoad) {
    let fuel_bay_id = load.fuel_bay_id;
    let fuel = unpack_for(entity, fuel_bay_id, load);
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::manage_stash_permit(),
    );
    assert!(
        !power_grid::bays(grid).contains(&fuel_bay_id)
            && !power_grid::stashed(grid).contains(&fuel_bay_id),
        EStashExists,
    );
    assert_room_for_bay(grid);
    grid.stash_fuel(fuel_bay_id, fuel);
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// Take `quantity` of `fuel_type` (at `SCALE`, 1e-9 kg), all or nothing. With
/// `fuel_bay_id`, only that online bay gives; without, each online bay of the
/// pool gives in proportion to what it holds. The game server calls it before a
/// warp with the warp's cost; an abort means no warp. Settles first, so burn
/// counts before the check. The request needs a `withdraw_fuel_requirement`, and
/// the frame then requires the admin.
public fun withdraw_fuel(
    entity: &mut Entity,
    req: &mut Request,
    fuel_type: u64,
    fuel_bay_id: Option<u64>,
    quantity: u64,
    clock: &Clock,
) {
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::withdraw_fuel_permit(),
    );
    assert!(quantity > 0, EZeroFuel);
    grid.settle(clock);
    let remaining = fuel_bay_id
        .map!(|id| withdraw_from_bay(grid, id, fuel_type, quantity))
        .destroy_or!(withdraw_from_pool(grid, fuel_type, quantity));
    grid.regrant(entity_id);
    event::emit(FuelWithdrawn { entity_id, fuel_type, fuel_bay_id, quantity, remaining });
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// Siphon `quantity` (at `SCALE`, 1e-9 kg; whole 0.0001 kg, at least 0.01 kg) out of bay
/// `fuel_bay_id`, online or not.
/// Settles first, so burn counts before the check. Emits `FuelSiphoned` with
/// the bay's values, from which the service mints the stack. The request needs
/// a `siphon_requirement`, and the frame then requires the admin.
public fun siphon(
    entity: &mut Entity,
    req: &mut Request,
    fuel_bay_id: u64,
    quantity: u64,
    clock: &Clock,
) {
    let entity_id = entity.id();
    let tenant = entity.key().tenant();
    fuel_properties::assert_whole_step(quantity);
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::siphon_permit(),
    );
    assert!(power_grid::bays(grid).contains(&fuel_bay_id), EFuelBayNotConnected);
    assert!(quantity > 0, EZeroFuel);
    fuel_properties::assert_min_stack(quantity);
    grid.settle(clock);
    assert!(grid.bay_state(fuel_bay_id).fuel().quantity() >= quantity, EBayShort);
    let taken = grid.take_from_bay(fuel_bay_id, quantity);
    grid.regrant(entity_id);
    event::emit(FuelSiphoned {
        tenant,
        entity_id,
        fuel_bay_id,
        fuel_type: taken.fuel_type().destroy_some(),
        quantity,
        impulse: taken.impulse(),
        volatility: taken.volatility(),
        containment_burden: taken.containment_burden(),
        thermal_inefficiency: taken.thermal_inefficiency(),
        unit_volume: taken.unit_volume(),
    });
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// Destroy a fuel load whose bay item no longer exists.
public fun destroy_fuel_load(load: FuelLoad) {
    let FuelLoad { tenant: _, entity_id, fuel_bay_id, fuel } = load;
    event::emit(FuelLoadDestroyed {
        entity_id,
        fuel_bay_id,
        fuel_type: fuel.fuel_type(),
        quantity: fuel.quantity(),
        impulse: fuel.impulse(),
        containment_burden: fuel.containment_burden(),
        volatility: fuel.volatility(),
        thermal_inefficiency: fuel.thermal_inefficiency(),
        unit_volume: fuel.unit_volume(),
    });
}

/// Bring a fuel bay online or offline. An offline bay keeps its fuel and feeds
/// nothing. Settles first, because burn depends on which bays feed the grid.
public fun set_fuel_bay(
    entity: &mut Entity,
    req: &mut Request,
    fuel_bay_id: u64,
    online: bool,
    clock: &Clock,
) {
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    assert!(power_grid::bays(grid).contains(&fuel_bay_id), EFuelBayNotConnected);
    grid.settle(clock);
    let already_online = grid.bay_state(fuel_bay_id).bay_online();
    if (online) assert!(!already_online, EFuelBayAlreadyOnline)
    else assert!(already_online, EFuelBayAlreadyOffline);
    grid.set_bay_online(fuel_bay_id, online);
    event::emit(FuelBayToggled { entity_id, fuel_bay_id, online });
    grid.regrant(entity_id);
    frame.require(access::requirement<OperateFuelBay>());
    req.enqueue(frame);
}

/// `set_fuel_bay` for many bays, all switched to `online`, with the same action
/// and permission. The grid settles and regrants once for the batch. Aborts if
/// any bay is already in that state.
public fun set_fuel_bays(
    entity: &mut Entity,
    req: &mut Request,
    fuel_bay_ids: vector<u64>,
    online: bool,
    clock: &Clock,
) {
    assert!(!fuel_bay_ids.is_empty(), ENoFuelBays);
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    grid.settle(clock);
    fuel_bay_ids.do_ref!(|id| {
        assert!(power_grid::bays(grid).contains(id), EFuelBayNotConnected);
        let already_online = grid.bay_state(*id).bay_online();
        if (online) assert!(!already_online, EFuelBayAlreadyOnline)
        else assert!(already_online, EFuelBayAlreadyOffline);
        grid.set_bay_online(*id, online);
    });
    grid.regrant(entity_id);
    fuel_bay_ids.do!(|fuel_bay_id| event::emit(FuelBayToggled { entity_id, fuel_bay_id, online }));
    frame.require(access::requirement<OperateFuelBay>());
    req.enqueue(frame);
}

// TODO: an `Item` to fuel path once inventory can connect to the fuel bay.
/// Load `amount` of a fuel variant into one bay and blend its stats by weighted
/// average, if it meets the owner's `FuelRequirement`. An empty bay takes any
/// type and locks to it until it runs dry; zero-impulse fuel is refused. The fuel
/// type and stats come from `variant`; `amount` is in its base units (1e-9 kg,
/// the grid's `SCALE`) and must be whole 0.0001 kg.
public fun deposit_fuel(
    entity: &mut Entity,
    req: &mut Request,
    fuel_bay_id: u64,
    variant: &Variant,
    amount: u64,
    clock: &Clock,
) {
    let entity_id = entity.id();
    assert_variant_tenant(entity, variant);
    let (requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::deposit_fuel_permit(),
    );
    let fuel_type = variant.key().type_id();
    let (
        impulse,
        containment_burden,
        volatility,
        thermal_inefficiency,
    ) = fuel_properties::from_variant(
        variant,
    );
    assert_fuel_stats(amount, impulse, volatility);
    enforce_fuel(&requirement, fuel_type, amount, impulse, containment_burden);
    blend_deposit(
        grid,
        entity_id,
        fuel_bay_id,
        fuel_type,
        amount,
        impulse,
        containment_burden,
        volatility,
        thermal_inefficiency,
        variant.unit_volume(),
        clock,
    );
    frame.require(access::requirement<Refuel>());
    frame.require(admin_service::sponsor_requirement());
    req.enqueue(frame);
}

/// Load fuel into one bay like `deposit_fuel`, without the owner and without
/// the owner's `FuelRequirement`. The request needs an
/// `admin_deposit_fuel_requirement`, and the frame then requires the admin.
public fun admin_deposit_fuel(
    entity: &mut Entity,
    req: &mut Request,
    fuel_bay_id: u64,
    variant: &Variant,
    amount: u64,
    clock: &Clock,
) {
    let entity_id = entity.id();
    assert_variant_tenant(entity, variant);
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::admin_deposit_fuel_permit(),
    );
    let (
        impulse,
        containment_burden,
        volatility,
        thermal_inefficiency,
    ) = fuel_properties::from_variant(
        variant,
    );
    assert_fuel_stats(amount, impulse, volatility);
    blend_deposit(
        grid,
        entity_id,
        fuel_bay_id,
        variant.key().type_id(),
        amount,
        impulse,
        containment_burden,
        volatility,
        thermal_inefficiency,
        variant.unit_volume(),
        clock,
    );
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

// === View Functions ===

public fun load_entity_id(load: &FuelLoad): ID {
    load.entity_id
}

public fun load_fuel_bay_id(load: &FuelLoad): u64 {
    load.fuel_bay_id
}

public fun load_tenant(load: &FuelLoad): String {
    load.tenant
}

public fun load_fuel(load: &FuelLoad): Fuel {
    load.fuel
}

/// Quantity at `SCALE`.
public fun load_amount(load: &FuelLoad): u64 {
    load.fuel.quantity()
}

public fun load_impulse(load: &FuelLoad): u64 {
    load.fuel.impulse()
}

public fun load_containment_burden(load: &FuelLoad): u64 {
    load.fuel.containment_burden()
}

public fun load_volatility(load: &FuelLoad): u64 {
    load.fuel.volatility()
}

public fun load_fuel_type(load: &FuelLoad): Option<u64> {
    load.fuel.fuel_type()
}

public fun load_thermal_inefficiency(load: &FuelLoad): u64 {
    load.fuel.thermal_inefficiency()
}

// === Private Functions ===

/// Unpack `load` for bay `fuel_bay_id` on `entity`. Aborts unless the load is
/// that bay's fuel and from the same tenant.
fun unpack_for(entity: &Entity, fuel_bay_id: u64, load: FuelLoad): Fuel {
    let FuelLoad { tenant, entity_id: _, fuel_bay_id: load_bay_id, fuel } = load;
    assert!(tenant == entity.key().tenant(), EWrongTenant);
    assert!(load_bay_id == fuel_bay_id, EWrongFuelBay);
    fuel
}

/// Install the bay component and connect it to the grid, `online` or offline, holding
/// `moved` fuel if given, else this grid's stash for it, else nothing.
fun connect(
    entity: &mut Entity,
    fuel_bay_id: u64,
    name: Option<String>,
    capacity: u64,
    containment_rating: u64,
    moved: Option<Fuel>,
    online: bool,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let entity_id = entity.id();
    let req = fuel_bay::install(entity, fuel_bay_id, name, ctx);
    let grid = power_grid::grid_mut(entity);
    let stash = grid.take_stash(fuel_bay_id);
    assert!(moved.is_none() || stash.is_none(), EStashExists);
    assert_room_for_bay(grid);
    let restored = if (moved.is_some()) moved else stash;
    let fuel = restored.destroy_or!(power_grid::empty_fuel());
    assert_fits(capacity, &fuel);
    grid.settle(clock);
    grid.connect_fuel_bay(fuel_bay_id, capacity, containment_rating, fuel);
    if (online) grid.set_bay_online(fuel_bay_id, true);
    grid.regrant(entity_id);
    event::emit(FuelBayAttached { entity_id, fuel_bay_id, capacity, containment_rating });
    if (online) event::emit(FuelBayToggled { entity_id, fuel_bay_id, online });
    req
}

/// `connect` for many bays: one admin request, one settle and one regrant.
/// `moved[i]` is bay `i`'s fuel if given, else this grid's stash for it, else nothing.
fun connect_batch(
    entity: &mut Entity,
    fuel_bay_ids: vector<u64>,
    names: vector<Option<String>>,
    capacities: vector<u64>,
    containment_ratings: vector<u64>,
    moved: vector<Option<Fuel>>,
    onlines: vector<bool>,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let entity_id = entity.id();
    let req = fuel_bay::install_batch(entity, fuel_bay_ids, names, ctx);
    let grid = power_grid::grid_mut(entity);
    grid.settle(clock);
    fuel_bay_ids.length().do!(|i| {
        let fuel_bay_id = fuel_bay_ids[i];
        let stash = grid.take_stash(fuel_bay_id);
        assert!(moved[i].is_none() || stash.is_none(), EStashExists);
        assert_room_for_bay(grid);
        let restored = if (moved[i].is_some()) moved[i] else stash;
        let fuel = restored.destroy_or!(power_grid::empty_fuel());
        assert_fits(capacities[i], &fuel);
        grid.connect_fuel_bay(fuel_bay_id, capacities[i], containment_ratings[i], fuel);
        if (onlines[i]) grid.set_bay_online(fuel_bay_id, true);
    });
    grid.regrant(entity_id);
    fuel_bay_ids.length().do!(|i| {
        let fuel_bay_id = fuel_bay_ids[i];
        event::emit(FuelBayAttached {
            entity_id,
            fuel_bay_id,
            capacity: capacities[i],
            containment_rating: containment_ratings[i],
        });
        if (onlines[i]) event::emit(FuelBayToggled { entity_id, fuel_bay_id, online: true });
    });
    req
}

/// Uninstall the bay component and disconnect it from the grid, returning its
/// fuel. The caller stashes the fuel or moves it on.
fun detach(
    entity: &mut Entity,
    fuel_bay_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, Fuel) {
    assert!(power_grid::is_fuel_bay_connected(entity, fuel_bay_id), EFuelBayNotConnected);
    let entity_id = entity.id();
    let req = fuel_bay::uninstall(entity, fuel_bay_id, ctx);
    let grid = power_grid::grid_mut(entity);
    grid.settle(clock);
    let fuel = grid.disconnect_fuel_bay(fuel_bay_id);
    grid.regrant(entity_id);
    event::emit(FuelBayDetached { entity_id, fuel_bay_id });
    (req, fuel)
}

/// `detach` for many bays: one admin request, one settle and one regrant.
/// Returns each bay's fuel in input order.
fun detach_batch(
    entity: &mut Entity,
    fuel_bay_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, vector<Fuel>) {
    assert!(!fuel_bay_ids.is_empty(), ENoFuelBays);
    fuel_bay_ids.do_ref!(
        |id| assert!(power_grid::is_fuel_bay_connected(entity, *id), EFuelBayNotConnected),
    );
    let entity_id = entity.id();
    let req = fuel_bay::uninstall_batch(entity, fuel_bay_ids, ctx);
    let grid = power_grid::grid_mut(entity);
    grid.settle(clock);
    let fuels = fuel_bay_ids.map_ref!(|id| grid.disconnect_fuel_bay(*id));
    grid.regrant(entity_id);
    fuel_bay_ids.do!(|fuel_bay_id| event::emit(FuelBayDetached { entity_id, fuel_bay_id }));
    (req, fuels)
}

/// Take `quantity` from the pool of `fuel_type` and return what it holds after.
fun withdraw_from_pool(grid: &mut PowerGrid, fuel_type: u64, quantity: u64): u64 {
    let held = grid.pool_fuel(fuel_type).quantity();
    assert!(held >= quantity, EFuelShort);
    grid.take_from_pool(fuel_type, quantity);
    held - quantity
}

/// Take `quantity` of `fuel_type` from online bay `fuel_bay_id`; return what the pool holds after.
fun withdraw_from_bay(grid: &mut PowerGrid, fuel_bay_id: u64, fuel_type: u64, quantity: u64): u64 {
    assert!(power_grid::bays(grid).contains(&fuel_bay_id), EFuelBayNotConnected);
    let bay = grid.bay_state(fuel_bay_id);
    assert!(bay.bay_online(), EFuelBayOffline);
    let fuel = bay.fuel();
    fuel.fuel_type().do!(|held| assert!(held == fuel_type, EFuelTypeMismatch));
    assert!(fuel.quantity() >= quantity, EBayShort);
    grid.take_from_bay(fuel_bay_id, quantity);
    grid.pool_fuel(fuel_type).quantity()
}

/// Abort unless the grid has room for one more fitted or stashed bay.
fun assert_room_for_bay(grid: &PowerGrid) {
    let held = power_grid::bays(grid).length() + power_grid::stashed(grid).length();
    assert!(held < power_grid::max_fuel_bays(), ETooManyFuelBays);
}

fun assert_fuel_stats(amount: u64, impulse: u64, volatility: u64) {
    assert!(amount > 0, EZeroFuel);
    assert!(impulse > 0, EZeroImpulse);
    assert!(volatility > 0, EZeroVolatility);
}

/// Settle, then blend `amount` (base units) at `unit_volume` into bay
/// `fuel_bay_id`, check the blend's volume fits, and emit `FuelAdded`.
fun blend_deposit(
    grid: &mut PowerGrid,
    entity_id: ID,
    fuel_bay_id: u64,
    fuel_type: u64,
    amount: u64,
    impulse: u64,
    containment_burden: u64,
    volatility: u64,
    thermal_inefficiency: u64,
    unit_volume: u64,
    clock: &Clock,
) {
    assert!(power_grid::bays(grid).contains(&fuel_bay_id), EFuelBayNotConnected);
    grid.settle(clock);
    let bay = grid.bay_state(fuel_bay_id);
    bay.fuel().fuel_type().do!(|held| assert!(held == fuel_type, EFuelTypeMismatch));
    fuel_properties::assert_whole_step(amount);
    let held = bay.fuel().quantity() as u128;
    assert!(
        held + (amount as u128) <= (power_grid::max_fuel_bay_quantity() as u128),
        EFuelBayTooHeavy,
    );
    grid.blend_into_bay(
        fuel_bay_id,
        power_grid::new_fuel(
            fuel_type,
            amount,
            impulse,
            containment_burden,
            volatility,
            thermal_inefficiency,
            unit_volume,
        ),
    );
    let bay = grid.bay_state(fuel_bay_id);
    assert_fits(bay.capacity(), &bay.fuel());
    let fuel = bay.fuel();
    event::emit(FuelAdded {
        entity_id,
        fuel_bay_id,
        fuel_type,
        amount,
        resulting_amount: fuel.quantity(),
        resulting_impulse: fuel.impulse(),
        resulting_containment_burden: fuel.containment_burden(),
        resulting_volatility: fuel.volatility(),
        resulting_thermal_inefficiency: fuel.thermal_inefficiency(),
        resulting_unit_volume: fuel.unit_volume(),
    });
    grid.regrant(entity_id);
}

/// Abort unless the fuel variant is in the entity's tenant.
fun assert_variant_tenant(entity: &Entity, variant: &Variant) {
    assert!(variant.key().tenant() == entity.key().tenant(), EVariantWrongTenant);
}

/// Abort unless `fuel`'s volume fits a bay of `capacity` nano-m³.
fun assert_fits(capacity: u64, fuel: &Fuel) {
    assert!(power_grid::fuel_volume(fuel) <= (capacity as u128), EFuelOverCapacity);
}

/// Abort if a deposit breaks a `FuelRequirement`. Mirrors its field order.
fun enforce_fuel(
    requirement: &Requirement,
    fuel_type: u64,
    amount: u64,
    impulse: u64,
    containment_burden: u64,
) {
    let mut encoded = bcs::new(requirement.data());
    let fuel_types = encoded.peel_vec_u64();
    let min_impulse = encoded.peel_option_u64();
    let max_containment_burden = encoded.peel_option_u64();
    let min_amount = encoded.peel_option_u64();
    let max_amount = encoded.peel_option_u64();
    assert!(fuel_types.is_empty() || fuel_types.contains(&fuel_type), EFuelTypeNotAllowed);
    min_impulse.do!(|min| power_grid::assert_impulse_at_least(impulse, min));
    max_containment_burden.do!(|max| assert!(containment_burden <= max, EBurdenAboveMax));
    min_amount.do!(|min| assert!(amount >= min, EFuelAmountBelowMin));
    max_amount.do!(|max| assert!(amount <= max, EFuelAmountAboveMax));
}

// === Test Functions ===

/// `(entity_id, fuel_type, quantity, remaining)`.
#[test_only]
public fun fuel_withdrawn_fields(withdrawn: &FuelWithdrawn): (ID, u64, u64, u64) {
    (withdrawn.entity_id, withdrawn.fuel_type, withdrawn.quantity, withdrawn.remaining)
}

#[test_only]
public fun fuel_withdrawn_bay_id(withdrawn: &FuelWithdrawn): Option<u64> {
    withdrawn.fuel_bay_id
}

/// `(entity_id, fuel_bay_id, fuel_type, quantity, impulse, volatility,
/// containment_burden, thermal_inefficiency)`.
#[test_only]
public fun fuel_siphoned_fields(siphoned: &FuelSiphoned): (ID, u64, u64, u64, u64, u64, u64, u64) {
    (
        siphoned.entity_id,
        siphoned.fuel_bay_id,
        siphoned.fuel_type,
        siphoned.quantity,
        siphoned.impulse,
        siphoned.volatility,
        siphoned.containment_burden,
        siphoned.thermal_inefficiency,
    )
}

#[test_only]
public fun fuel_siphoned_tenant(siphoned: &FuelSiphoned): String { siphoned.tenant }

#[test_only]
public fun fuel_siphoned_unit_volume(siphoned: &FuelSiphoned): u64 { siphoned.unit_volume }

#[test_only]
public fun fuel_added_unit_volume(added: &FuelAdded): u64 { added.resulting_unit_volume }

/// `(entity_id, fuel_bay_id, fuel_type, amount, resulting_amount, resulting_impulse,
/// resulting_containment_burden, resulting_volatility, resulting_thermal_inefficiency)`.
#[test_only]
public fun fuel_added_fields(added: &FuelAdded): (ID, u64, u64, u64, u64, u64, u64, u64, u64) {
    (
        added.entity_id,
        added.fuel_bay_id,
        added.fuel_type,
        added.amount,
        added.resulting_amount,
        added.resulting_impulse,
        added.resulting_containment_burden,
        added.resulting_volatility,
        added.resulting_thermal_inefficiency,
    )
}

/// `(entity_id, fuel_bay_id, capacity, containment_rating)`.
#[test_only]
public fun fuel_bay_attached_fields(attached: &FuelBayAttached): (ID, u64, u64, u64) {
    (attached.entity_id, attached.fuel_bay_id, attached.capacity, attached.containment_rating)
}

/// `(entity_id, fuel_bay_id, online)`.
#[test_only]
public fun fuel_bay_toggled_fields(toggled: &FuelBayToggled): (ID, u64, bool) {
    (toggled.entity_id, toggled.fuel_bay_id, toggled.online)
}

/// `(entity_id, fuel_bay_id, quantity, volatility)`.
#[test_only]
public fun fuel_load_destroyed_fields(destroyed: &FuelLoadDestroyed): (ID, u64, u64, u64) {
    (destroyed.entity_id, destroyed.fuel_bay_id, destroyed.quantity, destroyed.volatility)
}
