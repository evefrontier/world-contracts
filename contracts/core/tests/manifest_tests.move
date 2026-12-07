#[test_only]
module core::manifest_tests;

use core::{
    access_cap::AccessCap,
    admin_service,
    entity::{Self, Entity},
    manifest::{Self, Manifest, ManifestCap},
    request,
    test_helpers::{setup, take_registry, take_acl, claim}
};
use std::string;
use sui::test_scenario as ts;

const ADMIN: address = @0xA;
const AUTHOR: address = @0xB;
const PLAYER: address = @0xC;

/// Create a Character entity owned by `owner`; returns its id.
fun create_character(scenario: &mut ts::Scenario, id: u64, owner: address): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut e = claim(&mut registry, &acl, id, scenario.ctx());
    let mut req = e.mint_access(owner, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    let entity_id = e.id();
    entity::share(e);
    ts::return_shared(acl);
    ts::return_shared(registry);
    entity_id
}

/// AUTHOR creates a manifest named "members"; returns its id.
fun create_manifest(scenario: &mut ts::Scenario): ID {
    ts::next_tx(scenario, AUTHOR);
    let cap = manifest::new(string::utf8(b"members"), scenario.ctx());
    let manifest_id = cap.manifest_id();
    transfer::public_transfer(cap, AUTHOR);
    manifest_id
}

fun add(scenario: &mut ts::Scenario, manifest_id: ID, characters: vector<ID>) {
    ts::next_tx(scenario, AUTHOR);
    let mut manifest = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(scenario);
    manifest.add_characters(&cap, characters);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(manifest);
}

fun setup_listed(scenario: &mut ts::Scenario): (ID, ID) {
    setup(scenario);
    let character_id = create_character(scenario, 1, PLAYER);
    let manifest_id = create_manifest(scenario);
    add(scenario, manifest_id, vector[character_id]);
    (character_id, manifest_id)
}

/// PLAYER proves membership of `manifest_id` for a request naming `named_id`.
fun prove(scenario: &mut ts::Scenario, character_id: ID, manifest_id: ID, named_id: ID) {
    ts::next_tx(scenario, PLAYER);
    let manifest = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let character = ts::take_shared_by_id<Entity>(scenario, character_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut req = request::new_for_testing(
        option::none(),
        vector[manifest::member_requirement(named_id)],
    );
    manifest.verify_character(&mut req, &character, &cap);
    assert!(req.authorized_id() == option::some(character_id));
    assert!(req.requires().is_empty());
    req.destroy();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(character);
    ts::return_shared(manifest);
}

// === Author edits ===

#[test]
fun new_shares_empty_manifest() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let manifest_id = create_manifest(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    assert!(manifest.name() == string::utf8(b"members"));
    assert!(manifest.size() == 0);
    assert!(manifest.roster_version() == 0);
    assert!(manifest.cap_id() == object::id(&cap));
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(manifest);
    scenario.end();
}

#[test]
fun author_adds_removes_and_renames() {
    let mut scenario = ts::begin(ADMIN);
    let (character_id, manifest_id) = setup_listed(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let mut manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    assert!(manifest.contains(character_id));
    manifest.rename(&cap, string::utf8(b"haulers"));
    manifest.remove_characters(&cap, vector[character_id]);
    assert!(manifest.name() == string::utf8(b"haulers"));
    assert!(!manifest.contains(character_id));
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(manifest);
    scenario.end();
}

#[test]
fun removal_bumps_roster_version_once() {
    let mut scenario = ts::begin(ADMIN);
    let (first, manifest_id) = setup_listed(&mut scenario);
    let second = create_character(&mut scenario, 2, AUTHOR);
    let third = create_character(&mut scenario, 3, AUTHOR);
    add(&mut scenario, manifest_id, vector[second, third]);

    ts::next_tx(&mut scenario, AUTHOR);
    let mut manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    assert!(manifest.roster_version() == 0);
    manifest.remove_characters(&cap, vector[first, second]);
    assert!(manifest.roster_version() == 1);
    manifest.remove_characters(&cap, vector[third]);
    assert!(manifest.roster_version() == 2);
    manifest.add_characters(&cap, vector[first]);
    assert!(manifest.roster_version() == 2);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(manifest);
    scenario.end();
}

#[test, expected_failure(abort_code = manifest::EWrongCap)]
fun other_cap_cannot_edit() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let first_id = create_manifest(&mut scenario);
    ts::next_tx(&mut scenario, PLAYER);
    let other = manifest::new(string::utf8(b"other"), scenario.ctx());

    ts::next_tx(&mut scenario, PLAYER);
    let mut first = ts::take_shared_by_id<Manifest>(&scenario, first_id);
    first.add_characters(&other, vector[object::id_from_address(@0x1)]);
    abort
}

#[test, expected_failure(abort_code = manifest::EAlreadyListed)]
fun duplicate_add_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (character_id, manifest_id) = setup_listed(&mut scenario);
    add(&mut scenario, manifest_id, vector[character_id]);
    abort
}

#[test, expected_failure(abort_code = manifest::ENotListed)]
fun remove_missing_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let manifest_id = create_manifest(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let mut manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    manifest.remove_characters(&cap, vector[object::id_from_address(@0x1)]);
    abort
}

#[test, expected_failure(abort_code = manifest::ETooManyCharacters)]
fun over_max_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let manifest_id = create_manifest(&mut scenario);
    let ids = vector::tabulate!(manifest::max_characters() + 1, |i| {
        sui::address::from_u256((i + 1) as u256).to_id()
    });
    add(&mut scenario, manifest_id, ids);
    abort
}

// === Membership proof ===

#[test]
fun listed_character_proves_membership() {
    let mut scenario = ts::begin(ADMIN);
    let (character_id, manifest_id) = setup_listed(&mut scenario);
    prove(&mut scenario, character_id, manifest_id, manifest_id);
    scenario.end();
}

#[test, expected_failure(abort_code = manifest::ENotListed)]
fun unlisted_character_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let character_id = create_character(&mut scenario, 1, PLAYER);
    let manifest_id = create_manifest(&mut scenario);
    prove(&mut scenario, character_id, manifest_id, manifest_id);
    abort
}

#[test, expected_failure(abort_code = manifest::EWrongManifest)]
fun requirement_for_other_manifest_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (character_id, manifest_id) = setup_listed(&mut scenario);
    let other_id = create_manifest(&mut scenario);
    prove(&mut scenario, character_id, manifest_id, other_id);
    abort
}

#[test, expected_failure(abort_code = entity::EStaleAccessCap)]
fun stale_character_cap_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (character_id, manifest_id) = setup_listed(&mut scenario);

    // Re-mint the character's cap to PLAYER; the first cap goes stale.
    ts::next_tx(&mut scenario, ADMIN);
    let acl = take_acl(&scenario);
    let mut character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let mut req = character.mint_access(@0xD, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    character.complete_request(req);
    ts::return_shared(character);
    ts::return_shared(acl);

    prove(&mut scenario, character_id, manifest_id, manifest_id);
    abort
}

// === Delete ===

#[test]
fun author_deletes_manifest() {
    let mut scenario = ts::begin(ADMIN);
    let (character_id, manifest_id) = setup_listed(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    let mut req = manifest.request_author_delete();
    manifest::verify_author(&mut req, &cap);
    manifest.delete(req, vector[character_id]);
    manifest::destroy_cap(cap);

    ts::next_tx(&mut scenario, AUTHOR);
    assert!(!ts::has_most_recent_shared<Manifest>());
    assert!(!ts::has_most_recent_for_sender<ManifestCap>(&scenario));
    scenario.end();
}

#[test, expected_failure(abort_code = manifest::EWrongCap)]
fun other_cap_cannot_delete() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let first_id = create_manifest(&mut scenario);
    ts::next_tx(&mut scenario, PLAYER);
    let other = manifest::new(string::utf8(b"other"), scenario.ctx());

    ts::next_tx(&mut scenario, PLAYER);
    let first = ts::take_shared_by_id<Manifest>(&scenario, first_id);
    let mut req = first.request_author_delete();
    manifest::verify_author(&mut req, &other);
    abort
}

#[test]
fun admin_deletes_manifest() {
    let mut scenario = ts::begin(ADMIN);
    let (character_id, manifest_id) = setup_listed(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let acl = take_acl(&scenario);
    let manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let mut req = manifest::request_admin_delete();
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    manifest.delete(req, vector[character_id]);
    ts::return_shared(acl);

    ts::next_tx(&mut scenario, AUTHOR);
    assert!(!ts::has_most_recent_shared<Manifest>());
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    assert!(cap.manifest_id() == manifest_id);
    manifest::destroy_cap(cap);
    scenario.end();
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedAdmin)]
fun non_admin_cannot_delete() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let manifest_id = create_manifest(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let acl = take_acl(&scenario);
    let _manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let mut req = manifest::request_admin_delete();
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = request::ERequestNotComplete)]
fun delete_needs_completed_request() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let manifest_id = create_manifest(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let req = manifest.request_author_delete();
    manifest.delete(req, vector[]);
    abort
}

#[test, expected_failure(abort_code = manifest::EWrongManifest)]
fun author_request_for_other_manifest_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let first_id = create_manifest(&mut scenario);
    let second_id = create_manifest(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let first = ts::take_shared_by_id<Manifest>(&scenario, first_id);
    let second = ts::take_shared_by_id<Manifest>(&scenario, second_id);
    let cap = ts::take_from_sender_by_id<ManifestCap>(&scenario, first.cap_id());
    let mut req = first.request_author_delete();
    manifest::verify_author(&mut req, &cap);
    second.delete(req, vector[]);
    abort
}

#[test, expected_failure(abort_code = request::EWrongIssuer)]
fun delete_rejects_request_from_another_issuer() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let manifest_id = create_manifest(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    manifest.delete(request::new_for_testing(option::none(), vector[]), vector[]);
    abort
}

#[test, expected_failure(abort_code = manifest::ECharactersLeft)]
fun delete_must_name_every_character() {
    let mut scenario = ts::begin(ADMIN);
    let (_, manifest_id) = setup_listed(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    let mut req = manifest.request_author_delete();
    manifest::verify_author(&mut req, &cap);
    manifest.delete(req, vector[]);
    abort
}

#[test, expected_failure(abort_code = manifest::ENotListed)]
fun delete_naming_unlisted_character_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (_, manifest_id) = setup_listed(&mut scenario);

    ts::next_tx(&mut scenario, AUTHOR);
    let manifest = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let cap = ts::take_from_sender<ManifestCap>(&scenario);
    let mut req = manifest.request_author_delete();
    manifest::verify_author(&mut req, &cap);
    manifest.delete(req, vector[object::id_from_address(@0xDEAD)]);
    abort
}
