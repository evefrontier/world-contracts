/// Opaque in-game module state for fittings that have no on-chain logic yet.
/// Installed as `Component<GenericModule>`. Installing connects it to the Creation's
/// power grid; uninstalling disconnects it.
module generic_module::generic_module;

use core::{
    admin_service::{Self, AdminACL},
    component::{Self, Component},
    entity::Entity,
    request::Request
};
use power::{grid_load, power_grid::{Self, DrawKind}};
use std::{internal::Permit, string::String};
use sui::clock::Clock;

// === Errors ===

#[error(code = 0)]
const EWrongVersion: vector<u8> = b"Generic module version does not match the package version";
#[error(code = 1)]
const EModuleMissing: vector<u8> = b"Generic module is not installed on this entity";
#[error(code = 2)]
const EWrongTenant: vector<u8> =
    b"Generic modules can only move between entities of the same tenant";
#[error(code = 3)]
const ENoModules: vector<u8> = b"No generic modules to migrate";

// === Constants ===

const VERSION: u64 = 1;

// === Structs ===

public struct GenericModule has store {
    type_id: u64,
    data: vector<u8>,
}

// === Public Functions ===

/// Install a generic module and connect it to the power grid, desired `online` or
/// offline. Aborts if the Creation has no grid.
public fun install(
    entity: &mut Entity,
    component_id: u64,
    type_id: u64,
    name: Option<String>,
    data: vector<u8>,
    power_req: u64,
    draw_kind: DrawKind,
    priority: u64,
    line_loss: u64,
    online: bool,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let req = entity.install(
        component_id,
        name,
        GenericModule { type_id, data },
        VERSION,
        generic_module_permit(),
        ctx,
    );
    let power = power_grid::module_power_spec(
        power_req,
        draw_kind,
        priority,
        line_loss,
    );
    grid_load::connect<GenericModule>(
        entity,
        component_id,
        power,
        online,
        generic_module_permit(),
        clock,
    );
    req
}

/// Move the generic module at `component_id` from `from` to `to` with its data,
/// and its grid connection with it. Admin-gated: returns `from`'s request,
/// then `to`'s.
public fun migrate(
    from: &mut Entity,
    to: &mut Entity,
    component_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, Request) {
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    let (from_req, to_req) = move_component(from, to, component_id, ctx);
    grid_load::migrate<GenericModule>(from, to, component_id, generic_module_permit(), clock);
    (from_req, to_req)
}

/// `migrate` for many generic modules in one call, closing each admin request
/// against `acl`: the sender must be an admin. Each grid settles and regrants
/// once for the batch, not once per module.
public fun migrate_many(
    from: &mut Entity,
    to: &mut Entity,
    component_ids: vector<u64>,
    acl: &AdminACL,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(!component_ids.is_empty(), ENoModules);
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    let last = component_ids.length() - 1;
    last.do!(|i| {
        let (from_req, to_req) = move_component(from, to, component_ids[i], ctx);
        close_admin(from, from_req, acl, ctx);
        close_admin(to, to_req, acl, ctx);
    });
    // The grids are reachable only while both entities hold a request, so the
    // last module's requests stay open for the one grid move.
    let (from_req, to_req) = move_component(from, to, component_ids[last], ctx);
    grid_load::migrate_many<GenericModule>(
        from,
        to,
        component_ids,
        generic_module_permit(),
        clock,
    );
    close_admin(from, from_req, acl, ctx);
    close_admin(to, to_req, acl, ctx);
}

/// Uninstall a generic module and disconnect it from the power grid.
public fun uninstall(
    entity: &mut Entity,
    component_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let (_data, req) = extract_for_migration(entity, component_id, clock, ctx);
    req
}

/// Uninstall a generic module and return its bytes, disconnecting it from the power grid.
public fun extract_for_migration(
    entity: &mut Entity,
    component_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): (vector<u8>, Request) {
    assert!(entity.has_component_with_type<GenericModule>(component_id), EModuleMissing);

    let (c, req) = entity.uninstall<GenericModule>(component_id, generic_module_permit(), ctx);
    let GenericModule { type_id: _, data } = c.unwrap(generic_module_permit());
    grid_load::disconnect<GenericModule>(entity, component_id, generic_module_permit(), clock);
    (data, req)
}

// === View Functions ===

public fun data(entity: &Entity, component_id: u64): vector<u8> {
    borrow_module(entity, component_id).inner().data
}

public fun type_id(entity: &Entity, component_id: u64): u64 {
    borrow_module(entity, component_id).inner().type_id
}

public fun name(entity: &Entity, component_id: u64): Option<String> {
    borrow_module(entity, component_id).name()
}

// === Private Functions ===

/// Move the component at `component_id` from `from` to `to`, leaving its grid
/// connection to the caller. Returns `from`'s request, then `to`'s.
fun move_component(
    from: &mut Entity,
    to: &mut Entity,
    component_id: u64,
    ctx: &mut TxContext,
): (Request, Request) {
    borrow_module(from, component_id);
    let (c, from_req) = from.uninstall<GenericModule>(
        component_id,
        generic_module_permit(),
        ctx,
    );
    let name = c.name();
    let generic = c.unwrap(generic_module_permit());
    let to_req = to.install(component_id, name, generic, VERSION, generic_module_permit(), ctx);
    (from_req, to_req)
}

fun close_admin(entity: &mut Entity, mut req: Request, acl: &AdminACL, ctx: &mut TxContext) {
    admin_service::verify_admin(&mut req, acl, ctx);
    entity.complete_request(req);
}

fun borrow_module(entity: &Entity, component_id: u64): &Component<GenericModule> {
    assert!(entity.has_component_with_type<GenericModule>(component_id), EModuleMissing);
    let c = entity.component_ref(component_id, generic_module_permit());
    assert!(component::version(c) == VERSION, EWrongVersion);
    c
}

fun generic_module_permit(): Permit<GenericModule> {
    internal::permit<GenericModule>()
}
