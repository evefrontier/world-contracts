/// `admin_set_power_specs_checked` and `admin_set_generator_outputs_checked`
/// must do what the guard followed by the plain batch call does: same specs,
/// grants, events and aborts.
#[test_only]
module power::checked_update_tests;

use core::{entity::Entity, test_helpers::{setup, take_acl}};
use power::{
    grid_generator::{Self, GeneratorOutputChanged},
    grid_load::{Self, PowerSpecChanged},
    grid_scenario::{
        admin,
        close_admin,
        elastic_power,
        enable_set_generator_output,
        enable_set_power_spec,
        firm_power,
        generator_id,
        install_modules_in_state,
        power_up,
        setup_entity,
    },
    power_grid::{Self, DrawChanged, PowerGrid}
};
use std::string;
use sui::{
    clock::{Self, Clock},
    event,
    random::{Self, RandomGenerator},
    test_scenario as ts,
    vec_map
};

const SCALE: u64 = 1_000_000_000;
const MODULES: u64 = 40;
const FIRST_MODULE: u64 = 30_000;
const GENERATORS: u64 = 3;
/// 30 MW at `SCALE`, for each Generator.
const OUTPUT: u64 = 30_000_000_000;
const IMPULSE_LIMIT: u64 = 100_000_000_000;
const SET_POWER_SPEC: vector<u8> = b"admin_set_power_spec";
const SET_GENERATOR_OUTPUT: vector<u8> = b"admin_set_generator_output";

/// Events one update emitted.
public struct Emitted has drop {
    draws: vector<DrawChanged>,
    specs: vector<PowerSpecChanged>,
    outputs: vector<GeneratorOutputChanged>,
}

// === Through the action ===

/// Plain then checked, from the same state: same grid and same events. The
/// clock never moves, so every settle is a no-op and the runs start alike.
#[test]
fun checked_specs_match_guard_then_set() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    // Every third module: some Firm, some Elastic, more than `SMALL_BATCH`.
    let ids = vector::tabulate!(MODULES / 3, |i| FIRST_MODULE + 3 * i);
    let (old_reqs, old_firms) = specs(&mut scenario, entity_id, &ids);
    let new_reqs = vector::tabulate!(ids.length(), |i| (i + 1) * SCALE);
    let new_firms = vector::tabulate!(ids.length(), |i| i % 3 == 0);

    let plain = update_specs(
        &mut scenario,
        entity_id,
        &ids,
        &old_reqs,
        &old_firms,
        &new_reqs,
        &new_firms,
        false,
        &clock,
    );
    let after_plain = snapshot(&mut scenario, entity_id);
    // Back to where it started.
    update_specs(
        &mut scenario,
        entity_id,
        &ids,
        &new_reqs,
        &new_firms,
        &old_reqs,
        &old_firms,
        false,
        &clock,
    );
    let checked = update_specs(
        &mut scenario,
        entity_id,
        &ids,
        &old_reqs,
        &old_firms,
        &new_reqs,
        &new_firms,
        true,
        &clock,
    );
    let after_checked = snapshot(&mut scenario, entity_id);

    assert!(plain.draws.length() > 0);
    assert!(plain.draws == checked.draws);
    assert!(plain.specs == checked.specs);
    power_grid::assert_same_for_testing(&after_plain, &after_checked);
    after_plain.destroy_for_testing();
    after_checked.destroy_for_testing();
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun checked_outputs_match_guard_then_set() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    let ids = vector[generator_id(2), generator_id(0)];
    let old = vector[OUTPUT, OUTPUT];
    let lowered = vector[SCALE, 2 * SCALE];

    let plain = update_outputs(&mut scenario, entity_id, ids, old, lowered, false, &clock);
    let after_plain = snapshot(&mut scenario, entity_id);
    update_outputs(&mut scenario, entity_id, ids, lowered, old, false, &clock);
    let checked = update_outputs(&mut scenario, entity_id, ids, old, lowered, true, &clock);
    let after_checked = snapshot(&mut scenario, entity_id);

    assert!(plain.draws.length() > 0);
    assert!(plain.draws == checked.draws);
    assert!(plain.outputs == checked.outputs);
    power_grid::assert_same_for_testing(&after_plain, &after_checked);
    after_plain.destroy_for_testing();
    after_checked.destroy_for_testing();
    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = power_grid::EModuleSpecMismatch)]
fun checked_specs_abort_on_stale_spec() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    let ids = vector[FIRST_MODULE, FIRST_MODULE + 1];
    // Module 0 is Firm 1 MW; claim it is Elastic.
    update_specs(
        &mut scenario,
        entity_id,
        &ids,
        &vector[SCALE, 8 * SCALE],
        &vector[false, false],
        &vector[2 * SCALE, 2 * SCALE],
        &vector[true, true],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::EModuleNotConnected)]
fun checked_specs_abort_on_unknown_module() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_specs(
        &mut scenario,
        entity_id,
        &vector[FIRST_MODULE + 1_000],
        &vector[SCALE],
        &vector[true],
        &vector[SCALE],
        &vector[true],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::EDuplicateModule)]
fun checked_specs_abort_on_duplicate_module() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_specs(
        &mut scenario,
        entity_id,
        &vector[FIRST_MODULE, FIRST_MODULE],
        &vector[SCALE, SCALE],
        &vector[true, true],
        &vector[SCALE, SCALE],
        &vector[true, true],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::ELengthMismatch)]
fun checked_specs_abort_on_length_mismatch() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_specs(
        &mut scenario,
        entity_id,
        &vector[FIRST_MODULE],
        &vector[SCALE, SCALE],
        &vector[true],
        &vector[SCALE],
        &vector[true],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_load::ENoModules)]
fun checked_specs_abort_on_empty_batch() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_specs(
        &mut scenario,
        entity_id,
        &vector[],
        &vector[],
        &vector[],
        &vector[],
        &vector[],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::EGeneratorOutputMismatch)]
fun checked_outputs_abort_on_stale_output() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_outputs(
        &mut scenario,
        entity_id,
        vector[generator_id(0)],
        vector[SCALE],
        vector[SCALE],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::EGeneratorNotConnected)]
fun checked_outputs_abort_on_unknown_generator() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_outputs(
        &mut scenario,
        entity_id,
        vector[generator_id(9)],
        vector[OUTPUT],
        vector[SCALE],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::EDuplicateGenerator)]
fun checked_outputs_abort_on_duplicate_generator() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_outputs(
        &mut scenario,
        entity_id,
        vector[generator_id(0), generator_id(0)],
        vector[OUTPUT, OUTPUT],
        vector[SCALE, SCALE],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_generator::EZeroOutput)]
fun checked_outputs_abort_on_zero_output() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_outputs(
        &mut scenario,
        entity_id,
        vector[generator_id(0)],
        vector[OUTPUT],
        vector[0],
        true,
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_generator::ENoGenerators)]
fun checked_outputs_abort_on_empty_batch() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = grid(&mut scenario, &clock);
    update_outputs(&mut scenario, entity_id, vector[], vector[], vector[], true, &clock);

    abort
}

// === On random grids ===

/// `set_modules_power_checked` with each module's current spec as expected
/// leaves the grid as `set_modules_power` does.
#[test]
fun checked_set_matches_plain_set_on_random_grids() {
    let mut rng = random::new_generator_from_seed_for_testing(b"checked set");
    8u64.do!(|_| {
        let mut plain = random_grid(&mut rng);
        let mut checked = plain.copy_for_testing();
        let ids = power_grid::modules(&plain).keys();
        let mut picked = vector[];
        ids.do!(|id| if (rng.generate_bool()) picked.push_back(id));
        rng.shuffle(&mut picked);
        let expected_reqs = picked.map_ref!(|id| power_grid::module_state(&plain, *id).power_req());
        let expected_firms = picked.map_ref!(
            |id| power_grid::module_state(&plain, *id).draw_kind().is_firm(),
        );
        let reqs = picked.map_ref!(|_| rng.generate_u64_in_range(0, 20 * SCALE));
        let firms = picked.map_ref!(|_| rng.generate_bool());
        plain.set_modules_power(&picked, &reqs, &firms);
        checked.set_modules_power_checked(&picked, &expected_reqs, &expected_firms, &reqs, &firms);
        power_grid::assert_same_for_testing(&plain, &checked);
        plain.destroy_for_testing();
        checked.destroy_for_testing();
    });
}

/// `set_generators_max_output_checked` with each Generator's current output
/// as expected leaves the grid as `set_generators_max_output` does.
#[test]
fun checked_outputs_match_plain_set_on_random_grids() {
    let mut rng = random::new_generator_from_seed_for_testing(b"checked outputs");
    8u64.do!(|_| {
        let mut plain = random_grid(&mut rng);
        let mut checked = plain.copy_for_testing();
        let mut picked = power_grid::generators(&plain).keys();
        rng.shuffle(&mut picked);
        let expected = picked.map_ref!(|id| power_grid::generators(&plain).get(id).max_output_mw());
        let outputs = picked.map_ref!(|_| rng.generate_u64_in_range(1, 50 * SCALE));
        plain.set_generators_max_output(&picked, &outputs);
        checked.set_generators_max_output_checked(&picked, &expected, &outputs);
        power_grid::assert_same_for_testing(&plain, &checked);
        plain.destroy_for_testing();
        checked.destroy_for_testing();
    });
}

// === Helpers ===

/// Grid on, `GENERATORS` online Generators of `OUTPUT`, `MODULES` desired
/// online, even ones Firm 1 MW and odd ones Elastic 8 MW, so Elastic grants
/// are partial. Both admin actions enabled.
fun grid(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(
        scenario,
        vector::tabulate!(GENERATORS, |_| OUTPUT),
        vector::tabulate!(GENERATORS, |_| IMPULSE_LIMIT),
        clock,
    );
    power_up(scenario, entity_id, GENERATORS, clock);
    install_modules_in_state(
        scenario,
        entity_id,
        vector::tabulate!(MODULES, |i| FIRST_MODULE + i),
        vector::tabulate!(
            MODULES,
            |i| if (i % 2 == 0) firm_power(SCALE) else elastic_power(8 * SCALE),
        ),
        vector::tabulate!(MODULES, |_| true),
        clock,
    );
    enable_set_power_spec(scenario, entity_id);
    enable_set_generator_output(scenario, entity_id);
    entity_id
}

/// Stored `(power_reqs, firms)` of `ids`.
fun specs(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    ids: &vector<u64>,
): (vector<u64>, vector<bool>) {
    ts::next_tx(scenario, admin());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let grid = power_grid::power_grid(&entity);
    let reqs = ids.map_ref!(|id| grid.module_state(*id).power_req());
    let firms = ids.map_ref!(|id| grid.module_state(*id).draw_kind().is_firm());
    ts::return_shared(entity);
    (reqs, firms)
}

/// A copy of the entity's grid.
fun snapshot(scenario: &mut ts::Scenario, entity_id: ID): PowerGrid {
    ts::next_tx(scenario, admin());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let grid = power_grid::power_grid(&entity).copy_for_testing();
    ts::return_shared(entity);
    grid
}

/// One admin update of module specs, as the service sends it: the guard and
/// the plain call, or the checked call. Returns what it emitted.
fun update_specs(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    ids: &vector<u64>,
    old_reqs: &vector<u64>,
    old_firms: &vector<bool>,
    reqs: &vector<u64>,
    firms: &vector<bool>,
    checked: bool,
    clock: &Clock,
): Emitted {
    ts::next_tx(scenario, admin());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let draws_before = event::events_by_type<DrawChanged>().length();
    let specs_before = event::events_by_type<PowerSpecChanged>().length();
    if (!checked) power_grid::assert_module_specs(&entity, *ids, *old_reqs, *old_firms);
    let mut req = entity.interact(string::utf8(SET_POWER_SPEC), scenario.ctx());
    if (checked)
        grid_load::admin_set_power_specs_checked(
            &mut entity,
            &mut req,
            *ids,
            *old_reqs,
            *old_firms,
            *reqs,
            *firms,
            clock,
        ) else grid_load::admin_set_power_specs(&mut entity, &mut req, *ids, *reqs, *firms, clock);
    close_admin(&mut entity, req, &acl, scenario.ctx());
    let emitted = Emitted {
        draws: tail(event::events_by_type<DrawChanged>(), draws_before),
        specs: tail(event::events_by_type<PowerSpecChanged>(), specs_before),
        outputs: vector[],
    };
    ts::return_shared(acl);
    ts::return_shared(entity);
    emitted
}

/// `update_specs` for Generator outputs.
fun update_outputs(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    ids: vector<u64>,
    old: vector<u64>,
    outputs: vector<u64>,
    checked: bool,
    clock: &Clock,
): Emitted {
    ts::next_tx(scenario, admin());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let draws_before = event::events_by_type<DrawChanged>().length();
    let outputs_before = event::events_by_type<GeneratorOutputChanged>().length();
    if (!checked) power_grid::assert_generator_outputs(&entity, ids, old);
    let mut req = entity.interact(string::utf8(SET_GENERATOR_OUTPUT), scenario.ctx());
    if (checked)
        grid_generator::admin_set_generator_outputs_checked(
            &mut entity,
            &mut req,
            ids,
            old,
            outputs,
            clock,
        )
    else grid_generator::admin_set_generator_outputs(&mut entity, &mut req, ids, outputs, clock);
    close_admin(&mut entity, req, &acl, scenario.ctx());
    let emitted = Emitted {
        draws: tail(event::events_by_type<DrawChanged>(), draws_before),
        specs: vector[],
        outputs: tail(event::events_by_type<GeneratorOutputChanged>(), outputs_before),
    };
    ts::return_shared(acl);
    ts::return_shared(entity);
    emitted
}

/// `events` from index `from` on.
fun tail<T: copy + drop>(events: vector<T>, from: u64): vector<T> {
    vector::tabulate!(events.length() - from, |i| events[from + i])
}

/// A small random grid: a few Generators, one pool, up to 30 modules.
fun random_grid(rng: &mut RandomGenerator): PowerGrid {
    let mut generators = vec_map::empty();
    rng.generate_u64_in_range(1, 8).do!(|i| {
        generators.insert(
            100 + i,
            power_grid::generator_state_for_testing(
                7,
                vector[],
                rng.generate_u64_in_range(1, 50 * SCALE),
                IMPULSE_LIMIT,
                SCALE,
                rng.generate_bool(),
            ),
        );
    });
    let mut bays = vec_map::empty();
    bays.insert(
        20_000,
        power_grid::bay_state_for_testing(
            std::u64::max_value!(),
            true,
            power_grid::new_fuel(7, 1_000 * SCALE, 90 * SCALE, 0, SCALE, 0, SCALE),
        ),
    );
    let mut modules = vec_map::empty();
    rng.generate_u64_in_range(1, 30).do!(|i| {
        let kind = if (rng.generate_bool()) power_grid::firm() else power_grid::elastic();
        modules.insert(
            FIRST_MODULE + 5 * i,
            power_grid::module_state_for_testing(
                power_grid::module_power_spec(rng.generate_u64_in_range(0, 20 * SCALE), kind, 0, 0),
                rng.generate_bool(),
                0,
            ),
        );
    });
    power_grid::new_for_testing(true, 0, modules, generators, bays)
}
