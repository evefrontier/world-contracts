/// Module connect, disconnect, priority, desired state and power spec. A module
/// connects to the grid inside its own install and disconnects inside its own
/// uninstall. The owner sets a module's desired state, the admin can change its
/// draw, and `power_grid` derives the grant. Only the module's own package can
/// call `connect` or `disconnect`, since both take its `Permit<Module>`.
module power::grid_load;

use core::{
    access,
    admin_service,
    entity::Entity,
    entity_key::EntityKey,
    request::Request,
    requirement::Requirement
};
use power::power_grid::{Self, DrawKind, ModulePowerSpec, PowerGrid};
use std::internal::Permit;
use sui::{bcs, clock::Clock, event};

// === Errors ===

#[error(code = 0)]
const EModuleMissing: vector<u8> = b"Module component is not installed on this entity";
#[error(code = 1)]
const EModuleAlreadyConnected: vector<u8> = b"Module is already connected to this power grid";
#[error(code = 2)]
const ETooManyConnected: vector<u8> = b"Power grid has reached its maximum connected modules";
#[error(code = 3)]
const EOutOfFuel: vector<u8> = b"Power grid has no fuel in its online bays";
#[error(code = 4)]
const EDrawBelowMin: vector<u8> = b"Module's granted draw is below the requirement";
#[error(code = 5)]
const EDrawKindMismatch: vector<u8> = b"Module's draw kind does not match the requirement";
#[error(code = 6)]
const ENoGrant: vector<u8> = b"Module has no power granted";
#[error(code = 7)]
const EModuleStillInstalled: vector<u8> =
    b"Module component must be uninstalled before disconnecting";
#[error(code = 8)]
const EWrongTenant: vector<u8> = b"Modules can only move between entities of the same tenant";
#[error(code = 9)]
const EModuleOff: vector<u8> = b"Module needs no power but is not online";
#[error(code = 10)]
const ENoModules: vector<u8> = b"No modules to set";

// === Structs ===

/// Permission to set a module's desired state or priority (ADR 0007).
public struct OperateModule() has drop;

// === Events ===

public struct ModuleConnected has copy, drop {
    entity_id: ID,
    module_id: u64,
    line_loss: u64,
    priority: u64,
}

public struct ModuleDisconnected has copy, drop {
    entity_id: ID,
    module_id: u64,
}

public struct PriorityChanged has copy, drop {
    entity_id: ID,
    module_id: u64,
    /// Priority group the module moved into.
    priority: u64,
}

/// The admin changed a module's draw.
public struct PowerSpecChanged has copy, drop {
    entity_id: ID,
    /// The entity's game id, so the game server can match it without a lookup.
    entity_key: EntityKey,
    module_id: u64,
    power_req: u64,
    draw_kind: DrawKind,
}

/// The owner set a module's desired state.
public struct DesiredStateChanged has copy, drop {
    entity_id: ID,
    module_id: u64,
    online: bool,
}

// === Public Functions ===

/// Connect the installed module of type `Module` to the grid with `module_spec`. Called
/// from the module's own install, after `entity.install`. The module starts desired
/// `online` or offline. Aborts if the grid is not installed.
public fun connect<Module: store>(
    entity: &mut Entity,
    module_id: u64,
    module_spec: ModulePowerSpec,
    online: bool,
    _: Permit<Module>,
    clock: &Clock,
) {
    assert!(entity.has_component_with_type<Module>(module_id), EModuleMissing);
    let entity_id = entity.id();
    let grid = power_grid::grid_mut(entity);
    assert!(!grid.is_module_connected(module_id), EModuleAlreadyConnected);
    assert!(grid.modules().length() < power_grid::max_connected(), ETooManyConnected);
    grid.settle(clock);
    let line_loss = module_spec.spec_line_loss();
    let priority = module_spec.spec_priority();
    grid.connect_module(module_id, module_spec);
    if (online) grid.set_module_desired_online(module_id, true);
    grid.regrant(entity_id);
    event::emit(ModuleConnected { entity_id, module_id, line_loss, priority });
    if (online) event::emit(DesiredStateChanged { entity_id, module_id, online });
}

/// `connect` for many installed modules of type `Module`: the grid settles and
/// regrants once. Called from the module package's own batch install while it
/// still holds a request on `entity`.
public fun connect_many<Module: store>(
    entity: &mut Entity,
    module_ids: vector<u64>,
    module_specs: vector<ModulePowerSpec>,
    onlines: vector<bool>,
    _: Permit<Module>,
    clock: &Clock,
) {
    assert!(!module_ids.is_empty(), ENoModules);
    module_ids.do_ref!(|id| assert!(entity.has_component_with_type<Module>(*id), EModuleMissing));
    let entity_id = entity.id();
    let grid = power_grid::grid_mut(entity);
    assert!(
        grid.modules().length() + module_ids.length() <= power_grid::max_connected(),
        ETooManyConnected,
    );
    // VecMap::insert aborts on a duplicate key, already connected or repeated in the batch.
    module_ids.do_ref!(|id| assert!(!grid.is_module_connected(*id), EModuleAlreadyConnected));
    grid.settle(clock);
    grid.connect_modules(&module_ids, &module_specs, &onlines);
    grid.regrant(entity_id);
    module_ids.length().do!(|i| {
        let module_id = module_ids[i];
        event::emit(ModuleConnected {
            entity_id,
            module_id,
            line_loss: module_specs[i].spec_line_loss(),
            priority: module_specs[i].spec_priority(),
        });
        if (onlines[i]) event::emit(DesiredStateChanged { entity_id, module_id, online: true });
    });
}

/// Disconnect a module from the grid, releasing its grant. Called from the module's
/// own uninstall, after `entity.uninstall`. The other modules regrant.
public fun disconnect<Module: store>(
    entity: &mut Entity,
    module_id: u64,
    permit: Permit<Module>,
    clock: &Clock,
) {
    disconnect_batch(entity, vector[module_id], permit, clock);
}

/// `disconnect` for many uninstalled modules of type `Module`: the grid settles
/// and regrants once. Called from the module package's own batch uninstall.
public fun disconnect_batch<Module: store>(
    entity: &mut Entity,
    module_ids: vector<u64>,
    _: Permit<Module>,
    clock: &Clock,
) {
    assert!(!module_ids.is_empty(), ENoModules);
    module_ids.do_ref!(|id| assert!(!entity.has_component(*id), EModuleStillInstalled));
    let entity_id = entity.id();
    let grid = power_grid::grid_mut(entity);
    grid.settle(clock);
    let _ = grid.disconnect_modules(&module_ids);
    grid.regrant(entity_id);
    module_ids.do!(|module_id| event::emit(ModuleDisconnected { entity_id, module_id }));
}

/// Move a module's grid connection from `from` to `to`, keeping its spec and
/// desired state. Called from the
/// module's own migrate, after it uninstalled the module from `from` and
/// installed it on `to`. Both grids regrant.
public fun migrate<Module: store>(
    from: &mut Entity,
    to: &mut Entity,
    module_id: u64,
    _: Permit<Module>,
    clock: &Clock,
) {
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    assert!(!from.has_component(module_id), EModuleStillInstalled);
    assert!(to.has_component_with_type<Module>(module_id), EModuleMissing);
    let from_id = from.id();
    let to_id = to.id();

    let from_grid = power_grid::grid_mut(from);
    from_grid.assert_module_connected(module_id);
    from_grid.settle(clock);
    let state = from_grid.module_state(module_id);
    from_grid.disconnect_module(module_id);
    from_grid.regrant(from_id);
    event::emit(ModuleDisconnected { entity_id: from_id, module_id });

    let to_grid = power_grid::grid_mut(to);
    assert!(!to_grid.is_module_connected(module_id), EModuleAlreadyConnected);
    assert!(to_grid.modules().length() < power_grid::max_connected(), ETooManyConnected);
    to_grid.settle(clock);
    to_grid.reconnect_module(module_id, state);
    to_grid.regrant(to_id);
    event::emit(ModuleConnected {
        entity_id: to_id,
        module_id,
        line_loss: state.line_loss(),
        priority: state.priority(),
    });
}

/// `migrate` for many modules of type `Module` at once: each keeps its spec and
/// desired state. Each grid settles and regrants once instead of once per
/// module. Called from the module package's own batch migrate, after it moved
/// every component and while it still holds a request on both entities.
public fun migrate_many<Module: store>(
    from: &mut Entity,
    to: &mut Entity,
    module_ids: vector<u64>,
    _: Permit<Module>,
    clock: &Clock,
) {
    assert!(!module_ids.is_empty(), ENoModules);
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    module_ids.do_ref!(|module_id| {
        assert!(!from.has_component(*module_id), EModuleStillInstalled);
        assert!(to.has_component_with_type<Module>(*module_id), EModuleMissing);
    });
    let from_id = from.id();
    let to_id = to.id();

    let from_grid = power_grid::grid_mut(from);
    from_grid.settle(clock);
    let states = from_grid.disconnect_modules(&module_ids);
    from_grid.regrant(from_id);

    let to_grid = power_grid::grid_mut(to);
    assert!(
        to_grid.modules().length() + module_ids.length() <= power_grid::max_connected(),
        ETooManyConnected,
    );
    to_grid.settle(clock);
    module_ids.length().do!(|i| {
        assert!(!to_grid.is_module_connected(module_ids[i]), EModuleAlreadyConnected);
        to_grid.reconnect_module(module_ids[i], states[i]);
    });
    to_grid.regrant(to_id);

    module_ids.length().do!(|i| {
        let module_id = module_ids[i];
        event::emit(ModuleDisconnected { entity_id: from_id, module_id });
        event::emit(ModuleConnected {
            entity_id: to_id,
            module_id,
            line_loss: states[i].line_loss(),
            priority: states[i].priority(),
        });
    });
}

/// Move a connected module into priority group `priority`. Grants ignore it in v1.
public fun set_priority(
    entity: &mut Entity,
    req: &mut Request,
    module_id: u64,
    priority: u64,
    clock: &Clock,
) {
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    grid.assert_module_connected(module_id);
    grid.settle(clock);
    grid.set_module_priority(module_id, priority);
    grid.regrant(entity_id);
    event::emit(PriorityChanged { entity_id, module_id, priority });
    frame.require(access::requirement<OperateModule>());
    req.enqueue(frame);
}

/// Set a connected module's desired state. Accepted without power. The grid
/// regrants, and the module draws only if the grid can carry it.
public fun set_desired_state(
    entity: &mut Entity,
    req: &mut Request,
    module_id: u64,
    online: bool,
    clock: &Clock,
) {
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    grid.assert_module_connected(module_id);
    grid.settle(clock);
    grid.set_module_desired_online(module_id, online);
    grid.regrant(entity_id);
    event::emit(DesiredStateChanged { entity_id, module_id, online });
    frame.require(access::requirement<OperateModule>());
    req.enqueue(frame);
}

/// Set the desired state of several connected modules in one request, under
/// the same action and permission as `set_desired_state`. The grid settles and
/// regrants once for the whole batch, so the end state matches one call per
/// module. Up to 32 ids each is looked up on its own; above that the grid is
/// walked once, so the cost grows as about n log k, not n × k.
public fun set_desired_states(
    entity: &mut Entity,
    req: &mut Request,
    module_ids: vector<u64>,
    online: bool,
    clock: &Clock,
) {
    assert!(!module_ids.is_empty(), ENoModules);
    let entity_id = entity.id();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::operate_grid_permit(),
    );
    grid.settle(clock);
    grid.set_modules_desired_online(&module_ids, online);
    grid.regrant(entity_id);
    // Emitted after the regrant, in the same order as `set_desired_state`.
    module_ids.do!(|module_id| event::emit(DesiredStateChanged { entity_id, module_id, online }));
    frame.require(access::requirement<OperateModule>());
    req.enqueue(frame);
}

/// Change a connected module's `power_req` and `draw_kind`, keeping its
/// priority, line loss and desired state. Works while the module is online. The
/// grid regrants: like `set_desired_state`, a Firm draw above capacity trips it
/// unless the action also holds a `fits_requirement`. The request needs an
/// `admin_set_power_spec_requirement`, and the frame then requires the admin.
public fun admin_set_power_spec(
    entity: &mut Entity,
    req: &mut Request,
    module_id: u64,
    power_req: u64,
    draw_kind: DrawKind,
    clock: &Clock,
) {
    let entity_id = entity.id();
    let entity_key = entity.key();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::admin_set_power_spec_permit(),
    );
    grid.assert_module_connected(module_id);
    grid.settle(clock);
    grid.set_module_power(module_id, power_req, draw_kind);
    grid.regrant(entity_id);
    event::emit(PowerSpecChanged { entity_id, entity_key, module_id, power_req, draw_kind });
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// `admin_set_power_spec` for many modules in one request, under the same
/// action: `power_reqs[i]` and `firms[i]` (Firm when true) go to `module_ids[i]`. The grid
/// settles and regrants once.
public fun admin_set_power_specs(
    entity: &mut Entity,
    req: &mut Request,
    module_ids: vector<u64>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
    clock: &Clock,
) {
    assert!(!module_ids.is_empty(), ENoModules);
    let entity_id = entity.id();
    let entity_key = entity.key();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::admin_set_power_spec_permit(),
    );
    grid.settle(clock);
    grid.set_modules_power(&module_ids, &power_reqs, &firms);
    grid.regrant(entity_id);
    module_ids
        .length()
        .do!(
            |i| event::emit(PowerSpecChanged {
                entity_id,
                entity_key,
                module_id: module_ids[i],
                power_req: power_reqs[i],
                draw_kind: power_grid::draw_kind_of(firms[i]),
            }),
        );
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// `admin_set_power_specs` that first checks each module still has the spec the
/// caller read: aborts unless `module_ids[i]` needs `expected_power_reqs[i]`
/// and is Firm exactly when `expected_firms[i]`, as `power_grid::assert_module_specs`
/// does. Same requirement, events and result as the two calls in a row, with
/// one lookup of the modules instead of two.
public fun admin_set_power_specs_checked(
    entity: &mut Entity,
    req: &mut Request,
    module_ids: vector<u64>,
    expected_power_reqs: vector<u64>,
    expected_firms: vector<bool>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
    clock: &Clock,
) {
    assert!(!module_ids.is_empty(), ENoModules);
    let entity_id = entity.id();
    let entity_key = entity.key();
    let (_requirement, mut frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::admin_set_power_spec_permit(),
    );
    grid.settle(clock);
    grid.set_modules_power_checked(
        &module_ids,
        &expected_power_reqs,
        &expected_firms,
        &power_reqs,
        &firms,
    );
    grid.regrant(entity_id);
    module_ids
        .length()
        .do!(
            |i| event::emit(PowerSpecChanged {
                entity_id,
                entity_key,
                module_id: module_ids[i],
                power_req: power_reqs[i],
                draw_kind: power_grid::draw_kind_of(firms[i]),
            }),
        );
    frame.require(admin_service::admin_requirement());
    req.enqueue(frame);
}

/// Abort unless the module in the next `OnlineRequirement` holds a grant of the
/// required draw kind and size. A module that needs no power passes while it
/// is desired online and the grid is on, fuel or not. Settles first, so a grid
/// that ran out of fuel since the last touch fails here.
public fun assert_online(entity: &mut Entity, req: &mut Request, clock: &Clock) {
    let entity_id = entity.id();
    let (requirement, frame, grid) = power_grid::take_grid(
        entity,
        req,
        power_grid::online_permit(),
    );
    grid.settle(clock);
    grid.regrant(entity_id);
    enforce_online(&requirement, grid);
    frame.destroy_empty_frame();
}

// === Private Functions ===

/// Abort if a module's grant is short of an `OnlineRequirement`.
fun enforce_online(requirement: &Requirement, grid: &PowerGrid) {
    let mut encoded = bcs::new(requirement.data());
    let module_id = encoded.peel_u64();
    let draw = encoded.peel_u64();
    let draw_kind: DrawKind = power_grid::draw_kind_from_tag(encoded.peel_enum_tag());
    grid.assert_module_connected(module_id);
    let state = grid.module_state(module_id);
    let granted = state.active_draw_at_last_settled();
    if (state.power_req() == 0) {
        assert!(state.desired_online() && grid.on_at_last_settled(), EModuleOff);
    } else {
        assert!(grid.online_fuel().quantity() > 0, EOutOfFuel);
        assert!(granted > 0, ENoGrant);
    };
    assert!(state.draw_kind() == draw_kind, EDrawKindMismatch);
    assert!(granted >= draw, EDrawBelowMin);
}

// === Test Functions ===

/// `(entity_id, module_id, line_loss, priority)`.
#[test_only]
public fun module_connected_fields(connected: &ModuleConnected): (ID, u64, u64, u64) {
    (connected.entity_id, connected.module_id, connected.line_loss, connected.priority)
}

/// `(entity_id, module_id)`.
#[test_only]
public fun module_disconnected_fields(disconnected: &ModuleDisconnected): (ID, u64) {
    (disconnected.entity_id, disconnected.module_id)
}

/// `(entity_id, module_id, priority)`.
#[test_only]
public fun priority_changed_fields(changed: &PriorityChanged): (ID, u64, u64) {
    (changed.entity_id, changed.module_id, changed.priority)
}

/// `(entity_id, entity_key, module_id, power_req, draw_kind)`.
#[test_only]
public fun power_spec_changed_fields(
    changed: &PowerSpecChanged,
): (ID, EntityKey, u64, u64, DrawKind) {
    (changed.entity_id, changed.entity_key, changed.module_id, changed.power_req, changed.draw_kind)
}

/// `(entity_id, module_id, online)`.
#[test_only]
public fun desired_state_changed_fields(changed: &DesiredStateChanged): (ID, u64, bool) {
    (changed.entity_id, changed.module_id, changed.online)
}
