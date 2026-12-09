#[test_only]
module power::power_spec_tests;

use core::{entity::Entity, entity_key::EntityKey, test_helpers::setup};
use power::{
    grid_load::{Self, PowerSpecChanged},
    grid_scenario::{
        admin,
        admin_set_power_spec,
        admin_set_power_spec_fitted,
        draw,
        elastic_power,
        enable_set_power_spec,
        firm_power,
        install_module,
        install_module_in_state,
        owner,
        power,
        power_up,
        set_desired,
        setup_entity,
        temp_action,
    },
    power_grid
};
use sui::{clock::{Self, Clock}, event, test_scenario as ts};

const MOD_A: u64 = 401;
const MOD_B: u64 = 402;
/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// Generator fuel factor 90 (MW per kg/s at `SCALE`), as the game server sends it.
const FUEL_FACTOR: u64 = 90_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;
/// 12 MW at `SCALE`.
const RAISED: u64 = 12_000_000_000;
/// 4 MW at `SCALE`.
const LOWERED: u64 = 4_000_000_000;
/// 20 MW at `SCALE`, above `OUTPUT`.
const TOO_BIG: u64 = 20_000_000_000;
/// Long enough to burn all the test fuel.
const DEPLETING_MS: u64 = 10_000_000_000_000;

/// Grid on, one online Generator of `OUTPUT`, the set-power-spec admin actions enabled.
fun powered(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[OUTPUT], vector[FUEL_FACTOR], clock);
    power_up(scenario, entity_id, 1, clock);
    enable_set_power_spec(scenario, entity_id);
    entity_id
}

/// `(power_req, is_firm, priority, desired_online)` stored for `module_id`.
fun stored_spec(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
): (u64, bool, u64, bool) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let state = power_grid::power_grid(&entity).module_state(module_id);
    let power_req = state.power_req();
    let firm = state.draw_kind().is_firm();
    let priority = state.priority();
    let desired = state.desired_online();
    ts::return_shared(entity);
    (power_req, firm, priority, desired)
}

fun entity_key_of(scenario: &mut ts::Scenario, entity_id: ID): EntityKey {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let key = entity.key();
    ts::return_shared(entity);
    key
}

fun grid_on(scenario: &mut ts::Scenario, entity_id: ID): bool {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let on = power_grid::power_grid(&entity).on_at_last_settled();
    ts::return_shared(entity);
    on
}

#[test]
fun raise_firm_draw_while_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        RAISED,
        power_grid::firm(),
        &clock,
    );

    let changed = event::events_by_type<PowerSpecChanged>();
    assert!(changed.length() == 1);
    let (changed_id, entity_key, module_id, power_req, draw_kind) = changed[
        0,
    ].power_spec_changed_fields();
    assert!(changed_id == entity_id && entity_key == entity_key_of(&mut scenario, entity_id));
    assert!(module_id == MOD_A && power_req == RAISED && draw_kind.is_firm());
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == RAISED);
    let (stored_req, firm, priority, desired) = stored_spec(&mut scenario, entity_id, MOD_A);
    assert!(stored_req == RAISED && firm && priority == 0 && desired);

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun lower_firm_draw_while_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        LOWERED,
        power_grid::firm(),
        &clock,
    );

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == LOWERED);

    clock.destroy_for_testing();
    scenario.end();
}

/// A module installed with no draw gets one while online, and starts drawing.
#[test]
fun set_draw_on_module_installed_without_power() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(0), true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        DRAW,
        power_grid::firm(),
        &clock,
    );

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Switching to Elastic takes what is left after the Firm modules.
#[test]
fun switch_firm_to_elastic() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_B, firm_power(LOWERED), true, &clock);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        TOO_BIG,
        power_grid::elastic(),
        &clock,
    );

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == OUTPUT - LOWERED);
    assert!(draw(&mut scenario, entity_id, MOD_B, &clock) == LOWERED);
    assert!(grid_on(&mut scenario, entity_id));
    let (_, firm, _, _) = stored_spec(&mut scenario, entity_id, MOD_A);
    assert!(!firm);

    clock.destroy_for_testing();
    scenario.end();
}

/// An offline module keeps the new spec and draws it once set online.
#[test]
fun offline_module_draws_new_spec_when_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, elastic_power(DRAW), &clock);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        RAISED,
        power_grid::firm(),
        &clock,
    );
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == RAISED);

    clock.destroy_for_testing();
    scenario.end();
}

/// Without the pre-filter, a Firm draw above capacity trips the grid.
#[test]
fun firm_draw_above_capacity_trips_grid() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        TOO_BIG,
        power_grid::firm(),
        &clock,
    );

    assert!(!grid_on(&mut scenario, entity_id));
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// After a trip, switching on trips again until the draw comes back down; then
/// the owner switches the grid on.
#[test]
fun trip_recovers_after_draw_lowered() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        TOO_BIG,
        power_grid::firm(),
        &clock,
    );

    power(&mut scenario, entity_id, true, &clock);
    assert!(!grid_on(&mut scenario, entity_id));

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        DRAW,
        power_grid::firm(),
        &clock,
    );
    power(&mut scenario, entity_id, true, &clock);
    assert!(grid_on(&mut scenario, entity_id));
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun fitted_firm_draw_within_capacity_applies() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);

    admin_set_power_spec_fitted(
        &mut scenario,
        entity_id,
        MOD_A,
        RAISED,
        power_grid::firm(),
        &clock,
    );

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == RAISED);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = power_grid::EWouldOverload)]
fun fitted_firm_draw_above_capacity_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);

    admin_set_power_spec_fitted(
        &mut scenario,
        entity_id,
        MOD_A,
        TOO_BIG,
        power_grid::firm(),
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun set_power_spec_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);

    admin_set_power_spec(
        &mut scenario,
        owner(),
        entity_id,
        MOD_A,
        0,
        power_grid::firm(),
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::EModuleNotConnected)]
fun set_power_spec_on_unconnected_module_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        DRAW,
        power_grid::firm(),
        &clock,
    );

    abort
}

#[test]
fun module_spec_unchanged_by_other_modules_update() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_B, firm_power(LOWERED), true, &clock);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_B,
        0,
        power_grid::firm(),
        &clock,
    );

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    assert!(draw(&mut scenario, entity_id, MOD_B, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// An online module lowered to no draw still reads Online and passes the online
/// check, since it needs no grant.
#[test]
fun module_lowered_to_no_draw_stays_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, elastic_power(DRAW), true, &clock);

    admin_set_power_spec(
        &mut scenario,
        admin(),
        entity_id,
        MOD_A,
        0,
        power_grid::elastic(),
        &clock,
    );

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::module_status(&entity, MOD_A, &clock) == power_grid::online_status());
    let (_, _, online) = power_grid::projected_status(&entity, &clock);
    assert!(online == vector[MOD_A]);
    ts::return_shared(entity);
    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, 0, power_grid::elastic()),
        |entity, req| grid_load::assert_online(entity, req, &clock),
    );

    clock.destroy_for_testing();
    scenario.end();
}

/// A module with no draw that is switched off fails the online check.
#[test, expected_failure(abort_code = grid_load::EModuleOff)]
fun module_with_no_draw_switched_off_fails_online_check() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(0), &clock);

    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, 0, power_grid::firm()),
        |entity, req| grid_load::assert_online(entity, req, &clock),
    );

    abort
}

/// A module with no draw reads `GridOff` and leaves the online list once the
/// grid is switched off.
#[test]
fun module_with_no_draw_reads_grid_off() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(0), true, &clock);

    power(&mut scenario, entity_id, false, &clock);

    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::module_status(&entity, MOD_A, &clock) == power_grid::grid_off_status());
    let (_, _, online) = power_grid::projected_status(&entity, &clock);
    assert!(online.is_empty());
    ts::return_shared(entity);

    clock.destroy_for_testing();
    scenario.end();
}

/// With the grid off, a module with no draw fails the online check.
#[test, expected_failure(abort_code = grid_load::EModuleOff)]
fun module_with_no_draw_on_grid_off_fails_online_check() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(0), true, &clock);
    power(&mut scenario, entity_id, false, &clock);

    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, 0, power_grid::firm()),
        |entity, req| grid_load::assert_online(entity, req, &clock),
    );

    abort
}

/// Out of fuel with no Firm load, the grid stays on, so a module with no draw
/// still reads Online and passes the online check.
#[test]
fun module_with_no_draw_stays_online_without_fuel() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(0), true, &clock);

    clock.set_for_testing(DEPLETING_MS);

    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::module_status(&entity, MOD_A, &clock) == power_grid::online_status());
    let (_, _, online) = power_grid::projected_status(&entity, &clock);
    assert!(online == vector[MOD_A]);
    ts::return_shared(entity);
    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, 0, power_grid::firm()),
        |entity, req| grid_load::assert_online(entity, req, &clock),
    );

    clock.destroy_for_testing();
    scenario.end();
}
