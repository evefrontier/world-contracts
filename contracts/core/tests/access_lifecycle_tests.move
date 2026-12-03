#[test_only]
module core::access_lifecycle_tests;

use core::{
    access,
    access_cap::AccessCap,
    admin_service::{Self, AdminACL},
    entity::{Self, Entity},
    policy::{Self, Status},
    request::Request,
    test_helpers::{setup, take_registry, take_acl, claim}
};
use sui::test_scenario::{Self as ts, Scenario};

const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const PLAYER: address = @0xC;

const RELEASE: u8 = 0;
const RECALL: u8 = 1;
const ABANDON: u8 = 2;

/// Shared entity with its cap minted to `owner`; OWNER is a sponsor.
fun shared_entity(scenario: &mut Scenario, id: u64, owner: address): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let mut acl = take_acl(scenario);
    if (!acl.is_sponsor(OWNER)) acl.add_sponsors(vector[OWNER], scenario.ctx());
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

/// Run `op` with sponsor + owner cap. Abandon checks the cap itself.
fun finish(e: &mut Entity, acl: &AdminACL, cap: &AccessCap, op: u8, ctx: &mut TxContext) {
    let mut req = if (op == RELEASE) access::release(e, ctx)
    else if (op == RECALL) access::recall(e, ctx)
    else access::abandon(e, cap, ctx);
    admin_service::verify_sponsor(&mut req, acl, ctx);
    if (op != ABANDON) e.verify_owner(&mut req, cap);
    e.complete_request(req);
}

/// `sender` runs `op` on `creation_id` with its current owner cap.
fun run(scenario: &mut Scenario, sender: address, creation_id: ID, op: u8) {
    ts::next_tx(scenario, sender);
    let mut e = ts::take_shared_by_id<Entity>(scenario, creation_id);
    let acl = take_acl(scenario);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, e.access_cap_id().destroy_some());
    finish(&mut e, &acl, &cap, op, scenario.ctx());
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(e);
}

/// Game server claim: mint the cap to `claimant`, then settle.
fun claim_for(scenario: &mut Scenario, creation_id: ID, claimant: address) {
    ts::next_tx(scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(scenario, creation_id);
    let acl = take_acl(scenario);
    let mut req = e.mint_access(claimant, true, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    settle(&mut e, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(e);
}

fun settle(e: &mut Entity, acl: &AdminACL, ctx: &mut TxContext) {
    let mut req = access::settle_claim(e, ctx);
    admin_service::verify_admin(&mut req, acl, ctx);
    e.complete_request(req);
}

fun status_of(scenario: &mut Scenario, creation_id: ID): Status {
    ts::next_tx(scenario, ADMIN);
    let e = ts::take_shared_by_id<Entity>(scenario, creation_id);
    let status = e.policy().status();
    ts::return_shared(e);
    status
}

#[test]
fun release_then_recall() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    run(&mut scenario, OWNER, id, RELEASE);
    assert!(status_of(&mut scenario, id) == policy::released());
    run(&mut scenario, OWNER, id, RECALL);
    assert!(status_of(&mut scenario, id) == policy::owned());
    scenario.end();
}

#[test, expected_failure(abort_code = access::ENotOwned)]
fun release_twice_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    run(&mut scenario, OWNER, id, RELEASE);
    run(&mut scenario, OWNER, id, RELEASE);
    abort
}

#[test, expected_failure(abort_code = access::ENotReleased)]
fun abandon_is_final() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    ts::next_tx(&mut scenario, OWNER);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    run_with(&mut scenario, id, &cap, RELEASE);
    run_with(&mut scenario, id, &cap, ABANDON);
    assert!(status_of(&mut scenario, id) == policy::abandoned());
    run_with(&mut scenario, id, &cap, RECALL);
    abort
}

#[test, expected_failure(abort_code = access::EAlreadyAbandoned)]
fun abandon_twice_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    ts::next_tx(&mut scenario, OWNER);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    run_with(&mut scenario, id, &cap, ABANDON);
    run_with(&mut scenario, id, &cap, ABANDON);
    abort
}

#[test]
fun abandon_drops_the_owner() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    run(&mut scenario, OWNER, id, ABANDON);
    ts::next_tx(&mut scenario, ADMIN);
    let e = ts::take_shared_by_id<Entity>(&scenario, id);
    assert!(e.access_cap_id().is_none());
    assert!(e.policy().is_abandoned());
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = entity::EStaleAccessCap)]
fun abandoned_cap_cannot_edit_policy() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    run(&mut scenario, OWNER, id, ABANDON);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = access::set_open(&mut e, true, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedSponsor)]
fun release_needs_sponsor() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, PLAYER);
    run(&mut scenario, PLAYER, id, RELEASE);
    abort
}

#[test]
fun claim_moves_ownership() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    run(&mut scenario, OWNER, id, ABANDON);
    claim_for(&mut scenario, id, PLAYER);
    assert!(status_of(&mut scenario, id) == policy::owned());

    // The new owner can release; the old cap is stale.
    ts::next_tx(&mut scenario, ADMIN);
    let mut acl = take_acl(&scenario);
    acl.add_sponsors(vector[PLAYER], scenario.ctx());
    ts::return_shared(acl);
    run(&mut scenario, PLAYER, id, RELEASE);
    scenario.end();
}

#[test, expected_failure(abort_code = entity::EStaleAccessCap)]
fun old_owner_cap_stops_working_after_claim() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    ts::next_tx(&mut scenario, OWNER);
    let old_cap = ts::take_from_sender<AccessCap>(&scenario);
    run_with(&mut scenario, id, &old_cap, RELEASE);
    claim_for(&mut scenario, id, PLAYER);
    run_with(&mut scenario, id, &old_cap, ABANDON);
    abort
}

fun run_with(scenario: &mut Scenario, creation_id: ID, cap: &AccessCap, op: u8) {
    ts::next_tx(scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(scenario, creation_id);
    let acl = take_acl(scenario);
    finish(&mut e, &acl, cap, op, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(e);
}

#[test, expected_failure(abort_code = access::ENoClaimant)]
fun abandoned_entity_needs_a_cap_to_settle() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    run(&mut scenario, OWNER, id, ABANDON);
    ts::next_tx(&mut scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, id);
    let acl = take_acl(&scenario);
    settle(&mut e, &acl, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = access::ENotClaimable)]
fun owned_entity_cannot_be_claimed() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let id = shared_entity(&mut scenario, 1, OWNER);
    claim_for(&mut scenario, id, PLAYER);
    abort
}

// === Parked caps ===

/// Creation cap parked on a Character owned by OWNER; returns (creation, character).
fun parked(scenario: &mut Scenario): (ID, ID) {
    let character_id = shared_entity(scenario, 2, OWNER);
    let creation_id = shared_entity(scenario, 1, character_id.to_address());
    (creation_id, character_id)
}

fun destroy_parked(scenario: &mut Scenario, character_id: ID) {
    ts::next_tx(scenario, OWNER);
    let mut character = ts::take_shared_by_id<Entity>(scenario, character_id);
    let character_cap = ts::take_from_sender<AccessCap>(scenario);
    let parked_id = ts::most_recent_id_for_address<
        AccessCap,
    >(character_id.to_address()).destroy_some();
    let ticket = ts::receiving_ticket_by_id<AccessCap>(parked_id);
    character.destroy_parked_access(&character_cap, ticket);
    ts::return_to_sender(scenario, character_cap);
    ts::return_shared(character);
}

#[test]
fun stale_parked_cap_is_destroyed() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (creation_id, character_id) = parked(&mut scenario);

    // The game server re-mints the creation's cap elsewhere (e.g. a claim).
    ts::next_tx(&mut scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let acl = take_acl(&scenario);
    let mut req = e.mint_access(PLAYER, true, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(e);

    destroy_parked(&mut scenario, character_id);
    ts::next_tx(&mut scenario, OWNER);
    assert!(!ts::has_most_recent_for_address<AccessCap>(character_id.to_address()));
    scenario.end();
}

#[test]
fun current_parked_cap_can_be_destroyed() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (creation_id, character_id) = parked(&mut scenario);
    destroy_parked(&mut scenario, character_id);

    ts::next_tx(&mut scenario, OWNER);
    assert!(!ts::has_most_recent_for_address<AccessCap>(character_id.to_address()));
    // The Creation still names the deleted cap, so no one holds a working owner cap.
    let creation = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    assert!(creation.access_cap_id().is_some());
    ts::return_shared(creation);
    scenario.end();
}

// === Detach ===

#[test]
fun migrate_copies_policy_to_section() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let from_id = shared_entity(&mut scenario, 1, OWNER);
    let to_id = shared_entity(&mut scenario, 2, OWNER);
    run(&mut scenario, OWNER, from_id, RELEASE);

    ts::next_tx(&mut scenario, ADMIN);
    let mut from = ts::take_shared_by_id<Entity>(&scenario, from_id);
    let mut to = ts::take_shared_by_id<Entity>(&scenario, to_id);
    let acl = take_acl(&scenario);
    from.policy_mut().set_manifest(option::some(object::id_from_address(@0x1A)));
    let mut req = access::migrate(&from, &mut to, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    to.complete_request(req);
    assert!(to.policy().is_released());
    assert!(to.policy().manifest() == from.policy().manifest());
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
    scenario.end();
}
