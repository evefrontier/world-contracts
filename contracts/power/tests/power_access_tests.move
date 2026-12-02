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
use power::{
    grid_fuel::{Self, Refuel},
    grid_scenario::{Self, admin, owner, stranger, setup_entity},
    power_grid
};
use std::string;
use sui::{clock::{Self, Clock}, test_scenario as ts};
use variant::variant::Variant;

/// Fuel units (kg) a member loads per refuel.
const REFUEL_KG: u64 = 1_000;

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

/// A shared Character for entity `game_id`, its cap minted to `player`.
fun character_of(scenario: &mut ts::Scenario, player: address, game_id: u64): ID {
    ts::next_tx(scenario, admin());
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut character = claim(&mut registry, &acl, game_id, scenario.ctx());
    let mut req = character.mint_access(player, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    character.complete_request(req);
    let character_id = character.id();
    character.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    character_id
}

/// OWNER authors manifest `name` listing `characters` and keeps its cap.
fun manifest_of(scenario: &mut ts::Scenario, name: vector<u8>, characters: vector<ID>): ID {
    ts::next_tx(scenario, owner());
    let manifest_cap = manifest::new(string::utf8(name), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();
    transfer::public_transfer(manifest_cap, owner());
    ts::next_tx(scenario, owner());
    let mut m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(scenario, m.cap_id());
    m.add_characters(&manifest_cap, characters);
    ts::return_to_sender(scenario, manifest_cap);
    ts::return_shared(m);
    manifest_id
}

/// OWNER makes `manifest_id` the main manifest of `entity_id`.
fun attach_main(scenario: &mut ts::Scenario, entity_id: ID, manifest_id: ID) {
    ts::next_tx(scenario, owner());
    let m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(scenario, m.cap_id());
    owner_edits!(scenario, entity_id, |e, ctx| access::attach_manifest(e, &m, &manifest_cap, ctx));
    ts::return_to_address(owner(), manifest_cap);
    ts::return_shared(m);
}

/// OWNER points `Refuel` (every action) at `manifest_id`.
fun point_refuel_at(scenario: &mut ts::Scenario, entity_id: ID, manifest_id: ID) {
    ts::next_tx(scenario, owner());
    let m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(scenario, m.cap_id());
    owner_edits!(
        scenario,
        entity_id,
        |e, ctx| access::set_list_rule<Refuel>(e, option::none(), &m, &manifest_cap, ctx),
    );
    ts::return_to_address(owner(), manifest_cap);
    ts::return_shared(m);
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

/// Next tx is signed by `sender` with ADMIN, a sponsor, paying the gas.
fun next_tx_sponsored(scenario: &mut ts::Scenario, sender: address) {
    let ctx = scenario.ctx();
    let builder = ts::ctx_builder_from_sender(sender)
        .set_epoch(ctx.epoch())
        .set_epoch_timestamp(ctx.epoch_timestamp_ms())
        .set_reference_gas_price(ctx.reference_gas_price())
        .set_sponsor(admin());
    ts::next_with_context(scenario, builder);
}

/// STRANGER refuels the default bay through the game-sponsored `deposit_fuel`
/// action, meeting `Refuel` with `resolve` and, when `proof` names a manifest,
/// their character on it.
fun stranger_refuels(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    proof: Option<ID>,
    character_id: ID,
    clock: &Clock,
) {
    let variant_id = grid_scenario::fuel_variant(
        scenario,
        grid_scenario::fuel_type(),
        grid_scenario::impulse(),
        grid_scenario::burden(),
        grid_scenario::volatility(),
        grid_scenario::thermal(),
    );
    next_tx_sponsored(scenario, stranger());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let fuel = ts::take_immutable_by_id<Variant>(scenario, variant_id);
    let mut req = entity.interact(
        string::utf8(grid_scenario::deposit_action_name()),
        scenario.ctx(),
    );
    grid_fuel::deposit_fuel(
        &mut entity,
        &mut req,
        grid_scenario::fuel_bay_id(),
        &fuel,
        REFUEL_KG * grid_scenario::kg(),
        clock,
    );
    access::resolve(&entity, &mut req);
    proof.do!(|manifest_id| {
        let m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
        let character = ts::take_shared_by_id<Entity>(scenario, character_id);
        let character_cap = ts::take_from_sender<AccessCap>(scenario);
        m.verify_character(&mut req, &character, &character_cap);
        ts::return_to_sender(scenario, character_cap);
        ts::return_shared(character);
        ts::return_shared(m);
    });
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_immutable(fuel);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

fun bay_units(scenario: &mut ts::Scenario, entity_id: ID): u64 {
    grid_scenario::bay_fuel(scenario, entity_id, grid_scenario::fuel_bay_id()).quantity()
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
    let character_id = character_of(&mut scenario, stranger(), 2);
    let manifest_id = manifest_of(&mut scenario, b"members", vector[character_id]);
    attach_main(&mut scenario, entity_id, manifest_id);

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

// === Refuel ===

#[test]
fun main_manifest_member_refuels() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    let character_id = character_of(&mut scenario, stranger(), 2);
    let manifest_id = manifest_of(&mut scenario, b"members", vector[character_id]);
    attach_main(&mut scenario, entity_id, manifest_id);

    let before = bay_units(&mut scenario, entity_id);
    stranger_refuels(&mut scenario, entity_id, option::some(manifest_id), character_id, &clock);
    assert!(bay_units(&mut scenario, entity_id) == before + REFUEL_KG * power_grid::scale());
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun refuel_rule_lets_haulers_refuel() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    let character_id = character_of(&mut scenario, stranger(), 2);
    let members_id = manifest_of(&mut scenario, b"members", vector[]);
    let haulers_id = manifest_of(&mut scenario, b"haulers", vector[character_id]);
    attach_main(&mut scenario, entity_id, members_id);
    point_refuel_at(&mut scenario, entity_id, haulers_id);

    let before = bay_units(&mut scenario, entity_id);
    stranger_refuels(&mut scenario, entity_id, option::some(haulers_id), character_id, &clock);
    assert!(bay_units(&mut scenario, entity_id) == before + REFUEL_KG * power_grid::scale());
    clock.destroy_for_testing();
    scenario.end();
}

/// A rule for `Refuel` beats the main manifest: a member of it alone is refused.
#[test, expected_failure(abort_code = manifest::EWrongManifest)]
fun main_member_cannot_refuel_when_rule_names_haulers() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    let character_id = character_of(&mut scenario, stranger(), 2);
    let members_id = manifest_of(&mut scenario, b"members", vector[character_id]);
    let haulers_id = manifest_of(&mut scenario, b"haulers", vector[]);
    attach_main(&mut scenario, entity_id, members_id);
    point_refuel_at(&mut scenario, entity_id, haulers_id);
    stranger_refuels(&mut scenario, entity_id, option::some(members_id), character_id, &clock);
    abort
}

#[test, expected_failure(abort_code = manifest::ENotListed)]
fun unlisted_character_cannot_refuel() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    let character_id = character_of(&mut scenario, stranger(), 2);
    let manifest_id = manifest_of(&mut scenario, b"members", vector[]);
    attach_main(&mut scenario, entity_id, manifest_id);
    stranger_refuels(&mut scenario, entity_id, option::some(manifest_id), character_id, &clock);
    abort
}

#[test, expected_failure(abort_code = access::EOwnerOnly)]
fun stranger_cannot_refuel_a_closed_grid() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    let character_id = character_of(&mut scenario, stranger(), 2);
    stranger_refuels(&mut scenario, entity_id, option::none(), character_id, &clock);
    abort
}
