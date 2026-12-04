/// Named permissions checked against an entity's `Policy`.
///
/// A handler pushes `requirement<P>()`. The owner meets it with `verify_owner`;
/// anyone else calls `resolve`, which swaps it for the policy's rule. Only the
/// owner edits the policy. See ADR 0007.
module core::access;

use core::{
    access_cap::{Self, AccessCap},
    admin_service,
    entity::Entity,
    manifest::{Self, Manifest, ManifestCap},
    policy::{Self, RuleKey, Status},
    request::{Frame, Request},
    requirement::{Self, Requirement}
};
use std::{ascii, internal, string::String, type_name::{Self, TypeName}};
use sui::{bcs, event};

// === Errors ===

#[error(code = 0)]
const EWrongEntity: vector<u8> = b"Request targets a different entity";
#[error(code = 1)]
const EOwnerOnly: vector<u8> = b"No rule, open switch or manifest lets a non-owner do this";
#[error(code = 2)]
const ENotAuthor: vector<u8> = b"ManifestCap does not edit this manifest";
#[error(code = 3)]
const ENotListed: vector<u8> = b"Character is not on this manifest";
#[error(code = 4)]
const EReservedRequirement: vector<u8> = b"A rule cannot hold access or manifest requirements";
#[error(code = 5)]
const ENoRule: vector<u8> = b"No rule is set for this permission and action";
#[error(code = 6)]
const ENotOwned: vector<u8> = b"Only an Owned entity can be released";
#[error(code = 7)]
const ENotReleased: vector<u8> = b"Only a Released entity can be recalled";
#[error(code = 8)]
const EAlreadyAbandoned: vector<u8> = b"Entity is already abandoned";
#[error(code = 9)]
const ENotClaimable: vector<u8> = b"Only a Released or Abandoned entity can be claimed";
#[error(code = 10)]
const ENoClaimant: vector<u8> = b"Mint the claimant's cap before settling the claim";

// === Structs ===

/// Requirement marker: the caller holds permission `TypeName` on the target entity.
public struct Access(TypeName) has drop;

// === Events ===

public struct OpenChanged has copy, drop {
    entity_id: ID,
    open: bool,
}

public struct ManifestAttached has copy, drop {
    entity_id: ID,
    manifest_id: ID,
}

public struct ManifestDetached has copy, drop {
    entity_id: ID,
}

public struct StatusChanged has copy, drop {
    entity_id: ID,
    status: Status,
}

public struct RuleChanged has copy, drop {
    entity_id: ID,
    key: RuleKey,
    /// False when the rule was cleared.
    set: bool,
}

// === Public Functions ===

/// Requirement for permission `P` on the request's target entity.
public fun requirement<P>(): Requirement {
    requirement::from_config(option::none(), Access(type_name::with_original_ids<P>()))
}

/// Meet the next permission as the entity's owner.
public fun verify_owner(entity: &Entity, request: &mut Request, cap: &AccessCap) {
    let (_requirement, frame) = take(entity, request);
    entity.assert_current_cap(cap);
    request.set_authorized_id(entity.id());
    frame.destroy_empty_frame();
}

/// Replace the next permission with the policy's rule for it.
public fun resolve(entity: &Entity, request: &mut Request) {
    let (requirement, mut frame) = take(entity, request);
    let policy = entity.policy();
    policy.assert_version();
    if (policy.is_abandoned()) return frame.destroy_empty_frame();

    let permission = permission_of(&requirement);
    let rules = policy.rules();
    let for_action = policy::rule_key(permission, request.action());
    let for_permission = policy::rule_key(permission, option::none());
    let key = if (request.action().is_some() && rules.contains(&for_action)) {
        option::some(for_action)
    } else if (rules.contains(&for_permission)) {
        option::some(for_permission)
    } else option::none();

    if (key.is_some()) {
        push_rule(&mut frame, &rules[key.borrow()]);
    } else if (!policy.open()) {
        let manifest_id = policy.manifest().destroy_or!(abort EOwnerOnly);
        frame.require(manifest::member_requirement(manifest_id));
    };
    request.enqueue(frame);
}

/// Turn the open switch on or off. Owner only.
public fun set_open(entity: &mut Entity, open: bool, _ctx: &mut TxContext): Request {
    entity.policy_mut().set_open(open);
    event::emit(OpenChanged { entity_id: entity.id(), open });
    owner_request(entity)
}

/// Follow `manifest` as the main manifest, proven by its author cap. Owner only.
public fun attach_manifest(
    entity: &mut Entity,
    manifest: &Manifest,
    manifest_cap: &ManifestCap,
    _ctx: &mut TxContext,
): Request {
    assert_author(manifest, manifest_cap);
    attach(entity, object::id(manifest))
}

/// Follow `manifest` as the main manifest, proven by a listed character. Owner only.
public fun attach_listed_manifest(
    entity: &mut Entity,
    manifest: &Manifest,
    character: &Entity,
    character_cap: &AccessCap,
    _ctx: &mut TxContext,
): Request {
    assert_listed(manifest, character, character_cap);
    attach(entity, object::id(manifest))
}

/// Stop following the main manifest; rules are kept. Owner only.
public fun detach_manifest(entity: &mut Entity, _ctx: &mut TxContext): Request {
    detach(entity);
    owner_request(entity)
}

// TODO: temporary sponsored paths so the game can attach and detach manifests for
// players. They will be removed; this is not the final manifest flow.

/// `attach_manifest` through a game-sponsored transaction. Owner, game-sponsored.
public fun attach_manifest_sponsored(
    entity: &mut Entity,
    manifest: &Manifest,
    manifest_cap: &ManifestCap,
    _ctx: &mut TxContext,
): Request {
    assert_author(manifest, manifest_cap);
    set_main_manifest(entity, object::id(manifest));
    ownership_request(entity)
}

/// `detach_manifest` through a game-sponsored transaction. Owner, game-sponsored.
public fun detach_manifest_sponsored(entity: &mut Entity, _ctx: &mut TxContext): Request {
    detach(entity);
    ownership_request(entity)
}

/// Set the rule for permission `P`, or for `P` on one named action. Owner only.
public fun set_rule<P>(
    entity: &mut Entity,
    action: Option<String>,
    rule: vector<Requirement>,
    _ctx: &mut TxContext,
): Request {
    let reserved = rule.any!(|r| policy::is_reserved_requirement(r));
    assert!(!reserved, EReservedRequirement);
    put_rule<P>(entity, action, rule)
}

/// Point permission `P` (or one action) at `manifest`, proven by its author cap. Owner only.
public fun set_list_rule<P>(
    entity: &mut Entity,
    action: Option<String>,
    manifest: &Manifest,
    manifest_cap: &ManifestCap,
    _ctx: &mut TxContext,
): Request {
    assert_author(manifest, manifest_cap);
    put_rule<P>(entity, action, vector[manifest::member_requirement(object::id(manifest))])
}

/// Point permission `P` (or one action) at `manifest`, proven by a listed character. Owner only.
public fun set_listed_rule<P>(
    entity: &mut Entity,
    action: Option<String>,
    manifest: &Manifest,
    character: &Entity,
    character_cap: &AccessCap,
    _ctx: &mut TxContext,
): Request {
    assert_listed(manifest, character, character_cap);
    put_rule<P>(entity, action, vector[manifest::member_requirement(object::id(manifest))])
}

/// Remove the rule for permission `P` (or one action). Owner only.
public fun clear_rule<P>(
    entity: &mut Entity,
    action: Option<String>,
    _ctx: &mut TxContext,
): Request {
    let key = policy::rule_key(permission_name<P>(), action);
    assert!(entity.policy_mut().remove_rule(key), ENoRule);
    event::emit(RuleChanged { entity_id: entity.id(), key, set: false });
    owner_request(entity)
}

/// Let a character on the main manifest claim the entity. Owner, game-sponsored.
public fun release(entity: &mut Entity, _ctx: &mut TxContext): Request {
    assert!(entity.policy().is_owned(), ENotOwned);
    set_status(entity, policy::released());
    ownership_request(entity)
}

/// Cancel a release. Owner, game-sponsored.
public fun recall(entity: &mut Entity, _ctx: &mut TxContext): Request {
    assert!(entity.policy().is_released(), ENotReleased);
    set_status(entity, policy::owned());
    ownership_request(entity)
}

/// Give the entity up: `cap` stops working, the entity has no owner, and anyone
/// may use or claim it. Final. Owner, game-sponsored.
public fun abandon(entity: &mut Entity, cap: &AccessCap, _ctx: &mut TxContext): Request {
    assert!(!entity.policy().is_abandoned(), EAlreadyAbandoned);
    entity.assert_current_cap(cap);
    set_status(entity, policy::abandoned());
    entity.drop_access();
    entity.locked_request(vector[admin_service::sponsor_requirement()])
}

// === View Functions ===

/// Permission name `P` is recorded under in rules.
public fun permission_name<P>(): ascii::String {
    type_name::with_original_ids<P>().into_string()
}

/// Permission named by an `Access` requirement.
public fun permission_of(requirement: &Requirement): ascii::String {
    bcs::new(requirement.data()).peel_vec_u8().to_ascii_string()
}

// === Admin Functions ===

/// Mark a Released or Abandoned entity Owned again after the game server
/// minted the claimant's cap. Admin only.
public fun settle_claim(entity: &mut Entity, _ctx: &mut TxContext): Request {
    let policy = entity.policy();
    assert!(policy.is_released() || policy.is_abandoned(), ENotClaimable);
    assert!(entity.access_cap_id().is_some(), ENoClaimant);
    set_status(entity, policy::owned());
    entity.locked_request(vector[admin_service::admin_requirement()])
}

/// Copy `from`'s policy onto `to`. A detached section does not use it: it
/// starts with a fresh policy. Admin only.
public fun migrate(from: &Entity, to: &mut Entity, _ctx: &mut TxContext): Request {
    to.policy_mut().copy_from(from.policy());
    to.locked_request(vector[admin_service::admin_requirement()])
}

// === Private Functions ===

fun set_status(entity: &mut Entity, status: Status) {
    entity.policy_mut().set_status(status);
    event::emit(StatusChanged { entity_id: entity.id(), status });
}

fun ownership_request(entity: &mut Entity): Request {
    entity.locked_request(vector[
        admin_service::sponsor_requirement(),
        access_cap::owner_requirement(),
    ])
}

fun owner_request(entity: &mut Entity): Request {
    entity.locked_request(vector[access_cap::owner_requirement()])
}

fun attach(entity: &mut Entity, manifest_id: ID): Request {
    set_main_manifest(entity, manifest_id);
    owner_request(entity)
}

fun set_main_manifest(entity: &mut Entity, manifest_id: ID) {
    entity.policy_mut().set_manifest(option::some(manifest_id));
    event::emit(ManifestAttached { entity_id: entity.id(), manifest_id });
}

fun detach(entity: &mut Entity) {
    entity.policy_mut().set_manifest(option::none());
    event::emit(ManifestDetached { entity_id: entity.id() });
}

fun put_rule<P>(entity: &mut Entity, action: Option<String>, rule: vector<Requirement>): Request {
    let key = policy::rule_key(permission_name<P>(), action);
    entity.policy_mut().set_rule(key, rule);
    event::emit(RuleChanged { entity_id: entity.id(), key, set: true });
    owner_request(entity)
}

fun assert_author(manifest: &Manifest, manifest_cap: &ManifestCap) {
    assert!(manifest.is_author(manifest_cap), ENotAuthor);
}

fun assert_listed(manifest: &Manifest, character: &Entity, character_cap: &AccessCap) {
    character.assert_current_cap(character_cap);
    assert!(manifest.contains(character.id()), ENotListed);
}

fun take(entity: &Entity, request: &mut Request): (Requirement, Frame) {
    assert!(request.entity_id() == option::some(entity.id()), EWrongEntity);
    request.take_next(internal::permit<Access>())
}

/// Push `rule` so it resolves in declared order.
fun push_rule(frame: &mut Frame, rule: &vector<Requirement>) {
    rule.do_ref!(|requirement| frame.require(requirement.clone()));
}
