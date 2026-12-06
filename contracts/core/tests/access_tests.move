#[test_only]
module core::access_tests;

use core::{
    access,
    access_cap::AccessCap,
    admin_service,
    entity::{Self, Entity},
    manifest::{Self, Manifest},
    policy,
    request::{Self, Request},
    requirement::Requirement,
    test_helpers::{setup, take_registry, take_acl, claim}
};
use std::string::{Self, String};
use sui::test_scenario::{Self as ts, Scenario};

const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const PLAYER: address = @0xC;

public struct Perm() has drop;
public struct OtherPerm() has drop;

fun manifest_a(): ID { object::id_from_address(@0x1A) }

fun manifest_b(): ID { object::id_from_address(@0x1B) }

/// An unshared entity in an ADMIN tx.
fun new_entity(scenario: &mut Scenario, id: u64): Entity {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let e = claim(&mut registry, &acl, id, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(registry);
    e
}

/// A shared entity whose cap goes to `owner`; returns its id.
fun shared_entity(scenario: &mut Scenario, id: u64, owner: address): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut e = claim(&mut registry, &acl, id, scenario.ctx());
    let mut req = e.mint_access(owner, true, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(registry);
    let entity_id = e.id();
    entity::share(e);
    entity_id
}

fun request_for(e: &Entity, action: Option<String>, perm: Requirement): Request {
    if (action.is_some()) {
        request::new_for_action_testing(option::some(e.id()), action.destroy_some(), vector[perm])
    } else {
        request::new_for_testing(option::some(e.id()), vector[perm])
    }
}

/// Resolve permission `Perm` on `e` for `action` and return the request.
fun resolve(e: &Entity, action: Option<String>): Request {
    let mut req = request_for(e, action, access::requirement<Perm>());
    access::resolve(e, &mut req);
    req
}

fun next_member(req: &Request): ID {
    assert!(req.next().is<manifest::Member>());
    manifest::member_manifest_id(req.next())
}

fun act(): Option<String> { option::some(string::utf8(b"act")) }

fun rule_key<P>(action: Option<String>): policy::RuleKey {
    policy::rule_key(access::permission_name<P>(), action)
}

// === Defaults ===

#[test]
fun new_entity_has_closed_owned_policy() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e = new_entity(&mut scenario, 1);
    let policy = e.policy();
    assert!(policy.is_owned());
    assert!(!policy.open());
    assert!(policy.manifest().is_none());
    assert!(policy.rules().is_empty());
    entity::share(e);
    scenario.end();
}

// === Owner ===

#[test]
fun owner_cap_meets_permission() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation_id = shared_entity(&mut scenario, 1, OWNER);

    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = request_for(&e, option::none(), access::requirement<Perm>());
    access::verify_owner(&e, &mut req, &cap);
    assert!(req.requires().is_empty());
    assert!(req.authorized_id() == option::some(creation_id));
    req.destroy();
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = entity::ECapEntityMismatch)]
fun other_entity_cap_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation_id = shared_entity(&mut scenario, 1, OWNER);
    let _other = shared_entity(&mut scenario, 2, PLAYER);

    ts::next_tx(&mut scenario, PLAYER);
    let e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = request_for(&e, option::none(), access::requirement<Perm>());
    access::verify_owner(&e, &mut req, &cap);
    abort
}

// === Resolve ===

#[test, expected_failure(abort_code = access::EOwnerOnly)]
fun closed_without_manifest_is_owner_only() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e = new_entity(&mut scenario, 1);
    let _req = resolve(&e, option::none());
    abort
}

#[test]
fun open_lets_anyone_through() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let mut e = new_entity(&mut scenario, 1);
    e.policy_mut().set_open(true);
    let req = resolve(&e, option::none());
    assert!(req.requires().is_empty());
    req.destroy();
    entity::share(e);
    scenario.end();
}

#[test]
fun main_manifest_is_the_default() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let mut e = new_entity(&mut scenario, 1);
    e.policy_mut().set_manifest(option::some(manifest_a()));
    let req = resolve(&e, option::none());
    assert!(next_member(&req) == manifest_a());
    req.destroy();
    entity::share(e);
    scenario.end();
}

#[test]
fun abandoned_passes_before_any_rule() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let mut e = new_entity(&mut scenario, 1);
    let policy = e.policy_mut();
    policy.set_rule(
        rule_key<Perm>(option::none()),
        vector[manifest::member_requirement(manifest_a())],
    );
    policy.set_status(policy::abandoned());
    let req = resolve(&e, option::none());
    assert!(req.requires().is_empty());
    req.destroy();
    entity::share(e);
    scenario.end();
}

#[test]
fun permission_rule_beats_open_and_manifest() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let mut e = new_entity(&mut scenario, 1);
    let policy = e.policy_mut();
    policy.set_open(true);
    policy.set_manifest(option::some(manifest_a()));
    policy.set_rule(
        rule_key<Perm>(option::none()),
        vector[manifest::member_requirement(manifest_b())],
    );
    let req = resolve(&e, option::none());
    assert!(next_member(&req) == manifest_b());
    req.destroy();
    entity::share(e);
    scenario.end();
}

#[test]
fun action_rule_beats_permission_rule() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let mut e = new_entity(&mut scenario, 1);
    let policy = e.policy_mut();
    policy.set_rule(rule_key<Perm>(option::none()), vector[]);
    policy.set_rule(rule_key<Perm>(act()), vector[manifest::member_requirement(manifest_b())]);

    let req = resolve(&e, act());
    assert!(next_member(&req) == manifest_b());
    req.destroy();

    // Another action falls back to the permission's rule (anyone).
    let req = resolve(&e, option::some(string::utf8(b"other")));
    assert!(req.requires().is_empty());
    req.destroy();
    entity::share(e);
    scenario.end();
}

#[test]
fun rule_for_other_permission_is_ignored() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let mut e = new_entity(&mut scenario, 1);
    let policy = e.policy_mut();
    policy.set_manifest(option::some(manifest_a()));
    policy.set_rule(rule_key<OtherPerm>(option::none()), vector[]);
    let req = resolve(&e, option::none());
    assert!(next_member(&req) == manifest_a());
    req.destroy();
    entity::share(e);
    scenario.end();
}

#[test]
fun rule_resolves_in_declared_order() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let mut e = new_entity(&mut scenario, 1);
    e
        .policy_mut()
        .set_rule(
            rule_key<Perm>(option::none()),
            vector[
                manifest::member_requirement(manifest_a()),
                manifest::member_requirement(manifest_b()),
            ],
        );
    let req = resolve(&e, option::none());
    assert!(req.requires().length() == 2);
    assert!(next_member(&req) == manifest_a());
    req.destroy();
    entity::share(e);
    scenario.end();
}

#[test, expected_failure(abort_code = access::EWrongEntity)]
fun resolve_against_other_entity_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let target = new_entity(&mut scenario, 1);
    let mut other = new_entity(&mut scenario, 2);
    other.policy_mut().set_open(true);
    let mut req = request_for(&target, option::none(), access::requirement<Perm>());
    access::resolve(&other, &mut req);
    abort
}

#[test]
fun member_completes_through_manifest() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let character_id = shared_entity(&mut scenario, 2, PLAYER);
    ts::next_tx(&mut scenario, OWNER);
    let manifest_cap = manifest::new(string::utf8(b"members"), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();

    let mut e = new_entity(&mut scenario, 1);
    e.policy_mut().set_manifest(option::some(manifest_id));
    let creation_id = e.id();
    entity::share(e);

    ts::next_tx(&mut scenario, OWNER);
    let mut m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    m.add_characters(&manifest_cap, vector[character_id]);
    ts::return_shared(m);

    ts::next_tx(&mut scenario, PLAYER);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = request_for(&e, act(), access::requirement<Perm>());
    access::resolve(&e, &mut req);
    m.verify_character(&mut req, &character, &cap);
    assert!(req.requires().is_empty());
    req.destroy();

    transfer::public_transfer(manifest_cap, OWNER);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(character);
    ts::return_shared(m);
    ts::return_shared(e);
    scenario.end();
}

// === Deleted manifest ===

#[test]
fun deleted_manifest_leaves_owner_only() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation_id = shared_entity(&mut scenario, 1, OWNER);

    ts::next_tx(&mut scenario, OWNER);
    let manifest_cap = manifest::new(string::utf8(b"members"), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();
    transfer::public_transfer(manifest_cap, OWNER);

    ts::next_tx(&mut scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let policy = e.policy_mut();
    policy.set_open(true);
    policy.set_rule(
        rule_key<Perm>(option::none()),
        vector[manifest::member_requirement(manifest_id)],
    );
    ts::return_shared(e);
    let acl = take_acl(&scenario);
    let listed = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let mut req = manifest::request_admin_delete();
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    listed.delete(req, vector[]);
    ts::return_shared(acl);

    // A rule naming the deleted manifest still beats open, and nobody can meet it.
    ts::next_tx(&mut scenario, PLAYER);
    assert!(!ts::has_most_recent_shared<Manifest>());
    let e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let req = resolve(&e, option::none());
    assert!(next_member(&req) == manifest_id);
    req.destroy();
    ts::return_shared(e);

    // The owner still gets through.
    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = request_for(&e, option::none(), access::requirement<Perm>());
    access::verify_owner(&e, &mut req, &cap);
    assert!(req.requires().is_empty());
    req.destroy();
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}
