#[test_only]
module power::fuel_batch_tests;

use core::entity::Entity;
use power::{
    grid_fuel,
    grid_scenario::{
        admin,
        bay_fuel,
        fuel_bay_id,
        fuel_capacity,
        install_fuel,
        install_fuel_bays,
        install_fuel_in_state,
        kg,
        migrate_fuel_bays,
        owner,
        set_fuel_bays,
        settled_fuel,
        setup_empty_grid,
        setup_empty_grid_in_tenant,
        setup_entity,
        starting_fuel,
        stashed_fuel,
        uninstall_fuel_bays,
    },
    power_grid::{Self, FuelBayState}
};
use sui::{clock::{Self, Clock}, test_scenario as ts};

const BAY_2: u64 = 9_002;
const BAY_3: u64 = 9_003;

fun capacity(): u64 { fuel_capacity() * kg() }

fun bay_states(scenario: &mut ts::Scenario, entity_id: ID, ids: vector<u64>): vector<FuelBayState> {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let states = ids.map!(|id| power_grid::fuel_bay_state(&entity, id));
    ts::return_shared(entity);
    states
}

fun connected(scenario: &mut ts::Scenario, entity_id: ID, id: u64): bool {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let connected = power_grid::is_fuel_bay_connected(&entity, id);
    ts::return_shared(entity);
    connected
}

/// Grid entity 1: bay `fuel_bay_id()` online with the starting fuel, and empty offline `BAY_2`.
fun stocked(scenario: &mut ts::Scenario, clock: &Clock): ID {
    core::test_helpers::setup(scenario);
    let entity_id = setup_entity(scenario, vector[], vector[], clock);
    install_fuel(scenario, entity_id, BAY_2, fuel_capacity(), clock);
    entity_id
}

// === install_batch ===

/// A batch leaves the bays in the same state as the same bays installed one by one.
#[test]
fun install_batch_matches_singles() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let singles = setup_empty_grid(&mut scenario, 1, &clock);
    let batch = setup_empty_grid(&mut scenario, 2, &clock);
    let ids = vector[BAY_2, BAY_3];
    let capacities = vector[capacity(), 2 * capacity()];
    let onlines = vector[true, false];

    2u64.do!(
        |i| install_fuel_in_state(
            &mut scenario,
            singles,
            ids[i],
            capacities[i],
            onlines[i],
            &clock,
        ),
    );
    install_fuel_bays(&mut scenario, admin(), batch, ids, capacities, onlines, &clock);

    assert!(bay_states(&mut scenario, singles, ids) == bay_states(&mut scenario, batch, ids));

    clock.destroy_for_testing();
    scenario.end();
}

/// Uninstalled bays stash their fuel; a batch install takes it back.
#[test]
fun uninstall_batch_stashes_and_install_batch_restores() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    let ids = vector[BAY_2, fuel_bay_id()];

    uninstall_fuel_bays(&mut scenario, admin(), entity_id, ids, &clock);

    ids.do!(|id| assert!(!connected(&mut scenario, entity_id, id)));
    assert!(
        stashed_fuel(&mut scenario, entity_id, fuel_bay_id()).destroy_some().quantity() == starting_fuel(),
    );
    assert!(settled_fuel(&mut scenario, entity_id) == 0);

    install_fuel_bays(
        &mut scenario,
        admin(),
        entity_id,
        ids,
        vector[capacity(), capacity()],
        vector[false, true],
        &clock,
    );

    assert!(stashed_fuel(&mut scenario, entity_id, fuel_bay_id()).is_none());
    assert!(bay_fuel(&mut scenario, entity_id, fuel_bay_id()).quantity() == starting_fuel());
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::ENoFuelBays)]
fun install_batch_empty_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    install_fuel_bays(&mut scenario, admin(), entity_id, vector[], vector[], vector[], &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::ELengthMismatch)]
fun install_batch_length_mismatch_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    install_fuel_bays(
        &mut scenario,
        admin(),
        entity_id,
        vector[BAY_2, BAY_3],
        vector[capacity()],
        vector[true, true],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelOverCapacity)]
fun install_batch_stash_over_capacity_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    uninstall_fuel_bays(&mut scenario, admin(), entity_id, vector[fuel_bay_id()], &clock);
    install_fuel_bays(
        &mut scenario,
        admin(),
        entity_id,
        vector[fuel_bay_id()],
        vector[1],
        vector[false],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun install_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    install_fuel_bays(
        &mut scenario,
        owner(),
        entity_id,
        vector[BAY_2],
        vector[capacity()],
        vector[false],
        &clock,
    );

    abort
}

// === uninstall_batch ===

#[test, expected_failure(abort_code = grid_fuel::ENoFuelBays)]
fun uninstall_batch_empty_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    uninstall_fuel_bays(&mut scenario, admin(), entity_id, vector[], &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayNotConnected)]
fun uninstall_batch_unknown_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    uninstall_fuel_bays(&mut scenario, admin(), entity_id, vector[BAY_2, BAY_3], &clock);

    abort
}

#[test, expected_failure(abort_code = core::entity::EComponentMissing)]
fun uninstall_batch_duplicate_id_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    uninstall_fuel_bays(&mut scenario, admin(), entity_id, vector[BAY_2, BAY_2], &clock);

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun uninstall_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    uninstall_fuel_bays(&mut scenario, owner(), entity_id, vector[BAY_2], &clock);

    abort
}

// === migrate_batch ===

/// Each bay arrives with its exact fuel and state; nothing is stashed on `from`.
#[test]
fun migrate_batch_moves_each_bays_fuel() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = stocked(&mut scenario, &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    let ids = vector[BAY_2, fuel_bay_id()];
    let before = bay_states(&mut scenario, from, ids);

    migrate_fuel_bays(&mut scenario, admin(), from, to, ids, &clock);

    assert!(bay_states(&mut scenario, to, ids) == before);
    assert!(bay_fuel(&mut scenario, to, fuel_bay_id()).quantity() == starting_fuel());
    assert!(settled_fuel(&mut scenario, to) == starting_fuel());
    ids.do!(|id| {
        assert!(!connected(&mut scenario, from, id));
        assert!(stashed_fuel(&mut scenario, from, id).is_none());
    });

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EWrongTenant)]
fun migrate_batch_across_tenants_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = stocked(&mut scenario, &clock);
    let to = setup_empty_grid_in_tenant(&mut scenario, 2, b"OTHER", &clock);
    migrate_fuel_bays(&mut scenario, admin(), from, to, vector[fuel_bay_id()], &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EStashExists)]
fun migrate_batch_onto_a_stash_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = stocked(&mut scenario, &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    install_fuel(&mut scenario, to, BAY_2, fuel_capacity(), &clock);
    uninstall_fuel_bays(&mut scenario, admin(), to, vector[BAY_2], &clock);
    migrate_fuel_bays(&mut scenario, admin(), from, to, vector[BAY_2], &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayNotConnected)]
fun migrate_batch_unknown_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = stocked(&mut scenario, &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    migrate_fuel_bays(&mut scenario, admin(), from, to, vector[fuel_bay_id(), BAY_3], &clock);

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun migrate_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = stocked(&mut scenario, &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    migrate_fuel_bays(&mut scenario, owner(), from, to, vector[fuel_bay_id()], &clock);

    abort
}

// === set_fuel_bays ===

/// Switching a batch moves exactly those bays' fuel in and out of the pool.
#[test]
fun set_fuel_bays_switches_each() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    let ids = vector[BAY_2, fuel_bay_id()];

    set_fuel_bays(&mut scenario, entity_id, vector[BAY_2], true, &clock);
    set_fuel_bays(&mut scenario, entity_id, ids, false, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == 0);
    bay_states(&mut scenario, entity_id, ids).do!(|s| assert!(!s.bay_online()));

    set_fuel_bays(&mut scenario, entity_id, ids, true, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::ENoFuelBays)]
fun set_fuel_bays_empty_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    set_fuel_bays(&mut scenario, entity_id, vector[], true, &clock);

    abort
}

#[test]
fun set_fuel_bays_skips_those_already_in_state() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    let ids = vector[fuel_bay_id(), BAY_2];

    set_fuel_bays(&mut scenario, entity_id, ids, false, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == 0);
    bay_states(&mut scenario, entity_id, ids).do!(|s| assert!(!s.bay_online()));

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun set_fuel_bays_duplicate_id_switches_once() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);

    set_fuel_bays(&mut scenario, entity_id, vector[BAY_2, BAY_2], true, &clock);
    bay_states(&mut scenario, entity_id, vector[BAY_2]).do!(|s| assert!(s.bay_online()));

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayNotConnected)]
fun set_fuel_bays_unknown_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = stocked(&mut scenario, &clock);
    set_fuel_bays(&mut scenario, entity_id, vector[BAY_2, BAY_3], true, &clock);

    abort
}
