#[test_only]
module power::grid_load_tests;

use core::{entity::Entity, test_helpers::{claim, setup, take_acl, take_registry}};
use power::{
    grid_load,
    grid_scenario::{
        Self,
        catch_up,
        deposit_fuel,
        disconnect_consumer,
        draw,
        firm_power,
        elastic_power,
        install_module,
        mw,
        power,
        power_up,
        projected,
        set_desired,
        set_desired_batch,
        set_priority,
        setup_entity,
        settled_fuel,
        starting_fuel,
        stored_draw,
        temp_action,
        uninstall_module,
        uninstall_modules,
        impulse,
        burden,
        admin,
        owner,
    },
    power_grid
};
use sui::{clock::{Self, Clock}, test_scenario as ts};

const MOD_A: u64 = 401;
const MOD_B: u64 = 402;
const MOD_E: u64 = 403;
const MOD_F: u64 = 404;
/// The overview's power example modules.
const OV_A: u64 = 501;
const OV_B: u64 = 502;
const OV_C: u64 = 503;
const OV_D: u64 = 504;
const OV_E: u64 = 505;
/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// Impulse limit 100, above the test fuel's impulse, so it never caps.
const IMPULSE_LIMIT: u64 = 100_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;
/// Long enough at 10 MW that the whole tank burns, in ms.
const DEPLETING_MS: u64 = 10_000_000_000_000;
/// A fuel type no bay holds.
const OTHER_TYPE: u64 = 8;

/// Grid on, one online Generator of `OUTPUT`, fuel full. Modules are installed by the test.
fun powered(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[OUTPUT], vector[IMPULSE_LIMIT], clock);
    power_up(scenario, entity_id, 1, clock);
    entity_id
}

/// `(live draw, desired_online, connected module count)` at `clock`.
fun projected_module(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    clock: &Clock,
): (u64, bool, u64) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let states = power_grid::projected_module_states(&entity, clock);
    let live_draw = states.get(&module_id).active_draw_at_last_settled();
    let desired = states.get(&module_id).desired_online();
    let count = states.length();
    ts::return_shared(entity);
    (live_draw, desired, count)
}

/// `(online, desired_online, draw_at_last_settle)` for `module_id`, as of the last settle.
fun module_flags(scenario: &mut ts::Scenario, entity_id: ID, module_id: u64): (bool, bool, u64) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let state = power_grid::power_grid(&entity).module_state(module_id);
    let granted = state.active_draw_at_last_settled();
    let desired = state.desired_online();
    ts::return_shared(entity);
    (granted > 0, desired, granted)
}

// === Connect and disconnect ===

#[test]
fun install_connects_module_offline() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    let (online, desired, granted) = module_flags(&mut scenario, entity_id, MOD_A);
    assert!(!online);
    assert!(!desired);
    assert!(granted == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// Modules cannot connect to a Creation without an installed grid.
#[test, expected_failure(abort_code = power_grid::EComponentMissing)]
fun install_without_grid_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    ts::next_tx(&mut scenario, admin());
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let entity = claim(&mut registry, &acl, 2, scenario.ctx());
    let entity_id = entity.id();
    entity.share();
    ts::return_shared(acl);
    ts::return_shared(registry);

    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    abort
}

#[test]
fun uninstall_disconnects_and_others_regrant() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_E, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == OUTPUT - DRAW);

    uninstall_module(&mut scenario, entity_id, MOD_A, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// A locked entity (mid-interaction) must not let a module's permit disconnect a
/// module that is still installed. That would strand its component.
#[test, expected_failure(abort_code = grid_load::EModuleStillInstalled)]
fun disconnect_while_installed_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, DRAW, power_grid::firm()),
        |entity, _req| disconnect_consumer(entity, MOD_A, &clock),
    );

    abort
}

#[test, expected_failure(abort_code = power_grid::EModuleNotConnected)]
fun desired_state_on_unknown_module_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    abort
}

/// A module that needs no power still connects. Desired online, it draws nothing
/// and leaves the rest of the capacity for other modules.
#[test]
fun connect_zero_power_req_draws_nothing() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(0), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_B, true, &clock);

    let (online, desired, granted) = module_flags(&mut scenario, entity_id, MOD_A);
    assert!(!online);
    assert!(desired);
    assert!(granted == 0);
    assert!(draw(&mut scenario, entity_id, MOD_B, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

// === Desired state and grants ===

#[test]
fun desired_firm_module_draws_when_it_fits() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    let (_, _, used, online) = projected(&mut scenario, entity_id, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    assert!(used == DRAW);
    assert!(online == vector[MOD_A]);
    assert!(stored_draw(&mut scenario, entity_id, MOD_A) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Firm draws are all or nothing: when two desired Firm modules do not both fit,
/// the grid trips and neither draws. Stepping one down leaves it tripped; the
/// other draws once the owner switches the grid on.
#[test]
fun firm_modules_are_all_or_nothing() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    set_desired(&mut scenario, entity_id, MOD_B, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    assert!(draw(&mut scenario, entity_id, MOD_B, &clock) == 0);

    set_desired(&mut scenario, entity_id, MOD_B, false, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Elastic takes the leftover after Firm, up to its own ask.
#[test]
fun elastic_takes_leftover_after_firm() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_E, true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == OUTPUT - DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Elastic never blocks Firm: a Firm module that fits still draws in full.
#[test]
fun elastic_does_not_block_firm() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(OUTPUT), &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_E, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Elastic asks that overflow the leftover fill in connect order: 5 MW left
/// after Firm, asks of 6 and 4 get 5 and 0.
#[test]
fun elastic_first_ask_takes_the_leftover() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(mw(6)), &clock);
    install_module(&mut scenario, entity_id, MOD_F, elastic_power(mw(4)), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_E, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_F, true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == mw(5));
    assert!(draw(&mut scenario, entity_id, MOD_F, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// The first Elastic ask is met in full and the next gets what is left:
/// 5 MW left after Firm, asks of 4 and 4 get 4 and 1.
#[test]
fun elastic_next_ask_gets_what_is_left() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(mw(4)), &clock);
    install_module(&mut scenario, entity_id, MOD_F, elastic_power(mw(4)), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_E, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_F, true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == mw(4));
    assert!(draw(&mut scenario, entity_id, MOD_F, &clock) == mw(1));

    clock.destroy_for_testing();
    scenario.end();
}

// === Fractional MW ===

/// A 2.5 MW Generator runs a 0.5 MW Firm module: capacity and draw read back
/// exactly, and 10 s at impulse 90 burns a twentieth of 10 MW's 1_111_111_112.
#[test]
fun fractional_firm_draw_reads_back_exactly() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(
        &mut scenario,
        vector[2_500_000_000],
        vector[IMPULSE_LIMIT],
        &clock,
    );
    power_up(&mut scenario, entity_id, 1, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(500_000_000), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    let (_, capacity, used, online) = projected(&mut scenario, entity_id, &clock);
    assert!(capacity == 2_500_000_000 && used == 500_000_000 && online == vector[MOD_A]);
    assert!(stored_draw(&mut scenario, entity_id, MOD_A) == 500_000_000);

    clock.set_for_testing(10_000);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel() - 55_555_556);

    clock.destroy_for_testing();
    scenario.end();
}

/// Elastic takes a fractional leftover: 2.5 MW less 0.75 MW Firm leaves 1.75 MW
/// for a 3 MW ask.
#[test]
fun elastic_takes_a_fractional_leftover() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(
        &mut scenario,
        vector[2_500_000_000],
        vector[IMPULSE_LIMIT],
        &clock,
    );
    power_up(&mut scenario, entity_id, 1, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(750_000_000), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(mw(3)), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_E, true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 750_000_000);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == 1_750_000_000);
    let (_, _, used, _) = projected(&mut scenario, entity_id, &clock);
    assert!(used == mw(2) + 500_000_000);

    clock.destroy_for_testing();
    scenario.end();
}

/// The overview's power example on a 100 MW limit, step by step.
#[test]
fun overview_power_example() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[mw(100)], vector[IMPULSE_LIMIT], &clock);
    power_up(&mut scenario, entity_id, 1, &clock);
    install_module(&mut scenario, entity_id, OV_A, firm_power(mw(70)), &clock);
    install_module(&mut scenario, entity_id, OV_B, firm_power(mw(20)), &clock);
    install_module(&mut scenario, entity_id, OV_C, elastic_power(mw(30)), &clock);
    install_module(&mut scenario, entity_id, OV_D, firm_power(mw(10)), &clock);
    install_module(&mut scenario, entity_id, OV_E, firm_power(mw(20)), &clock);

    // A needs 70, B needs 20: both run, 10 spare.
    set_desired(&mut scenario, entity_id, OV_A, true, &clock);
    set_desired(&mut scenario, entity_id, OV_B, true, &clock);
    assert!(draw(&mut scenario, entity_id, OV_A, &clock) == mw(70));
    assert!(draw(&mut scenario, entity_id, OV_B, &clock) == mw(20));
    // C asks to charge at 30 and gets the 10 left.
    set_desired(&mut scenario, entity_id, OV_C, true, &clock);
    assert!(draw(&mut scenario, entity_id, OV_C, &clock) == mw(10));
    // D's fixed 10 comes before charging, so C drops to 0.
    set_desired(&mut scenario, entity_id, OV_D, true, &clock);
    assert!(draw(&mut scenario, entity_id, OV_D, &clock) == mw(10));
    assert!(draw(&mut scenario, entity_id, OV_C, &clock) == 0);
    // E's 20 overloads: the grid trips.
    set_desired(&mut scenario, entity_id, OV_E, true, &clock);
    let (_, capacity, used, online) = projected(&mut scenario, entity_id, &clock);
    assert!(capacity == 0 && used == 0 && online.is_empty());
    // E off again: still tripped until the owner switches the grid on.
    set_desired(&mut scenario, entity_id, OV_E, false, &clock);
    assert!(draw(&mut scenario, entity_id, OV_A, &clock) == 0);
    power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, OV_A, &clock) == mw(70));
    assert!(draw(&mut scenario, entity_id, OV_B, &clock) == mw(20));
    assert!(draw(&mut scenario, entity_id, OV_D, &clock) == mw(10));
    assert!(draw(&mut scenario, entity_id, OV_C, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// Intent is accepted with no power. Switching on before a Generator is online
/// trips the grid; it draws once a Generator is online and the grid is on.
#[test]
fun desired_state_is_stored_without_power() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[OUTPUT], vector[IMPULSE_LIMIT], &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    let (online, desired, granted) = module_flags(&mut scenario, entity_id, MOD_A);
    assert!(!online);
    assert!(desired);
    assert!(granted == 0);

    power(&mut scenario, entity_id, true, &clock);
    assert!(!power_grid_on(&mut scenario, entity_id));
    grid_scenario::set_generator(&mut scenario, entity_id, 0, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Switching the grid off drops every grant, and switching it back on regrants
/// without any owner action on the modules.
#[test]
fun power_off_drops_and_power_on_regrants() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    power(&mut scenario, entity_id, false, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    assert!(stored_draw(&mut scenario, entity_id, MOD_A) == 0);
    let (_, desired, _) = module_flags(&mut scenario, entity_id, MOD_A);
    assert!(desired);

    power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun generator_offline_trips_until_power_on() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    grid_scenario::set_generator(&mut scenario, entity_id, 0, false, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    grid_scenario::set_generator(&mut scenario, entity_id, 0, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Priority is stored but grants ignore it in v1.
#[test]
fun priority_does_not_change_grants() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_priority(&mut scenario, entity_id, MOD_A, 7, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::power_grid(&entity).module_state(MOD_A).priority() == 7);
    ts::return_shared(entity);

    clock.destroy_for_testing();
    scenario.end();
}

// === Fuel depletion ===

/// Depletion writes nothing on its own. The views read zero, and the stored
/// grant and fuel stay until the next settle.
#[test]
fun depletion_is_view_only_until_settle() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    let (live_draw, desired, count) = projected_module(&mut scenario, entity_id, MOD_A, &clock);
    assert!(live_draw == DRAW);
    assert!(desired);
    assert!(count == 1);

    clock.set_for_testing(DEPLETING_MS);
    let (fuel_left, capacity, used, online) = projected(&mut scenario, entity_id, &clock);
    assert!(fuel_left == 0);
    assert!(capacity == 0);
    assert!(used == 0);
    assert!(online.is_empty());
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    let (live_draw, desired, count) = projected_module(&mut scenario, entity_id, MOD_A, &clock);
    assert!(live_draw == 0);
    assert!(desired);
    assert!(count == 1);
    assert!(stored_draw(&mut scenario, entity_id, MOD_A) == DRAW);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());

    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == 0);
    assert!(stored_draw(&mut scenario, entity_id, MOD_A) == 0);
    let (_, desired, _) = module_flags(&mut scenario, entity_id, MOD_A);
    assert!(desired);

    clock.destroy_for_testing();
    scenario.end();
}

/// Running dry trips the grid. Refuelling leaves it tripped; the desired module
/// draws again once the owner switches the grid on.
#[test]
fun refuel_leaves_grid_tripped() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    clock.set_for_testing(DEPLETING_MS);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    deposit_fuel(&mut scenario, entity_id, 100, impulse(), burden(), &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    assert!(!power_grid_on(&mut scenario, entity_id));
    power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// A run-out tripped the grid but nothing settled since. Power On settles first,
/// so it sees the trip instead of aborting `EAlreadyOn`; with no fuel it trips again.
#[test]
fun power_on_after_unsettled_trip_does_not_abort() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    clock.set_for_testing(DEPLETING_MS);
    assert!(power_grid_on(&mut scenario, entity_id));
    power(&mut scenario, entity_id, true, &clock);
    assert!(!power_grid_on(&mut scenario, entity_id));
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    deposit_fuel(&mut scenario, entity_id, 100, impulse(), burden(), &clock);
    power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// Power Off after an unsettled trip aborts: settling shows the grid is already off.
#[test, expected_failure(abort_code = power_grid::EAlreadyOff)]
fun power_off_after_unsettled_trip_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    clock.set_for_testing(DEPLETING_MS);
    power(&mut scenario, entity_id, false, &clock);

    abort
}

// === Consumer checks ===

#[test]
fun online_check_passes_while_granted() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, DRAW, power_grid::firm()),
        |entity, req| grid_load::assert_online(entity, req, &clock),
    );

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_load::ENoGrant)]
fun online_check_aborts_when_not_desired() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, DRAW, power_grid::firm()),
        |entity, req| grid_load::assert_online(entity, req, &clock),
    );

    abort
}

#[test, expected_failure(abort_code = grid_load::EOutOfFuel)]
fun online_check_aborts_after_fuel_runs_out() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    clock.set_for_testing(DEPLETING_MS);
    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_A, DRAW, power_grid::firm()),
        |entity, req| grid_load::assert_online(entity, req, &clock),
    );

    abort
}

/// `power_grid::refresh` skips its regrant on a grid already settled now, so every
/// change must leave the grants a regrant would give.
#[test]
fun every_change_leaves_nothing_to_regrant() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    let (a, b) = (MOD_A, MOD_B);
    install_module(&mut scenario, entity_id, a, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, b, elastic_power(DRAW), &clock);
    assert_regranted(&mut scenario, entity_id);

    set_desired(&mut scenario, entity_id, b, true, &clock);
    assert_regranted(&mut scenario, entity_id);
    set_desired(&mut scenario, entity_id, a, true, &clock);
    assert_regranted(&mut scenario, entity_id);
    set_priority(&mut scenario, entity_id, b, 1, &clock);
    assert_regranted(&mut scenario, entity_id);

    grid_scenario::enable_withdraw(&mut scenario, entity_id);
    grid_scenario::withdraw(&mut scenario, admin(), entity_id, power_grid::scale(), &clock);
    assert_regranted(&mut scenario, entity_id);
    grid_scenario::enable_siphon(&mut scenario, entity_id);
    grid_scenario::siphon(
        &mut scenario,
        admin(),
        entity_id,
        grid_scenario::fuel_bay_id(),
        power_grid::scale(),
        &clock,
    );
    assert_regranted(&mut scenario, entity_id);
    grid_scenario::deposit_fuel(&mut scenario, entity_id, 1, impulse(), burden(), &clock);
    assert_regranted(&mut scenario, entity_id);

    // Each of these trips the grid while Firm module `a` is desired online.
    grid_scenario::set_generator(&mut scenario, entity_id, 0, false, &clock);
    assert_regranted(&mut scenario, entity_id);
    grid_scenario::set_generator(&mut scenario, entity_id, 0, true, &clock);
    assert_regranted(&mut scenario, entity_id);
    power(&mut scenario, entity_id, true, &clock);
    assert_regranted(&mut scenario, entity_id);
    grid_scenario::set_fuel_bay(
        &mut scenario,
        entity_id,
        grid_scenario::fuel_bay_id(),
        false,
        &clock,
    );
    assert_regranted(&mut scenario, entity_id);
    grid_scenario::set_fuel_bay(
        &mut scenario,
        entity_id,
        grid_scenario::fuel_bay_id(),
        true,
        &clock,
    );
    assert_regranted(&mut scenario, entity_id);

    power(&mut scenario, entity_id, true, &clock);
    uninstall_module(&mut scenario, entity_id, a, &clock);
    assert_regranted(&mut scenario, entity_id);

    // The one change that does not regrant: only an offline Generator takes it.
    grid_scenario::install_generator_in_state(
        &mut scenario,
        entity_id,
        grid_scenario::generator_id(1),
        grid_scenario::fuel_type(),
        vector[grid_scenario::fuel_type(), OTHER_TYPE],
        OUTPUT,
        IMPULSE_LIMIT,
        grid_scenario::volatility_limit(),
        false,
        &clock,
    );
    assert_regranted(&mut scenario, entity_id);
    grid_scenario::set_generator_fuel_type(
        &mut scenario,
        entity_id,
        grid_scenario::generator_id(1),
        OTHER_TYPE,
    );
    assert_regranted(&mut scenario, entity_id);

    clock.destroy_for_testing();
    scenario.end();
}

/// Abort unless a regrant of the stored grid would change nothing.
fun assert_regranted(scenario: &mut ts::Scenario, entity_id: ID) {
    ts::next_tx(scenario, admin());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let grid = power_grid::power_grid(&entity);
    let mut regranted = grid.copy_for_testing();
    regranted.regrant_reference(entity_id);
    power_grid::assert_same_for_testing(grid, &regranted);
    regranted.destroy_for_testing();
    ts::return_shared(entity);
}

/// Whether the grid is on, as stored.
fun power_grid_on(scenario: &mut ts::Scenario, entity_id: ID): bool {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let on = power_grid::power_grid(&entity).on_at_last_settled();
    ts::return_shared(entity);
    on
}

/// Power On while the desired Firm load still doesn't fit trips the grid again.
#[test]
fun power_on_that_does_not_fit_trips_again() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_B, true, &clock);
    assert!(!power_grid_on(&mut scenario, entity_id));

    power(&mut scenario, entity_id, true, &clock);
    assert!(!power_grid_on(&mut scenario, entity_id));
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// With no Firm load, running dry leaves nothing overloaded: the grid stays on.
#[test]
fun elastic_run_out_does_not_trip() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, elastic_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    clock.set_for_testing(DEPLETING_MS);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(power_grid_on(&mut scenario, entity_id));
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

// === Power Off and Power On ===

/// A module switched off while power is off stays off after Power On; the
/// others set to run come back.
#[test]
fun module_switched_off_during_power_off_stays_off() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(mw(5)), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(mw(5)), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_B, true, &clock);

    power(&mut scenario, entity_id, false, &clock);
    set_desired(&mut scenario, entity_id, MOD_B, false, &clock);
    power(&mut scenario, entity_id, true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == mw(5));
    assert!(draw(&mut scenario, entity_id, MOD_B, &clock) == 0);
    let (_, desired_b, _) = module_flags(&mut scenario, entity_id, MOD_B);
    assert!(!desired_b);

    clock.destroy_for_testing();
    scenario.end();
}

// === No fuel ===

/// The only Generator burns a type no bay holds. Switching a Firm module on is
/// accepted and stored, but it doesn't fit the 0 MW limit: the grid trips and
/// the module reads `NoFuel`.
#[test]
fun switch_on_without_fuel_trips_and_reads_no_fuel() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    grid_scenario::install_generator(
        &mut scenario,
        entity_id,
        grid_scenario::generator_id(0),
        OTHER_TYPE,
        vector[],
        OUTPUT,
        IMPULSE_LIMIT,
        grid_scenario::volatility_limit(),
        &clock,
    );
    power_up(&mut scenario, entity_id, 1, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    let (online, desired, _) = module_flags(&mut scenario, entity_id, MOD_A);
    assert!(!online && desired);
    assert!(!power_grid_on(&mut scenario, entity_id));
    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::module_status(&entity, MOD_A, &clock) == power_grid::no_fuel_status());
    ts::return_shared(entity);

    clock.destroy_for_testing();
    scenario.end();
}

// === Batch desired state ===

/// One batch call gives the same grants as one call per module.
#[test]
fun batch_matches_single_calls() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(DRAW), &clock);
    set_desired_batch(&mut scenario, entity_id, vector[MOD_A, MOD_E], true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == OUTPUT - DRAW);
    let (_, desired_a, _) = module_flags(&mut scenario, entity_id, MOD_A);
    let (_, desired_e, _) = module_flags(&mut scenario, entity_id, MOD_E);
    assert!(desired_a && desired_e);

    set_desired_batch(&mut scenario, entity_id, vector[MOD_A, MOD_E], false, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == 0);
    let (_, desired_a, _) = module_flags(&mut scenario, entity_id, MOD_A);
    let (_, desired_e, _) = module_flags(&mut scenario, entity_id, MOD_E);
    assert!(!desired_a && !desired_e);

    clock.destroy_for_testing();
    scenario.end();
}

/// A batch whose Firm need exceeds capacity trips the grid, as single calls do.
#[test]
fun batch_firm_over_capacity_trips() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);
    set_desired_batch(&mut scenario, entity_id, vector[MOD_A, MOD_B], true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    assert!(draw(&mut scenario, entity_id, MOD_B, &clock) == 0);
    assert!(!power_grid_on(&mut scenario, entity_id));

    clock.destroy_for_testing();
    scenario.end();
}

/// A batch naming a module that is not connected aborts as a whole.
#[test, expected_failure(abort_code = power_grid::EModuleNotConnected)]
fun batch_with_unknown_module_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired_batch(&mut scenario, entity_id, vector[MOD_A, MOD_B], true, &clock);

    abort
}

/// IDs in any order give the same result.
#[test]
fun batch_accepts_unordered_ids() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(DRAW), &clock);
    set_desired_batch(&mut scenario, entity_id, vector[MOD_E, MOD_A], true, &clock);

    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == OUTPUT - DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = power_grid::EDuplicateModule)]
fun batch_with_duplicate_id_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    set_desired_batch(&mut scenario, entity_id, vector[MOD_A, MOD_A], true, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_load::ENoModules)]
fun empty_batch_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    set_desired_batch(&mut scenario, entity_id, vector[], true, &clock);

    abort
}

/// Only the owner can set desired states in a batch.
#[test, expected_failure(abort_code = core::request::ERequestNotComplete)]
fun batch_by_non_owner_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    grid_scenario::as_stranger!(
        &mut scenario,
        entity_id,
        grid_scenario::operate_action_name(),
        |entity, req| grid_load::set_desired_states(entity, req, vector[MOD_A], true, &clock),
    );

    abort
}

// === Access ===

/// Only the owner can set a module's desired state.
#[test, expected_failure(abort_code = core::request::ERequestNotComplete)]
fun desired_state_by_non_owner_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    grid_scenario::as_stranger!(
        &mut scenario,
        entity_id,
        grid_scenario::operate_action_name(),
        |entity, req| grid_load::set_desired_state(entity, req, MOD_A, true, &clock),
    );

    abort
}

/// Only the owner can move a module's priority.
#[test, expected_failure(abort_code = core::request::ERequestNotComplete)]
fun set_priority_by_non_owner_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    grid_scenario::as_stranger!(
        &mut scenario,
        entity_id,
        grid_scenario::operate_action_name(),
        |entity, req| grid_load::set_priority(entity, req, MOD_A, 3, &clock),
    );

    abort
}

// === disconnect_batch ===

#[test]
fun uninstall_batch_disconnects_all_and_others_regrant() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW / 2), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW / 2), &clock);
    install_module(&mut scenario, entity_id, MOD_E, elastic_power(DRAW), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_B, true, &clock);
    set_desired(&mut scenario, entity_id, MOD_E, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == OUTPUT - DRAW);

    uninstall_modules(&mut scenario, entity_id, vector[MOD_B, MOD_A], &clock);

    ts::next_tx(&mut scenario, admin());
    {
        let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
        let grid = power_grid::power_grid(&entity);
        assert!(!grid.is_module_connected(MOD_A) && !grid.is_module_connected(MOD_B));
        ts::return_shared(entity);
    };
    assert!(draw(&mut scenario, entity_id, MOD_E, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_load::EModuleStillInstalled)]
fun disconnect_batch_while_installed_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = powered(&mut scenario, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);
    install_module(&mut scenario, entity_id, MOD_B, firm_power(DRAW), &clock);
    uninstall_module(&mut scenario, entity_id, MOD_A, &clock);

    temp_action!(
        &mut scenario,
        entity_id,
        power_grid::online_requirement(MOD_B, DRAW, power_grid::firm()),
        |entity, _req| grid_scenario::disconnect_consumers(entity, vector[MOD_B], &clock),
    );

    abort
}
