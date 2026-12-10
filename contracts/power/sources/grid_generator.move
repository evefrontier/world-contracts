/// Generator install, uninstall, on/off, fuel type, and its output and fuels. Installing
/// the component connects it to the grid. Borrows the grid and asks `power_grid`
/// to write capacity.
module power::grid_generator;

use core::{
    access,
    admin_service,
    entity::Entity,
    entity_key::EntityKey,
    request::Request,
    requirement::Requirement
};
use power::{generator, power_grid};
use std::string::String;
use sui::{bcs, clock::Clock, event, vec_map::{Self, VecMap}};

// === Errors ===

#[error(code = 1)]
const EGeneratorNotConnected: vector<u8> = b"Generator is not connected to this power grid";
#[error(code = 2)]
const EGeneratorAlreadyOnline: vector<u8> = b"Generator is already online";
#[error(code = 3)]
const EGeneratorAlreadyOffline: vector<u8> = b"Generator is already offline";
#[error(code = 4)]
const EGeneratorNotOnline: vector<u8> = b"Generator's online state does not match the requirement";
#[error(code = 5)]
const EOutputBelowMin: vector<u8> = b"Generator output is below the requirement";
#[error(code = 7)]
const EWrongTenant: vector<u8> = b"Generators can only move between entities of the same tenant";
#[error(code = 10)]
const EFuelTypeNotSelectable: vector<u8> = b"Fuel type is not one the Generator can burn";
#[error(code = 11)]
const ESameFuelType: vector<u8> = b"Generator already burns this fuel type";
#[error(code = 12)]
const EGeneratorOnline: vector<u8> = b"Switch the Generator offline before changing its fuel type";
#[error(code = 13)]
const ETooManyGenerators: vector<u8> = b"Power grid has reached its maximum installed generators";
#[error(code = 14)]
const ENoFuels: vector<u8> = b"Generator needs at least one fuel";
#[error(code = 15)]
const EFuelsLengthMismatch: vector<u8> = b"Each fuel type needs one fuel factor";
#[error(code = 16)]
const EDuplicateFuelType: vector<u8> = b"Generator lists a fuel type twice";
#[error(code = 17)]
const EZeroFuelFactor: vector<u8> = b"Fuel factor must be greater than zero";
#[error(code = 18)]
const ETooManyFuels: vector<u8> = b"Generator lists too many fuels";

// === Constants ===

/// Most fuels one Generator can list.
const MAX_GENERATOR_FUELS: u64 = 100;

// === Structs ===

/// Permission to switch a generator or its fuel type (ADR 0007).
public struct OperateGenerator() has drop;

// === Events ===

public struct GeneratorConnected has copy, drop {
    entity_id: ID,
    generator_id: u64,
    fuel_type: u64,
    fuel_types: vector<u64>,
    fuel_factors: vector<u64>,
    max_output_mw: u64,
}

public struct GeneratorDisconnected has copy, drop {
    entity_id: ID,
    generator_id: u64,
}

public struct GeneratorToggled has copy, drop {
    entity_id: ID,
    generator_id: u64,
    online: bool,
}

/// The admin changed a Generator's output and fuels.
public struct GeneratorOutputChanged has copy, drop {
    entity_id: ID,
    /// The entity's game id, so the game server can match it without a lookup.
    entity_key: EntityKey,
    generator_id: u64,
    max_output_mw: u64,
    fuel_types: vector<u64>,
    fuel_factors: vector<u64>,
}

/// The owner switched an offline Generator to burn `fuel_type`.
public struct GeneratorFuelTypeChanged has copy, drop {
    entity_id: ID,
    generator_id: u64,
    fuel_type: u64,
}

// === Public Functions ===

/// Install a Generator and add it to the grid, `online` or offline. It can burn
/// any of `fuel_types`, each at the matching fuel factor (at `SCALE`), and burns
/// `fuel_type`, one of them, until the owner switches it. It gives
/// `max_output_mw` (at `SCALE`; 0 supplies nothing) while it burns. Admin-gated.
public fun install(
    entity: &mut Entity,
    component_id: u64,
    name: Option<String>,
    fuel_type: u64,
    fuel_types: vector<u64>,
    fuel_factors: vector<u64>,
    max_output_mw: u64,
    online: bool,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let fuels = new_fuels(fuel_types, fuel_factors);
    assert!(fuel_types.contains(&fuel_type), EFuelTypeNotSelectable);
    let entity_id = entity.id();
    let req = generator::install(entity, component_id, name, ctx);
    let grid = power_grid::grid_mut(entity);
    assert!(
        power_grid::generators(grid).length() < power_grid::max_generators(),
        ETooManyGenerators,
    );
    grid.settle(clock);
    grid.connect_generator(component_id, fuel_type, fuels, max_output_mw);
    if (online) grid.set_generator_online(component_id, true);
    grid.regrant(entity_id);
    event::emit(GeneratorConnected {
        entity_id,
        generator_id: component_id,
        fuel_type,
        fuel_types,
        fuel_factors,
        max_output_mw,
    });
    if (online) event::emit(GeneratorToggled { entity_id, generator_id: component_id, online });
    req
}

/// Uninstall a Generator and remove it from the grid. Settles first, so burn
/// still includes it, then drops its output from capacity if it was online.
/// Admin-gated.
public fun uninstall(
    entity: &mut Entity,
    generator_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    assert!(power_grid::is_generator_connected(entity, generator_id), EGeneratorNotConnected);
    let entity_id = entity.id();
    let req = generator::uninstall(entity, generator_id, ctx);
    let grid = power_grid::grid_mut(entity);
    grid.settle(clock);
    grid.disconnect_generator(generator_id);
    grid.regrant(entity_id);
    event::emit(GeneratorDisconnected { entity_id, generator_id });
    req
}

/// Move Generator `generator_id` from `from` to `to`, keeping its stats, so its
/// output leaves `from`'s capacity and joins `to`'s, keeping its online state.
/// Admin-gated: returns `from`'s request, then `to`'s.
public fun migrate(
    from: &mut Entity,
    to: &mut Entity,
    generator_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, Request) {
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    assert!(power_grid::is_generator_connected(from, generator_id), EGeneratorNotConnected);
    let state = power_grid::generator_state(from, generator_id);
    let name = generator::name(from, generator_id);
    let from_req = uninstall(from, generator_id, clock, ctx);
    let to_req = install(
        to,
        generator_id,
        name,
        state.generator_fuel_type(),
        state.generator_fuel_types(),
        state.generator_fuel_factors(),
        state.max_output_mw(),
        state.online(),
        clock,
        ctx,
    );
    (from_req, to_req)
}

/// Bring a Generator online or offline. Settles before capacity changes,
/// because burn depends on which Generators run.
public fun set_generator(
    entity: &mut Entity,
    req: &mut Request,
    generator_id: u64,
    online: bool,
    clock: &Clock,
) {
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    assert!(power_grid::generators(grid).contains(&generator_id), EGeneratorNotConnected);
    grid.settle(clock);
    let already_online = power_grid::generators(grid).get(&generator_id).online();
    if (online) assert!(!already_online, EGeneratorAlreadyOnline)
    else assert!(already_online, EGeneratorAlreadyOffline);
    grid.set_generator_online(generator_id, online);
    event::emit(GeneratorToggled { entity_id, generator_id, online });
    grid.regrant(entity_id);
    frame.require(access::requirement<OperateGenerator>());
    req.enqueue(frame);
}

/// Set an offline Generator's preferred fuel to `fuel_type`, one of its fuels:
/// it burns that while its pool has fuel, then falls back in list order.
public fun set_generator_fuel_type(
    entity: &mut Entity,
    req: &mut Request,
    generator_id: u64,
    fuel_type: u64,
) {
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    assert!(power_grid::generators(grid).contains(&generator_id), EGeneratorNotConnected);
    let state = power_grid::generators(grid).get(&generator_id);
    assert!(!state.online(), EGeneratorOnline);
    assert!(state.generator_fuel_types().contains(&fuel_type), EFuelTypeNotSelectable);
    assert!(state.generator_fuel_type() != fuel_type, ESameFuelType);
    grid.set_generator_fuel_type(generator_id, fuel_type);
    event::emit(GeneratorFuelTypeChanged { entity_id, generator_id, fuel_type });
    frame.require(access::requirement<OperateGenerator>());
    req.enqueue(frame);
}

/// Replace a connected Generator's output and fuels, online or offline, as
/// `install` takes them; 0 output supplies nothing. The fuels must still include
/// the type it burns, so the owner's choice stands. Settles first, so burn up to
/// now uses the old values, then regrants: like switching a Generator offline, a
/// drop below the desired Firm load trips the grid unless the action also holds
/// a `fits_requirement`. The request needs an
/// `admin_set_generator_output_requirement`, and the frame then requires the admin.
public fun admin_set_generator_output(
    entity: &mut Entity,
    req: &mut Request,
    generator_id: u64,
    max_output_mw: u64,
    fuel_types: vector<u64>,
    fuel_factors: vector<u64>,
    clock: &Clock,
) {
    let fuels = new_fuels(fuel_types, fuel_factors);
    let entity_id = entity.id();
    let entity_key = entity.key();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::admin_set_generator_output_permit(),
    );
    assert!(power_grid::generators(grid).contains(&generator_id), EGeneratorNotConnected);
    let burning = power_grid::generators(grid).get(&generator_id).generator_fuel_type();
    assert!(fuel_types.contains(&burning), EFuelTypeNotSelectable);
    grid.settle(clock);
    grid.set_generator_output(generator_id, max_output_mw, fuels);
    grid.regrant(entity_id);
    event::emit(GeneratorOutputChanged {
        entity_id,
        entity_key,
        generator_id,
        max_output_mw,
        fuel_types,
        fuel_factors,
    });
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// Abort unless a Generator meets the next `GeneratorRequirement`.
public fun assert_generator(entity: &mut Entity, req: &mut Request) {
    let (requirement, frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::generator_requirement_permit(),
    );
    enforce_generator(&requirement, grid);
    frame.destroy_empty_frame();
}

// === Private Functions ===

/// Map each of `fuel_types` to its factor in `fuel_factors`. Aborts unless both
/// list the same number (1 to `MAX_GENERATOR_FUELS`), no type repeats and every
/// factor is above 0.
fun new_fuels(fuel_types: vector<u64>, fuel_factors: vector<u64>): VecMap<u64, u64> {
    let count = fuel_types.length();
    assert!(count > 0, ENoFuels);
    assert!(count <= MAX_GENERATOR_FUELS, ETooManyFuels);
    assert!(fuel_factors.length() == count, EFuelsLengthMismatch);
    let mut fuels = vec_map::empty();
    count.do!(|i| {
        assert!(fuel_factors[i] > 0, EZeroFuelFactor);
        assert!(!fuels.contains(&fuel_types[i]), EDuplicateFuelType);
        fuels.insert(fuel_types[i], fuel_factors[i]);
    });
    fuels
}

/// Abort if a Generator is short of a `GeneratorRequirement`.
fun enforce_generator(requirement: &Requirement, grid: &power_grid::PowerGrid) {
    let mut encoded = bcs::new(requirement.data());
    let generator_id = encoded.peel_u64();
    let online = encoded.peel_bool();
    let max_output_mw = encoded.peel_option_u64();
    assert!(power_grid::generators(grid).contains(&generator_id), EGeneratorNotConnected);
    let state = power_grid::generators(grid).get(&generator_id);
    assert!(state.online() == online, EGeneratorNotOnline);
    max_output_mw.do!(|min_output| {
        assert!(state.max_output_mw() >= min_output, EOutputBelowMin)
    });
}

// === Test Functions ===

/// `(entity_id, generator_id, fuel_type, fuel_types, fuel_factors, max_output_mw)`.
#[test_only]
public fun generator_connected_fields(
    generator_connected: &GeneratorConnected,
): (ID, u64, u64, vector<u64>, vector<u64>, u64) {
    (
        generator_connected.entity_id,
        generator_connected.generator_id,
        generator_connected.fuel_type,
        generator_connected.fuel_types,
        generator_connected.fuel_factors,
        generator_connected.max_output_mw,
    )
}

/// `(entity_id, generator_id, fuel_type)`.
#[test_only]
public fun generator_fuel_type_changed_fields(changed: &GeneratorFuelTypeChanged): (ID, u64, u64) {
    (changed.entity_id, changed.generator_id, changed.fuel_type)
}

/// `(entity_id, generator_id)`.
#[test_only]
public fun generator_disconnected_fields(
    generator_disconnected: &GeneratorDisconnected,
): (ID, u64) {
    (generator_disconnected.entity_id, generator_disconnected.generator_id)
}

/// `(entity_id, generator_id, online)`.
#[test_only]
public fun generator_toggled_fields(generator_toggled: &GeneratorToggled): (ID, u64, bool) {
    (generator_toggled.entity_id, generator_toggled.generator_id, generator_toggled.online)
}

/// `(entity_id, entity_key, generator_id, max_output_mw, fuel_types, fuel_factors)`.
#[test_only]
public fun generator_output_changed_fields(
    changed: &GeneratorOutputChanged,
): (ID, EntityKey, u64, u64, vector<u64>, vector<u64>) {
    (
        changed.entity_id,
        changed.entity_key,
        changed.generator_id,
        changed.max_output_mw,
        changed.fuel_types,
        changed.fuel_factors,
    )
}
