/// Named permissions checked against an entity's `Policy`.
///
/// A handler pushes `requirement<P>()`. The owner meets it with `verify_owner`;
/// anyone else calls `resolve`, which swaps it for the policy's rule. See ADR 0007.
module core::access;

use core::{
    access_cap::AccessCap,
    entity::Entity,
    manifest,
    policy,
    request::{Frame, Request},
    requirement::{Self, Requirement}
};
use std::{ascii, internal, type_name::{Self, TypeName}};
use sui::bcs;

// === Errors ===

#[error(code = 0)]
const EWrongEntity: vector<u8> = b"Request targets a different entity";
#[error(code = 1)]
const EOwnerOnly: vector<u8> = b"No rule, open switch or manifest lets a non-owner do this";

// === Structs ===

/// Requirement marker: the caller holds permission `TypeName` on the target entity.
public struct Access(TypeName) has drop;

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

// === View Functions ===

/// Permission name `P` is recorded under in rules.
public fun permission_name<P>(): ascii::String {
    type_name::with_original_ids<P>().into_string()
}

/// Permission named by an `Access` requirement.
public fun permission_of(requirement: &Requirement): ascii::String {
    bcs::new(requirement.data()).peel_vec_u8().to_ascii_string()
}

// === Private Functions ===

fun take(entity: &Entity, request: &mut Request): (Requirement, Frame) {
    assert!(request.entity_id() == option::some(entity.id()), EWrongEntity);
    request.take_next(internal::permit<Access>())
}

/// Push `rule` so it resolves in declared order.
fun push_rule(frame: &mut Frame, rule: &vector<Requirement>) {
    rule.do_ref!(|requirement| frame.require(requirement.clone()));
}
