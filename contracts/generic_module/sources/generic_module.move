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
const ENoModules: vector<u8> = b"No generic modules given";
#[error(code = 4)]
const ELengthMismatch: vector<u8> = b"Install arguments differ in length";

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

/// `install` for many generic modules under one lock and one admin request: entry
/// `i` of each vector describes module `component_ids[i]`, and `firms[i]` picks a
/// Firm draw over Elastic. The grid settles and regrants once for the batch.
public fun install_batch(
    entity: &mut Entity,
    component_ids: vector<u64>,
    type_ids: vector<u64>,
    names: vector<Option<String>>,
    mut datas: vector<vector<u8>>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
    priorities: vector<u64>,
    line_losses: vector<u64>,
    onlines: vector<bool>,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    let count = component_ids.length();
    assert!(count > 0, ENoModules);
    assert!(
        type_ids.length() == count && names.length() == count && datas.length() == count
            && power_reqs.length() == count && firms.length() == count
            && priorities.length() == count && line_losses.length() == count
            && onlines.length() == count,
        ELengthMismatch,
    );
    datas.reverse();
    let modules = vector::tabulate!(
        count,
        |i| GenericModule { type_id: type_ids[i], data: datas.pop_back() },
    );
    let req = entity.install_batch(
        component_ids,
        names,
        modules,
        VERSION,
        generic_module_permit(),
        ctx,
    );
    let specs = vector::tabulate!(
        count,
        |i| power_grid::module_power_spec(
            power_reqs[i],
            power_grid::draw_kind_of(firms[i]),
            priorities[i],
            line_losses[i],
        ),
    );
    grid_load::connect_many<GenericModule>(
        entity,
        component_ids,
        specs,
        onlines,
        generic_module_permit(),
        clock,
    );
    req
}

/// Deprecated: use `install_batch`. Closes the batch's admin request against `acl`.
public fun install_many(
    entity: &mut Entity,
    component_ids: vector<u64>,
    type_ids: vector<u64>,
    names: vector<Option<String>>,
    datas: vector<vector<u8>>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
    priorities: vector<u64>,
    line_losses: vector<u64>,
    onlines: vector<bool>,
    acl: &AdminACL,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let req = install_batch(
        entity,
        component_ids,
        type_ids,
        names,
        datas,
        power_reqs,
        firms,
        priorities,
        line_losses,
        onlines,
        clock,
        ctx,
    );
    close_admin(entity, req, acl, ctx);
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
    let (from_req, to_req) = migrate_module(from, to, component_id, ctx);
    grid_load::migrate<GenericModule>(from, to, component_id, generic_module_permit(), clock);
    (from_req, to_req)
}

/// `migrate` for many generic modules under one request per entity. Each grid
/// settles and regrants once for the batch. Returns `from`'s request, then `to`'s.
public fun migrate_batch(
    from: &mut Entity,
    to: &mut Entity,
    component_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): (Request, Request) {
    assert!(!component_ids.is_empty(), ENoModules);
    assert!(from.key().tenant() == to.key().tenant(), EWrongTenant);
    component_ids.do_ref!(|id| { let _ = borrow_module(from, *id); });
    let (mut components, from_req) = from.uninstall_batch<GenericModule>(
        component_ids,
        generic_module_permit(),
        ctx,
    );
    components.reverse();
    let mut names = vector[];
    let mut modules = vector[];
    while (!components.is_empty()) {
        let c = components.pop_back();
        names.push_back(c.name());
        modules.push_back(c.unwrap(generic_module_permit()));
    };
    components.destroy_empty();
    let to_req = to.install_batch(
        component_ids,
        names,
        modules,
        VERSION,
        generic_module_permit(),
        ctx,
    );
    grid_load::migrate_many<GenericModule>(
        from,
        to,
        component_ids,
        generic_module_permit(),
        clock,
    );
    (from_req, to_req)
}

/// Deprecated: use `migrate_batch`. Closes both admin requests against `acl`.
public fun migrate_many(
    from: &mut Entity,
    to: &mut Entity,
    component_ids: vector<u64>,
    acl: &AdminACL,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let (from_req, to_req) = migrate_batch(from, to, component_ids, clock, ctx);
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

/// `uninstall` for many generic modules under one lock and one admin request. The
/// grid settles and regrants once for the batch.
public fun uninstall_batch(
    entity: &mut Entity,
    component_ids: vector<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): Request {
    assert!(!component_ids.is_empty(), ENoModules);
    component_ids.do_ref!(
        |id| assert!(entity.has_component_with_type<GenericModule>(*id), EModuleMissing),
    );
    let (components, req) = entity.uninstall_batch<GenericModule>(
        component_ids,
        generic_module_permit(),
        ctx,
    );
    components.do!(|c| {
        let GenericModule { type_id: _, data: _ } = c.unwrap(generic_module_permit());
    });
    grid_load::disconnect_batch<GenericModule>(
        entity,
        component_ids,
        generic_module_permit(),
        clock,
    );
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
fun migrate_module(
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
