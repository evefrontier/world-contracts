/// Installs that start the grid, a Generator, a fuel bay or a module online.
#[test_only]
module power::install_state_tests;

use core::{admin_service, entity::Entity, test_helpers::{claim, setup, take_acl, take_registry}};
use power::{
    grid_scenario::{
        admin_deposit,
        draw,
        enable_admin_deposit,
        fuel_capacity,
        impulse,
        kg,
        starting_units,
        firm_power,
        fuel_type,
        generator_id,
        install_fuel_in_state,
        install_generator_in_state,
        install_module_in_state,
        owner,
        power,
        power_up,
        setup_entity,
        admin,
        volatility_limit,
    },
    power_grid
};
use sui::{clock::{Self, Clock}, test_scenario as ts};

const MOD_A: u64 = 401;
const NEW_BAY: u64 = 9_002;
/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// Impulse limit 100, above the test fuel's impulse, so it never caps.
const IMPULSE_LIMIT: u64 = 100_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;

/// Whether the grid was on at its last settle.
fun grid_on(scenario: &mut ts::Scenario, entity_id: ID): bool {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let on = power_grid::power_grid(&entity).on_at_last_settled();
    ts::return_shared(entity);
    on
}

/// Claim item `item_id`, install a grid switched `on`, and share it.
fun new_grid(scenario: &mut ts::Scenario, item_id: u64, on: bool, clock: &Clock): ID {
    ts::next_tx(scenario, admin());
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut entity = claim(&mut registry, &acl, item_id, scenario.ctx());
    let mut req = power_grid::install(&mut entity, on, clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    let entity_id = entity.id();
    entity.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    entity_id
}

#[test]
fun grid_installed_on() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let on_id = new_grid(&mut scenario, 5, true, &clock);
    let off_id = new_grid(&mut scenario, 6, false, &clock);
    assert!(grid_on(&mut scenario, on_id));
    assert!(!grid_on(&mut scenario, off_id));
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun generator_installed_online_powers_module() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    power(&mut scenario, entity_id, true, &clock);
    install_generator_in_state(
        &mut scenario,
        entity_id,
        generator_id(0),
        fuel_type(),
        vector[],
        OUTPUT,
        IMPULSE_LIMIT,
        volatility_limit(),
        true,
        &clock,
    );
    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::generator_state(&entity, generator_id(0)).online());
    ts::return_shared(entity);

    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    assert!(grid_on(&mut scenario, entity_id));
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun fuel_bay_installed_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel_in_state(&mut scenario, entity_id, NEW_BAY, 1_000, true, &clock);
    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::fuel_bay_state(&entity, NEW_BAY).bay_online());
    ts::return_shared(entity);
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun module_installed_online_draws() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[OUTPUT], vector[IMPULSE_LIMIT], &clock);
    power_up(&mut scenario, entity_id, 1, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::power_grid(&entity).module_state(MOD_A).desired_online());
    ts::return_shared(entity);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    clock.destroy_for_testing();
    scenario.end();
}

/// A Firm module installed online with no capacity trips the grid, as any
/// other change that leaves desired Firm need above capacity does.
#[test]
fun firm_module_online_without_capacity_trips_grid() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    power(&mut scenario, entity_id, true, &clock);
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    assert!(!grid_on(&mut scenario, entity_id));
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    clock.destroy_for_testing();
    scenario.end();
}

/// The admin alone brings a new creation online: grid installed on, bay
/// installed online and filled through the admin deposit, then a Generator and a
/// Firm module installed online. The entity has no owner access minted.
#[test]
fun admin_only_startup_powers_module() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_grid(&mut scenario, 7, true, &clock);
    install_fuel_in_state(&mut scenario, entity_id, NEW_BAY, fuel_capacity() * kg(), true, &clock);
    enable_admin_deposit(&mut scenario, entity_id);
    admin_deposit(
        &mut scenario,
        admin(),
        entity_id,
        NEW_BAY,
        fuel_type(),
        starting_units(),
        impulse(),
        &clock,
    );
    install_generator_in_state(
        &mut scenario,
        entity_id,
        generator_id(0),
        fuel_type(),
        vector[],
        OUTPUT,
        IMPULSE_LIMIT,
        volatility_limit(),
        true,
        &clock,
    );
    install_module_in_state(&mut scenario, entity_id, MOD_A, firm_power(DRAW), true, &clock);
    assert!(grid_on(&mut scenario, entity_id));
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);
    clock.destroy_for_testing();
    scenario.end();
}
