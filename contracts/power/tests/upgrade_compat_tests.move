#[test_only]
/// The paths kept for the fuel factor package upgrade: states written before
/// it, the deprecated `install` and the output-only admin update.
module power::upgrade_compat_tests;

use core::{admin_service, entity::Entity, test_helpers::{setup, take_acl}};
use power::{
    grid_generator,
    grid_scenario::{
        admin,
        admin_set_generator_fuels,
        enable_set_generator_output,
        fuel_factor,
        fuel_type,
        generator_id,
        mw,
        setup_entity,
    },
    power_grid
};
use sui::{clock::{Self, Clock}, event, test_scenario as ts};

/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// An impulse limit of 50 and a volatility limit of 1, at `SCALE`, as stored before the upgrade.
const LEGACY_IMPULSE: u64 = 50_000_000_000;
const LEGACY_VOLATILITY: u64 = 1_000_000_000;
const OTHER_TYPE: u64 = 8;
const NEW_FACTOR: u64 = 40_000_000_000;
const INSTALLED: u64 = 9_201;

fun one_generator(scenario: &mut ts::Scenario, clock: &Clock): ID {
    setup_entity(scenario, vector[OUTPUT], vector[fuel_factor()], clock)
}

/// Install offline Generator `INSTALLED` as stored before the upgrade, burning `fuel_type()`.
fun install_legacy(scenario: &mut ts::Scenario, entity_id: ID, selectable: vector<u64>) {
    ts::next_tx(scenario, admin());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = power_grid::install_legacy_generator_for_testing(
        &mut entity,
        INSTALLED,
        fuel_type(),
        selectable,
        OUTPUT,
        LEGACY_IMPULSE,
        LEGACY_VOLATILITY,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `(fuel types, fuel factors, impulse_limit, volatility_limit, max_output_mw)` of Generator `id`.
fun read(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    id: u64,
): (vector<u64>, vector<u64>, u64, u64, u64) {
    ts::next_tx(scenario, admin());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let state = power_grid::generator_state(&entity, id);
    let types = state.generator_fuel_types();
    let factors = state.generator_fuel_factors();
    let (impulse, volatility, output) = (
        state.impulse_limit(),
        state.volatility_limit(),
        state.max_output_mw(),
    );
    assert!(state.selectable_fuel_types() == types);
    ts::return_shared(entity);
    (types, factors, impulse, volatility, output)
}

#[test]
fun legacy_fixed_type_reads_impulse_limit_as_factor() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = one_generator(&mut scenario, &clock);
    install_legacy(&mut scenario, entity_id, vector[]);
    let (types, factors, _, _, _) = read(&mut scenario, entity_id, INSTALLED);
    assert!(types == vector[fuel_type()] && factors == vector[LEGACY_IMPULSE]);
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun legacy_selectable_types_share_impulse_limit() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = one_generator(&mut scenario, &clock);
    install_legacy(&mut scenario, entity_id, vector[fuel_type(), OTHER_TYPE]);
    let (types, factors, _, _, _) = read(&mut scenario, entity_id, INSTALLED);
    assert!(types == vector[fuel_type(), OTHER_TYPE]);
    assert!(factors == vector[LEGACY_IMPULSE, LEGACY_IMPULSE]);
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun admin_fuels_rewrite_a_legacy_state() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = one_generator(&mut scenario, &clock);
    install_legacy(&mut scenario, entity_id, vector[]);
    enable_set_generator_output(&mut scenario, entity_id);
    admin_set_generator_fuels(
        &mut scenario,
        admin(),
        entity_id,
        INSTALLED - generator_id(0),
        OUTPUT,
        vector[fuel_type(), OTHER_TYPE],
        vector[NEW_FACTOR, fuel_factor()],
        &clock,
    );
    let (types, factors, impulse, volatility, _) = read(&mut scenario, entity_id, INSTALLED);
    assert!(types == vector[fuel_type(), OTHER_TYPE]);
    assert!(factors == vector[NEW_FACTOR, fuel_factor()]);
    assert!(impulse == 0 && volatility == 0);
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun output_only_update_keeps_fuels_and_allows_zero() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = one_generator(&mut scenario, &clock);
    enable_set_generator_output(&mut scenario, entity_id);
    ts::next_tx(&mut scenario, admin());
    let mut entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let acl = take_acl(&scenario);
    let mut req = entity.interact(b"admin_set_generator_output".to_string(), scenario.ctx());
    grid_generator::admin_set_generator_output(&mut entity, &mut req, generator_id(0), 0, &clock);
    power::grid_scenario::close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
    let (types, factors, _, _, output) = read(&mut scenario, entity_id, generator_id(0));
    assert!(types == vector[fuel_type()] && factors == vector[fuel_factor()] && output == 0);
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
fun deprecated_install_uses_impulse_limit_for_every_type() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = one_generator(&mut scenario, &clock);
    ts::next_tx(&mut scenario, admin());
    let mut entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let acl = take_acl(&scenario);
    let mut req = grid_generator::install(
        &mut entity,
        INSTALLED,
        option::none(),
        OTHER_TYPE,
        vector[fuel_type(), OTHER_TYPE],
        mw(0),
        LEGACY_IMPULSE,
        LEGACY_VOLATILITY,
        false,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
    let set = event::events_by_type<grid_generator::GeneratorFuelsSet>();
    let (_, set_id, _, set_factors) = set[set.length() - 1].generator_fuels_set_fields();
    assert!(set_id == INSTALLED && set_factors == vector[LEGACY_IMPULSE, LEGACY_IMPULSE]);
    let (types, factors, impulse, volatility, output) = read(&mut scenario, entity_id, INSTALLED);
    assert!(types == vector[fuel_type(), OTHER_TYPE]);
    assert!(factors == vector[LEGACY_IMPULSE, LEGACY_IMPULSE]);
    assert!(impulse == 0 && volatility == 0 && output == 0);
    clock.destroy_for_testing();
    scenario.end();
}
