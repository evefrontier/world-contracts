/// Shared power permissions: open, main manifest and strangers (ADR 0007).
#[test_only]
module power::power_access_tests;

use core::{
    access,
    access_cap::AccessCap,
    admin_service,
    entity::Entity,
    manifest::{Self, Manifest, ManifestCap},
    test_helpers::{claim, setup, take_acl, take_registry}
};
use power::{grid_scenario::{Self, admin, owner, stranger, setup_entity}, power_grid};
use std::string;
use sui::{clock::{Self, Clock}, test_scenario as ts};

fun grid(scenario: &mut ts::Scenario, clock: &Clock): ID {
    setup(scenario);
    setup_entity(scenario, vector[], vector[], clock)
}

/// OWNER edits the policy with `$edit`, signing with the owner cap.
macro fun owner_edits(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $edit: |&mut Entity, &mut TxContext| -> core::request::Request,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, owner());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut req = $edit(&mut entity, scenario.ctx());
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

/// STRANGER switches the grid on, meeting `SwitchGrid` through `resolve`.
fun stranger_powers_on(scenario: &mut ts::Scenario, entity_id: ID, clock: &Clock) {
    ts::next_tx(scenario, stranger());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let mut req = entity.interact(
        string::utf8(grid_scenario::operate_action_name()),
        scenario.ctx(),
    );
    power_grid::set_power_grid(&mut entity, &mut req, true, clock);
    access::resolve(&entity, &mut req);
    entity.complete_request(req);
    ts::return_shared(entity);
}

fun is_on(scenario: &mut ts::Scenario, entity_id: ID, clock: &Clock): bool {
    ts::next_tx(scenario, admin());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let on = power_grid::projected_on(&entity, clock);
    ts::return_shared(entity);
    on
}

#[test]
fun anyone_switches_an_open_grid() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    owner_edits!(&mut scenario, entity_id, |e, ctx| access::set_open(e, true, ctx));
    stranger_powers_on(&mut scenario, entity_id, &clock);
    assert!(is_on(&mut scenario, entity_id, &clock));
    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = access::EOwnerOnly)]
fun stranger_cannot_switch_a_closed_grid() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    stranger_powers_on(&mut scenario, entity_id, &clock);
    abort
}

#[test]
fun manifest_member_switches_the_grid() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);

    // STRANGER's Character, listed on OWNER's manifest.
    ts::next_tx(&mut scenario, admin());
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let mut character = claim(&mut registry, &acl, 2, scenario.ctx());
    let mut req = character.mint_access(stranger(), false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    character.complete_request(req);
    let character_id = character.id();
    character.share();
    ts::return_shared(acl);
    ts::return_shared(registry);

    ts::next_tx(&mut scenario, owner());
    let manifest_cap = manifest::new(string::utf8(b"members"), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();
    transfer::public_transfer(manifest_cap, owner());
    ts::next_tx(&mut scenario, owner());
    let mut m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let manifest_cap = ts::take_from_sender<ManifestCap>(&scenario);
    m.add_characters(&manifest_cap, vector[character_id]);
    owner_edits!(
        &mut scenario,
        entity_id,
        |e, ctx| access::attach_manifest(e, &m, &manifest_cap, ctx),
    );
    ts::return_to_address(owner(), manifest_cap);
    ts::return_shared(m);

    ts::next_tx(&mut scenario, stranger());
    let mut entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let m = ts::take_shared_by_id<Manifest>(&scenario, manifest_id);
    let character_cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = entity.interact(
        string::utf8(grid_scenario::operate_action_name()),
        scenario.ctx(),
    );
    power_grid::set_power_grid(&mut entity, &mut req, true, &clock);
    access::resolve(&entity, &mut req);
    m.verify_character(&mut req, &character, &character_cap);
    entity.complete_request(req);
    ts::return_to_sender(&scenario, character_cap);
    ts::return_shared(m);
    ts::return_shared(character);
    ts::return_shared(entity);

    assert!(is_on(&mut scenario, entity_id, &clock));
    clock.destroy_for_testing();
    scenario.end();
}
