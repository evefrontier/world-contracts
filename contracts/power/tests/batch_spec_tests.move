#[test_only]
module power::batch_spec_tests;

use core::{entity::Entity, test_helpers::setup};
use power::{
    grid_generator,
    grid_load,
    grid_scenario::{
        admin,
        admin_set_generator_outputs,
        admin_set_power_specs,
        draw,
        elastic_power,
        enable_set_generator_output,
        enable_set_power_spec,
        firm_power,
        generator_id,
        install_module,
        owner,
        power_up,
        set_desired,
        setup_entity,
    },
    power_grid
};
use sui::{clock::{Self, Clock}, test_scenario as ts};

const MOD_A: u64 = 401;
const MOD_B: u64 = 402;
/// First module id of a large grid.
const MANY_BASE: u64 = 1000;
/// More modules than `power_grid::SMALL_BATCH`, so lookups take the grid walk.
const MANY: u64 = 40;
/// 30 MW at `SCALE`.
const OUTPUT: u64 = 30_000_000_000;
/// 20 MW at `SCALE`.
const OTHER_OUTPUT: u64 = 20_000_000_000;
/// Impulse limit 100, above the test fuel's impulse, so it never caps.
const IMPULSE_LIMIT: u64 = 100_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;
/// 4 MW at `SCALE`.
const LOWERED: u64 = 4_000_000_000;

/// Grid on, two online Generators of `OUTPUT`, both admin batch actions enabled.
fun powered(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(
        scenario,
        vector[OUTPUT, OUTPUT],
        vector[IMPULSE_LIMIT, IMPULSE_LIMIT],
        clock,
    );
    power_up(scenario, entity_id, 2, clock);
    enable_set_power_spec(scenario, entity_id);
    enable_set_generator_output(scenario, entity_id);
    entity_id
}

/// `(power_req, is_firm)` stored for `module_id`.
fun stored_spec(scenario: &mut ts::Scenario, entity_id: ID, module_id: u64): (u64, bool) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let state = power_grid::power_grid(&entity).module_state(module_id);
    let power_req = state.power_req();
    let firm = state.draw_kind().is_firm();
    ts::return_shared(entity);
    (power_req, firm)
}

fun max_output(scenario: &mut ts::Scenario, entity_id: ID, index: u64): u64 {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let output = power_grid::generator_state(&entity, generator_id(index)).max_output_mw();
    ts::return_shared(entity);
    output
}

/// Run `assert_module_specs` on `entity_id`.
fun check_specs(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_ids: vector<u64>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    power_grid::assert_module_specs(&entity, module_ids, power_reqs, firms);
    ts::return_shared(entity);
}

/// Run `assert_generator_outputs` on `entity_id`; `indexes` as for `generator_id`.
fun check_outputs(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    indexes: vector<u64>,
    max_outputs: vector<u64>,
) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    power_grid::assert_generator_outputs(&entity, indexes.map!(|i| generator_id(i)), max_outputs);
    ts::return_shared(entity);
}

/// `MANY` Firm modules of `DRAW`, desired offline, ids from `MANY_BASE`.
fun install_many(scenario: &mut ts::Scenario, entity_id: ID, clock: &Clock): vector<u64> {
    let ids = vector::tabulate!(MANY, |i| MANY_BASE + i);
    ids.do_ref!(|id| install_module(scenario, entity_id, *id, firm_power(DRAW), clock));
    ids
}

// === Power specs ===

/// One batch call sets each module's spec and regrants once.
#[test]
fun batch_sets_each_spec() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_B, true, &clock);

    admin_set_power_specs(
        &mut scenario,
        entity_id,
        vector[MOD_B, MOD_A],
        vector[DRAW, LOWERED],
        vector[false, true],
        &clock,
    );

    let (req_a, firm_a) = stored_spec(&mut scenario, entity_id, MOD_A);
    let (req_b, firm_b) = stored_spec(&mut scenario, entity_id, MOD_B);
    assert!(req_a == LOWERED && firm_a);
    assert!(req_b == DRAW && !firm_b);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == LOWERED);
    assert!(draw(&mut scenario, entity_id, MOD_B, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// A batch above `SMALL_BATCH` takes the grid walk and still matches each id to its spec.
#[test]
fun large_batch_sets_each_spec() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    let ids = install_many(&mut scenario, entity_id, &clock);
    let mut reversed = ids;
    reversed.reverse();
    let reqs = reversed.map_ref!(|id| *id - MANY_BASE + 1);
    let kinds = vector::tabulate!(MANY, |_| false);

    admin_set_power_specs(&mut scenario, entity_id, reversed, reqs, kinds, &clock);

    ids.do_ref!(|id| {
        let (power_req, firm) = stored_spec(&mut scenario, entity_id, *id);
        assert!(power_req == *id - MANY_BASE + 1 && !firm);
    });
    check_specs(&mut scenario, entity_id, reversed, reqs, vector::tabulate!(MANY, |_| false));

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = power_grid::ELengthMismatch)]
fun batch_specs_length_mismatch_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    admin_set_power_specs(
        &mut scenario,
        entity_id,
        vector[MOD_A],
        vector[DRAW, DRAW],
        vector[true],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_load::ENoModules)]
fun empty_specs_batch_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    admin_set_power_specs(&mut scenario, entity_id, vector[], vector[], vector[], &clock);

    abort
}

// === Spec checks ===

#[test]
fun spec_check_passes_on_match() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_B, elastic_power(LOWERED), &clock);
    check_specs(
        &mut scenario,
        entity_id,
        vector[MOD_A, MOD_B],
        vector[DRAW, LOWERED],
        vector[true, false],
    );

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = power_grid::EModuleSpecMismatch)]
fun spec_check_aborts_on_wrong_draw_kind() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    check_specs(&mut scenario, entity_id, vector[MOD_A], vector[DRAW], vector[false]);

    abort
}

/// The grid walk also catches one wrong spec among many.
#[test, expected_failure(abort_code = power_grid::EModuleSpecMismatch)]
fun large_spec_check_aborts_on_one_wrong_req() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    let ids = install_many(&mut scenario, entity_id, &clock);
    let mut reqs = vector::tabulate!(MANY, |_| DRAW);
    *&mut reqs[MANY / 2] = LOWERED;
    check_specs(&mut scenario, entity_id, ids, reqs, vector::tabulate!(MANY, |_| true));

    abort
}

#[test, expected_failure(abort_code = power_grid::EModuleNotConnected)]
fun spec_check_aborts_on_unknown_module() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    check_specs(&mut scenario, entity_id, vector[MOD_B], vector[DRAW], vector[true]);

    abort
}

// === Generator outputs ===

#[test]
fun batch_sets_each_generator_output() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);

    admin_set_generator_outputs(
        &mut scenario,
        entity_id,
        vector[1, 0],
        vector[OTHER_OUTPUT, DRAW],
        &clock,
    );

    assert!(max_output(&mut scenario, entity_id, 0) == DRAW);
    assert!(max_output(&mut scenario, entity_id, 1) == OTHER_OUTPUT);
    check_outputs(&mut scenario, entity_id, vector[0, 1], vector[DRAW, OTHER_OUTPUT]);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_generator::EZeroOutput)]
fun batch_zero_output_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    admin_set_generator_outputs(&mut scenario, entity_id, vector[0, 1], vector[DRAW, 0], &clock);

    abort
}

#[test, expected_failure(abort_code = grid_generator::ENoGenerators)]
fun empty_output_batch_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    admin_set_generator_outputs(&mut scenario, entity_id, vector[], vector[], &clock);

    abort
}

#[test, expected_failure(abort_code = power_grid::EGeneratorNotConnected)]
fun batch_output_on_unknown_generator_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    admin_set_generator_outputs(&mut scenario, entity_id, vector[5], vector[DRAW], &clock);

    abort
}

#[test, expected_failure(abort_code = power_grid::EDuplicateGenerator)]
fun batch_output_on_duplicate_generator_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    admin_set_generator_outputs(&mut scenario, entity_id, vector[0, 0], vector[DRAW, DRAW], &clock);

    abort
}

#[test, expected_failure(abort_code = power_grid::EGeneratorOutputMismatch)]
fun output_check_aborts_on_mismatch() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    check_outputs(&mut scenario, entity_id, vector[0], vector[DRAW]);

    abort
}
