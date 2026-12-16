/// `Entity` in-game can be a ship or a structure. It stays small: components and actions are
/// stored as dynamic fields, so installing behavior never changes its type.
///
/// On-chain object IDs are derived from `ObjectRegistry` using a tenant-scoped game
/// identifier (`id + tenant`), so each in-game ID maps to exactly one entity.
///
/// Lifecycle operations (`install`, `install_batch`, `uninstall`, `uninstall_batch`, `enable_action`, `enable_admin_action`,
/// `disable_action`, `disable_admin_action`, `interact`, `request_delete`) lock the entity and
/// return a `Request` the transaction must satisfy. `complete_request` unlocks;
/// `delete` consumes the object and a `DeleteTicket` minted only by `request_delete`.
module core::entity;

use core::{
    access_cap::{Self, AccessCap, ReturnReceipt},
    action::Action,
    admin_service,
    component::{Self, Component},
    entity_key::{Self, EntityKey},
    object_registry::ObjectRegistry,
    policy::{Self, Policy},
    request::{Self, Request},
    requirement::Requirement
};
use std::{internal::Permit, string::String};
use sui::{
    derived_object,
    dynamic_field as df,
    event,
    transfer::Receiving,
    vec_map::{Self, VecMap},
    vec_set::{Self, VecSet}
};

// === Errors ===

#[error(code = 0)]
const EWrongVersion: vector<u8> = b"Entity version does not match the package version";
#[error(code = 1)]
const ENotLocked: vector<u8> = b"Entity is not locked";
#[error(code = 2)]
const EWrongEntity: vector<u8> = b"Component does not belong to this entity";
#[error(code = 3)]
const ERequirementNotComponentScoped: vector<u8> = b"Requirement is not component-scoped";
#[error(code = 4)]
const EUnknownAction: vector<u8> = b"Action is not enabled on this entity";
#[error(code = 5)]
const EComponentExists: vector<u8> = b"Component is already installed";
#[error(code = 6)]
const EComponentMissing: vector<u8> = b"Component is not installed";
#[error(code = 7)]
const EActionExists: vector<u8> = b"Action is already enabled";
#[error(code = 8)]
const EEntityAlreadyExists: vector<u8> = b"Entity already exists for this key";
#[error(code = 10)]
const ELocked: vector<u8> = b"Entity is locked";
#[error(code = 11)]
const EComponentsInstalled: vector<u8> = b"Entity still has components installed";
#[error(code = 12)]
const EStaleAccessCap: vector<u8> = b"AccessCap is not this entity's current cap";
#[error(code = 13)]
const ECapEntityMismatch: vector<u8> = b"AccessCap belongs to a different entity";
#[error(code = 14)]
const ENotDocked: vector<u8> = b"Entity has no docked entities";
#[error(code = 15)]
const EWrongSource: vector<u8> = b"Source is neither this entity nor docked with it";
#[error(code = 16)]
const ESelfDock: vector<u8> = b"Entity cannot be docked to itself";
#[error(code = 17)]
const EReservedRequirement: vector<u8> =
    b"Owner actions cannot hold access or manifest requirements";
#[error(code = 18)]
const ENoComponents: vector<u8> = b"Batch has no components";
#[error(code = 19)]
const ELengthMismatch: vector<u8> = b"Batch vectors differ in length";

// === Constants ===

const VERSION: u64 = 1;

// === Structs ===

public struct ComponentKey(u64) has copy, drop, store;
public struct InFlight() has copy, drop, store;

/// Actions the owner manages with `enable_action` and `disable_action`.
public struct OwnerActionsKey() has copy, drop, store;

/// Actions an admin manages with `enable_admin_action` and `disable_admin_action`.
public struct AdminActionsKey() has copy, drop, store;

/// Entities docked with this one, managed with `dock` and `undock`.
public struct DockedEntitiesKey() has copy, drop, store;

/// Dynamic-field key for the entity's access `Policy` (ADR 0007).
public struct PolicyKey() has copy, drop, store;

public struct Entity has key {
    id: UID,
    version: u64,
    /// Tenant-scoped game identifier used to derive this entity's object ID.
    key: EntityKey,
    access_cap_id: Option<ID>,
    /// Ids of the installed components. Must be empty on `delete`.
    component_ids: VecSet<u64>,
}

/// Proof that delete started via `request_delete`.
/// `request_delete` mints it and only `delete` consumes it.
public struct DeleteTicket {
    entity_id: ID,
}

// === Events ===

public struct EntityCreated has copy, drop {
    entity_id: ID,
    key: EntityKey,
}

public struct EntityDeleted has copy, drop {
    entity_id: ID,
    key: EntityKey,
}

/// `chaser_id` docked at `target_id`. Emitted by `dock` and by the "dock" action
/// (`docking::dock`).
public struct EntityDocked has copy, drop {
    target_id: ID,
    chaser_id: ID,
}

/// `chaser_id` undocked from `target_id`. Emitted by `undock`.
public struct EntityUndocked has copy, drop {
    target_id: ID,
    chaser_id: ID,
}

// === Public Functions ===

/// Claim an entity with a deterministic ID derived from `id + tenant`. The same
/// in-game ID can only ever back a single entity. Locked on return with an admin
/// requirement: the caller must `admin_service::verify_admin` then
/// `complete_request` before configuring the entity.
public fun new(registry: &mut ObjectRegistry, id: u64, tenant: String): (Entity, Request) {
    let key = entity_key::new(id, tenant);
    assert!(!registry.exists(key), EEntityAlreadyExists);

    let uid = derived_object::claim(registry.borrow_id(), key);
    let mut entity = Entity {
        id: uid,
        version: VERSION,
        key,
        access_cap_id: option::none(),
        component_ids: vec_set::empty(),
    };
    df::add(&mut entity.id, OwnerActionsKey(), vec_map::empty<String, Action>());
    df::add(&mut entity.id, AdminActionsKey(), vec_map::empty<String, Action>());
    df::add(&mut entity.id, DockedEntitiesKey(), vec_set::empty<ID>());
    df::add(&mut entity.id, PolicyKey(), policy::new());

    event::emit(EntityCreated { entity_id: entity.id.to_inner(), key });
    entity.lock();
    let req = request::new(
        option::some(entity.id.to_inner()),
        vector[admin_service::admin_requirement()],
    );
    (entity, req)
}

/// Share the entity once configured.
public fun share(entity: Entity) {
    transfer::share_object(entity);
}

/// Mint an `AccessCap` for this entity and transfer it to `owner`.
/// `owner` is a Sui address: either an account address or an object ID
/// (object-owner), per Sui ownership semantics.
public fun mint_access(
    entity: &mut Entity,
    owner: address,
    transferable: bool,
    ctx: &mut TxContext,
): Request {
    assert!(entity.version == VERSION, EWrongVersion);
    let cap_id = access_cap::mint(entity.id.to_inner(), owner, transferable, ctx);
    entity.access_cap_id = option::some(cap_id);
    entity.lock();
    request::new(
        option::some(entity.id.to_inner()),
        vector[admin_service::admin_requirement()],
    )
}

/// Clear this entity's owner. Admin-gated. Every `AccessCap` minted for it so
/// far stops verifying; a later `mint_access` sets a new owner.
public fun revoke_access(entity: &mut Entity, _ctx: &mut TxContext): Request {
    assert!(entity.version == VERSION, EWrongVersion);
    entity.access_cap_id = option::none();
    entity.lock();
    request::new(
        option::some(entity.id.to_inner()),
        vector[admin_service::admin_requirement()],
    )
}

/// Satisfy the next (owner) requirement on a request against this entity.
/// `cap` must be the entity's current cap, so a revoked or replaced cap aborts.
public fun verify_owner(entity: &Entity, request: &mut Request, cap: &AccessCap) {
    assert!(entity.version == VERSION, EWrongVersion);
    access_cap::verify(request, cap);
    assert!(entity.access_cap_id == option::some(object::id(cap)), EStaleAccessCap);
}

/// Check the caller's current cap. `entity` may differ from the request target.
public fun verify_caller(entity: &Entity, request: &mut Request, cap: &AccessCap) {
    entity.assert_current_cap(cap);
    access_cap::verify_caller(request, cap);
}

/// Borrow an `AccessCap` parked on this entity (object-owned). `entity_cap` must
/// be this entity's current cap, proving the caller owns it. Returns the parked cap
/// and a non-droppable receipt that must be consumed by `return_access` or
/// `access_cap::transfer_with_receipt`.
public fun borrow_access(
    entity: &mut Entity,
    entity_cap: &AccessCap,
    ticket: Receiving<AccessCap>,
): (AccessCap, ReturnReceipt) {
    assert!(entity.version == VERSION, EWrongVersion);
    let (cap, receipt) = access_cap::borrow(&mut entity.id, entity_cap, ticket);
    assert!(entity.access_cap_id == option::some(object::id(entity_cap)), EStaleAccessCap);
    (cap, receipt)
}

/// Delete any cap parked on this Character, e.g. one left over after a claim or a
/// merge deleted its Creation. `character_cap` must be current. Deleting a cap
/// that is still current leaves its Creation with no working owner cap.
public fun destroy_parked_access(
    character: &mut Entity,
    character_cap: &AccessCap,
    ticket: Receiving<AccessCap>,
) {
    let (cap, receipt) = character.borrow_access(character_cap, ticket);
    access_cap::destroy(cap, receipt);
}

/// Put a borrowed cap back on this entity, consuming the receipt.
public fun return_access(entity: &mut Entity, cap: AccessCap, receipt: ReturnReceipt) {
    assert!(entity.version == VERSION, EWrongVersion);
    access_cap::return_to(&mut entity.id, cap, receipt)
}

/// Install component state `T` under `component_id`. `name` is an optional
/// display label and is not unique. The `Permit<T>` proves the caller's package
/// authored `T`. Returns a `Request` the transaction must complete.
public fun install<T: store>(
    entity: &mut Entity,
    component_id: u64,
    name: Option<String>,
    inner: T,
    version: u64,
    permit: Permit<T>,
    ctx: &mut TxContext,
): Request {
    entity.install_batch(vector[component_id], vector[name], vector[inner], version, permit, ctx)
}

/// Remove the component at `component_id`, returning its wrapped state to the caller.
public fun uninstall<T: store>(
    entity: &mut Entity,
    component_id: u64,
    permit: Permit<T>,
    ctx: &mut TxContext,
): (Component<T>, Request) {
    let (mut components, req) = entity.uninstall_batch(vector[component_id], permit, ctx);
    let c = components.pop_back();
    components.destroy_empty();
    (c, req)
}

/// Install several components of type `T` under one lock and one admin `Request`.
public fun install_batch<T: store>(
    entity: &mut Entity,
    component_ids: vector<u64>,
    names: vector<Option<String>>,
    mut inners: vector<T>,
    version: u64,
    _: Permit<T>,
    _ctx: &mut TxContext,
): Request {
    assert!(entity.version == VERSION, EWrongVersion);
    let count = component_ids.length();
    assert!(count > 0, ENoComponents);
    assert!(names.length() == count && inners.length() == count, ELengthMismatch);

    inners.reverse();
    count.do!(|i| {
        let component_id = component_ids[i];
        assert!(!df::exists(&entity.id, ComponentKey(component_id)), EComponentExists);
        df::add(
            &mut entity.id,
            ComponentKey(component_id),
            component::new(names[i], inners.pop_back(), version),
        );
        entity.component_ids.insert(component_id);
    });
    inners.destroy_empty();
    entity.lock();
    request::new(
        option::some(entity.id.to_inner()),
        vector[admin_service::admin_requirement()],
    )
}

/// Remove several components of type `T` under one lock and one admin `Request`.
/// Components return in input order.
public fun uninstall_batch<T: store>(
    entity: &mut Entity,
    component_ids: vector<u64>,
    _: Permit<T>,
    _ctx: &mut TxContext,
): (vector<Component<T>>, Request) {
    assert!(entity.version == VERSION, EWrongVersion);
    assert!(!component_ids.is_empty(), ENoComponents);

    let mut components = vector[];
    component_ids.do_ref!(|component_id| {
        let key = ComponentKey(*component_id);
        assert!(df::exists_with_type<_, Component<T>>(&entity.id, key), EComponentMissing);
        components.push_back(df::remove(&mut entity.id, key));
        entity.component_ids.remove(component_id);
    });
    entity.lock();
    let req = request::new(
        option::some(entity.id.to_inner()),
        vector[admin_service::admin_requirement()],
    );
    (components, req)
}

/// Expose a programmable `action` under `name`. Owner-gated: the entity's owner
/// (holder of its `AccessCap`) configures the action and its requirements.
/// Admins can also expose actions via `enable_admin_action`.
public fun enable_action(
    entity: &mut Entity,
    name: String,
    action: Action,
    _ctx: &mut TxContext,
): Request {
    let reserved = action.requirements().any!(|r| policy::is_reserved_requirement(r));
    assert!(!reserved, EReservedRequirement);
    add_action(entity, OwnerActionsKey(), name, action);
    request::new(
        option::some(entity.id.to_inner()),
        vector[access_cap::owner_requirement()],
    )
}

/// Expose `action` under `name` in the admin map. Admin-gated. `interact` looks in
/// this map before the owner's, so an admin action shadows an owner action with the
/// same name.
public fun enable_admin_action(
    entity: &mut Entity,
    name: String,
    action: Action,
    _ctx: &mut TxContext,
): Request {
    add_action(entity, AdminActionsKey(), name, action);
    request::new(
        option::some(entity.id.to_inner()),
        vector[admin_service::admin_requirement()],
    )
}

/// Remove an action the owner exposed. Owner-gated, like `enable_action`. It does
/// not touch admin actions.
public fun disable_action(entity: &mut Entity, name: String, _ctx: &mut TxContext): Request {
    remove_action(entity, OwnerActionsKey(), name);
    request::new(
        option::some(entity.id.to_inner()),
        vector[access_cap::owner_requirement()],
    )
}

/// Remove an action an admin exposed. Admin-gated. It does not touch the owner's
/// actions. Use it to remove the admin actions that target a component before you
/// uninstall that component.
public fun disable_admin_action(entity: &mut Entity, name: String, _ctx: &mut TxContext): Request {
    remove_action(entity, AdminActionsKey(), name);
    request::new(
        option::some(entity.id.to_inner()),
        vector[admin_service::admin_requirement()],
    )
}

/// Interact with a registered action, producing the `Request` to satisfy. Admin
/// actions are checked first, then the owner's.
public fun interact(entity: &mut Entity, action: String, _ctx: &mut TxContext): Request {
    assert!(entity.version == VERSION, EWrongVersion);

    let admin_actions: &VecMap<String, Action> = df::borrow(&entity.id, AdminActionsKey());
    let owner_actions: &VecMap<String, Action> = df::borrow(&entity.id, OwnerActionsKey());
    // An admin action shadows an owner action with the same name. An owner should
    // give its actions names that no admin action uses, or they are unreachable.
    let actions = if (admin_actions.contains(&action)) admin_actions else owner_actions;
    assert!(actions.contains(&action), EUnknownAction);
    let entity_id = option::some(entity.id.to_inner());
    let request = actions.get(&action).to_request(entity_id, copy action, vector[]);

    entity.lock();
    request
}

/// Mutable access to a component, only valid mid-interaction. The target
/// component id is read off the request's next requirement (not the caller's
/// args), so a handler can never mutate the wrong component.
public fun component_mut<T: store>(
    entity: &mut Entity,
    req: &Request,
    _: Permit<T>,
): &mut Component<T> {
    assert!(entity.version == VERSION, EWrongVersion);
    assert!(entity.is_locked(), ENotLocked);
    assert!(req.entity_id().is_some_and!(|id| id == entity.id.to_inner()), EWrongEntity);

    let component_id = req.next().component_id().destroy_or!(abort ERequirementNotComponentScoped);
    df::borrow_mut(&mut entity.id, ComponentKey(component_id))
}

/// Mutable access to a component outside a `Request`, for install and uninstall
/// hooks that update a sibling component. Only callable while the entity is
/// locked, which the install or uninstall that calls it has just done.
public fun component_mut_locked<T: store>(
    entity: &mut Entity,
    component_id: u64,
    _: Permit<T>,
): &mut Component<T> {
    assert!(entity.version == VERSION, EWrongVersion);
    assert!(entity.is_locked(), ENotLocked);
    df::borrow_mut(&mut entity.id, ComponentKey(component_id))
}

/// Read-only access to a component by `component_id`. `Permit<T>` enforces that
/// only the package that authored `T` can read it; no lock is required since
/// nothing is mutated.
public fun component_ref<T: store>(
    entity: &Entity,
    component_id: u64,
    _: Permit<T>,
): &Component<T> {
    assert!(entity.version == VERSION, EWrongVersion);
    assert!(
        df::exists_with_type<_, Component<T>>(&entity.id, ComponentKey(component_id)),
        EComponentMissing,
    );
    df::borrow(&entity.id, ComponentKey(component_id))
}

/// Start admin teardown. The request carries `admin_requirement` today; more
/// requirements can be added later. Finish with `verify_admin` (and any future
/// handlers) then `delete`.
public fun request_delete(entity: &mut Entity): (Request, DeleteTicket) {
    assert!(entity.version == VERSION, EWrongVersion);
    assert!(!entity.is_locked(), ELocked);
    entity.lock();
    let entity_id = entity.id.to_inner();
    let req = request::new(
        option::some(entity_id),
        vector[admin_service::admin_requirement()],
    );
    (req, DeleteTicket { entity_id })
}

/// Consume the entity after `request_delete` and a completed request. Aborts
/// while a component is installed: uninstall every component first. Strips the
/// actions, docked and policy DFs and deletes the UID. The derived `EntityKey` stays claimed.
public fun delete(mut entity: Entity, req: Request, ticket: DeleteTicket) {
    assert!(entity.version == VERSION, EWrongVersion);
    assert!(entity.is_locked(), ENotLocked);
    assert!(entity.component_ids.is_empty(), EComponentsInstalled);
    let DeleteTicket { entity_id } = ticket;
    assert!(entity_id == entity.id.to_inner(), EWrongEntity);
    req.entity_id().do!(|id| assert!(id == entity.id.to_inner(), EWrongEntity));
    req.complete();
    entity.unlock();

    let _: VecMap<String, Action> = df::remove(&mut entity.id, OwnerActionsKey());
    let _: VecMap<String, Action> = df::remove(&mut entity.id, AdminActionsKey());
    let _: VecSet<ID> = df::remove(&mut entity.id, DockedEntitiesKey());
    let policy: Policy = df::remove(&mut entity.id, PolicyKey());
    policy.destroy();
    let Entity { id, version: _, key, access_cap_id: _, component_ids: _ } = entity;
    event::emit(EntityDeleted { entity_id: id.to_inner(), key });
    id.delete();
}

/// Complete a request against this entity and unlock it.
public fun complete_request(entity: &mut Entity, req: Request) {
    assert!(entity.version == VERSION, EWrongVersion);
    assert!(entity.is_locked(), ENotLocked);
    req.entity_id().do!(|id| assert!(id == entity.id.to_inner(), EWrongEntity));
    req.complete();
    entity.unlock();
}

/// Abort unless an item from `source` may be deposited into `destination`: either
/// `source` is `destination` itself, or `source` is docked with `destination`.
public fun assert_docked(destination: &Entity, source: ID) {
    let destination_id = destination.id.to_inner();
    if (source == destination_id) return;
    let docked: &VecSet<ID> = df::borrow(&destination.id, DockedEntitiesKey());
    assert!(!docked.is_empty(), ENotDocked);
    assert!(docked.contains(&source), EWrongSource);
}

/// Record the docking of two entities, the chaser and the target, on both sides.
/// Locks both and returns `(target request, chaser request)`, each admin-gated: the
/// caller must `admin_service::verify_admin` then `complete_request` on each entity.
public fun dock(target: &mut Entity, chaser: &mut Entity): (Request, Request) {
    record_dock(target, chaser);
    target.lock();
    chaser.lock();
    (
        request::new(
            option::some(target.id.to_inner()),
            vector[admin_service::admin_requirement()],
        ),
        request::new(
            option::some(chaser.id.to_inner()),
            vector[admin_service::admin_requirement()],
        ),
    )
}

/// Undock two docked entities on both sides. Returns `(target request, chaser request)`,
/// admin-gated like `dock`.
public fun undock(target: &mut Entity, chaser: &mut Entity): (Request, Request) {
    assert!(target.version == VERSION, EWrongVersion);
    assert!(chaser.version == VERSION, EWrongVersion);
    let target_id = target.id.to_inner();
    let chaser_id = chaser.id.to_inner();
    let target_docked: &mut VecSet<ID> = df::borrow_mut(&mut target.id, DockedEntitiesKey());
    assert!(target_docked.contains(&chaser_id), EWrongSource);

    target_docked.remove(&chaser_id);
    let chaser_docked: &mut VecSet<ID> = df::borrow_mut(&mut chaser.id, DockedEntitiesKey());
    chaser_docked.remove(&target_id);
    event::emit(EntityUndocked { target_id, chaser_id });
    target.lock();
    chaser.lock();
    (
        request::new(
            option::some(target.id.to_inner()),
            vector[admin_service::admin_requirement()],
        ),
        request::new(
            option::some(chaser.id.to_inner()),
            vector[admin_service::admin_requirement()],
        ),
    )
}

// === View Functions ===

public fun id(entity: &Entity): ID {
    object::id(entity)
}

public fun key(entity: &Entity): EntityKey {
    entity.key
}

public fun access_cap_id(entity: &Entity): Option<ID> {
    entity.access_cap_id
}

/// The entity's access policy.
public fun policy(entity: &Entity): &Policy {
    df::borrow(&entity.id, PolicyKey())
}

public fun component_ids(entity: &Entity): vector<u64> {
    *entity.component_ids.keys()
}

public fun docked_entities(entity: &Entity): VecSet<ID> {
    *df::borrow(&entity.id, DockedEntitiesKey())
}

public fun has_component(entity: &Entity, component_id: u64): bool {
    df::exists(&entity.id, ComponentKey(component_id))
}

public fun has_component_with_type<T: store>(entity: &Entity, component_id: u64): bool {
    df::exists_with_type<_, Component<T>>(&entity.id, ComponentKey(component_id))
}

public fun version(entity: &Entity): u64 {
    entity.version
}

/// Owner action names in insertion order. A name also used by an admin action
/// is unreachable via `interact`; prefix owner action names to keep them distinct.
public fun owner_action_names(entity: &Entity): vector<String> {
    action_names_in(entity, OwnerActionsKey())
}

/// Admin action names in insertion order.
public fun admin_action_names(entity: &Entity): vector<String> {
    action_names_in(entity, AdminActionsKey())
}

public fun has_owner_action(entity: &Entity, name: String): bool {
    action_map(entity, OwnerActionsKey()).contains(&name)
}

public fun has_admin_action(entity: &Entity, name: String): bool {
    action_map(entity, AdminActionsKey()).contains(&name)
}

/// The owner action `name`; aborts if absent.
public fun owner_action(entity: &Entity, name: String): &Action {
    action_in(entity, OwnerActionsKey(), name)
}

/// The admin action `name`; aborts if absent.
public fun admin_action(entity: &Entity, name: String): &Action {
    action_in(entity, AdminActionsKey(), name)
}

// === Package Functions ===

/// Mutable access to the entity's policy, for `core::access` edits.
public(package) fun policy_mut(entity: &mut Entity): &mut Policy {
    assert!(entity.version == VERSION, EWrongVersion);
    df::borrow_mut(&mut entity.id, PolicyKey())
}

/// Lock the entity and start a request against it; `requires` in declared order.
public(package) fun locked_request(
    entity: &mut Entity,
    mut requires: vector<Requirement>,
): Request {
    assert!(entity.version == VERSION, EWrongVersion);
    entity.lock();
    requires.reverse();
    request::new(option::some(entity.id.to_inner()), requires)
}

/// Record `chaser` docked at `target` on both sides. `chaser` must not be mid-request.
public(package) fun record_dock(target: &mut Entity, chaser: &mut Entity) {
    assert!(chaser.version == VERSION, EWrongVersion);
    assert!(target.version == VERSION, EWrongVersion);
    assert!(!chaser.is_locked(), ELocked);
    let target_id = target.id.to_inner();
    let chaser_id = chaser.id.to_inner();
    assert!(chaser_id != target_id, ESelfDock);
    let target_docked: &mut VecSet<ID> = df::borrow_mut(&mut target.id, DockedEntitiesKey());
    target_docked.insert(chaser_id);
    let chaser_docked: &mut VecSet<ID> = df::borrow_mut(&mut chaser.id, DockedEntitiesKey());
    chaser_docked.insert(target_id);
    event::emit(EntityDocked { target_id, chaser_id });
}

/// Leave the entity with no owner: its current cap goes stale.
public(package) fun drop_access(entity: &mut Entity) {
    assert!(entity.version == VERSION, EWrongVersion);
    entity.access_cap_id = option::none();
}

/// Abort unless `cap` is this entity's current cap.
public(package) fun assert_current_cap(entity: &Entity, cap: &AccessCap) {
    assert!(entity.version == VERSION, EWrongVersion);
    access_cap::assert_version(cap);
    assert!(object::id(entity) == cap.entity(), ECapEntityMismatch);
    assert!(entity.access_cap_id == option::some(object::id(cap)), EStaleAccessCap);
}

// === Private Functions ===

fun action_map<K: copy + drop + store>(entity: &Entity, key: K): &VecMap<String, Action> {
    df::borrow(&entity.id, key)
}

fun action_names_in<K: copy + drop + store>(entity: &Entity, key: K): vector<String> {
    action_map(entity, key).keys()
}

fun action_in<K: copy + drop + store>(entity: &Entity, key: K, name: String): &Action {
    let map = action_map(entity, key);
    assert!(map.contains(&name), EUnknownAction);
    // `map.get(&name)` would tie the returned ref to the local `name`; go by index.
    let (_, action) = map.get_entry_by_idx(map.get_idx(&name));
    action
}

fun add_action<K: copy + drop + store>(entity: &mut Entity, key: K, name: String, action: Action) {
    assert!(entity.version == VERSION, EWrongVersion);
    let actions: &mut VecMap<String, Action> = df::borrow_mut(&mut entity.id, key);
    assert!(!actions.contains(&name), EActionExists);
    actions.insert(name, action);
    entity.lock();
}

fun remove_action<K: copy + drop + store>(entity: &mut Entity, key: K, name: String) {
    assert!(entity.version == VERSION, EWrongVersion);
    let actions: &mut VecMap<String, Action> = df::borrow_mut(&mut entity.id, key);
    assert!(actions.contains(&name), EUnknownAction);
    let (_, _action) = actions.remove(&name);
    entity.lock();
}

fun lock(entity: &mut Entity) {
    df::add(&mut entity.id, InFlight(), true);
}

fun unlock(entity: &mut Entity) {
    let _: bool = df::remove(&mut entity.id, InFlight());
}

fun is_locked(entity: &Entity): bool {
    df::exists(&entity.id, InFlight())
}

// === Test Functions ===

/// `(target_id, chaser_id)`.
#[test_only]
public fun entity_docked_fields(docked: &EntityDocked): (ID, ID) {
    (docked.target_id, docked.chaser_id)
}

/// `(target_id, chaser_id)`.
#[test_only]
public fun entity_undocked_fields(undocked: &EntityUndocked): (ID, ID) {
    (undocked.target_id, undocked.chaser_id)
}
