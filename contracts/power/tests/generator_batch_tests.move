#[test_only]
module power::generator_batch_tests;

use core::entity::Entity;
use power::{
    grid_generator,
    grid_scenario::{
        admin,
        generator_id,
        install_generator_in_state,
        install_generators,
        migrate_generators,
        owner,
        power_up,
        set_generators,
        setup_empty_grid,
        setup_empty_grid_in_tenant,
        setup_entity,
        uninstall_generators,
        fuel_type,
        volatility_limit,
    },
    power_grid::{Self, GeneratorState}
};
use sui::{clock::{Self, Clock}, test_scenario as ts};

/// 15, 25 and 35 MW at `SCALE`.
const OUTPUTS: vector<u64> = vector[15_000_000_000, 25_000_000_000, 35_000_000_000];
/// Above the test fuel's impulse, so it never caps.
const IMPULSE_LIMIT: u64 = 100_000_000_000;

fun impulses(n: u64): vector<u64> { vector::tabulate!(n, |_| IMPULSE_LIMIT) }

fun ids(n: u64): vector<u64> { vector::tabulate!(n, |i| generator_id(i)) }

fun states(scenario: &mut ts::Scenario, entity_id: ID, ids: vector<u64>): vector<GeneratorState> {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let states = ids.map!(|id| power_grid::generator_state(&entity, id));
    ts::return_shared(entity);
    states
}

fun capacity(scenario: &mut ts::Scenario, entity_id: ID): u64 {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let capacity = power_grid::power_grid(&entity).capacity_mw();
    ts::return_shared(entity);
    capacity
}

fun connected(scenario: &mut ts::Scenario, entity_id: ID, id: u64): bool {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let connected = power_grid::is_generator_connected(&entity, id);
    ts::return_shared(entity);
    connected
}

/// Grid entity 1 with the three `OUTPUTS` Generators, fuelled and all online.
fun powered(scenario: &mut ts::Scenario, clock: &Clock): ID {
    core::test_helpers::setup(scenario);
    let entity_id = setup_entity(scenario, OUTPUTS, impulses(3), clock);
    power_up(scenario, entity_id, 3, clock);
    entity_id
}

// === install_batch ===

/// A batch leaves the grid in the same state as the same Generators installed one by one.
#[test]
fun install_batch_matches_singles() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let singles = setup_empty_grid(&mut scenario, 1, &clock);
    let batch = setup_empty_grid(&mut scenario, 2, &clock);
    let onlines = vector[true, false, true];

    3u64.do!(
        |i| install_generator_in_state(
            &mut scenario,
            singles,
            generator_id(i),
            fuel_type(),
            vector[],
            OUTPUTS[i],
            IMPULSE_LIMIT,
            volatility_limit(),
            onlines[i],
            &clock,
        ),
    );
    install_generators(
        &mut scenario,
        admin(),
        batch,
        ids(3),
        OUTPUTS,
        impulses(3),
        onlines,
        &clock,
    );

    assert!(states(&mut scenario, singles, ids(3)) == states(&mut scenario, batch, ids(3)));
    assert!(capacity(&mut scenario, singles) == capacity(&mut scenario, batch));

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_generator::ENoGenerators)]
fun install_batch_empty_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    install_generators(
        &mut scenario,
        admin(),
        entity_id,
        vector[],
        vector[],
        vector[],
        vector[],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_generator::ELengthMismatch)]
fun install_batch_length_mismatch_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    install_generators(
        &mut scenario,
        admin(),
        entity_id,
        ids(2),
        OUTPUTS,
        impulses(2),
        vector[true, true],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_generator::EZeroOutput)]
fun install_batch_zero_output_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    install_generators(
        &mut scenario,
        admin(),
        entity_id,
        ids(2),
        vector[OUTPUTS[0], 0],
        impulses(2),
        vector[true, true],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = core::entity::EComponentExists)]
fun install_batch_duplicate_id_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    let id = generator_id(0);
    install_generators(
        &mut scenario,
        admin(),
        entity_id,
        vector[id, id],
        vector[OUTPUTS[0], OUTPUTS[1]],
        impulses(2),
        vector[true, true],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_generator::ETooManyGenerators)]
fun install_batch_over_cap_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    core::test_helpers::setup(&mut scenario);
    let entity_id = setup_empty_grid(&mut scenario, 1, &clock);
    let n = power_grid::max_generators() + 1;
    install_generators(
        &mut scenario,
        admin(),
        entity_id,
        ids(n),
        vector::tabulate!(n, |_| OUTPUTS[0]),
        impulses(n),
        vector::tabulate!(n, |_| false),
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
    install_generators(
        &mut scenario,
        owner(),
        entity_id,
        ids(1),
        vector[OUTPUTS[0]],
        impulses(1),
        vector[true],
        &clock,
    );

    abort
}

// === uninstall_batch ===

/// The chosen Generators leave and their output drops from capacity; the rest stay.
#[test]
fun uninstall_batch_drops_their_output() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    assert!(capacity(&mut scenario, entity_id) == OUTPUTS[0] + OUTPUTS[1] + OUTPUTS[2]);

    uninstall_generators(
        &mut scenario,
        admin(),
        entity_id,
        vector[generator_id(2), generator_id(0)],
        &clock,
    );

    assert!(capacity(&mut scenario, entity_id) == OUTPUTS[1]);
    assert!(!connected(&mut scenario, entity_id, generator_id(0)));
    assert!(!connected(&mut scenario, entity_id, generator_id(2)));
    assert!(connected(&mut scenario, entity_id, generator_id(1)));

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_generator::ENoGenerators)]
fun uninstall_batch_empty_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    uninstall_generators(&mut scenario, admin(), entity_id, vector[], &clock);

    abort
}

#[test, expected_failure(abort_code = grid_generator::EGeneratorNotConnected)]
fun uninstall_batch_unknown_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    uninstall_generators(
        &mut scenario,
        admin(),
        entity_id,
        vector[generator_id(0), generator_id(9)],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = core::entity::EComponentMissing)]
fun uninstall_batch_duplicate_id_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    uninstall_generators(
        &mut scenario,
        admin(),
        entity_id,
        vector[generator_id(0), generator_id(0)],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun uninstall_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    uninstall_generators(&mut scenario, owner(), entity_id, ids(1), &clock);

    abort
}

// === migrate_batch ===

/// Each Generator arrives with its exact state; the one left behind keeps powering `from`.
#[test]
fun migrate_batch_keeps_each_state() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = powered(&mut scenario, &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    let moved = vector[generator_id(2), generator_id(0)];
    let before = states(&mut scenario, from, moved);

    migrate_generators(&mut scenario, admin(), from, to, moved, &clock);

    assert!(states(&mut scenario, to, moved) == before);
    assert!(capacity(&mut scenario, from) == OUTPUTS[1]);
    moved.do!(|id| assert!(!connected(&mut scenario, from, id)));

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_generator::EWrongTenant)]
fun migrate_batch_across_tenants_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = powered(&mut scenario, &clock);
    let to = setup_empty_grid_in_tenant(&mut scenario, 2, b"OTHER", &clock);
    migrate_generators(&mut scenario, admin(), from, to, ids(1), &clock);

    abort
}

#[test, expected_failure(abort_code = grid_generator::EGeneratorNotConnected)]
fun migrate_batch_unknown_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = powered(&mut scenario, &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    migrate_generators(
        &mut scenario,
        admin(),
        from,
        to,
        vector[generator_id(0), generator_id(9)],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun migrate_batch_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let from = powered(&mut scenario, &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    migrate_generators(&mut scenario, owner(), from, to, ids(1), &clock);

    abort
}

// === set_generators ===

/// Switching a batch moves exactly those Generators' output in and out of capacity.
#[test]
fun set_generators_switches_each() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    let switched = vector[generator_id(2), generator_id(0)];

    set_generators(&mut scenario, entity_id, switched, false, &clock);
    assert!(capacity(&mut scenario, entity_id) == OUTPUTS[1]);
    states(&mut scenario, entity_id, switched).do!(|s| assert!(!s.online()));

    set_generators(&mut scenario, entity_id, switched, true, &clock);
    assert!(capacity(&mut scenario, entity_id) == OUTPUTS[0] + OUTPUTS[1] + OUTPUTS[2]);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_generator::ENoGenerators)]
fun set_generators_empty_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    set_generators(&mut scenario, entity_id, vector[], false, &clock);

    abort
}

#[test]
fun set_generators_skips_those_already_in_state() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    set_generators(&mut scenario, entity_id, vector[generator_id(0)], false, &clock);

    set_generators(&mut scenario, entity_id, ids(3), false, &clock);
    assert!(capacity(&mut scenario, entity_id) == 0);
    states(&mut scenario, entity_id, ids(3)).do!(|s| assert!(!s.online()));

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun set_generators_duplicate_id_switches_once() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);

    set_generators(
        &mut scenario,
        entity_id,
        vector[generator_id(0), generator_id(0)],
        false,
        &clock,
    );
    assert!(capacity(&mut scenario, entity_id) == OUTPUTS[1] + OUTPUTS[2]);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_generator::EGeneratorNotConnected)]
fun set_generators_unknown_aborts() {
    let mut scenario = ts::begin(admin());
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    set_generators(
        &mut scenario,
        entity_id,
        vector[generator_id(0), generator_id(9)],
        false,
        &clock,
    );

    abort
}
