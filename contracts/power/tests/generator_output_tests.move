#[test_only]
module power::generator_output_tests;

use core::{entity::Entity, test_helpers::setup};
use power::{
    grid_generator::{Self, GeneratorOutputChanged},
    grid_scenario::{
        admin,
        admin_set_generator_fuels,
        admin_set_generator_output,
        draw,
        elastic_power,
        enable_set_generator_output,
        firm_power,
        fuel_factor,
        fuel_type,
        generator_id,
        install_module_in_state,
        owner,
        power_up,
        projected,
        set_generator,
        setup_entity,
    },
    power_grid
};
use sui::{clock::{Self, Clock}, event, test_scenario as ts};

const MOD_A: u64 = 501;
/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// Generator fuel factor 90 (MW per kg/s at `SCALE`), as the game server sends it.
const FUEL_FACTOR: u64 = 90_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;
/// 20 MW at `SCALE`.
const RAISED: u64 = 20_000_000_000;
/// 12 MW at `SCALE`, still above `DRAW`.
const LOWERED: u64 = 12_000_000_000;
/// 5 MW at `SCALE`, below `DRAW`.
const TOO_LOW: u64 = 5_000_000_000;

/// Grid on, one online Generator of `OUTPUT`, the set-output admin action enabled.
fun powered(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[OUTPUT], vector[FUEL_FACTOR], clock);
    power_up(scenario, entity_id, 1, clock);
    enable_set_generator_output(scenario, entity_id);
    entity_id
}

/// `(stored max_output_mw, grid capacity, grid on)`.
fun grid_view(scenario: &mut ts::Scenario, entity_id: ID): (u64, u64, bool) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let max_output = power_grid::generator_state(&entity, generator_id(0)).max_output_mw();
    let grid = power_grid::power_grid(&entity);
    let capacity = grid.capacity_mw();
    let on = grid.on_at_last_settled();
    ts::return_shared(entity);
    (max_output, capacity, on)
}

#[test]
fun raise_output_while_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, elastic_power(RAISED), true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == OUTPUT);

    admin_set_generator_output(&mut scenario, admin(), entity_id, 0, RAISED, &clock);

    let changed = event::events_by_type<GeneratorOutputChanged>();
    assert!(changed.length() == 1);
    let (changed_id, _, generator, max_output) = changed[0].generator_output_changed_fields();
    assert!(changed_id == entity_id && generator == generator_id(0) && max_output == RAISED);
    let set = event::events_by_type<grid_generator::GeneratorFuelsSet>();
    let (_, set_generator, types, factors) = set[set.length() - 1].generator_fuels_set_fields();
    assert!(set_generator == generator_id(0));
    assert!(types == vector[fuel_type()] && factors == vector[fuel_factor()]);
    let (stored, capacity, on) = grid_view(&mut scenario, entity_id);
    assert!(stored == RAISED && capacity == RAISED && on);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == RAISED);

    clock.destroy_for_testing();
    scenario.end();
}

/// Lowered but still above the Firm load, the grid stays on.
#[test]
fun lower_output_within_firm_load() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);

    admin_set_generator_output(&mut scenario, admin(), entity_id, 0, LOWERED, &clock);

    let (stored, capacity, on) = grid_view(&mut scenario, entity_id);
    assert!(stored == LOWERED && capacity == LOWERED && on);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Lowered below the Firm load, the grid trips, like switching a Generator off.
#[test]
fun lower_output_below_firm_load_trips_grid() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);

    admin_set_generator_output(&mut scenario, admin(), entity_id, 0, TOO_LOW, &clock);

    let (_, _, on) = grid_view(&mut scenario, entity_id);
    assert!(!on);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// An offline Generator keeps the new output and supplies it once online.
#[test]
fun offline_generator_supplies_new_output_when_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    set_generator(&mut scenario, entity_id, 0, false, &clock);

    admin_set_generator_output(&mut scenario, admin(), entity_id, 0, RAISED, &clock);
    let (stored, capacity, _) = grid_view(&mut scenario, entity_id);
    assert!(stored == RAISED && capacity == 0);

    set_generator(&mut scenario, entity_id, 0, true, &clock);
    let (_, capacity, _) = grid_view(&mut scenario, entity_id);
    assert!(capacity == RAISED);

    clock.destroy_for_testing();
    scenario.end();
}

/// Set to 0, the Generator supplies nothing and its pool stops burning; the grid
/// stays on while no Firm load needs it.
#[test]
fun zero_output_supplies_nothing() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, elastic_power(DRAW), true, &clock);

    admin_set_generator_output(&mut scenario, admin(), entity_id, 0, 0, &clock);

    let (stored, capacity, on) = grid_view(&mut scenario, entity_id);
    assert!(stored == 0 && capacity == 0 && on);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    let (before, _, _, _) = projected(&mut scenario, entity_id, &clock);
    clock.increment_for_testing(60_000);
    let (after, _, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(after == before);

    clock.destroy_for_testing();
    scenario.end();
}

/// Doubling the fuel factor halves the burn from then on; burn up to the
/// update used the old factor.
#[test]
fun higher_fuel_factor_burns_less() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    let (start, _, _, _) = projected(&mut scenario, entity_id, &clock);
    clock.increment_for_testing(1_000);
    let (after_first, _, _, _) = projected(&mut scenario, entity_id, &clock);
    let first = start - after_first;

    admin_set_generator_fuels(
        &mut scenario,
        admin(),
        entity_id,
        0,
        OUTPUT,
        vector[fuel_type()],
        vector[2 * fuel_factor()],
        &clock,
    );
    let (stored_left, _, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(stored_left == after_first);
    clock.increment_for_testing(1_000);
    let (after_second, _, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(after_first - after_second == first.div_ceil(2));

    clock.destroy_for_testing();
    scenario.end();
}

/// The update checks the fuels as install does.
#[test, expected_failure(abort_code = grid_generator::EZeroFuelFactor)]
fun set_zero_fuel_factor_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);

    admin_set_generator_fuels(
        &mut scenario,
        admin(),
        entity_id,
        0,
        OUTPUT,
        vector[fuel_type()],
        vector[0],
        &clock,
    );

    abort
}

/// The update must keep the fuel the Generator burns, so the owner's choice stands.
#[test, expected_failure(abort_code = grid_generator::EFuelTypeNotSelectable)]
fun set_fuels_without_burning_type_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);

    admin_set_generator_fuels(
        &mut scenario,
        admin(),
        entity_id,
        0,
        OUTPUT,
        vector[fuel_type() + 1],
        vector[fuel_factor()],
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun set_output_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);

    admin_set_generator_output(&mut scenario, owner(), entity_id, 0, RAISED, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_generator::EGeneratorNotConnected)]
fun set_output_on_unconnected_generator_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);

    admin_set_generator_output(&mut scenario, admin(), entity_id, 1, RAISED, &clock);

    abort
}
