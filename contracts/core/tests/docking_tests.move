/// The "dock" action: who may dock follows the target's policy (ADR 0007).
#[test_only]
module core::docking_tests;

use core::{
    access,
    access_cap::AccessCap,
    admin_service::{Self, AdminACL},
    docking::{Self, Dock},
    entity::{Self, Entity},
    manifest::{Self, Manifest, ManifestCap},
    request::Request,
    test_helpers::{setup, take_acl, take_registry, claim}
};
use std::string::{Self, String};
use sui::{event, test_scenario::{Self as ts, Scenario}};

const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const PILOT: address = @0xC;

fun dock_action(): String { string::utf8(b"dock") }

/// A shared entity whose cap goes to `owner`, with the "dock" admin action.
fun creation(scenario: &mut Scenario, id: u64, owner: address): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut e = claim(&mut registry, &acl, id, scenario.ctx());
    let mut req = e.mint_access(owner, true, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    let action = core::action::new(vector[docking::dock_requirement()]);
    let mut req = e.enable_admin_action(dock_action(), action, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    let entity_id = e.id();
    entity::share(e);
    ts::return_shared(acl);
    ts::return_shared(registry);
    entity_id
}

/// ADMIN is a sponsor; a station owned by OWNER and a ship owned by PILOT.
fun station_and_ship(scenario: &mut Scenario): (ID, ID) {
    setup(scenario);
    ts::next_tx(scenario, ADMIN);
    let mut acl = take_acl(scenario);
    acl.add_sponsors(vector[ADMIN], scenario.ctx());
    ts::return_shared(acl);
    (creation(scenario, 1, OWNER), creation(scenario, 2, PILOT))
}

/// A shared Character for `game_id`, its cap minted to `player`.
fun character_of(scenario: &mut Scenario, game_id: u64, player: address): ID {
    ts::next_tx(scenario, ADMIN);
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

/// OWNER authors a manifest listing `characters` and keeps its cap.
fun manifest_of(scenario: &mut Scenario, characters: vector<ID>): ID {
    ts::next_tx(scenario, OWNER);
    let manifest_cap = manifest::new(string::utf8(b"dockers"), scenario.ctx());
    let manifest_id = manifest_cap.manifest_id();
    transfer::public_transfer(manifest_cap, OWNER);
    ts::next_tx(scenario, OWNER);
    let mut m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(scenario, m.cap_id());
    m.add_characters(&manifest_cap, characters);
    ts::return_to_sender(scenario, manifest_cap);
    ts::return_shared(m);
    manifest_id
}

/// OWNER edits the station's policy with `$edit`, signing with the owner cap.
macro fun owner_edits(
    $scenario: &mut Scenario,
    $entity_id: ID,
    $edit: |&mut Entity, &mut TxContext| -> Request,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut req = $edit(&mut e, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// OWNER points `Dock` (or `Dock` on `action`) at `manifest_id`.
fun point_dock_at(scenario: &mut Scenario, entity_id: ID, action: Option<String>, manifest_id: ID) {
    ts::next_tx(scenario, OWNER);
    let m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(scenario, m.cap_id());
    owner_edits!(
        scenario,
        entity_id,
        |e, ctx| access::set_list_rule<Dock>(e, action, &m, &manifest_cap, ctx),
    );
    ts::return_to_address(OWNER, manifest_cap);
    ts::return_shared(m);
}

/// OWNER makes `manifest_id` the station's main manifest.
fun attach_main(scenario: &mut Scenario, entity_id: ID, manifest_id: ID) {
    ts::next_tx(scenario, OWNER);
    let m = ts::take_shared_by_id<Manifest>(scenario, manifest_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(scenario, m.cap_id());
    owner_edits!(scenario, entity_id, |e, ctx| access::attach_manifest(e, &m, &manifest_cap, ctx));
    ts::return_to_address(OWNER, manifest_cap);
    ts::return_shared(m);
}

/// Next tx is signed by `sender` with ADMIN, a sponsor, paying the gas.
fun next_tx_sponsored(scenario: &mut Scenario, sender: address) {
    let ctx = scenario.ctx();
    let builder = ts::ctx_builder_from_sender(sender)
        .set_epoch(ctx.epoch())
        .set_epoch_timestamp(ctx.epoch_timestamp_ms())
        .set_reference_gas_price(ctx.reference_gas_price())
        .set_sponsor(ADMIN);
    ts::next_with_context(scenario, builder);
}

/// Start the "dock" action on `station` and dock `ship`; returns the request.
fun start_dock(station: &mut Entity, ship: &mut Entity, ctx: &mut TxContext): Request {
    let mut req = station.interact(dock_action(), ctx);
    docking::dock(station, ship, &mut req);
    req
}

/// Meet the sponsor check and finish the request.
fun finish(station: &mut Entity, mut req: Request, acl: &AdminACL, ctx: &mut TxContext) {
    admin_service::verify_sponsor(&mut req, acl, ctx);
    station.complete_request(req);
}

/// PILOT docks `ship_id` at `station_id` through `resolve`, proving `proof`'s manifest
/// with `character_id` when given.
fun pilot_docks(
    scenario: &mut Scenario,
    station_id: ID,
    ship_id: ID,
    proof: Option<ID>,
    character_id: Option<ID>,
) {
    next_tx_sponsored(scenario, PILOT);
    let mut station = ts::take_shared_by_id<Entity>(scenario, station_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let acl = take_acl(scenario);
    let mut req = start_dock(&mut station, &mut ship, scenario.ctx());
    access::resolve(&station, &mut req);
    if (proof.is_some()) {
        let m = ts::take_shared_by_id<Manifest>(scenario, proof.destroy_some());
        let character = ts::take_shared_by_id<Entity>(scenario, character_id.destroy_some());
        let character_cap = ts::take_from_sender_by_id<AccessCap>(
            scenario,
            character.access_cap_id().destroy_some(),
        );
        m.verify_character(&mut req, &character, &character_cap);
        ts::return_to_sender(scenario, character_cap);
        ts::return_shared(character);
        ts::return_shared(m);
    };
    finish(&mut station, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(ship);
    ts::return_shared(station);
}

fun assert_docked(scenario: &mut Scenario, station_id: ID, ship_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let station = ts::take_shared_by_id<Entity>(scenario, station_id);
    let ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    assert!(station.docked_entities().contains(&ship_id));
    assert!(ship.docked_entities().contains(&station_id));
    ts::return_shared(ship);
    ts::return_shared(station);
}

// === Owner ===

#[test]
fun owner_docks_with_cap() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);

    next_tx_sponsored(&mut scenario, OWNER);
    let mut station = ts::take_shared_by_id<Entity>(&scenario, station_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let acl = take_acl(&scenario);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = start_dock(&mut station, &mut ship, scenario.ctx());
    access::verify_owner(&station, &mut req, &cap);
    finish(&mut station, req, &acl, scenario.ctx());
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(ship);
    ts::return_shared(station);

    assert_docked(&mut scenario, station_id, ship_id);
    scenario.end();
}

#[test]
fun dock_action_emits_entity_docked() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);

    next_tx_sponsored(&mut scenario, OWNER);
    let mut station = ts::take_shared_by_id<Entity>(&scenario, station_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let acl = take_acl(&scenario);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = start_dock(&mut station, &mut ship, scenario.ctx());
    access::verify_owner(&station, &mut req, &cap);
    finish(&mut station, req, &acl, scenario.ctx());

    let docked = event::events_by_type<entity::EntityDocked>();
    assert!(docked.length() == 1);
    let (target_id, chaser_id) = docked[0].entity_docked_fields();
    assert!(target_id == station_id && chaser_id == ship_id);

    ts::return_to_sender(&scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(ship);
    ts::return_shared(station);
    scenario.end();
}

// === Policy ===

#[test, expected_failure(abort_code = access::EOwnerOnly)]
fun stranger_cannot_dock_at_closed_creation() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);
    pilot_docks(&mut scenario, station_id, ship_id, option::none(), option::none());
    abort
}

#[test]
fun anyone_docks_at_open_creation() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);
    owner_edits!(&mut scenario, station_id, |e, ctx| access::set_open(e, true, ctx));
    pilot_docks(&mut scenario, station_id, ship_id, option::none(), option::none());
    assert_docked(&mut scenario, station_id, ship_id);
    scenario.end();
}

#[test]
fun main_manifest_member_docks() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);
    let character_id = character_of(&mut scenario, 10, PILOT);
    let manifest_id = manifest_of(&mut scenario, vector[character_id]);
    attach_main(&mut scenario, station_id, manifest_id);
    pilot_docks(
        &mut scenario,
        station_id,
        ship_id,
        option::some(manifest_id),
        option::some(character_id),
    );
    assert_docked(&mut scenario, station_id, ship_id);
    scenario.end();
}

#[test]
fun docking_manifest_member_docks() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);
    let character_id = character_of(&mut scenario, 10, PILOT);
    let manifest_id = manifest_of(&mut scenario, vector[character_id]);
    point_dock_at(&mut scenario, station_id, option::some(dock_action()), manifest_id);
    pilot_docks(
        &mut scenario,
        station_id,
        ship_id,
        option::some(manifest_id),
        option::some(character_id),
    );
    assert_docked(&mut scenario, station_id, ship_id);
    scenario.end();
}

#[test]
fun docking_rule_beats_open() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);
    let character_id = character_of(&mut scenario, 10, PILOT);
    let manifest_id = manifest_of(&mut scenario, vector[character_id]);
    owner_edits!(&mut scenario, station_id, |e, ctx| access::set_open(e, true, ctx));
    point_dock_at(&mut scenario, station_id, option::none(), manifest_id);

    next_tx_sponsored(&mut scenario, PILOT);
    let mut station = ts::take_shared_by_id<Entity>(&scenario, station_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let mut req = start_dock(&mut station, &mut ship, scenario.ctx());
    access::resolve(&station, &mut req);
    assert!(req.next().is<manifest::Member>());
    assert!(manifest::member_manifest_id(req.next()) == manifest_id);
    req.destroy();
    ts::return_shared(ship);
    ts::return_shared(station);
    scenario.end();
}

#[test]
fun anyone_docks_at_abandoned_creation() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);

    next_tx_sponsored(&mut scenario, OWNER);
    let mut station = ts::take_shared_by_id<Entity>(&scenario, station_id);
    let acl = take_acl(&scenario);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let req = access::abandon(&mut station, &cap, scenario.ctx());
    finish(&mut station, req, &acl, scenario.ctx());
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(station);

    pilot_docks(&mut scenario, station_id, ship_id, option::none(), option::none());
    assert_docked(&mut scenario, station_id, ship_id);
    scenario.end();
}

// === Guards ===

#[test, expected_failure(abort_code = admin_service::EUnauthorizedSponsor)]
fun dock_without_game_sponsor_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);

    ts::next_tx(&mut scenario, OWNER);
    let mut station = ts::take_shared_by_id<Entity>(&scenario, station_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let acl = take_acl(&scenario);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = start_dock(&mut station, &mut ship, scenario.ctx());
    access::verify_owner(&station, &mut req, &cap);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = docking::EWrongEntity)]
fun dock_with_other_entity_request_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);
    let other_id = creation(&mut scenario, 3, OWNER);

    next_tx_sponsored(&mut scenario, OWNER);
    let mut station = ts::take_shared_by_id<Entity>(&scenario, station_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let mut other = ts::take_shared_by_id<Entity>(&scenario, other_id);
    let mut req = other.interact(dock_action(), scenario.ctx());
    docking::dock(&mut station, &mut ship, &mut req);
    abort
}

#[test, expected_failure(abort_code = entity::ELocked)]
fun dock_locked_chaser_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (station_id, ship_id) = station_and_ship(&mut scenario);

    next_tx_sponsored(&mut scenario, OWNER);
    let mut station = ts::take_shared_by_id<Entity>(&scenario, station_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let _ship_req = ship.interact(dock_action(), scenario.ctx());
    let _req = start_dock(&mut station, &mut ship, scenario.ctx());
    abort
}
