/// Generator install, uninstall, on/off, fuel type and rated output. Installing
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
use sui::{bcs, clock::Clock, event};

// === Errors ===

#[error(code = 0)]
const EZeroOutput: vector<u8> = b"Generator rated output must be greater than zero";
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
#[error(code = 8)]
const EZeroImpulseLimit: vector<u8> = b"Generator impulse limit must be greater than zero";
#[error(code = 9)]
const EZeroVolatilityLimit: vector<u8> = b"Generator volatility limit must be greater than zero";
#[error(code = 10)]
const EFuelTypeNotSelectable: vector<u8> = b"Fuel type is not one the Generator can burn";
#[error(code = 11)]
const ESameFuelType: vector<u8> = b"Generator already burns this fuel type";
#[error(code = 12)]
const EGeneratorOnline: vector<u8> = b"Switch the Generator offline before changing its fuel type";
#[error(code = 13)]
const ETooManyGenerators: vector<u8> = b"Power grid has reached its maximum installed generators";
#[error(code = 14)]
const ENoGenerators: vector<u8> = b"No Generators to set";
#[error(code = 15)]
const ELengthMismatch: vector<u8> = b"Generator arguments differ in length";

// === Structs ===

/// Permission to switch a generator or its fuel type (ADR 0007).
public struct OperateGenerator() has drop;

// === Events ===

public struct GeneratorConnected has copy, drop {
    entity_id: ID,
    generator_id: u64,
    fuel_type: u64,
    selectable_fuel_types: vector<u64>,
    max_output_mw: u64,
    impulse_limit: u64,
    volatility_limit: u64,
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

/// The admin changed a Generator's rated output.
public struct GeneratorOutputChanged has copy, drop {
    entity_id: ID,
    /// The entity's game id, so the game server can match it without a lookup.
    entity_key: EntityKey,
    generator_id: u64,
    max_output_mw: u64,
}

/// The owner switched an offline Generator to burn `fuel_type`.
public struct GeneratorFuelTypeChanged has copy, drop {
    entity_id: ID,
    generator_id: u64,
    fuel_type: u64,
}

// === Public Functions ===

/// Install a Generator burning `fuel_type` and add it to the grid, `online` or offline.
/// `selectable_fuel_types` is empty for a fixed-type Generator, else lists the
/// types the owner may switch to, `fuel_type` among them. Limits at `SCALE`.
/// Admin-gated.
public fun install(
    entity: &mut Entity,
    component_id: u64,
    name: Option<String>,
    fuel_type: u64,
    selectable_fuel_types: vector<u64>,
    max_output_mw: u64,
    impulse_limit: u64,
    volatility_limit: u64,
    online: bool,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    assert_spec(fuel_type, &selectable_fuel_types, max_output_mw, impulse_limit, volatility_limit);
    let entity_id = entity.id();
    let req = generator::install(entity, component_id, name, ctx);
    let grid = power_grid::grid_mut(entity);
    assert!(
        power_grid::generators(grid).length() < power_grid::max_generators(),
        ETooManyGenerators,
    );
    grid.settle(clock);
    grid.connect_generator(
        component_id,
        fuel_type,
        selectable_fuel_types,
        max_output_mw,
        impulse_limit,
        volatility_limit,
    );
    if (online) grid.set_generator_online(component_id, true);
    grid.regrant(entity_id);
    event::emit(GeneratorConnected {
        entity_id,
        generator_id: component_id,
        fuel_type,
        selectable_fuel_types,
        max_output_mw,
        impulse_limit,
        volatility_limit,
    });
    if (online) event::emit(GeneratorToggled { entity_id, generator_id: component_id, online });
    req
}

/// `install` for many Generators under one lock and one admin request: entry `i`
/// of each vector describes Generator `component_ids[i]`. The grid settles and
/// regrants once for the batch.
public fun install_batch(
    entity: &mut Entity,
    component_ids: vector<u64>,
    names: vector<Option<String>>,
    fuel_types: vector<u64>,
    selectable_fuel_types: vector<vector<u64>>,
    max_outputs_mw: vector<u64>,
    impulse_limits: vector<u64>,
    volatility_limits: vector<u64>,
    onlines: vector<bool>,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let count = component_ids.length();
    assert!(count > 0, ENoGenerators);
    assert!(
        names.length() == count && fuel_types.length() == count
            && selectable_fuel_types.length() == count && max_outputs_mw.length() == count
            && impulse_limits.length() == count && volatility_limits.length() == count
            && onlines.length() == count,
        ELengthMismatch,
    );
    count.do!(
        |i| assert_spec(
            fuel_types[i],
            &selectable_fuel_types[i],
            max_outputs_mw[i],
            impulse_limits[i],
            volatility_limits[i],
        ),
    );
    let entity_id = entity.id();
    let req = generator::install_batch(entity, component_ids, names, ctx);
    let grid = power_grid::grid_mut(entity);
    assert!(
        power_grid::generators(grid).length() + count <= power_grid::max_generators(),
        ETooManyGenerators,
    );
    grid.settle(clock);
    count.do!(|i| {
        grid.connect_generator(
            component_ids[i],
            fuel_types[i],
            selectable_fuel_types[i],
            max_outputs_mw[i],
            impulse_limits[i],
            volatility_limits[i],
        );
        if (onlines[i]) grid.set_generator_online(component_ids[i], true);
    });
    grid.regrant(entity_id);
    count.do!(|i| {
        let generator_id = component_ids[i];
        event::emit(GeneratorConnected {
            entity_id,
            generator_id,
            fuel_type: fuel_types[i],
            selectable_fuel_types: selectable_fuel_types[i],
            max_output_mw: max_outputs_mw[i],
            impulse_limit: impulse_limits[i],
            volatility_limit: volatility_limits[i],
        });
        if (onlines[i]) event::emit(GeneratorToggled { entity_id, generator_id, online: true });
    });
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

/// `uninstall` for many Generators under one lock and one admin request. The grid
/// settles and regrants once for the batch.
public fun uninstall_batch(
    entity: &mut Entity,
    generator_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    assert!(!generator_ids.is_empty(), ENoGenerators);
    generator_ids.do_ref!(
        |id| assert!(power_grid::is_generator_connected(entity, *id), EGeneratorNotConnected),
    );
    let entity_id = entity.id();
    let req = generator::uninstall_batch(entity, generator_ids, ctx);
    let grid = power_grid::grid_mut(entity);
    grid.settle(clock);
    generator_ids.do_ref!(|id| grid.disconnect_generator(*id));
    grid.regrant(entity_id);
    generator_ids.do!(
        |generator_id| event::emit(GeneratorDisconnected { entity_id, generator_id }),
    );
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
        state.selectable_fuel_types(),
        state.max_output_mw(),
        state.impulse_limit(),
        state.volatility_limit(),
        state.online(),
        clock,
        ctx,
    );
    (from_req, to_req)
}

/// `migrate` for many Generators under one request per entity, each keeping its
/// stats and online state. Each grid settles and regrants once for the batch.
/// Returns `from`'s request, then `to`'s.
public fun migrate_batch(
    from: &mut Entity,
    to: &mut Entity,
    generator_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, Request) {
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    assert!(!generator_ids.is_empty(), ENoGenerators);
    generator_ids.do_ref!(
        |id| assert!(power_grid::is_generator_connected(from, *id), EGeneratorNotConnected),
    );
    let states = generator_ids.map_ref!(|id| power_grid::generator_state(from, *id));
    let names = generator_ids.map_ref!(|id| generator::name(from, *id));
    let from_req = uninstall_batch(from, generator_ids, clock, ctx);
    let to_req = install_batch(
        to,
        generator_ids,
        names,
        states.map_ref!(|s| s.generator_fuel_type()),
        states.map_ref!(|s| s.selectable_fuel_types()),
        states.map_ref!(|s| s.max_output_mw()),
        states.map_ref!(|s| s.impulse_limit()),
        states.map_ref!(|s| s.volatility_limit()),
        states.map_ref!(|s| s.online()),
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

/// `set_generator` for many Generators, all switched to `online`, with the same
/// action and permission. The grid settles and regrants once for the batch.
/// Aborts if any Generator is already in that state.
public fun set_generators(
    entity: &mut Entity,
    req: &mut Request,
    generator_ids: vector<u64>,
    online: bool,
    clock: &Clock,
) {
    assert!(!generator_ids.is_empty(), ENoGenerators);
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    grid.settle(clock);
    generator_ids.do_ref!(|id| {
        let generators = power_grid::generators(grid);
        assert!(generators.contains(id), EGeneratorNotConnected);
        let already_online = generators.get(id).online();
        if (online) assert!(!already_online, EGeneratorAlreadyOnline)
        else assert!(already_online, EGeneratorAlreadyOffline);
        grid.set_generator_online(*id, online);
    });
    grid.regrant(entity_id);
    generator_ids.do!(
        |generator_id| event::emit(GeneratorToggled { entity_id, generator_id, online }),
    );
    frame.require(access::requirement<OperateGenerator>());
    req.enqueue(frame);
}

/// Set an offline Generator's preferred fuel to `fuel_type`, one of its
/// selectable types: it burns that while its pool has fuel, then falls back in
/// list order.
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
    assert!(state.selectable_fuel_types().contains(&fuel_type), EFuelTypeNotSelectable);
    assert!(state.generator_fuel_type() != fuel_type, ESameFuelType);
    grid.set_generator_fuel_type(generator_id, fuel_type);
    event::emit(GeneratorFuelTypeChanged { entity_id, generator_id, fuel_type });
    frame.require(access::requirement<OperateGenerator>());
    req.enqueue(frame);
}

/// Change a connected Generator's rated output, online or offline. Settles
/// first, so burn up to now uses the old output, then regrants: like switching
/// a Generator offline, a drop below the desired Firm load trips the grid unless
/// the action also holds a `fits_requirement`. The request needs an
/// `admin_set_generator_output_requirement`, and the frame then requires the admin.
public fun admin_set_generator_output(
    entity: &mut Entity,
    req: &mut Request,
    generator_id: u64,
    max_output_mw: u64,
    clock: &Clock,
) {
    assert!(max_output_mw > 0, EZeroOutput);
    let entity_id = entity.id();
    let entity_key = entity.key();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::admin_set_generator_output_permit(),
    );
    assert!(power_grid::generators(grid).contains(&generator_id), EGeneratorNotConnected);
    grid.settle(clock);
    grid.set_generator_max_output(generator_id, max_output_mw);
    grid.regrant(entity_id);
    event::emit(GeneratorOutputChanged { entity_id, entity_key, generator_id, max_output_mw });
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// `admin_set_generator_output` for many Generators in one request, under the
/// same action: `max_outputs[i]` goes to `generator_ids[i]`. The grid settles
/// and regrants once.
public fun admin_set_generator_outputs(
    entity: &mut Entity,
    req: &mut Request,
    generator_ids: vector<u64>,
    max_outputs: vector<u64>,
    clock: &Clock,
) {
    assert!(!generator_ids.is_empty(), ENoGenerators);
    max_outputs.do_ref!(|max_output_mw| assert!(*max_output_mw > 0, EZeroOutput));
    let entity_id = entity.id();
    let entity_key = entity.key();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::admin_set_generator_output_permit(),
    );
    grid.settle(clock);
    grid.set_generators_max_output(&generator_ids, &max_outputs);
    grid.regrant(entity_id);
    generator_ids
        .length()
        .do!(
            |i| event::emit(GeneratorOutputChanged {
                entity_id,
                entity_key,
                generator_id: generator_ids[i],
                max_output_mw: max_outputs[i],
            }),
        );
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

fun assert_spec(
    fuel_type: u64,
    selectable_fuel_types: &vector<u64>,
    max_output_mw: u64,
    impulse_limit: u64,
    volatility_limit: u64,
) {
    assert!(max_output_mw > 0, EZeroOutput);
    assert!(impulse_limit > 0, EZeroImpulseLimit);
    assert!(volatility_limit > 0, EZeroVolatilityLimit);
    assert!(
        selectable_fuel_types.is_empty() || selectable_fuel_types.contains(&fuel_type),
        EFuelTypeNotSelectable,
    );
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

/// `(entity_id, generator_id, fuel_type, selectable_fuel_types, max_output_mw,
/// impulse_limit, volatility_limit)`.
#[test_only]
public fun generator_connected_fields(
    generator_connected: &GeneratorConnected,
): (ID, u64, u64, vector<u64>, u64, u64, u64) {
    (
        generator_connected.entity_id,
        generator_connected.generator_id,
        generator_connected.fuel_type,
        generator_connected.selectable_fuel_types,
        generator_connected.max_output_mw,
        generator_connected.impulse_limit,
        generator_connected.volatility_limit,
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

/// `(entity_id, entity_key, generator_id, max_output_mw)`.
#[test_only]
public fun generator_output_changed_fields(
    changed: &GeneratorOutputChanged,
): (ID, EntityKey, u64, u64) {
    (changed.entity_id, changed.entity_key, changed.generator_id, changed.max_output_mw)
}
