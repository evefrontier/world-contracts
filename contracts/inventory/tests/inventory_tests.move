#[test_only]
module inventory::inventory_tests;

use core::{
    access,
    access_cap::{Self, AccessCap},
    action,
    admin_service::{Self, AdminACL},
    entity::{Self, Entity},
    manifest::{Self, Manifest, ManifestCap},
    object_registry::ObjectRegistry,
    request::{Self, Request},
    requirement::{Self, Requirement},
    test_helpers::{claim, setup, take_acl, take_registry, tenant}
};
use inventory::{inventory, item::{Self, Item}};
use power::{grid_fuel::{Self, Refuel}, grid_generator, grid_load, grid_scenario, power_grid};
use std::string::{Self, String};
use sui::{bcs, clock::{Self, Clock}, event, test_scenario as ts};
use variant::variant::{Self, Variant, VariantKey, VariantRegistry};

const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const PLAYER: address = @0xC;
const FUEL: u64 = 88834;
const LENS: u64 = 55;
const VOL: u64 = 2;
const MODULE_ID: u64 = 0x51;
const MODULE_ID_2: u64 = 0x52;
const TYPE_ID: u64 = 1;
/// Firm draw stored on the inventory at install, 1 MW at `SCALE`. `OnlineRequirement`
/// asks for this.
const DRAW: u64 = 1_000_000_000;
const GENERATOR_ID: u64 = 0x71;
const FUEL_BAY_ID: u64 = 0x72;

fun unit_name(): String { string::utf8(b"SU-01") }

/// Key of the plain (variant 0) `type_id` item in the test tenant.
fun key_of(type_id: u64): VariantKey { variant::new_key(tenant(), type_id, 0) }

/// ID of the frozen plain `type_id` units record in `tenant`, registering it (and
/// the registry) on first use. Runs in its own `ADMIN` tx.
fun variant_for(scenario: &mut ts::Scenario, tenant: String, type_id: u64, unit_volume: u64): ID {
    ts::next_tx(scenario, ADMIN);
    if (!ts::has_most_recent_shared<VariantRegistry>()) {
        variant::init_for_testing(scenario.ctx());
        ts::next_tx(scenario, ADMIN);
    };
    let mut registry = ts::take_shared<VariantRegistry>(scenario);
    let key = variant::new_key(tenant, type_id, 0);
    if (!registry.exists(key)) {
        registry.register_for_testing(
            tenant,
            type_id,
            0,
            variant::units(),
            unit_volume,
            vector[],
            vector[],
            vector[],
        );
    };
    let id = object::id_from_address(registry.derive_id(key));
    ts::return_shared(registry);
    id
}

/// Enable an action gated by the target's owner plus `item_req`. The owner
/// signs with their `AccessCap` (enable is owner-gated); the same cap also
/// satisfies the `Owner` requirement baked into the action itself, so only
/// that owner (or whoever they later hand items to via a composite action)
/// can ever move items through it.
fun enable(
    e: &mut Entity,
    name: vector<u8>,
    item_req: Requirement,
    owner_cap: &AccessCap,
    ctx: &mut TxContext,
) {
    let act = action::new(vector[access_cap::owner_requirement(), item_req]);
    let mut req = e.enable_action(string::utf8(name), act, ctx);
    e.verify_owner(&mut req, owner_cap);
    e.complete_request(req);
}

/// Claim an entity, install an inventory, and mint a transferable owner cap
/// to `owner`. Admin-only; the owner configures actions separately.
fun build_entity_with_inventory(
    scenario: &mut ts::Scenario,
    registry: &mut ObjectRegistry,
    acl: &AdminACL,
    id: u64,
    owner: address,
    capacity: u64,
): Entity {
    let mut e = claim(registry, acl, id, scenario.ctx());
    install_inventory(
        scenario,
        &mut e,
        acl,
        MODULE_ID,
        TYPE_ID,
        option::some(unit_name()),
        capacity,
    );

    let mut req = e.mint_access(owner, true, scenario.ctx());
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);

    e
}

/// Install the power grid on `e` if it is not there yet. Admin-only.
fun install_grid(scenario: &mut ts::Scenario, e: &mut Entity, acl: &AdminACL) {
    if (e.has_component(power_grid::component_id())) return;
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = power_grid::install(e, false, &clock, scenario.ctx());
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);
    clock.destroy_for_testing();
}

/// Install the grid if needed, then the Inventory under `component_id`, connected
/// to the grid. Admin-only.
fun install_inventory(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    acl: &AdminACL,
    component_id: u64,
    type_id: u64,
    name: Option<String>,
    capacity: u64,
) {
    install_grid(scenario, e, acl);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = inventory::install(
        e,
        component_id,
        type_id,
        name,
        capacity,
        DRAW,
        power_grid::firm(),
        0,
        0,
        false,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);
    clock.destroy_for_testing();
}

/// Uninstall the Inventory under `component_id`, leaving the grid. Admin-only.
fun uninstall_inventory(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    acl: &AdminACL,
    component_id: u64,
) {
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = inventory::uninstall(e, component_id, &clock, scenario.ctx());
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);
    clock.destroy_for_testing();
}

/// Claim a bare entity (no inventory) and mint a soulbound cap to `owner`.
/// Used to give a player a real `AccessCap` that does not own the entity
/// under test.
fun claim_with_cap(
    scenario: &mut ts::Scenario,
    registry: &mut ObjectRegistry,
    acl: &AdminACL,
    id: u64,
    owner: address,
): Entity {
    let mut e = claim(registry, acl, id, scenario.ctx());
    let mut req = e.mint_access(owner, false, scenario.ctx());
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);
    e
}

/// Owner enables `act` on the shared entity, signing with their cap. Runs in its
/// own `owner` tx and leaves the entity shared.
fun owner_enable(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    name: vector<u8>,
    act: action::Action,
) {
    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut req = e.enable_action(string::utf8(name), act, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// Owner exposes the standard bridge/deposit/withdraw action set on the shared
/// entity. A bridge call is signed by the owner. The gas sponsor must be on
/// `AdminACL`. Cross-owner movement happens only through an owner-configured
/// composite action, like `swap` below.
fun configure_default_actions(scenario: &mut ts::Scenario, e_id: ID, owner: address) {
    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let any = option::none();
    enable(
        &mut e,
        b"bridge_in",
        inventory::bridge_in_requirement(MODULE_ID, any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    enable(
        &mut e,
        b"bridge_out",
        inventory::bridge_out_requirement(MODULE_ID, any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    enable(
        &mut e,
        b"deposit",
        inventory::deposit_requirement(MODULE_ID, any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    enable(
        &mut e,
        b"withdraw",
        inventory::withdraw_requirement(MODULE_ID, any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

// === Interaction helpers (caller supplies its own cap and the action name) ===

/// Put `ADMIN` on the sponsor list.
fun ensure_admin_sponsors(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, ADMIN);
    let mut acl = take_acl(scenario);
    if (!admin_service::is_sponsor(&acl, ADMIN)) {
        admin_service::add_sponsors(&mut acl, vector[ADMIN], scenario.ctx());
    };
    ts::return_shared(acl);
}

/// Cap stays with `owner`.
fun next_tx_owner_signs_admin_pays(scenario: &mut ts::Scenario, owner: address) {
    let epoch = scenario.ctx().epoch();
    let timestamp = scenario.ctx().epoch_timestamp_ms();
    let rgp = scenario.ctx().reference_gas_price();
    let builder = ts::ctx_builder_from_sender(owner)
        .set_epoch(epoch)
        .set_epoch_timestamp(timestamp)
        .set_reference_gas_price(rgp)
        .set_sponsor(ADMIN);
    ts::next_with_context(scenario, builder);
}

/// Owner signs a bridge. The cap stays with the owner. `AdminACL` is shared.
/// The gas sponsor is `ADMIN`.
fun bridge_in(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    action: vector<u8>,
    type_id: u64,
    qty: u64,
    vol: u64,
) {
    let record_id = variant_for(scenario, tenant(), type_id, vol);
    bridge_in_record(scenario, e_id, owner, action, record_id, qty);
}

/// Bridge `qty` of the frozen variant `record_id` in through `action`.
fun bridge_in_record(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    action: vector<u8>,
    record_id: ID,
    qty: u64,
) {
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let record = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::game_item_to_chain_inventory(&mut e, &mut req, &record, qty);
    ts::return_immutable(record);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::verify_owner(&e, &mut req, &cap);
    clock.destroy_for_testing();
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(e);
}

fun bridge_out(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    action: vector<u8>,
    type_id: u64,
    qty: u64,
) {
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::chain_item_to_game_inventory(&mut e, &mut req, key_of(type_id), qty);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::verify_owner(&e, &mut req, &cap);
    clock.destroy_for_testing();
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(e);
}

/// Admin docks the shared `chaser_id` at the shared `target_id` (both sides), in its own tx.
fun dock_at(scenario: &mut ts::Scenario, target_id: ID, chaser_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut target = ts::take_shared_by_id<Entity>(scenario, target_id);
    let mut chaser = ts::take_shared_by_id<Entity>(scenario, chaser_id);
    let acl = take_acl(scenario);
    let (mut target_req, mut chaser_req) = target.dock(&mut chaser);
    admin_service::verify_admin(&mut target_req, &acl, scenario.ctx());
    admin_service::verify_admin(&mut chaser_req, &acl, scenario.ctx());
    target.complete_request(target_req);
    chaser.complete_request(chaser_req);
    ts::return_shared(acl);
    ts::return_shared(chaser);
    ts::return_shared(target);
}

/// Admin undocks the shared `chaser_id` from the shared `target_id` (both sides), in its own tx.
fun undock_from(scenario: &mut ts::Scenario, target_id: ID, chaser_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut target = ts::take_shared_by_id<Entity>(scenario, target_id);
    let mut chaser = ts::take_shared_by_id<Entity>(scenario, chaser_id);
    let acl = take_acl(scenario);
    let (mut target_req, mut chaser_req) = target.undock(&mut chaser);
    admin_service::verify_admin(&mut target_req, &acl, scenario.ctx());
    admin_service::verify_admin(&mut chaser_req, &acl, scenario.ctx());
    target.complete_request(target_req);
    chaser.complete_request(chaser_req);
    ts::return_shared(acl);
    ts::return_shared(chaser);
    ts::return_shared(target);
}

fun deposit(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    cap: &AccessCap,
    action: vector<u8>,
    item: Item,
) {
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, cap);
    inventory::deposit(e, &mut req, item);
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(e, &mut req, &clock);
    access::verify_owner(e, &mut req, cap);
    clock.destroy_for_testing();
    e.complete_request(req);
}

fun withdraw(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    cap: &AccessCap,
    action: vector<u8>,
    type_id: u64,
    qty: u64,
): Item {
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, cap);
    let item = inventory::withdraw(e, &mut req, key_of(type_id), qty, scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(e, &mut req, &clock);
    access::verify_owner(e, &mut req, cap);
    clock.destroy_for_testing();
    e.complete_request(req);
    item
}

fun deposit_batch(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    cap: &AccessCap,
    action: vector<u8>,
    items: vector<Item>,
) {
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, cap);
    inventory::deposit_batch(e, &mut req, items);
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(e, &mut req, &clock);
    access::verify_owner(e, &mut req, cap);
    clock.destroy_for_testing();
    e.complete_request(req);
}

fun withdraw_batch(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    cap: &AccessCap,
    action: vector<u8>,
    type_ids: vector<u64>,
    quantities: vector<u64>,
): vector<Item> {
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, cap);
    let keys = type_ids.map!(|type_id| key_of(type_id));
    let items = inventory::withdraw_batch(e, &mut req, keys, quantities, scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(e, &mut req, &clock);
    access::verify_owner(e, &mut req, cap);
    clock.destroy_for_testing();
    e.complete_request(req);
    items
}

/// Install a generator and fuel bay, fuel the bay, and grant `MODULE_ID`.
fun power_inventory(scenario: &mut ts::Scenario, entity_id: ID, owner: address) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = grid_generator::install(
        &mut entity,
        GENERATOR_ID,
        option::none(),
        7,
        vector[],
        grid_scenario::mw(10),
        100_000_000_000,
        5_000_000_000,
        false,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    let mut req = grid_fuel::install(
        &mut entity,
        FUEL_BAY_ID,
        option::none(),
        1_000 * grid_scenario::kg(),
        0,
        false,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(entity);

    ts::next_tx(scenario, owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let any = option::none();
    enable_owner_in_handler(
        &mut entity,
        b"operate_grid",
        power_grid::operate_grid_requirement(),
        &cap,
        scenario.ctx(),
    );
    enable_owner_in_handler(
        &mut entity,
        b"deposit_fuel",
        power_grid::deposit_fuel_requirement(vector[], any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);

    let fuel_id = grid_scenario::fuel_variant(
        scenario,
        7,
        90_000_000_000,
        14_000_000_000,
        5_000_000_000,
        0,
    );
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let fuel = ts::take_immutable_by_id<Variant>(scenario, fuel_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = entity.interact(string::utf8(b"deposit_fuel"), scenario.ctx());
    grid_fuel::deposit_fuel(
        &mut entity,
        &mut req,
        FUEL_BAY_ID,
        &fuel,
        100 * grid_scenario::kg(),
        &clock,
    );
    ts::return_immutable(fuel);
    access::verify_owner(&entity, &mut req, &cap);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(entity);

    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        grid_fuel::set_fuel_bay(entity, req, FUEL_BAY_ID, true, clock);
    });
    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        power_grid::set_power_grid(entity, req, true, clock);
    });
    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        grid_generator::set_generator(entity, req, GENERATOR_ID, true, clock);
    });
    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        grid_load::set_desired_state(entity, req, MODULE_ID, true, clock);
    });
}

/// Owner action whose only requirement is `requirement`. The handler pushes the owner check.
fun enable_owner_in_handler(
    entity: &mut Entity,
    name: vector<u8>,
    requirement: Requirement,
    owner_cap: &AccessCap,
    ctx: &mut TxContext,
) {
    let act = action::new(vector[requirement]);
    let mut req = entity.enable_action(string::utf8(name), act, ctx);
    entity.verify_owner(&mut req, owner_cap);
    entity.complete_request(req);
}

fun set_desired(scenario: &mut ts::Scenario, entity_id: ID, owner: address, online: bool) {
    ts::next_tx(scenario, owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = entity.interact(string::utf8(b"operate_grid"), scenario.ctx());
    grid_load::set_desired_state(&mut entity, &mut req, MODULE_ID, online, &clock);
    access::verify_owner(&entity, &mut req, &cap);
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

/// `owner` lets anyone move cargo through action `name` (a vending swap).
fun share_cargo_action(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
    name: vector<u8>,
) {
    ts::next_tx(scenario, owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let action_name = option::some(string::utf8(name));
    let mut req = access::set_rule<inventory::CargoIn>(
        &mut entity,
        action_name,
        vector[],
        scenario.ctx(),
    );
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = access::set_rule<inventory::CargoOut>(
        &mut entity,
        action_name,
        vector[],
        scenario.ctx(),
    );
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

macro fun run_operate_grid(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $owner: address,
    $handler: |&mut Entity, &mut Request, &Clock|,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, $owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = entity.interact(string::utf8(b"operate_grid"), scenario.ctx());
    $handler(&mut entity, &mut req, &clock);
    access::verify_owner(&entity, &mut req, &cap);
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

// === View helpers ===

fun inv(e: &Entity): &inventory::Inventory {
    inventory::inventory(e, MODULE_ID)
}

#[test]
fun install_reports_component_and_capacity() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);

    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    assert!(e.has_component(MODULE_ID));
    assert!(inventory::type_id(inv(&e)) == TYPE_ID);
    assert!(inv(&e).capacity() == 1000);
    assert!(inv(&e).used() == 0);

    let installed = event::events_by_type<inventory::InventoryInstalled>();
    assert!(installed.length() == 1);
    let (entity_id, component_id, inventory_type_id, name, capacity) = inventory::installed_fields(
        &installed[0],
    );
    assert!(entity_id == e.id());
    assert!(component_id == MODULE_ID);
    assert!(inventory_type_id == TYPE_ID);
    assert!(name == option::some(unit_name()));
    assert!(capacity == 1000);

    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun install_two_inventories_on_one_entity() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let mut e = claim(&mut registry, &acl, 1, scenario.ctx());

    install_inventory(
        &mut scenario,
        &mut e,
        &acl,
        MODULE_ID,
        TYPE_ID,
        option::some(unit_name()),
        1000,
    );

    install_inventory(
        &mut scenario,
        &mut e,
        &acl,
        MODULE_ID_2,
        TYPE_ID,
        option::some(string::utf8(b"SU-02")),
        500,
    );

    assert!(e.has_component(MODULE_ID));
    assert!(e.has_component(MODULE_ID_2));
    assert!(inventory::inventory(&e, MODULE_ID).capacity() == 1000);
    assert!(inventory::inventory(&e, MODULE_ID_2).capacity() == 500);

    let installed = event::events_by_type<inventory::InventoryInstalled>();
    assert!(installed.length() == 2);
    let (entity_a, component_a, _, _, capacity_a) = inventory::installed_fields(&installed[0]);
    let (entity_b, component_b, _, _, capacity_b) = inventory::installed_fields(&installed[1]);
    assert!(entity_a == entity_b);
    assert!(component_a == MODULE_ID && capacity_a == 1000);
    assert!(component_b == MODULE_ID_2 && capacity_b == 500);

    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun owner_interaction_inventory() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);
    power_inventory(&mut scenario, e_id, OWNER);

    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", FUEL, 100, VOL); // used 200, bal 100
    let minted = event::events_by_type<item::ItemMinted>();
    assert!(minted.length() == 1);
    let (key, quantity, entity_id, component_id, balance_after, used_after) = item::minted_fields(
        &minted[0],
    );
    assert!(key == key_of(FUEL) && quantity == 100);
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(balance_after == 100 && used_after == 200);

    bridge_out(&mut scenario, e_id, OWNER, b"bridge_out", FUEL, 50); // used 100, bal 50
    let burned = event::events_by_type<item::ItemBurned>();
    assert!(burned.length() == 1);
    let (key, quantity, entity_id, component_id, balance_after, used_after) = item::burned_fields(
        &burned[0],
    );
    assert!(key == key_of(FUEL) && quantity == 50);
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(balance_after == 50 && used_after == 100);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let item = withdraw(&mut scenario, &mut e, &cap, b"withdraw", FUEL, 20); // used 60, bal 30
    assert!(item.quantity() == 20);
    let transit_id = object::id(&item);
    deposit(&mut scenario, &mut e, &cap, b"deposit", item); // used 100, bal 50

    assert!(inv(&e).used() == 100);
    assert!(inv(&e).items().balance(key_of(FUEL)) == 50);

    let withdrawn = event::events_by_type<item::ItemWithdrawn>();
    assert!(withdrawn.length() == 1);
    let (
        key,
        quantity,
        entity_id,
        component_id,
        out_transit,
        balance_after,
        used_after,
    ) = item::withdrawn_fields(&withdrawn[0]);
    assert!(key == key_of(FUEL) && quantity == 20);
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(out_transit == transit_id);
    assert!(balance_after == 30 && used_after == 60);

    let deposited = event::events_by_type<item::ItemDeposited>();
    assert!(deposited.length() == 1);
    let (
        key,
        quantity,
        entity_id,
        component_id,
        in_transit,
        balance_after,
        used_after,
    ) = item::deposited_fields(&deposited[0]);
    assert!(key == key_of(FUEL) && quantity == 20);
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(in_transit == transit_id);
    assert!(balance_after == 50 && used_after == 100);

    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

/// Shared entity holding 10 FUEL, so its `used` is exactly `10 * VOL`.
fun entity_with_ten_fuel(scenario: &mut ts::Scenario): ID {
    setup(scenario);
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let e = build_entity_with_inventory(scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(scenario, e_id, OWNER);
    power_inventory(scenario, e_id, OWNER);
    bridge_in(scenario, e_id, OWNER, b"bridge_in", FUEL, 10, VOL);
    e_id
}

// Over-balance must hit the balance check, not underflow `used`.
#[test, expected_failure(abort_code = item::EInsufficientQuantity)]
fun bridge_out_over_balance_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    bridge_out(&mut scenario, e_id, OWNER, b"bridge_out", FUEL, 11);

    abort
}

#[test, expected_failure(abort_code = item::EInsufficientQuantity)]
fun withdraw_over_balance_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let _item = withdraw(&mut scenario, &mut e, &cap, b"withdraw", FUEL, 11);

    abort
}

#[test, expected_failure(abort_code = access_cap::ENotOwner)]
fun bridge_in_by_non_owner_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    // PLAYER holds a real cap, just not one for this entity.
    let other = claim_with_cap(&mut scenario, &mut registry, &acl, 2, PLAYER);
    e.share();
    other.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);

    ts::next_tx(&mut scenario, PLAYER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let player_cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = e.interact(string::utf8(b"bridge_in"), scenario.ctx());
    e.verify_owner(&mut req, &player_cap);

    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedSponsor)]
fun bridge_in_by_owner_without_sponsor_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let acl = take_acl(&scenario);
    let fuel = ts::take_immutable_by_id<Variant>(&scenario, fuel_id);
    let mut req = e.interact(string::utf8(b"bridge_in"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::game_item_to_chain_inventory(&mut e, &mut req, &fuel, 10);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());

    abort
}

#[test]
fun swap_moves_items_between_two_entities() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    // A owns entity_a (offers LENS for FUEL). B owns entity_b (pays with FUEL).
    let player_a = OWNER;
    let player_b = PLAYER;

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let entity_a = build_entity_with_inventory(
        &mut scenario,
        &mut registry,
        &acl,
        1,
        player_a,
        1000,
    );
    let entity_a_id = entity_a.id();
    let entity_b = build_entity_with_inventory(
        &mut scenario,
        &mut registry,
        &acl,
        2,
        player_b,
        1000,
    );
    let entity_b_id = entity_b.id();
    entity_a.share();
    entity_b.share();
    ts::return_shared(acl);
    ts::return_shared(registry);

    configure_default_actions(&mut scenario, entity_a_id, player_a);
    configure_default_actions(&mut scenario, entity_b_id, player_b);
    power_inventory(&mut scenario, entity_a_id, player_a);
    power_inventory(&mut scenario, entity_b_id, player_b);

    // Admin bridges a LENS onto entity_a. The call needs the entity cap and an admin.
    bridge_in(&mut scenario, entity_a_id, player_a, b"bridge_in", LENS, 1, VOL);

    // A opens a public swap on entity_a: deposit one FUEL, withdraw the LENS.
    owner_enable(
        &mut scenario,
        entity_a_id,
        player_a,
        b"swap",
        action::new(vector[
            inventory::deposit_requirement(
                MODULE_ID,
                option::some(FUEL),
                option::none(),
                option::some(1),
                option::some(1),
            ),
            inventory::withdraw_requirement(
                MODULE_ID,
                option::some(LENS),
                option::none(),
                option::some(1),
                option::some(1),
            ),
        ]),
    );
    share_cargo_action(&mut scenario, entity_a_id, player_a, b"swap");

    // Admin bridges a FUEL onto entity_b. The call needs the entity cap and an admin.
    bridge_in(&mut scenario, entity_b_id, player_b, b"bridge_in", FUEL, 1, VOL);

    // B's ship (entity_b) docks at entity_a. Docking records both sides, so entity_a
    // accepts FUEL from entity_b and entity_b accepts the LENS from entity_a.
    dock_at(&mut scenario, entity_a_id, entity_b_id);

    ts::next_tx(&mut scenario, player_b);
    let mut entity_b = ts::take_shared_by_id<Entity>(&scenario, entity_b_id);
    let cap_b = ts::take_from_sender<AccessCap>(&scenario);
    let fuel = withdraw(&mut scenario, &mut entity_b, &cap_b, b"withdraw", FUEL, 1);

    let mut entity_a = ts::take_shared_by_id<Entity>(&scenario, entity_a_id);
    let mut req = entity_a.interact(string::utf8(b"swap"), scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    inventory::deposit(&mut entity_a, &mut req, fuel);
    grid_load::assert_online(&mut entity_a, &mut req, &clock);
    access::resolve(&entity_a, &mut req);
    let lens = inventory::withdraw(&mut entity_a, &mut req, key_of(LENS), 1, scenario.ctx());
    grid_load::assert_online(&mut entity_a, &mut req, &clock);
    access::resolve(&entity_a, &mut req);
    clock.destroy_for_testing();
    entity_a.complete_request(req);

    deposit(&mut scenario, &mut entity_b, &cap_b, b"deposit", lens);
    ts::return_to_sender(&scenario, cap_b);

    assert!(inv(&entity_a).items().balance(key_of(FUEL)) == 1);
    assert!(inv(&entity_a).items().balance(key_of(LENS)) == 0);
    assert!(inv(&entity_b).items().balance(key_of(LENS)) == 1);
    assert!(inv(&entity_b).items().balance(key_of(FUEL)) == 0);

    // `transit_id` pairs each withdrawal with its deposit.
    let withdrawn = event::events_by_type<item::ItemWithdrawn>();
    let deposited = event::events_by_type<item::ItemDeposited>();
    assert!(withdrawn.length() == 2 && deposited.length() == 2);
    let (fuel_key, _, fuel_from, _, fuel_transit, _, _) = item::withdrawn_fields(&withdrawn[0]);
    let (_, _, fuel_to, _, fuel_landed, _, _) = item::deposited_fields(&deposited[0]);
    let (lens_key, _, lens_from, _, lens_transit, _, _) = item::withdrawn_fields(&withdrawn[1]);
    let (_, _, lens_to, _, lens_landed, _, _) = item::deposited_fields(&deposited[1]);
    assert!(fuel_key == key_of(FUEL) && lens_key == key_of(LENS));
    assert!(fuel_transit == fuel_landed && lens_transit == lens_landed);
    assert!(fuel_transit != lens_transit);
    assert!(fuel_from == entity_b_id && fuel_to == entity_a_id);
    assert!(lens_from == entity_a_id && lens_to == entity_b_id);

    ts::return_shared(entity_a);
    ts::return_shared(entity_b);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::EOverCapacity)]
fun bridge_in_over_capacity_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 100);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let fuel = ts::take_immutable_by_id<Variant>(&scenario, fuel_id);
    let mut req = e.interact(string::utf8(b"bridge_in"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::game_item_to_chain_inventory(&mut e, &mut req, &fuel, 60); // 120 > 100

    abort
}

/// A variant registered under another tenant cannot be bridged into this entity.
#[test, expected_failure(abort_code = inventory::EWrongTenant)]
fun bridge_in_other_tenant_variant_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);
    let fuel_id = variant_for(&mut scenario, string::utf8(b"OTHER"), FUEL, VOL);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let fuel = ts::take_immutable_by_id<Variant>(&scenario, fuel_id);
    let mut req = e.interact(string::utf8(b"bridge_in"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::game_item_to_chain_inventory(&mut e, &mut req, &fuel, 10);

    abort
}

#[test, expected_failure(abort_code = inventory::EItemTypeNotAllowed)]
fun bridge_in_wrong_type_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    owner_enable(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_fuel",
        action::new(vector[
            access_cap::owner_requirement(),
            inventory::bridge_in_requirement(
                MODULE_ID,
                option::some(FUEL),
                option::none(),
                option::none(),
                option::none(),
            ),
        ]),
    );
    let other_id = variant_for(&mut scenario, tenant(), FUEL + 1, VOL);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let other = ts::take_immutable_by_id<Variant>(&scenario, other_id);
    let mut req = e.interact(string::utf8(b"bridge_fuel"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::game_item_to_chain_inventory(&mut e, &mut req, &other, 10);

    abort
}

#[test]
fun uninstall_destroys_inventory() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(registry);
    ts::return_shared(acl);
    configure_default_actions(&mut scenario, e_id, OWNER);
    power_inventory(&mut scenario, e_id, OWNER);

    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", FUEL, 100, VOL);

    ts::next_tx(&mut scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let acl = take_acl(&scenario);
    uninstall_inventory(&mut scenario, &mut e, &acl, MODULE_ID);
    assert!(!e.has_component(MODULE_ID));

    let torn_down = event::events_by_type<inventory::InventoryUninstalled>();
    assert!(torn_down.length() == 1);
    let (
        entity_id,
        component_id,
        used_before,
        balance_count,
        batch_count,
    ) = inventory::uninstalled_fields(&torn_down[0]);
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(used_before == 200 && balance_count == 1 && batch_count == 1);

    let destroyed = event::events_by_type<item::ItemsDestroyed>();
    assert!(destroyed.length() == 1);
    let (entity_id, component_id, batch_index, balances) = item::items_destroyed_fields(
        &destroyed[0],
    );
    assert!(entity_id == e_id && component_id == MODULE_ID && batch_index == 0);
    assert!(balances.length() == 1);
    let (key, quantity, volume) = item::destroyed_balance_fields(&balances[0]);
    assert!(key == key_of(FUEL) && quantity == 100 && volume == 100 * VOL);
    assert!(event::events_by_type<item::ItemBurned>().is_empty());

    ts::return_shared(acl);
    ts::return_shared(e);
    scenario.end();
}

#[test]
fun reinstall_opens_a_new_epoch_under_the_same_component_id() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(registry);
    ts::return_shared(acl);
    configure_default_actions(&mut scenario, e_id, OWNER);
    power_inventory(&mut scenario, e_id, OWNER);

    // First epoch: 100 FUEL at VOL each.
    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", FUEL, 100, VOL);
    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    assert!(inv(&e).used() == 200);
    ts::return_shared(e);

    // The seam: one tx closes the first epoch and opens the second under the
    // same key, so both events are the only thing telling them apart.
    ts::next_tx(&mut scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let acl = take_acl(&scenario);
    uninstall_inventory(&mut scenario, &mut e, &acl, MODULE_ID);

    install_inventory(
        &mut scenario,
        &mut e,
        &acl,
        MODULE_ID,
        TYPE_ID,
        option::some(string::utf8(b"SU-01b")),
        500,
    );

    let torn_down = event::events_by_type<inventory::InventoryUninstalled>();
    assert!(torn_down.length() == 1);
    let (torn_entity, torn_component, used_before, _, _) = inventory::uninstalled_fields(
        &torn_down[0],
    );
    assert!(torn_entity == e_id && torn_component == MODULE_ID);
    assert!(used_before == 200);

    let installed = event::events_by_type<inventory::InventoryInstalled>();
    assert!(installed.length() == 1);
    let (new_entity, new_component, _, _, capacity) = inventory::installed_fields(&installed[0]);
    assert!(new_entity == e_id && new_component == MODULE_ID);
    assert!(capacity == 500);

    assert!(inv(&e).capacity() == 500);
    assert!(inv(&e).used() == 0);
    assert!(inventory::balance_of(&e, MODULE_ID, key_of(FUEL)) == 0);
    ts::return_shared(acl);
    ts::return_shared(e);

    // Reinstall connects desired-offline. Ask for the grant again before bridging.
    set_desired(&mut scenario, e_id, OWNER, true);

    // Second epoch: its own items, under the key the first one used. The FUEL
    // balance does not carry across.
    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", LENS, 50, VOL);
    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    assert!(inventory::balance_of(&e, MODULE_ID, key_of(LENS)) == 50);
    assert!(inventory::balance_of(&e, MODULE_ID, key_of(FUEL)) == 0);
    assert!(inv(&e).used() == 100);
    ts::return_shared(e);

    scenario.end();
}

/// Moving items between two inventories on one entity needs no docking: the
/// item's source is the entity it is deposited into.
#[test]
fun move_between_two_inventories_without_docking() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let mut e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    install_inventory(
        &mut scenario,
        &mut e,
        &acl,
        MODULE_ID_2,
        TYPE_ID,
        option::some(string::utf8(b"SU-02")),
        500,
    );
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);
    let any = option::none();
    owner_enable(
        &mut scenario,
        e_id,
        OWNER,
        b"deposit_2",
        action::new(vector[
            access_cap::owner_requirement(),
            inventory::deposit_requirement(MODULE_ID_2, any, any, any, any),
        ]),
    );
    power_inventory(&mut scenario, e_id, OWNER);
    run_operate_grid!(&mut scenario, e_id, OWNER, |entity, req, clock| {
        grid_load::set_desired_state(entity, req, MODULE_ID_2, true, clock);
    });
    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", FUEL, 10, VOL);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    assert!(e.docked_entities().is_empty());
    let fuel = withdraw(&mut scenario, &mut e, &cap, b"withdraw", FUEL, 4);
    deposit(&mut scenario, &mut e, &cap, b"deposit_2", fuel);

    assert!(inv(&e).items().balance(key_of(FUEL)) == 6);
    assert!(inventory::inventory(&e, MODULE_ID_2).items().balance(key_of(FUEL)) == 4);

    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = grid_load::ENoGrant)]
fun withdraw_without_power_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);
    power_inventory(&mut scenario, e_id, OWNER);
    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", FUEL, 1, VOL);
    set_desired(&mut scenario, e_id, OWNER, false);

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let _item = withdraw(&mut scenario, &mut e, &cap, b"withdraw", FUEL, 1);

    abort
}

#[test, expected_failure(abort_code = entity::ENotDocked)]
fun deposit_at_another_entity_with_nothing_docked_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let x = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let x_id = x.id();
    let z = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 2, PLAYER, 1000);
    let z_id = z.id();
    x.share();
    z.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, x_id, OWNER);
    configure_default_actions(&mut scenario, z_id, PLAYER);
    power_inventory(&mut scenario, x_id, OWNER);
    bridge_in(&mut scenario, x_id, OWNER, b"bridge_in", FUEL, 1, VOL);

    ts::next_tx(&mut scenario, OWNER);
    let mut x = ts::take_shared_by_id<Entity>(&scenario, x_id);
    let mut z = ts::take_shared_by_id<Entity>(&scenario, z_id);
    let x_cap = ts::take_from_address<AccessCap>(&scenario, OWNER);
    let z_cap = ts::take_from_address<AccessCap>(&scenario, PLAYER);
    let fuel = withdraw(&mut scenario, &mut x, &x_cap, b"withdraw", FUEL, 1);
    deposit(&mut scenario, &mut z, &z_cap, b"deposit", fuel);

    abort
}

/// X was docked at Z, then undocked, so Z no longer accepts items from X.
#[test, expected_failure(abort_code = entity::ENotDocked)]
fun deposit_at_another_entity_after_undock_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let x = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let x_id = x.id();
    let z = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 2, PLAYER, 1000);
    let z_id = z.id();
    x.share();
    z.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, x_id, OWNER);
    configure_default_actions(&mut scenario, z_id, PLAYER);
    power_inventory(&mut scenario, x_id, OWNER);
    bridge_in(&mut scenario, x_id, OWNER, b"bridge_in", FUEL, 1, VOL);
    dock_at(&mut scenario, z_id, x_id);
    undock_from(&mut scenario, z_id, x_id);

    ts::next_tx(&mut scenario, OWNER);
    let mut x = ts::take_shared_by_id<Entity>(&scenario, x_id);
    let mut z = ts::take_shared_by_id<Entity>(&scenario, z_id);
    let x_cap = ts::take_from_address<AccessCap>(&scenario, OWNER);
    let z_cap = ts::take_from_address<AccessCap>(&scenario, PLAYER);
    let fuel = withdraw(&mut scenario, &mut x, &x_cap, b"withdraw", FUEL, 1);
    deposit(&mut scenario, &mut z, &z_cap, b"deposit", fuel);

    abort
}

/// Z has something docked, but not X, so an item withdrawn from X can't be deposited at Z.
#[test, expected_failure(abort_code = entity::EWrongSource)]
fun deposit_from_an_undocked_source_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let x = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let x_id = x.id();
    let z = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 2, PLAYER, 1000);
    let z_id = z.id();
    let ship = claim(&mut registry, &acl, 3, scenario.ctx());
    let ship_id = ship.id();
    x.share();
    z.share();
    ship.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, x_id, OWNER);
    configure_default_actions(&mut scenario, z_id, PLAYER);
    power_inventory(&mut scenario, x_id, OWNER);
    bridge_in(&mut scenario, x_id, OWNER, b"bridge_in", FUEL, 1, VOL);
    dock_at(&mut scenario, z_id, ship_id);

    ts::next_tx(&mut scenario, OWNER);
    let mut x = ts::take_shared_by_id<Entity>(&scenario, x_id);
    let mut z = ts::take_shared_by_id<Entity>(&scenario, z_id);
    let x_cap = ts::take_from_address<AccessCap>(&scenario, OWNER);
    let z_cap = ts::take_from_address<AccessCap>(&scenario, PLAYER);
    let fuel = withdraw(&mut scenario, &mut x, &x_cap, b"withdraw", FUEL, 1);
    deposit(&mut scenario, &mut z, &z_cap, b"deposit", fuel);

    abort
}

/// Z has X docked, so an item withdrawn from X can be deposited at Z.
#[test]
fun deposit_from_a_docked_source() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let x = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let x_id = x.id();
    let z = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 2, PLAYER, 1000);
    let z_id = z.id();
    x.share();
    z.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, x_id, OWNER);
    configure_default_actions(&mut scenario, z_id, PLAYER);
    power_inventory(&mut scenario, x_id, OWNER);
    power_inventory(&mut scenario, z_id, PLAYER);
    bridge_in(&mut scenario, x_id, OWNER, b"bridge_in", FUEL, 1, VOL);
    dock_at(&mut scenario, z_id, x_id);

    ts::next_tx(&mut scenario, OWNER);
    let mut x = ts::take_shared_by_id<Entity>(&scenario, x_id);
    let mut z = ts::take_shared_by_id<Entity>(&scenario, z_id);
    let x_cap = ts::take_from_address<AccessCap>(&scenario, OWNER);
    let z_cap = ts::take_from_address<AccessCap>(&scenario, PLAYER);
    let fuel = withdraw(&mut scenario, &mut x, &x_cap, b"withdraw", FUEL, 1);
    deposit(&mut scenario, &mut z, &z_cap, b"deposit", fuel);

    assert!(inv(&x).items().balance(key_of(FUEL)) == 0);
    assert!(inv(&z).items().balance(key_of(FUEL)) == 1);

    ts::return_to_address(OWNER, x_cap);
    ts::return_to_address(PLAYER, z_cap);
    ts::return_shared(x);
    ts::return_shared(z);
    scenario.end();
}

/// Installing the Inventory connects it to the grid. Uninstalling disconnects
/// it and leaves the grid installed.
#[test]
fun install_connects_and_uninstall_disconnects() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let entity_id = e.id();
    e.share();
    ts::return_shared(registry);
    ts::return_shared(acl);

    ts::next_tx(&mut scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::power_grid(&e).is_module_connected(MODULE_ID));
    let acl = take_acl(&scenario);
    uninstall_inventory(&mut scenario, &mut e, &acl, MODULE_ID);
    assert!(!e.has_component(MODULE_ID));
    assert!(e.has_component(power_grid::component_id()));
    assert!(!power_grid::power_grid(&e).is_module_connected(MODULE_ID));
    ts::return_shared(acl);
    ts::return_shared(e);

    scenario.end();
}

/// The grid must be installed before an Inventory can connect to it.
#[test, expected_failure(abort_code = power_grid::EComponentMissing)]
fun install_without_grid_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let mut e = claim(&mut registry, &acl, 1, scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    let _req = inventory::install(
        &mut e,
        MODULE_ID,
        TYPE_ID,
        option::some(unit_name()),
        1000,
        DRAW,
        power_grid::firm(),
        0,
        0,
        false,
        &clock,
        scenario.ctx(),
    );

    abort
}

// === Migrate ===

/// Share a bare entity under `id` with only a power grid, in `tenant`.
fun share_grid_entity(scenario: &mut ts::Scenario, id: u64, tenant: vector<u8>): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let (mut e, mut req) = entity::new(&mut registry, id, string::utf8(tenant));
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    install_grid(scenario, &mut e, &acl);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    e_id
}

fun migrate_inventory(scenario: &mut ts::Scenario, from_id: ID, to_id: ID, component_id: u64) {
    ts::next_tx(scenario, ADMIN);
    let mut from = ts::take_shared_by_id<Entity>(scenario, from_id);
    let mut to = ts::take_shared_by_id<Entity>(scenario, to_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let (mut from_req, mut to_req) = inventory::migrate(
        &mut from,
        &mut to,
        component_id,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut from_req, &acl, scenario.ctx());
    from.complete_request(from_req);
    admin_service::verify_admin(&mut to_req, &acl, scenario.ctx());
    to.complete_request(to_req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
}

#[test]
fun migrate_moves_inventory_with_its_items() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let from_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, from_id, OWNER);
    power_inventory(&mut scenario, from_id, OWNER);
    bridge_in(&mut scenario, from_id, OWNER, b"bridge_in", FUEL, 100, VOL);
    let to_id = share_grid_entity(&mut scenario, 2, b"test");

    migrate_inventory(&mut scenario, from_id, to_id, MODULE_ID);

    assert!(event::events_by_type<item::ItemBurned>().is_empty());
    let migrated = event::events_by_type<inventory::InventoryMigrated>();
    assert!(migrated.length() == 1);
    let (
        from_entity,
        to_entity,
        component_id,
        inventory_type_id,
        capacity,
        used,
    ) = inventory::migrated_fields(&migrated[0]);
    assert!(from_entity == from_id && to_entity == to_id && component_id == MODULE_ID);
    assert!(inventory_type_id == TYPE_ID);
    assert!(capacity == 1000 && used == 100 * VOL);
    ts::next_tx(&mut scenario, ADMIN);
    let from = ts::take_shared_by_id<Entity>(&scenario, from_id);
    let to = ts::take_shared_by_id<Entity>(&scenario, to_id);
    assert!(!from.has_component(MODULE_ID));
    assert!(inv(&to).used() == 100 * VOL);
    assert!(inv(&to).items().balance(key_of(FUEL)) == 100);
    assert!(inv(&to).capacity() == 1000);
    assert!(inventory::type_id(inv(&to)) == TYPE_ID);
    assert!(power_grid::power_grid(&to).module_state(MODULE_ID).desired_online());
    assert!(!power_grid::power_grid(&from).is_module_connected(MODULE_ID));
    ts::return_shared(from);
    ts::return_shared(to);
    scenario.end();
}

fun install_batch_as(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    ids: vector<u64>,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let n = ids.length();
    let mut req = inventory::install_batch(
        &mut entity,
        ids,
        vector::tabulate!(n, |i| TYPE_ID + i),
        vector::tabulate!(n, |_| option::none()),
        vector::tabulate!(n, |i| 1000 + i),
        vector::tabulate!(n, |_| DRAW),
        vector::tabulate!(n, |_| true),
        vector::tabulate!(n, |_| 0),
        vector::tabulate!(n, |_| 0),
        vector::tabulate!(n, |i| i == 0),
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(entity);
}

#[test]
fun install_batch_installs_each_inventory() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let entity_id = share_grid_entity(&mut scenario, 1, b"test");

    install_batch_as(&mut scenario, ADMIN, entity_id, vector[0x300, 0x301]);

    assert!(event::events_by_type<inventory::InventoryInstalled>().length() == 2);
    ts::next_tx(&mut scenario, ADMIN);
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let grid = power_grid::power_grid(&entity);
    assert!(grid.module_state(0x300).desired_online());
    assert!(!grid.module_state(0x301).desired_online());
    assert!(grid.module_state(0x301).power_req() == DRAW);
    ts::return_shared(entity);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::ENoInventories)]
fun install_batch_empty_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let entity_id = share_grid_entity(&mut scenario, 1, b"test");
    install_batch_as(&mut scenario, ADMIN, entity_id, vector[]);

    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedAdmin)]
fun install_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let entity_id = share_grid_entity(&mut scenario, 1, b"test");
    install_batch_as(&mut scenario, OWNER, entity_id, vector[0x300]);

    abort
}

fun migrate_batch_as(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    component_ids: vector<u64>,
) {
    ts::next_tx(scenario, sender);
    let mut from = ts::take_shared_by_id<Entity>(scenario, from_id);
    let mut to = ts::take_shared_by_id<Entity>(scenario, to_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let (mut from_req, mut to_req) = inventory::migrate_batch(
        &mut from,
        &mut to,
        component_ids,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut from_req, &acl, scenario.ctx());
    from.complete_request(from_req);
    admin_service::verify_admin(&mut to_req, &acl, scenario.ctx());
    to.complete_request(to_req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
}

/// Shared entity 1 with a powered Inventory holding 100 FUEL, and bare grid entity 2.
fun stocked_pair(scenario: &mut ts::Scenario): (ID, ID) {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let e = build_entity_with_inventory(scenario, &mut registry, &acl, 1, OWNER, 1000);
    let from_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(scenario, from_id, OWNER);
    power_inventory(scenario, from_id, OWNER);
    bridge_in(scenario, from_id, OWNER, b"bridge_in", FUEL, 100, VOL);
    (from_id, share_grid_entity(scenario, 2, b"test"))
}

#[test]
fun migrate_batch_moves_inventory_with_its_items() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (from_id, to_id) = stocked_pair(&mut scenario);

    migrate_batch_as(&mut scenario, ADMIN, from_id, to_id, vector[MODULE_ID]);

    assert!(event::events_by_type<item::ItemBurned>().is_empty());
    assert!(event::events_by_type<inventory::InventoryMigrated>().length() == 1);
    ts::next_tx(&mut scenario, ADMIN);
    let from = ts::take_shared_by_id<Entity>(&scenario, from_id);
    let to = ts::take_shared_by_id<Entity>(&scenario, to_id);
    assert!(!from.has_component(MODULE_ID));
    assert!(inv(&to).items().balance(key_of(FUEL)) == 100);
    assert!(power_grid::power_grid(&to).module_state(MODULE_ID).desired_online());
    assert!(!power_grid::power_grid(&from).is_module_connected(MODULE_ID));
    ts::return_shared(from);
    ts::return_shared(to);
    scenario.end();
}

/// Two Inventories move in one batch: each keeps its own items, grid connection
/// and desired state, and each emits `InventoryMigrated` in list order.
#[test]
fun migrate_batch_moves_each_inventory_with_its_items() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let mut e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    install_inventory(
        &mut scenario,
        &mut e,
        &acl,
        MODULE_ID_2,
        TYPE_ID,
        option::some(string::utf8(b"SU-02")),
        500,
    );
    let from_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, from_id, OWNER);
    let any = option::none();
    owner_enable(
        &mut scenario,
        from_id,
        OWNER,
        b"deposit_2",
        action::new(vector[
            access_cap::owner_requirement(),
            inventory::deposit_requirement(MODULE_ID_2, any, any, any, any),
        ]),
    );
    power_inventory(&mut scenario, from_id, OWNER);
    run_operate_grid!(&mut scenario, from_id, OWNER, |entity, req, clock| {
        grid_load::set_desired_state(entity, req, MODULE_ID_2, true, clock);
    });
    bridge_in(&mut scenario, from_id, OWNER, b"bridge_in", FUEL, 10, VOL);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, from_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let fuel = withdraw(&mut scenario, &mut e, &cap, b"withdraw", FUEL, 4);
    deposit(&mut scenario, &mut e, &cap, b"deposit_2", fuel);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    let to_id = share_grid_entity(&mut scenario, 2, b"test");

    migrate_batch_as(&mut scenario, ADMIN, from_id, to_id, vector[MODULE_ID_2, MODULE_ID]);

    let migrated = event::events_by_type<inventory::InventoryMigrated>();
    assert!(migrated.length() == 2);
    let (from_a, to_a, component_a, _, _, used_a) = inventory::migrated_fields(&migrated[0]);
    let (from_b, to_b, component_b, _, _, used_b) = inventory::migrated_fields(&migrated[1]);
    assert!(from_a == from_id && from_b == from_id && to_a == to_id && to_b == to_id);
    assert!(component_a == MODULE_ID_2 && used_a == 4 * VOL);
    assert!(component_b == MODULE_ID && used_b == 6 * VOL);
    assert!(event::events_by_type<item::ItemBurned>().is_empty());

    ts::next_tx(&mut scenario, ADMIN);
    let from = ts::take_shared_by_id<Entity>(&scenario, from_id);
    let to = ts::take_shared_by_id<Entity>(&scenario, to_id);
    assert!(!from.has_component(MODULE_ID) && !from.has_component(MODULE_ID_2));
    assert!(inv(&to).items().balance(key_of(FUEL)) == 6);
    assert!(inventory::inventory(&to, MODULE_ID_2).items().balance(key_of(FUEL)) == 4);
    let from_grid = power_grid::power_grid(&from);
    assert!(!from_grid.is_module_connected(MODULE_ID));
    assert!(!from_grid.is_module_connected(MODULE_ID_2));
    let to_grid = power_grid::power_grid(&to);
    assert!(to_grid.module_state(MODULE_ID).desired_online());
    assert!(to_grid.module_state(MODULE_ID_2).desired_online());
    ts::return_shared(from);
    ts::return_shared(to);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::ENoInventories)]
fun migrate_batch_empty_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (from_id, to_id) = stocked_pair(&mut scenario);
    migrate_batch_as(&mut scenario, ADMIN, from_id, to_id, vector[]);

    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedAdmin)]
fun migrate_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (from_id, to_id) = stocked_pair(&mut scenario);
    migrate_batch_as(&mut scenario, OWNER, from_id, to_id, vector[MODULE_ID]);

    abort
}

#[test, expected_failure(abort_code = inventory::EComponentMissing)]
fun migrate_missing_inventory_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let from_id = share_grid_entity(&mut scenario, 1, b"test");
    let to_id = share_grid_entity(&mut scenario, 2, b"test");

    migrate_inventory(&mut scenario, from_id, to_id, MODULE_ID);

    abort
}

#[test, expected_failure(abort_code = inventory::EWrongTenant)]
fun migrate_across_tenants_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let from_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    let to_id = share_grid_entity(&mut scenario, 2, b"OTHER");

    migrate_inventory(&mut scenario, from_id, to_id, MODULE_ID);

    abort
}

// === Batched withdraw / deposit ===

/// Entry `i` of a batch is `(key_of(type_id), quantity, transit_id, balance_after, used_after)`.
fun assert_moved(
    entry: &item::MovedBalance,
    type_id: u64,
    quantity: u64,
    transit_id: ID,
    balance_after: u64,
    used_after: u64,
) {
    let (t, q, id, bal, used) = item::moved_balance_fields(entry);
    assert!(t == key_of(type_id) && q == quantity && id == transit_id);
    assert!(bal == balance_after && used == used_after);
}

#[test]
fun batch_withdraw_and_deposit_round_trip() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario); // FUEL 10, used 20
    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", LENS, 5, VOL); // used 30

    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);

    // A repeated type is applied in order, so its `balance_after` steps down.
    let items = withdraw_batch(
        &mut scenario,
        &mut e,
        &cap,
        b"withdraw",
        vector[FUEL, LENS, FUEL],
        vector[4, 2, 3],
    );
    assert!(items.length() == 3);
    let t0 = object::id(&items[0]);
    let t1 = object::id(&items[1]);
    let t2 = object::id(&items[2]);
    assert!(items[0].key() == key_of(FUEL) && items[0].quantity() == 4);
    assert!(items[1].key() == key_of(LENS) && items[1].quantity() == 2);
    assert!(items[2].key() == key_of(FUEL) && items[2].quantity() == 3);

    let withdrawn = event::events_by_type<item::ItemsWithdrawn>();
    assert!(withdrawn.length() == 1);
    let (entity_id, component_id, batch_index, batch_count, entries) = item::items_withdrawn_fields(
        &withdrawn[0],
    );
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(batch_index == 0 && batch_count == 1 && entries.length() == 3);
    assert_moved(&entries[0], FUEL, 4, t0, 6, 22);
    assert_moved(&entries[1], LENS, 2, t1, 3, 18);
    assert_moved(&entries[2], FUEL, 3, t2, 3, 12);
    assert!(event::events_by_type<item::ItemWithdrawn>().is_empty());

    deposit_batch(&mut scenario, &mut e, &cap, b"deposit", items);
    assert!(inv(&e).used() == 30);
    assert!(
        inv(&e).items().balance(key_of(FUEL)) == 10 && inv(&e).items().balance(key_of(LENS)) == 5,
    );

    // Each deposit entry carries the `transit_id` of the withdrawal it completes.
    let deposited = event::events_by_type<item::ItemsDeposited>();
    assert!(deposited.length() == 1);
    let (entity_id, component_id, batch_index, batch_count, entries) = item::items_deposited_fields(
        &deposited[0],
    );
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(batch_index == 0 && batch_count == 1 && entries.length() == 3);
    assert_moved(&entries[0], FUEL, 4, t0, 7, 20);
    assert_moved(&entries[1], LENS, 2, t1, 5, 24);
    assert_moved(&entries[2], FUEL, 3, t2, 10, 30);
    assert!(event::events_by_type<item::ItemDeposited>().is_empty());

    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::EBatchLengthMismatch)]
fun withdraw_batch_length_mismatch_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let _items = withdraw_batch(&mut scenario, &mut e, &cap, b"withdraw", vector[FUEL], vector[]);

    abort
}

#[test, expected_failure(abort_code = inventory::EEmptyBatch)]
fun withdraw_batch_empty_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let _items = withdraw_batch(&mut scenario, &mut e, &cap, b"withdraw", vector[], vector[]);

    abort
}

/// An entry over the action's max aborts the batch.
#[test, expected_failure(abort_code = inventory::EQuantityAboveMax)]
fun withdraw_batch_entry_over_rule_max_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let small = inventory::withdraw_requirement(
        MODULE_ID,
        option::none(),
        option::none(),
        option::none(),
        option::some(3),
    );
    enable(&mut e, b"withdraw_small", small, &cap, scenario.ctx());
    let _items = withdraw_batch(
        &mut scenario,
        &mut e,
        &cap,
        b"withdraw_small",
        vector[FUEL, FUEL],
        vector[2, 4],
    );

    abort
}

/// Capacity is checked against the batch's total volume.
/// One requirement's max bounds the batch's total, even when every entry fits.
#[test, expected_failure(abort_code = inventory::EQuantityAboveMax)]
fun withdraw_batch_total_over_rule_max_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let small = inventory::withdraw_requirement(
        MODULE_ID,
        option::none(),
        option::none(),
        option::none(),
        option::some(3),
    );
    enable(&mut e, b"withdraw_small", small, &cap, scenario.ctx());
    let _items = withdraw_batch(
        &mut scenario,
        &mut e,
        &cap,
        b"withdraw_small",
        vector[FUEL, FUEL],
        vector[2, 2],
    );

    abort
}

#[test]
fun withdraw_batch_total_at_rule_max_succeeds() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let small = inventory::withdraw_requirement(
        MODULE_ID,
        option::none(),
        option::none(),
        option::some(4),
        option::some(4),
    );
    enable(&mut e, b"withdraw_four", small, &cap, scenario.ctx());
    // Each entry is below the min of 4; only the total has to meet it.
    let items = withdraw_batch(
        &mut scenario,
        &mut e,
        &cap,
        b"withdraw_four",
        vector[FUEL, FUEL],
        vector[2, 2],
    );
    assert!(inv(&e).items().balance(key_of(FUEL)) == 6);
    deposit_batch(&mut scenario, &mut e, &cap, b"deposit", items);

    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::EItemTypeNotAllowed)]
fun withdraw_batch_entry_wrong_type_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", LENS, 5, VOL);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let fuel_only = inventory::withdraw_requirement(
        MODULE_ID,
        option::some(FUEL),
        option::none(),
        option::none(),
        option::none(),
    );
    enable(&mut e, b"withdraw_fuel", fuel_only, &cap, scenario.ctx());
    let _items = withdraw_batch(
        &mut scenario,
        &mut e,
        &cap,
        b"withdraw_fuel",
        vector[FUEL, LENS],
        vector[1, 1],
    );

    abort
}

/// One requirement's max bounds the batch's total, even when every item fits.
#[test, expected_failure(abort_code = inventory::EQuantityAboveMax)]
fun deposit_batch_total_over_rule_max_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let small = inventory::deposit_requirement(
        MODULE_ID,
        option::none(),
        option::none(),
        option::none(),
        option::some(3),
    );
    enable(&mut e, b"deposit_small", small, &cap, scenario.ctx());
    let items = withdraw_batch(
        &mut scenario,
        &mut e,
        &cap,
        b"withdraw",
        vector[FUEL, FUEL],
        vector[2, 2],
    );
    deposit_batch(&mut scenario, &mut e, &cap, b"deposit_small", items);

    abort
}

/// A one-FUEL-for-one-LENS swap cannot pay out several LENS through one batch.
#[test, expected_failure(abort_code = inventory::EQuantityAboveMax)]
fun swap_batch_withdraw_cannot_exceed_payment() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let entity_a = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let entity_a_id = entity_a.id();
    let entity_b = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 2, PLAYER, 1000);
    let entity_b_id = entity_b.id();
    entity_a.share();
    entity_b.share();
    ts::return_shared(acl);
    ts::return_shared(registry);

    configure_default_actions(&mut scenario, entity_a_id, OWNER);
    configure_default_actions(&mut scenario, entity_b_id, PLAYER);
    power_inventory(&mut scenario, entity_a_id, OWNER);
    power_inventory(&mut scenario, entity_b_id, PLAYER);
    bridge_in(&mut scenario, entity_a_id, OWNER, b"bridge_in", LENS, 3, VOL);
    owner_enable(
        &mut scenario,
        entity_a_id,
        OWNER,
        b"swap",
        action::new(vector[
            inventory::deposit_requirement(
                MODULE_ID,
                option::some(FUEL),
                option::none(),
                option::some(1),
                option::some(1),
            ),
            inventory::withdraw_requirement(
                MODULE_ID,
                option::some(LENS),
                option::none(),
                option::some(1),
                option::some(1),
            ),
        ]),
    );
    share_cargo_action(&mut scenario, entity_a_id, OWNER, b"swap");
    bridge_in(&mut scenario, entity_b_id, PLAYER, b"bridge_in", FUEL, 1, VOL);

    dock_at(&mut scenario, entity_a_id, entity_b_id);

    ts::next_tx(&mut scenario, PLAYER);
    let mut entity_b = ts::take_shared_by_id<Entity>(&scenario, entity_b_id);
    let cap_b = ts::take_from_sender<AccessCap>(&scenario);
    let fuel = withdraw(&mut scenario, &mut entity_b, &cap_b, b"withdraw", FUEL, 1);

    let mut entity_a = ts::take_shared_by_id<Entity>(&scenario, entity_a_id);
    let mut req = entity_a.interact(string::utf8(b"swap"), scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    inventory::deposit(&mut entity_a, &mut req, fuel);
    grid_load::assert_online(&mut entity_a, &mut req, &clock);
    access::resolve(&entity_a, &mut req);
    let _lens = inventory::withdraw_batch(
        &mut entity_a,
        &mut req,
        vector[key_of(LENS), key_of(LENS), key_of(LENS)],
        vector[1, 1, 1],
        scenario.ctx(),
    );

    abort
}

#[test, expected_failure(abort_code = entity::ENotDocked)]
fun deposit_batch_from_undocked_entity_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let x = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let x_id = x.id();
    let z = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 2, PLAYER, 1000);
    let z_id = z.id();
    x.share();
    z.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, x_id, OWNER);
    configure_default_actions(&mut scenario, z_id, PLAYER);
    power_inventory(&mut scenario, x_id, OWNER);
    power_inventory(&mut scenario, z_id, PLAYER);
    bridge_in(&mut scenario, x_id, OWNER, b"bridge_in", FUEL, 20, VOL);

    // X and Z are never docked, so Z refuses X's items.
    ts::next_tx(&mut scenario, OWNER);
    let mut x = ts::take_shared_by_id<Entity>(&scenario, x_id);
    let x_cap = ts::take_from_sender<AccessCap>(&scenario);
    let items = withdraw_batch(
        &mut scenario,
        &mut x,
        &x_cap,
        b"withdraw",
        vector[FUEL, FUEL],
        vector[2, 2],
    );
    let mut z = ts::take_shared_by_id<Entity>(&scenario, z_id);
    let z_cap = ts::take_from_address<AccessCap>(&scenario, PLAYER);
    deposit_batch(&mut scenario, &mut z, &z_cap, b"deposit", items);

    abort
}

#[test, expected_failure(abort_code = inventory::EOverCapacity)]
fun deposit_batch_over_capacity_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);

    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let x = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 1000);
    let x_id = x.id();
    let z = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 2, PLAYER, 30);
    let z_id = z.id();
    x.share();
    z.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, x_id, OWNER);
    configure_default_actions(&mut scenario, z_id, PLAYER);
    power_inventory(&mut scenario, x_id, OWNER);
    power_inventory(&mut scenario, z_id, PLAYER);
    bridge_in(&mut scenario, x_id, OWNER, b"bridge_in", FUEL, 20, VOL);

    // 8 + 8 units at VOL 2 is 32 volume against Z's 30; each half alone fits.
    dock_at(&mut scenario, z_id, x_id);

    ts::next_tx(&mut scenario, OWNER);
    let mut x = ts::take_shared_by_id<Entity>(&scenario, x_id);
    let x_cap = ts::take_from_sender<AccessCap>(&scenario);
    let items = withdraw_batch(
        &mut scenario,
        &mut x,
        &x_cap,
        b"withdraw",
        vector[FUEL, FUEL],
        vector[8, 8],
    );
    let mut z = ts::take_shared_by_id<Entity>(&scenario, z_id);
    let z_cap = ts::take_from_address<AccessCap>(&scenario, PLAYER);
    deposit_batch(&mut scenario, &mut z, &z_cap, b"deposit", items);

    abort
}

/// A mass variant takes space per kg: at 1/8000 m³ per kg (density 8,000 kg/m³),
/// 12.5 kg is 0.0015625 m³ (1,562,500 nano-m³), and the stack rounds once.
#[test]
fun bridge_in_mass_variant_sizes_per_kg() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let e = build_entity_with_inventory(&mut scenario, &mut registry, &acl, 1, OWNER, 10_000_000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(&mut scenario, e_id, OWNER);
    power_inventory(&mut scenario, e_id, OWNER);

    ts::next_tx(&mut scenario, ADMIN);
    if (!ts::has_most_recent_shared<VariantRegistry>()) {
        variant::init_for_testing(scenario.ctx());
        ts::next_tx(&mut scenario, ADMIN);
    };
    let mut variants = ts::take_shared<VariantRegistry>(&scenario);
    let ore = variants.register_for_testing(
        tenant(),
        FUEL,
        1,
        variant::mass(),
        125_000,
        vector[],
        vector[],
        vector[],
    );
    ts::return_shared(variants);

    bridge_in_record(&mut scenario, e_id, OWNER, b"bridge_in", ore, 12_500_000_000);
    let (_, _, _, _, balance_after, used_after) = item::minted_fields(
        &event::events_by_type<item::ItemMinted>()[0],
    );
    assert!(balance_after == 12_500_000_000 && used_after == 1_562_500);

    scenario.end();
}

// === deposit_fuel_item ===

/// The fuel `power_inventory` loads: type 7, impulse 90, burden 14, volatility 5.
fun default_fuel(scenario: &mut ts::Scenario): ID {
    grid_scenario::fuel_variant(scenario, 7, 90_000_000_000, 14_000_000_000, 5_000_000_000, 0)
}

/// A powered storage unit with a fuel bay, holding `kgs` kg of the default fuel.
fun fuelled_unit(scenario: &mut ts::Scenario, kgs: u64): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let e = build_entity_with_inventory(
        scenario,
        &mut registry,
        &acl,
        1,
        OWNER,
        1_000 * grid_scenario::kg(),
    );
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(scenario, e_id, OWNER);
    power_inventory(scenario, e_id, OWNER);
    let fuel = default_fuel(scenario);
    bridge_in_record(scenario, e_id, OWNER, b"bridge_in", fuel, kgs * grid_scenario::kg());
    e_id
}

/// In one sponsored owner transaction: withdraw `qty` (base units) of `stock`, then burn it
/// into the fuel bay naming `record` as its variant. `sponsored` false skips the
/// game service as gas sponsor; `owner_signs` false skips the owner on the burn.
fun burn_fuel(
    scenario: &mut ts::Scenario,
    e_id: ID,
    stock: ID,
    record: ID,
    qty: u64,
    sponsored: bool,
    owner_signs: bool,
) {
    ensure_admin_sponsors(scenario);
    if (sponsored) next_tx_owner_signs_admin_pays(scenario, OWNER)
    else {
        // A fresh context: a plain `next_tx` keeps the previous sponsor.
        let epoch = scenario.ctx().epoch();
        let timestamp = scenario.ctx().epoch_timestamp_ms();
        let rgp = scenario.ctx().reference_gas_price();
        let builder = ts::ctx_builder_from_sender(OWNER)
            .set_epoch(epoch)
            .set_epoch_timestamp(timestamp)
            .set_reference_gas_price(rgp);
        ts::next_with_context(scenario, builder);
    };
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let held = ts::take_immutable_by_id<Variant>(scenario, stock);
    // The same frozen record can be taken only once per transaction.
    let other = if (record != stock)
        option::some(ts::take_immutable_by_id<Variant>(scenario, record)) else option::none();
    let named = other.borrow_with_default(&held);
    let clock = clock::create_for_testing(scenario.ctx());

    let mut req = e.interact(string::utf8(b"withdraw"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    let item = inventory::withdraw(&mut e, &mut req, held.key(), qty, scenario.ctx());
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);

    let mut req = e.interact(string::utf8(b"deposit_fuel"), scenario.ctx());
    inventory::deposit_fuel_item(&mut e, &mut req, item, named, FUEL_BAY_ID, &clock);
    if (owner_signs) access::verify_owner(&e, &mut req, &cap);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    e.complete_request(req);

    clock.destroy_for_testing();
    other.do!(|record| ts::return_immutable(record));
    ts::return_immutable(held);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(e);
}

#[test]
fun deposit_fuel_item_burns_item_into_bay() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = fuelled_unit(&mut scenario, 5);
    let fuel = default_fuel(&mut scenario);

    burn_fuel(&mut scenario, e_id, fuel, fuel, 3 * grid_scenario::kg(), true, true);

    let deposited = event::events_by_type<inventory::FuelItemDeposited>();
    assert!(deposited.length() == 1);
    let (_, key, quantity, entity_id, fuel_bay_id) = deposited[0].fuel_item_deposited_fields();
    assert!(key.type_id() == 7 && quantity == 3 * grid_scenario::kg());
    assert!(entity_id == e_id && fuel_bay_id == FUEL_BAY_ID);
    let added = event::events_by_type<grid_fuel::FuelAdded>();
    let (_, bay, fuel_type, amount, _, _, _, _, _) = added[0].fuel_added_fields();
    assert!(bay == FUEL_BAY_ID && fuel_type == 7 && amount == 3 * grid_scenario::kg());

    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    assert!(inventory::balance_of(&e, MODULE_ID, key) == 2 * grid_scenario::kg());
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::EWrongVariant)]
fun deposit_fuel_item_with_other_variant_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = fuelled_unit(&mut scenario, 5);
    let fuel = default_fuel(&mut scenario);
    let other = grid_scenario::fuel_variant(
        &mut scenario,
        7,
        80_000_000_000,
        14_000_000_000,
        5_000_000_000,
        0,
    );
    burn_fuel(&mut scenario, e_id, fuel, other, 3 * grid_scenario::kg(), true, true);
    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedSponsor)]
fun deposit_fuel_item_without_sponsor_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = fuelled_unit(&mut scenario, 5);
    let fuel = default_fuel(&mut scenario);
    burn_fuel(&mut scenario, e_id, fuel, fuel, 3 * grid_scenario::kg(), false, true);
    abort
}

#[test, expected_failure(abort_code = power::fuel_properties::ENotMass)]
fun deposit_fuel_item_of_counted_item_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = fuelled_unit(&mut scenario, 5);
    bridge_in(&mut scenario, e_id, OWNER, b"bridge_in", FUEL, 3, VOL);
    let plain = variant_for(&mut scenario, tenant(), FUEL, VOL);
    burn_fuel(&mut scenario, e_id, plain, plain, 3, true, true);
    abort
}

/// The sponsor alone cannot load the fuel: the owner must sign the burn.
#[test, expected_failure(abort_code = request::EWrongRequirementType)]
fun deposit_fuel_item_without_owner_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = fuelled_unit(&mut scenario, 5);
    let fuel = default_fuel(&mut scenario);
    burn_fuel(&mut scenario, e_id, fuel, fuel, 3 * grid_scenario::kg(), true, false);
    abort
}

// === deposit_fuel_item by a manifest member ===

/// OWNER's fuelled unit with a `member_withdraw` action (no owner cap in it),
/// PLAYER's character on a "members" manifest that OWNER authors and attaches
/// as the main one. Returns (unit, fuel, members, character).
fun member_unit(scenario: &mut ts::Scenario): (ID, ID, ID, ID) {
    setup(scenario);
    let e_id = fuelled_unit(scenario, 5);
    let fuel = default_fuel(scenario);
    let any = option::none();
    let withdraw = inventory::withdraw_requirement(MODULE_ID, any, any, any, any);
    owner_enable(scenario, e_id, OWNER, b"member_withdraw", action::new(vector[withdraw]));

    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut character = claim(&mut registry, &acl, 2, scenario.ctx());
    let mut req = character.mint_access(PLAYER, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    character.complete_request(req);
    let character_id = character.id();
    character.share();
    ts::return_shared(acl);
    ts::return_shared(registry);

    let members_id = owner_manifest(scenario, b"members", vector[character_id]);
    ts::next_tx(scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let m = ts::take_shared_by_id<Manifest>(scenario, members_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(scenario, m.cap_id());
    let mut req = access::attach_manifest(&mut e, &m, &manifest_cap, scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, manifest_cap);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(m);
    ts::return_shared(e);
    (e_id, fuel, members_id, character_id)
}

/// OWNER authors manifest `name` listing `characters` and keeps its cap.
fun owner_manifest(scenario: &mut ts::Scenario, name: vector<u8>, characters: vector<ID>): ID {
    ts::next_tx(scenario, OWNER);
    let manifest_cap = manifest::new(string::utf8(name), scenario.ctx());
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

/// PLAYER, game-sponsored, takes `qty` of the unit's fuel out (`CargoOut`) and
/// burns it into the bay (`Refuel`), proving both with their character on
/// `proof`.
fun member_burns_fuel(
    scenario: &mut ts::Scenario,
    e_id: ID,
    fuel: ID,
    proof: ID,
    character_id: ID,
    qty: u64,
) {
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, PLAYER);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let character = ts::take_shared_by_id<Entity>(scenario, character_id);
    let m = ts::take_shared_by_id<Manifest>(scenario, proof);
    let character_cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let held = ts::take_immutable_by_id<Variant>(scenario, fuel);
    let clock = clock::create_for_testing(scenario.ctx());

    let mut req = e.interact(string::utf8(b"member_withdraw"), scenario.ctx());
    let item = inventory::withdraw(&mut e, &mut req, held.key(), qty, scenario.ctx());
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::resolve(&e, &mut req);
    m.verify_character(&mut req, &character, &character_cap);
    e.complete_request(req);

    let mut req = e.interact(string::utf8(b"deposit_fuel"), scenario.ctx());
    inventory::deposit_fuel_item(&mut e, &mut req, item, &held, FUEL_BAY_ID, &clock);
    access::resolve(&e, &mut req);
    m.verify_character(&mut req, &character, &character_cap);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    e.complete_request(req);

    clock.destroy_for_testing();
    ts::return_immutable(held);
    ts::return_to_sender(scenario, character_cap);
    ts::return_shared(acl);
    ts::return_shared(m);
    ts::return_shared(character);
    ts::return_shared(e);
}

#[test]
fun main_manifest_member_burns_fuel_item() {
    let mut scenario = ts::begin(ADMIN);
    let (e_id, fuel, members_id, character_id) = member_unit(&mut scenario);
    member_burns_fuel(&mut scenario, e_id, fuel, members_id, character_id, 3 * grid_scenario::kg());

    let deposited = event::events_by_type<inventory::FuelItemDeposited>();
    assert!(deposited.length() == 1);
    let (_, key, quantity, entity_id, fuel_bay_id) = deposited[0].fuel_item_deposited_fields();
    assert!(quantity == 3 * grid_scenario::kg());
    assert!(entity_id == e_id && fuel_bay_id == FUEL_BAY_ID);

    ts::next_tx(&mut scenario, PLAYER);
    let e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    assert!(inventory::balance_of(&e, MODULE_ID, key) == 2 * grid_scenario::kg());
    ts::return_shared(e);
    scenario.end();
}

/// A `Refuel` rule naming another manifest beats the main one: the member can
/// take the fuel out (`CargoOut` still follows the main manifest) but not burn it.
#[test, expected_failure(abort_code = manifest::EWrongManifest)]
fun refuel_rule_stops_main_member_burning_fuel_item() {
    let mut scenario = ts::begin(ADMIN);
    let (e_id, fuel, members_id, character_id) = member_unit(&mut scenario);
    let haulers_id = owner_manifest(&mut scenario, b"haulers", vector[]);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let m = ts::take_shared_by_id<Manifest>(&scenario, haulers_id);
    let manifest_cap = ts::take_from_sender_by_id<ManifestCap>(&scenario, m.cap_id());
    let mut req = access::set_list_rule<Refuel>(
        &mut e,
        option::none(),
        &m,
        &manifest_cap,
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(&scenario, manifest_cap);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(m);
    ts::return_shared(e);

    member_burns_fuel(&mut scenario, e_id, fuel, members_id, character_id, 3 * grid_scenario::kg());
    abort
}

/// Burn 3 kg of a made-up `Item` of `key` from `source` into the fuel bay, naming
/// `record`. For checks that abort before the item's source is used.
fun burn_made_up_item(
    scenario: &mut ts::Scenario,
    e_id: ID,
    record: ID,
    key: VariantKey,
    source: ID,
) {
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let fuel = ts::take_immutable_by_id<Variant>(scenario, record);
    let clock = clock::create_for_testing(scenario.ctx());
    let qty = 3 * grid_scenario::kg();
    let item = item::new_for_testing(
        key,
        qty,
        fuel.unit_volume(),
        fuel.decimals(),
        source,
        scenario.ctx(),
    );
    let mut req = e.interact(string::utf8(b"deposit_fuel"), scenario.ctx());
    inventory::deposit_fuel_item(&mut e, &mut req, item, &fuel, FUEL_BAY_ID, &clock);
    abort
}

/// An item from an entity that is not docked here cannot fuel this entity.
#[test, expected_failure(abort_code = entity::ENotDocked)]
fun deposit_fuel_item_from_undocked_entity_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = fuelled_unit(&mut scenario, 5);
    let fuel = default_fuel(&mut scenario);
    let elsewhere = object::id_from_address(@0x99);
    burn_made_up_item(&mut scenario, e_id, fuel, variant::new_key(tenant(), 7, 0), elsewhere);
    abort
}

/// An item of another tenant cannot fuel this entity.
#[test, expected_failure(abort_code = inventory::EWrongTenant)]
fun deposit_fuel_item_of_other_tenant_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = fuelled_unit(&mut scenario, 5);
    let fuel = default_fuel(&mut scenario);
    let key = variant::new_key(string::utf8(b"OTHER"), 7, 0);
    burn_made_up_item(&mut scenario, e_id, fuel, key, e_id);
    abort
}

// === Builder property gate ===
// This module stands in for a builder package: it defines its own requirement,
// checks an item's variant property, then deposits that same item.

#[error(code = 100)]
const EGateBelowMin: vector<u8> = b"Item property is below the gate's minimum";
#[error(code = 101)]
const EGateWrongVariant: vector<u8> = b"Variant record is not the item's variant";

const ORE: u64 = 777;
const HARDNESS: u32 = 12;

/// A builder's rule: accept only items whose `property_id` is at least `min` (at 1e9).
public struct MinProperty has drop {
    property_id: u32,
    min: u64,
}

/// The builder's requirement type; only this module can satisfy it.
public struct Gate(MinProperty) has drop;

fun gate_requirement(property_id: u32, min: u64): Requirement {
    requirement::from_config(option::none(), Gate(MinProperty { property_id, min }))
}

/// Builder handler, declared just before `Deposit` in the action: check `item` is
/// `record`'s variant and meets the rule, then deposit that same `item`.
fun gated_deposit(e: &mut Entity, req: &mut Request, item: Item, record: &Variant) {
    let (rule, frame) = req.take_next(internal::permit<Gate>());
    let mut config = bcs::new(rule.data());
    let property_id = config.peel_u32();
    let min = config.peel_u64();
    assert!(item.key() == record.key(), EGateWrongVariant);
    assert!(record.value_u64(property_id).destroy_or!(0) >= min, EGateBelowMin);
    frame.destroy_empty_frame();
    inventory::deposit(e, req, item);
}

/// A mass ore variant with `hardness` (at 1e9), registered in the test tenant.
fun ore(scenario: &mut ts::Scenario, variant_id: u64, hardness: u128): ID {
    ts::next_tx(scenario, ADMIN);
    if (!ts::has_most_recent_shared<VariantRegistry>()) {
        variant::init_for_testing(scenario.ctx());
        ts::next_tx(scenario, ADMIN);
    };
    let mut variants = ts::take_shared<VariantRegistry>(scenario);
    let id = variants.register_for_testing(
        tenant(),
        ORE,
        variant_id,
        variant::mass(),
        1,
        vector[HARDNESS],
        vector[hardness],
        vector[false],
    );
    ts::return_shared(variants);
    id
}

/// A powered storage unit with a `gated_deposit` action (hardness >= 30) and 1 kg
/// each of a hard (50) and a soft (10) ore. Returns `(entity, hard, soft)`.
fun gated_unit(scenario: &mut ts::Scenario): (ID, ID, ID) {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let e = build_entity_with_inventory(scenario, &mut registry, &acl, 1, OWNER, 1_000);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    configure_default_actions(scenario, e_id, OWNER);
    power_inventory(scenario, e_id, OWNER);
    let any = option::none();
    owner_enable(
        scenario,
        e_id,
        OWNER,
        b"gated_deposit",
        action::new(vector[
            access_cap::owner_requirement(),
            gate_requirement(HARDNESS, 30_000_000_000),
            inventory::deposit_requirement(MODULE_ID, any, any, any, any),
        ]),
    );
    let hard = ore(scenario, 1, 50_000_000_000);
    let soft = ore(scenario, 2, 10_000_000_000);
    let kg = grid_scenario::kg();
    bridge_in_record(scenario, e_id, OWNER, b"bridge_in", hard, kg);
    bridge_in_record(scenario, e_id, OWNER, b"bridge_in", soft, kg);
    (e_id, hard, soft)
}

/// The owner withdraws 1 kg of `stock`, then puts it back through
/// `gated_deposit`, presenting `record` as its variant.
fun gate_flow(scenario: &mut ts::Scenario, e_id: ID, stock: ID, record: ID) {
    ts::next_tx(scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let held = ts::take_immutable_by_id<Variant>(scenario, stock);
    let other = if (record != stock)
        option::some(ts::take_immutable_by_id<Variant>(scenario, record)) else option::none();
    let presented = other.borrow_with_default(&held);
    let clock = clock::create_for_testing(scenario.ctx());

    let mut req = e.interact(string::utf8(b"withdraw"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    let item = inventory::withdraw(
        &mut e,
        &mut req,
        held.key(),
        grid_scenario::kg(),
        scenario.ctx(),
    );
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);

    let mut req = e.interact(string::utf8(b"gated_deposit"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    gated_deposit(&mut e, &mut req, item, presented);
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);

    clock.destroy_for_testing();
    other.do!(|record| ts::return_immutable(record));
    ts::return_immutable(held);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

#[test]
fun builder_gate_accepts_item_meeting_property() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (e_id, hard, _) = gated_unit(&mut scenario);

    gate_flow(&mut scenario, e_id, hard, hard);
    // Events are per transaction: read them before the next one.
    assert!(event::events_by_type<item::ItemDeposited>().length() == 1);

    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let key = variant::new_key(tenant(), ORE, 1);
    assert!(inventory::balance_of(&e, MODULE_ID, key) == grid_scenario::kg());
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = EGateBelowMin)]
fun builder_gate_refuses_item_below_property() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (e_id, _, soft) = gated_unit(&mut scenario);
    gate_flow(&mut scenario, e_id, soft, soft);
    abort
}

/// Presenting a hard ore's record for a soft ore item can't get it through.
#[test, expected_failure(abort_code = EGateWrongVariant)]
fun builder_gate_refuses_another_variants_record() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (e_id, hard, soft) = gated_unit(&mut scenario);
    gate_flow(&mut scenario, e_id, soft, hard);
    abort
}

// === Rules pinned to a variant ===

/// `gated_unit` plus an owner-gated `action` whose item rule admits only `ORE`
/// variant 1 (the hard ore).
fun unit_with_hard_ore_rule(scenario: &mut ts::Scenario, action: vector<u8>, deposit: bool): ID {
    let (e_id, _, _) = gated_unit(scenario);
    let (ore, hard, any) = (option::some(ORE), option::some(1), option::none());
    let rule = if (deposit) inventory::deposit_requirement(MODULE_ID, ore, hard, any, any)
    else inventory::withdraw_requirement(MODULE_ID, ore, hard, any, any);
    owner_enable(
        scenario,
        e_id,
        OWNER,
        action,
        action::new(vector[access_cap::owner_requirement(), rule]),
    );
    e_id
}

/// The owner withdraws 1 kg of `ORE` variant `variant_id` through `action`.
fun withdraw_ore(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    cap: &AccessCap,
    action: vector<u8>,
    variant_id: u64,
): Item {
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, cap);
    let key = variant::new_key(tenant(), ORE, variant_id);
    let item = inventory::withdraw(e, &mut req, key, grid_scenario::kg(), scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(e, &mut req, &clock);
    access::verify_owner(e, &mut req, cap);
    clock.destroy_for_testing();
    e.complete_request(req);
    item
}

#[test]
fun withdraw_rule_pinned_to_variant_releases_it() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = unit_with_hard_ore_rule(&mut scenario, b"withdraw_hard", false);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);

    let item = withdraw_ore(&mut scenario, &mut e, &cap, b"withdraw_hard", 1);
    assert!(item.key() == variant::new_key(tenant(), ORE, 1));
    assert!(inventory::balance_of(&e, MODULE_ID, item.key()) == 0);
    deposit(&mut scenario, &mut e, &cap, b"deposit", item);

    ts::return_to_sender(&scenario, cap);
    ts::return_shared(e);
    scenario.end();
}

/// A withdraw rule pinned to the hard ore can't release the soft one, though it
/// is the same type.
#[test, expected_failure(abort_code = inventory::EItemVariantNotAllowed)]
fun withdraw_rule_pinned_to_variant_refuses_another_variant_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = unit_with_hard_ore_rule(&mut scenario, b"withdraw_hard", false);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let _item = withdraw_ore(&mut scenario, &mut e, &cap, b"withdraw_hard", 2);
    abort
}

/// Every entry of a batch must be the pinned variant.
#[test, expected_failure(abort_code = inventory::EItemVariantNotAllowed)]
fun deposit_batch_rule_pinned_to_variant_refuses_another_variant_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let e_id = unit_with_hard_ore_rule(&mut scenario, b"deposit_hard", true);
    ts::next_tx(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let hard = withdraw_ore(&mut scenario, &mut e, &cap, b"withdraw", 1);
    let soft = withdraw_ore(&mut scenario, &mut e, &cap, b"withdraw", 2);
    deposit_batch(&mut scenario, &mut e, &cap, b"deposit_hard", vector[hard, soft]);
    abort
}

#[test, expected_failure(abort_code = inventory::EVariantWithoutType)]
fun rule_with_variant_but_no_type_aborts() {
    let _rule = inventory::withdraw_requirement(
        MODULE_ID,
        option::none(),
        option::some(1),
        option::none(),
        option::none(),
    );
    abort
}

// === Deprecated install_many / migrate_many ===

#[test]
fun install_many_and_migrate_many_close_their_requests() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let from_id = share_grid_entity(&mut scenario, 1, b"test");
    let to_id = share_grid_entity(&mut scenario, 2, b"test");

    ts::next_tx(&mut scenario, ADMIN);
    let mut from = ts::take_shared_by_id<Entity>(&scenario, from_id);
    let mut to = ts::take_shared_by_id<Entity>(&scenario, to_id);
    let acl = take_acl(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let ids = vector[0x300, 0x301];
    inventory::install_many(
        &mut from,
        ids,
        vector[TYPE_ID, TYPE_ID],
        vector[option::none(), option::none()],
        vector[1000, 2000],
        vector[DRAW, DRAW],
        vector[true, false],
        vector[0, 0],
        vector[0, 0],
        vector[true, false],
        &acl,
        &clock,
        scenario.ctx(),
    );
    inventory::migrate_many(&mut from, &mut to, ids, &acl, &clock, scenario.ctx());

    assert!(!from.has_component(0x300) && !from.has_component(0x301));
    assert!(inventory::inventory(&to, 0x301).capacity() == 2000);
    assert!(power_grid::power_grid(&to).modules().length() == 2);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
    scenario.end();
}

// === uninstall_batch ===

fun uninstall_batch_as(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    component_ids: vector<u64>,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = inventory::uninstall_batch(&mut entity, component_ids, &clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// Each Inventory leaves the entity and grid, and emits its teardown events in input order.
#[test]
fun uninstall_batch_destroys_each_inventory() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let (entity_id, _) = stocked_pair(&mut scenario);
    install_batch_as(&mut scenario, ADMIN, entity_id, vector[0x300, 0x301]);
    let ids = vector[0x301, MODULE_ID, 0x300];

    uninstall_batch_as(&mut scenario, ADMIN, entity_id, ids);

    let torn_down = event::events_by_type<inventory::InventoryUninstalled>();
    assert!(torn_down.length() == 3);
    3u64.do!(|i| {
        let (e_id, component_id, used_before, balance_count, _) = inventory::uninstalled_fields(
            &torn_down[i],
        );
        assert!(e_id == entity_id && component_id == ids[i]);
        let stocked = component_id == MODULE_ID;
        assert!((used_before == 200) == stocked && (balance_count == 1) == stocked);
    });
    let destroyed = event::events_by_type<item::ItemsDestroyed>();
    assert!(destroyed.length() == 1);
    let (_, component_id, _, _) = item::items_destroyed_fields(&destroyed[0]);
    assert!(component_id == MODULE_ID);

    ts::next_tx(&mut scenario, ADMIN);
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    ids.do!(|id| {
        assert!(!entity.has_component(id));
        assert!(!power_grid::power_grid(&entity).is_module_connected(id));
    });
    ts::return_shared(entity);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::ENoInventories)]
fun uninstall_batch_empty_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let entity_id = share_grid_entity(&mut scenario, 1, b"test");
    uninstall_batch_as(&mut scenario, ADMIN, entity_id, vector[]);

    abort
}

#[test, expected_failure(abort_code = inventory::EComponentMissing)]
fun uninstall_batch_missing_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let entity_id = share_grid_entity(&mut scenario, 1, b"test");
    install_batch_as(&mut scenario, ADMIN, entity_id, vector[0x300]);
    uninstall_batch_as(&mut scenario, ADMIN, entity_id, vector[0x300, 0x999]);

    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedAdmin)]
fun uninstall_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let entity_id = share_grid_entity(&mut scenario, 1, b"test");
    install_batch_as(&mut scenario, ADMIN, entity_id, vector[0x300]);
    uninstall_batch_as(&mut scenario, OWNER, entity_id, vector[0x300]);

    abort
}

// === Batched bridge ===

/// Owner signs a bridge-in of `quantities[i]` of the frozen variant
/// `record_ids[i]` for each `i`, as one batch through `action`. The gas sponsor
/// is `ADMIN`.
fun bridge_in_batch(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    action: vector<u8>,
    record_ids: vector<ID>,
    quantities: vector<u64>,
) {
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    // A returned immutable can't be taken again in the same tx, so take each
    // record once even when the batch repeats it.
    let mut unique = vector<ID>[];
    record_ids.do_ref!(|id| if (!unique.contains(id)) unique.push_back(*id));
    let records = unique.map_ref!(|id| ts::take_immutable_by_id<Variant>(scenario, *id));
    let mut batch = inventory::new_bridge_in_batch();
    record_ids.length().do!(|i| {
        let (_, j) = unique.index_of(&record_ids[i]);
        inventory::add_bridge_in(&mut batch, &records[j], quantities[i]);
    });
    records.destroy!(|record| ts::return_immutable(record));
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::game_item_to_chain_inventory_batch(&mut e, &mut req, batch);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::verify_owner(&e, &mut req, &cap);
    clock.destroy_for_testing();
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(e);
}

/// Owner signs a bridge-out of `quantities[i]` of `key_of(type_ids[i])` for each
/// `i`, as one batch through `action`. The gas sponsor is `ADMIN`.
fun bridge_out_batch(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    action: vector<u8>,
    type_ids: vector<u64>,
    quantities: vector<u64>,
) {
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let mut req = e.interact(string::utf8(action), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    let keys = type_ids.map!(|type_id| key_of(type_id));
    inventory::chain_item_to_game_inventory_batch(&mut e, &mut req, keys, quantities);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    let clock = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(&mut e, &mut req, &clock);
    access::verify_owner(&e, &mut req, &cap);
    clock.destroy_for_testing();
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(e);
}

/// `owner` signs and pays: unlike `ts::next_tx`, this drops a sponsor carried
/// over from an earlier sponsored tx.
fun next_tx_owner_signs_and_pays(scenario: &mut ts::Scenario, owner: address) {
    let epoch = scenario.ctx().epoch();
    let timestamp = scenario.ctx().epoch_timestamp_ms();
    let rgp = scenario.ctx().reference_gas_price();
    let builder = ts::ctx_builder_from_sender(owner)
        .set_epoch(epoch)
        .set_epoch_timestamp(timestamp)
        .set_reference_gas_price(rgp);
    ts::next_with_context(scenario, builder);
}

/// A bridge batch entry is `(key_of(type_id), quantity, balance_after, used_after)`.
fun assert_bridged(
    entry: &item::BridgedBalance,
    type_id: u64,
    quantity: u64,
    balance_after: u64,
    used_after: u64,
) {
    let (key, q, bal, used) = item::bridged_balance_fields(entry);
    assert!(key == key_of(type_id) && q == quantity);
    assert!(bal == balance_after && used == used_after);
}

/// Owner adds action `name`: the owner check plus `item_req`.
fun owner_enable_item_action(
    scenario: &mut ts::Scenario,
    e_id: ID,
    name: vector<u8>,
    item_req: Requirement,
) {
    owner_enable(
        scenario,
        e_id,
        OWNER,
        name,
        action::new(vector[access_cap::owner_requirement(), item_req]),
    );
}

#[test]
fun batch_bridge_in_and_out_round_trip() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario); // FUEL 10, used 20
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    let lens_id = variant_for(&mut scenario, tenant(), LENS, VOL);

    // A repeated variant is applied in order, so its `balance_after` steps up.
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_in",
        vector[fuel_id, lens_id, fuel_id],
        vector[5, 3, 2],
    );
    let minted = event::events_by_type<item::ItemsMinted>();
    assert!(minted.length() == 1);
    let (entity_id, component_id, batch_index, batch_count, entries) = item::items_minted_fields(
        &minted[0],
    );
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(batch_index == 0 && batch_count == 1 && entries.length() == 3);
    assert_bridged(&entries[0], FUEL, 5, 15, 30);
    assert_bridged(&entries[1], LENS, 3, 3, 36);
    assert_bridged(&entries[2], FUEL, 2, 17, 40);
    assert!(event::events_by_type<item::ItemMinted>().is_empty());

    // Burning a whole stack drops it.
    bridge_out_batch(&mut scenario, e_id, OWNER, b"bridge_out", vector[LENS, FUEL], vector[3, 7]);
    let burned = event::events_by_type<item::ItemsBurned>();
    assert!(burned.length() == 1);
    let (entity_id, component_id, batch_index, batch_count, entries) = item::items_burned_fields(
        &burned[0],
    );
    assert!(entity_id == e_id && component_id == MODULE_ID);
    assert!(batch_index == 0 && batch_count == 1 && entries.length() == 2);
    assert_bridged(&entries[0], LENS, 3, 0, 34);
    assert_bridged(&entries[1], FUEL, 7, 10, 20);
    assert!(event::events_by_type<item::ItemBurned>().is_empty());

    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    assert!(inv(&e).used() == 20);
    assert!(inv(&e).items().balance(key_of(FUEL)) == 10);
    assert!(inv(&e).items().balance_count() == 1);
    ts::return_shared(e);
    scenario.end();
}

#[test, expected_failure(abort_code = inventory::EEmptyBatch)]
fun bridge_in_batch_empty_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    bridge_in_batch(&mut scenario, e_id, OWNER, b"bridge_in", vector[], vector[]);

    abort
}

#[test, expected_failure(abort_code = inventory::EEmptyBatch)]
fun bridge_out_batch_empty_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    bridge_out_batch(&mut scenario, e_id, OWNER, b"bridge_out", vector[], vector[]);

    abort
}

#[test, expected_failure(abort_code = inventory::EBatchLengthMismatch)]
fun bridge_out_batch_length_mismatch_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    bridge_out_batch(&mut scenario, e_id, OWNER, b"bridge_out", vector[FUEL], vector[1, 1]);

    abort
}

/// One requirement's max bounds the batch's total, even when every item fits.
#[test, expected_failure(abort_code = inventory::EQuantityAboveMax)]
fun bridge_in_batch_total_over_rule_max_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let any = option::none();
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_in_small",
        inventory::bridge_in_requirement(MODULE_ID, any, any, any, option::some(5)),
    );
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_in_small",
        vector[fuel_id, fuel_id],
        vector[3, 3],
    );

    abort
}

#[test, expected_failure(abort_code = inventory::EQuantityAboveMax)]
fun bridge_out_batch_total_over_rule_max_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let any = option::none();
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_out_small",
        inventory::bridge_out_requirement(MODULE_ID, any, any, any, option::some(5)),
    );
    bridge_out_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_out_small",
        vector[FUEL, FUEL],
        vector[3, 3],
    );

    abort
}

/// The total stops at the rule's max, so a huge entry aborts with the named
/// error instead of overflowing the sum.
#[test, expected_failure(abort_code = inventory::EQuantityAboveMax)]
fun bridge_out_batch_huge_entry_aborts_above_max_not_overflow() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let any = option::none();
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_out_small",
        inventory::bridge_out_requirement(MODULE_ID, any, any, any, option::some(5)),
    );
    bridge_out_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_out_small",
        vector[FUEL, FUEL],
        vector[5, std::u64::max_value!()],
    );

    abort
}

/// The rule's min applies to every entry: small items can't add up to it.
#[test, expected_failure(abort_code = inventory::EQuantityBelowMin)]
fun bridge_in_batch_entry_under_rule_min_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let any = option::none();
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_in_large",
        inventory::bridge_in_requirement(MODULE_ID, any, any, option::some(4), any),
    );
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_in_large",
        vector[fuel_id, fuel_id, fuel_id, fuel_id],
        vector[1, 1, 1, 1],
    );

    abort
}

#[test, expected_failure(abort_code = inventory::EQuantityBelowMin)]
fun bridge_out_batch_entry_under_rule_min_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let any = option::none();
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_out_large",
        inventory::bridge_out_requirement(MODULE_ID, any, any, option::some(4), any),
    );
    bridge_out_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_out_large",
        vector[FUEL, FUEL, FUEL, FUEL],
        vector[1, 1, 1, 1],
    );

    abort
}

/// Every entry at the rule's min bridges, in both directions.
#[test]
fun bridge_batch_entries_at_rule_min_succeed() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario); // FUEL 10, used 20
    let any = option::none();
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_in_large",
        inventory::bridge_in_requirement(MODULE_ID, any, any, option::some(4), any),
    );
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_out_large",
        inventory::bridge_out_requirement(MODULE_ID, any, any, option::some(4), any),
    );
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_in_large",
        vector[fuel_id, fuel_id],
        vector[4, 4],
    );
    bridge_out_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_out_large",
        vector[FUEL, FUEL],
        vector[4, 4],
    );

    ts::next_tx(&mut scenario, OWNER);
    let e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    assert!(inv(&e).items().balance(key_of(FUEL)) == 10);
    ts::return_shared(e);
    scenario.end();
}

/// Every entry must pass the rule's type, not just the first.
#[test, expected_failure(abort_code = inventory::EItemTypeNotAllowed)]
fun bridge_in_batch_entry_wrong_type_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let any = option::none();
    owner_enable_item_action(
        &mut scenario,
        e_id,
        b"bridge_fuel",
        inventory::bridge_in_requirement(MODULE_ID, option::some(FUEL), any, any, any),
    );
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    let lens_id = variant_for(&mut scenario, tenant(), LENS, VOL);
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_fuel",
        vector[fuel_id, lens_id],
        vector[1, 1],
    );

    abort
}

/// A variant registered under another tenant cannot ride along in a batch.
#[test, expected_failure(abort_code = inventory::EWrongTenant)]
fun bridge_in_batch_other_tenant_variant_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    let other_id = variant_for(&mut scenario, string::utf8(b"OTHER"), FUEL, VOL);
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_in",
        vector[fuel_id, other_id],
        vector[1, 1],
    );

    abort
}

/// Capacity is checked against the whole batch: each entry fits on its own.
#[test, expected_failure(abort_code = inventory::EOverCapacity)]
fun bridge_in_batch_over_capacity_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario); // capacity 1000, used 20
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    let lens_id = variant_for(&mut scenario, tenant(), LENS, VOL);
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_in",
        vector[fuel_id, lens_id],
        vector[300, 300], // 20 + 600 + 600 > 1000
    );

    abort
}

/// Entries burn in order, so a repeated key cannot take more than the stack.
#[test, expected_failure(abort_code = item::EInsufficientQuantity)]
fun bridge_out_batch_over_balance_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    bridge_out_batch(&mut scenario, e_id, OWNER, b"bridge_out", vector[FUEL, FUEL], vector[6, 6]);

    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedSponsor)]
fun bridge_in_batch_by_owner_without_sponsor_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);

    next_tx_owner_signs_and_pays(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let acl = take_acl(&scenario);
    let fuel = ts::take_immutable_by_id<Variant>(&scenario, fuel_id);
    let mut batch = inventory::new_bridge_in_batch();
    inventory::add_bridge_in(&mut batch, &fuel, 1);
    inventory::add_bridge_in(&mut batch, &fuel, 1);
    let mut req = e.interact(string::utf8(b"bridge_in"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::game_item_to_chain_inventory_batch(&mut e, &mut req, batch);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());

    abort
}

#[test, expected_failure(abort_code = admin_service::EUnauthorizedSponsor)]
fun bridge_out_batch_by_owner_without_sponsor_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);

    next_tx_owner_signs_and_pays(&mut scenario, OWNER);
    let mut e = ts::take_shared_by_id<Entity>(&scenario, e_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let acl = take_acl(&scenario);
    let mut req = e.interact(string::utf8(b"bridge_out"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    inventory::chain_item_to_game_inventory_batch(
        &mut e,
        &mut req,
        vector[key_of(FUEL), key_of(FUEL)],
        vector[1, 1],
    );
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());

    abort
}

/// The batch still pushes the online requirement: an offline unit can't bridge in.
#[test, expected_failure(abort_code = grid_load::ENoGrant)]
fun bridge_in_batch_without_power_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    set_desired(&mut scenario, e_id, OWNER, false);
    bridge_in_batch(&mut scenario, e_id, OWNER, b"bridge_in", vector[fuel_id], vector[1]);

    abort
}

/// Nor bridge out.
#[test, expected_failure(abort_code = grid_load::ENoGrant)]
fun bridge_out_batch_without_power_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    set_desired(&mut scenario, e_id, OWNER, false);
    bridge_out_batch(&mut scenario, e_id, OWNER, b"bridge_out", vector[FUEL], vector[1]);

    abort
}

/// A zero entry aborts even when the batch total is non-zero.
#[test, expected_failure(abort_code = item::EZeroQuantity)]
fun bridge_in_batch_zero_entry_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let e_id = entity_with_ten_fuel(&mut scenario);
    let fuel_id = variant_for(&mut scenario, tenant(), FUEL, VOL);
    bridge_in_batch(
        &mut scenario,
        e_id,
        OWNER,
        b"bridge_in",
        vector[fuel_id, fuel_id],
        vector[4, 0],
    );

    abort
}
