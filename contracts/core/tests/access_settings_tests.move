#[test_only]
module core::access_settings_tests;

use core::{
    access,
    access_cap::{Self, AccessCap},
    action,
    admin_service,
    entity::{Self, Entity},
    manifest::{Self, Manifest, ManifestCap},
    policy,
    test_helpers::{setup, take_registry, take_acl, claim}
};
use std::string::{Self, String};
use sui::test_scenario::{Self as ts, Scenario};

const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const PLAYER: address = @0xC;

public struct Perm() has drop;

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

/// Creation owned by OWNER, Character owned by PLAYER, and a manifest whose cap
/// OWNER holds, listing the character when `listed`.
fun world(scenario: &mut Scenario, listed: bool): (ID, ID, ID) {
    setup(scenario);
    let creation_id = shared_entity(scenario, 1, OWNER);
    let character_id = shared_entity(scenario, 2, PLAYER);
    ts::next_tx(scenario, OWNER);
    let manifest_cap = manifest::new(string::utf8(b"members"), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();
    transfer::public_transfer(manifest_cap, OWNER);
    if (listed) {
        ts::next_tx(scenario, OWNER);
        let mut m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
        let manifest_cap = ts::take_from_sender<ManifestCap>(scenario);
        m.add_characters(&manifest_cap, vector[character_id]);
        ts::return_to_sender(scenario, manifest_cap);
        ts::return_shared(m);
    };
    (creation_id, character_id, manifest_id)
}

fun none(): Option<String> { option::none() }

/// The sender's current AccessCap for `e`.
fun cap_of(scenario: &Scenario, e: &Entity): AccessCap {
    ts::take_from_sender_by_id<AccessCap>(scenario, e.access_cap_id().destroy_some())
}

#[test]
fun owner_sets_open() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = cap_of(&scenario, &e);
    let mut req = access::set_open(&mut e, true, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    assert!(e.policy().open());
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = access_cap::ENotOwner)]
fun non_owner_cannot_set_open() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, PLAYER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = access::set_open(&mut e, true, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    abort
}

#[test]
fun author_attaches_then_detach_keeps_rules() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, manifest_id) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let manifest_cap = ts::take_from_sender<ManifestCap>(&scenario);
    let cap = cap_of(&scenario, &e);

    let mut req = access::attach_manifest(&mut e, &m, &manifest_cap, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    assert!(e.policy().manifest() == option::some(manifest_id));

    let mut req = access::set_list_rule<Perm>(&mut e, none(), &m, &manifest_cap, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);

    let mut req = access::detach_manifest(&mut e, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    assert!(e.policy().manifest().is_none());
    let key = policy::rule_key(access::permission_name<Perm>(), none());
    assert!(e.policy().rules().contains(&key));

    ts::return_to_sender(&scenario, cap);
    ts::return_to_sender(&scenario, manifest_cap);
    ts::return_shared(m);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = access::ENotAuthor)]
fun other_manifest_cap_cannot_attach() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, manifest_id) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let other_cap = manifest::new(string::utf8(b"other"), scenario.ctx());
    let _req = access::attach_manifest(&mut e, &m, &other_cap, scenario.ctx());
    abort
}

// === Sponsored attach / detach (temporary) ===

fun add_sponsor(scenario: &mut Scenario, sponsor: address) {
    ts::next_tx(scenario, ADMIN);
    let mut acl = take_acl(scenario);
    acl.add_sponsors(vector[sponsor], scenario.ctx());
    ts::return_shared(acl);
}

#[test]
fun sponsor_attaches_then_detaches() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, manifest_id) = world(&mut scenario, false);
    add_sponsor(&mut scenario, OWNER);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let manifest_cap = ts::take_from_sender<ManifestCap>(&scenario);
    let cap = cap_of(&scenario, &e);
    let acl = take_acl(&scenario);

    let mut req = access::attach_manifest_sponsored(&mut e, &m, &manifest_cap, scenario.ctx());
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    assert!(e.policy().manifest() == option::some(manifest_id));

    let mut req = access::detach_manifest_sponsored(&mut e, scenario.ctx());
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    assert!(e.policy().manifest().is_none());

    ts::return_shared(acl);
    ts::return_to_sender(&scenario, cap);
    ts::return_to_sender(&scenario, manifest_cap);
    ts::return_shared(m);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedSponsor)]
fun sponsored_attach_needs_sponsor() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, manifest_id) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let manifest_cap = ts::take_from_sender<ManifestCap>(&scenario);
    let acl = take_acl(&scenario);
    let mut req = access::attach_manifest_sponsored(&mut e, &m, &manifest_cap, scenario.ctx());
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = access::ENotAuthor)]
fun sponsored_attach_needs_author_cap() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, manifest_id) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let other_cap = manifest::new(string::utf8(b"other"), scenario.ctx());
    let _req = access::attach_manifest_sponsored(&mut e, &m, &other_cap, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = access_cap::ENotOwner)]
fun non_owner_cannot_detach_sponsored() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);
    add_sponsor(&mut scenario, PLAYER);

    ts::next_tx(&mut scenario, PLAYER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let acl = take_acl(&scenario);
    let mut req = access::detach_manifest_sponsored(&mut e, scenario.ctx());
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    abort
}

#[test]
fun listed_character_attaches() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation_id = shared_entity(&mut scenario, 1, OWNER);
    let character_id = shared_entity(&mut scenario, 2, PLAYER);
    ts::next_tx(&mut scenario, PLAYER);
    let manifest_cap = manifest::new(string::utf8(b"officers"), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();
    ts::next_tx(&mut scenario, PLAYER);
    let mut m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    m.add_characters(&manifest_cap, vector[character_id]);
    ts::return_shared(m);
    transfer::public_transfer(manifest_cap, PLAYER);

    // PLAYER hands their character cap to OWNER so OWNER can prove the listing.
    ts::next_tx(&mut scenario, PLAYER);
    let character_cap = ts::take_from_sender<AccessCap>(&scenario);
    access_cap::transfer_access(character_cap, OWNER);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let character_cap = cap_of(&scenario, &character);
    let cap = cap_of(&scenario, &e);
    let mut req = access::attach_listed_manifest(
        &mut e,
        &m,
        &character,
        &character_cap,
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    assert!(e.policy().manifest() == option::some(manifest_id));

    ts::return_to_sender(&scenario, cap);
    ts::return_to_sender(&scenario, character_cap);
    ts::return_shared(m);
    ts::return_shared(character);
    ts::return_shared(e);
    scenario.end();
}

/// OWNER (player B) authors a manifest listing PLAYER's (player A) character.
/// A attaches it to their own Creation, whose cap is parked on their Character.
#[test]
fun listed_member_attaches_someone_elses_manifest() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let character_id = shared_entity(&mut scenario, 2, PLAYER);
    let creation_id = shared_entity(&mut scenario, 1, character_id.to_address());

    // B creates the manifest, adds A, and keeps the cap.
    ts::next_tx(&mut scenario, OWNER);
    let manifest_cap = manifest::new(string::utf8(b"members"), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();
    transfer::public_transfer(manifest_cap, OWNER);
    ts::next_tx(&mut scenario, OWNER);
    let mut m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let manifest_cap = ts::take_from_sender<ManifestCap>(&scenario);
    m.add_characters(&manifest_cap, vector[character_id]);
    ts::return_to_sender(&scenario, manifest_cap);
    ts::return_shared(m);

    // A attaches it with their own character cap; no manifest cap involved.
    ts::next_tx(&mut scenario, PLAYER);
    let mut character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let character_cap = ts::take_from_sender<AccessCap>(&scenario);
    let ticket = ts::receiving_ticket_by_id<AccessCap>(e.access_cap_id().destroy_some());
    let (creation_cap, receipt) = character.borrow_access(&character_cap, ticket);
    let mut req = access::attach_listed_manifest(
        &mut e,
        &m,
        &character,
        &character_cap,
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &creation_cap);
    e.complete_request(req);
    character.return_access(creation_cap, receipt);
    assert!(e.policy().manifest() == option::some(manifest_id));

    ts::return_to_sender(&scenario, character_cap);
    ts::return_shared(m);
    ts::return_shared(e);
    ts::return_shared(character);
    scenario.end();
}

#[test, expected_failure(abort_code = access::ENotListed)]
fun unlisted_character_cannot_attach() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, character_id, manifest_id) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, PLAYER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let character_cap = ts::take_from_sender<AccessCap>(&scenario);
    let _req = access::attach_listed_manifest(
        &mut e,
        &m,
        &character,
        &character_cap,
        scenario.ctx(),
    );
    abort
}

#[test, expected_failure(abort_code = access::EReservedRequirement)]
fun rule_cannot_hold_access_requirement() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let rule = vector[access::requirement<Perm>()];
    let _req = access::set_rule<Perm>(&mut e, none(), rule, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = access::EReservedRequirement)]
fun rule_cannot_hold_member_requirement() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, manifest_id) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let rule = vector[manifest::member_requirement(manifest_id)];
    let _req = access::set_rule<Perm>(&mut e, none(), rule, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = policy::ETooManyRules)]
fun rules_are_capped() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = cap_of(&scenario, &e);
    policy::max_rules().do!(|i| {
        let mut req = access::set_rule<Perm>(
            &mut e,
            option::some(i.to_string()),
            vector[],
            scenario.ctx(),
        );
        e.verify_owner(&mut req, &cap);
        e.complete_request(req);
    });
    // Replacing an existing rule still fits.
    let mut req = access::set_rule<Perm>(
        &mut e,
        option::some(0u64.to_string()),
        vector[],
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    let _req = access::set_rule<Perm>(&mut e, none(), vector[], scenario.ctx());
    abort
}

#[test]
fun owner_sets_and_clears_builder_rule() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let cap = cap_of(&scenario, &e);
    let act = option::some(string::utf8(b"act"));
    let rule = vector[admin_service::sponsor_requirement()];
    let mut req = access::set_rule<Perm>(&mut e, act, rule, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    let key = policy::rule_key(access::permission_name<Perm>(), act);
    assert!(e.policy().rules().contains(&key));

    let mut req = access::clear_rule<Perm>(&mut e, act, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    assert!(!e.policy().rules().contains(&key));

    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = access::ENoRule)]
fun clear_missing_rule_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let _req = access::clear_rule<Perm>(&mut e, none(), scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = entity::EReservedRequirement)]
fun owner_action_cannot_hold_access_requirement() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, _) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let act = action::new(vector[access::requirement<Perm>()]);
    let _req = e.enable_action(string::utf8(b"act"), act, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = entity::EReservedRequirement)]
fun owner_action_cannot_hold_member_requirement() {
    let mut scenario = ts::begin(ADMIN);
    let (creation_id, _, manifest_id) = world(&mut scenario, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, creation_id);
    let act = action::new(vector[manifest::member_requirement(manifest_id)]);
    let _req = e.enable_action(string::utf8(b"act"), act, scenario.ctx());
    abort
}
