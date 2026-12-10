#[test_only]
module power::status_tests;

use core::{entity::Entity, test_helpers::setup};
use power::{
    grid_scenario::{
        admin,
        firm_power,
        fuel_bay_id,
        fuel_capacity,
        generator_id,
        impulse,
        burden,
        install_fuel,
        install_module,
        owner,
        power,
        power_up,
        deposit_fuel_into,
        set_desired,
        set_fuel_bay,
        set_generator,
        setup_entity,
        volatility,
    },
    power_grid::{Self, PowerStatus}
};
use sui::{clock::{Self, Clock}, test_scenario as ts};

const MOD_A: u64 = 401;
const MOD_B: u64 = 402;
const FUEL_B: u64 = 9_002;
/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;
/// Generator fuel factor 90 (MW per kg/s at `SCALE`), as the game server sends it.
const FUEL_FACTOR: u64 = 90_000_000_000;
/// Long enough at 10 MW that the whole bay burns, in ms.
const DEPLETING_MS: u64 = 10_000_000_000_000;

// === Helpers ===

/// Grid on, one online Generator of `OUTPUT`, `MOD_A` desired and drawing.
fun running(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[OUTPUT], vector[FUEL_FACTOR], clock);
    power_up(scenario, entity_id, 1, clock);
    install_module(scenario, entity_id, MOD_A, firm_power(DRAW), clock);
    set_desired(scenario, entity_id, MOD_A, true, clock);
    entity_id
}

fun module_status(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    clock: &Clock,
): PowerStatus {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let status = power_grid::module_status(&entity, module_id, clock);
    ts::return_shared(entity);
    status
}

fun generator_status(scenario: &mut ts::Scenario, entity_id: ID, clock: &Clock): PowerStatus {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let status = power_grid::generator_status(&entity, generator_id(0), clock);
    ts::return_shared(entity);
    status
}

// === Modules ===

#[test]
fun running_module_reads_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);

    assert!(module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::online_status());
    assert!(generator_status(&mut scenario, entity_id, &clock) == power_grid::online_status());

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun switched_off_module_reads_off() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);

    set_desired(&mut scenario, entity_id, MOD_A, false, &clock);
    set_generator(&mut scenario, entity_id, 0, false, &clock);

    assert!(module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::off_status());
    assert!(generator_status(&mut scenario, entity_id, &clock) == power_grid::off_status());

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun power_off_reads_grid_off() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);

    power(&mut scenario, entity_id, false, &clock);

    assert!(
        module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::grid_off_status(),
    );
    assert!(generator_status(&mut scenario, entity_id, &clock) == power_grid::grid_off_status());

    clock.destroy_for_testing();
    scenario.end();
}

/// A second Firm module that doesn't fit trips the grid: both modules and the
/// Generator read `GridOff`.
#[test]
fun overload_reads_grid_off() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);

    set_desired(&mut scenario, entity_id, MOD_B, true, &clock);

    assert!(
        module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::grid_off_status(),
    );
    assert!(
        module_status(&mut scenario, entity_id, MOD_B, &clock) == power_grid::grid_off_status(),
    );
    assert!(generator_status(&mut scenario, entity_id, &clock) == power_grid::grid_off_status());

    clock.destroy_for_testing();
    scenario.end();
}

/// The only bay ran dry: modules and the still-online Generator read `NoFuel`.
#[test]
fun dry_bays_read_no_fuel() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);

    clock.set_for_testing(DEPLETING_MS);

    assert!(module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::no_fuel_status());
    assert!(generator_status(&mut scenario, entity_id, &clock) == power_grid::no_fuel_status());

    clock.destroy_for_testing();
    scenario.end();
}

/// The online bay is empty but a reserve bay holds fuel: `BaysOffline`.
#[test]
fun fuel_only_offline_reads_bays_offline() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, fuel_capacity(), &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        100,
        impulse(),
        burden(),
        volatility(),
        &clock,
    );

    clock.set_for_testing(DEPLETING_MS);

    assert!(
        module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::bays_offline_status(),
    );
    assert!(
        generator_status(&mut scenario, entity_id, &clock) == power_grid::bays_offline_status(),
    );
    set_fuel_bay(&mut scenario, entity_id, FUEL_B, true, &clock);
    assert!(
        module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::grid_off_status(),
    );
    power(&mut scenario, entity_id, true, &clock);
    assert!(module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::online_status());

    clock.destroy_for_testing();
    scenario.end();
}

/// A switch-on with every bay offline is accepted and reads `BaysOffline`.
#[test]
fun switch_on_with_bays_offline_reads_bays_offline() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[OUTPUT], vector[FUEL_FACTOR], &clock);
    power_up(&mut scenario, entity_id, 1, &clock);
    set_fuel_bay(&mut scenario, entity_id, fuel_bay_id(), false, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    assert!(
        module_status(&mut scenario, entity_id, MOD_A, &clock) == power_grid::bays_offline_status(),
    );

    clock.destroy_for_testing();
    scenario.end();
}

/// `module_statuses` lists every connected module.
#[test]
fun module_statuses_lists_every_module() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);

    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let statuses = power_grid::module_statuses(&entity, &clock);
    assert!(statuses.length() == 2);
    let (mod_a, mod_b) = (MOD_A, MOD_B);
    assert!(statuses[&mod_a] == power_grid::online_status());
    assert!(statuses[&mod_b] == power_grid::off_status());
    ts::return_shared(entity);

    clock.destroy_for_testing();
    scenario.end();
}

// === Projected reads ===

/// `(projected_on, projected_capacity_mw, projected_output_mw)` and the stored
/// `(on_at_last_settled, capacity_mw, output_mw)` at `clock`.
fun now_and_settled(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    clock: &Clock,
): (bool, u64, u64, bool, u64, u64) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let grid = power_grid::power_grid(&entity);
    let state = grid.generators()[&generator_id(0)];
    let on = power_grid::projected_on(&entity, clock);
    let capacity = power_grid::projected_capacity_mw(&entity, clock);
    let output = power_grid::projected_output_mw(&entity, generator_id(0), clock);
    let settled_on = grid.on_at_last_settled();
    let settled_capacity = grid.capacity_mw();
    let settled_output = grid.output_mw(&state);
    ts::return_shared(entity);
    (on, capacity, output, settled_on, settled_capacity, settled_output)
}

/// Before a run-out the projected reads match the stored ones.
#[test]
fun projected_reads_match_settled_before_run_out() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);

    let (on, capacity, output, settled_on, settled_capacity, settled_output) = now_and_settled(
        &mut scenario,
        entity_id,
        &clock,
    );
    assert!(on && settled_on);
    assert!(capacity == OUTPUT && settled_capacity == OUTPUT);
    assert!(output == OUTPUT && settled_output == OUTPUT);

    clock.destroy_for_testing();
    scenario.end();
}

/// After the only pool runs dry with no settle, the stored reads are stale while
/// the projected ones show the trip and zero output.
#[test]
fun projected_reads_see_run_out_before_settle() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);

    clock.set_for_testing(DEPLETING_MS);

    let (on, capacity, output, settled_on, settled_capacity, settled_output) = now_and_settled(
        &mut scenario,
        entity_id,
        &clock,
    );
    assert!(!on && settled_on);
    assert!(capacity == 0 && settled_capacity == OUTPUT);
    assert!(output == 0 && settled_output == OUTPUT);

    clock.destroy_for_testing();
    scenario.end();
}

/// `projected_output_mw` of a Generator not installed aborts.
#[test, expected_failure(abort_code = power_grid::EComponentMissing)]
fun projected_output_of_missing_generator_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = running(&mut scenario, &clock);

    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    power_grid::projected_output_mw(&entity, generator_id(9), &clock);

    abort
}
