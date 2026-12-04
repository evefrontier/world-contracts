#[test_only]
module power::admin_ops_tests;

use core::{access, access_cap::AccessCap, admin_service, entity::Entity, test_helpers::setup};
use power::{
    grid_fuel,
    grid_generator,
    grid_load,
    grid_scenario::{
        admin,
        as_admin,
        as_owner,
        draw,
        enable_admin_action,
        firm_power,
        fuel_bay_id,
        generator_id,
        install_module,
        operate_action_name,
        owner,
        setup_entity,
        stranger,
    },
    power_grid
};
use std::string;
use sui::{clock::{Self, Clock}, event, test_scenario as ts};

const MOD_A: u64 = 401;
/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// Impulse limit 100, above the test fuel's impulse, so it never caps.
const IMPULSE_LIMIT: u64 = 100_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;

/// One admin action on `admin_operate_grid_requirement` serves every `admin_*` grid operation.
const ADMIN_OPERATE: vector<u8> = b"admin_operate_grid";

/// A new creation: grid off, one offline Generator of `OUTPUT`, an online fuel
/// bay, and module `MOD_A` connected desired offline. The admin action is enabled.
fun new_creation(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[OUTPUT], vector[IMPULSE_LIMIT], clock);
    install_module(scenario, entity_id, MOD_A, firm_power(DRAW), clock);
    enable_admin_action(
        scenario,
        entity_id,
        ADMIN_OPERATE,
        power_grid::admin_operate_grid_requirement(),
    );
    entity_id
}

/// OWNER edits the policy with `$edit`, signing with the owner cap.
macro fun owner_edits(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $edit: |&mut Entity, &mut TxContext| -> core::request::Request,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, owner());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut req = $edit(&mut entity, scenario.ctx());
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

fun admin_power(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    on: bool,
    clock: &Clock,
) {
    as_admin!(
        scenario,
        sender,
        entity_id,
        ADMIN_OPERATE,
        |entity, req| power_grid::admin_set_power_grid(entity, req, on, clock),
    );
}

fun admin_generator(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    online: bool,
    clock: &Clock,
) {
    as_admin!(
        scenario,
        sender,
        entity_id,
        ADMIN_OPERATE,
        |entity, req| grid_generator::admin_set_generator(
            entity,
            req,
            generator_id(0),
            online,
            clock,
        ),
    );
}

fun admin_fuel_bay(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    online: bool,
    clock: &Clock,
) {
    as_admin!(
        scenario,
        sender,
        entity_id,
        ADMIN_OPERATE,
        |entity, req| grid_fuel::admin_set_fuel_bay(entity, req, fuel_bay_id(), online, clock),
    );
}

fun admin_desired(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    module_id: u64,
    online: bool,
    clock: &Clock,
) {
    as_admin!(
        scenario,
        sender,
        entity_id,
        ADMIN_OPERATE,
        |entity, req| grid_load::admin_set_desired_state(entity, req, module_id, online, clock),
    );
}

/// `(grid on, generator online, bay online, module desired online)` now.
fun flags(scenario: &mut ts::Scenario, entity_id: ID, clock: &Clock): (bool, bool, bool, bool) {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let on = power_grid::projected_on(&entity, clock);
    let generator = power_grid::generator_state(&entity, generator_id(0)).online();
    let bay = power_grid::fuel_bay_state(&entity, fuel_bay_id()).bay_online();
    let desired = power_grid::power_grid(&entity).module_state(MOD_A).desired_online();
    ts::return_shared(entity);
    (on, generator, bay, desired)
}

// === Bring a new creation online ===

/// The admin brings a new creation online without the owner: grid, Generator
/// and module desired state. Its module then draws.
#[test]
fun admin_brings_new_creation_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);
    let (on, generator, bay, desired) = flags(&mut scenario, entity_id, &clock);
    assert!(!on && !generator && bay && !desired);

    admin_power(&mut scenario, admin(), entity_id, true, &clock);
    let toggled = event::events_by_type<power_grid::PowerToggled>();
    assert!(toggled.length() == 1);
    let (toggled_entity, on) = toggled[0].toggled_fields();
    assert!(toggled_entity == entity_id && on);

    admin_generator(&mut scenario, admin(), entity_id, true, &clock);
    let toggled = event::events_by_type<grid_generator::GeneratorToggled>();
    assert!(toggled.length() == 1);
    let (toggled_entity, toggled_id, online) = toggled[0].generator_toggled_fields();
    assert!(toggled_entity == entity_id && toggled_id == generator_id(0) && online);

    admin_desired(&mut scenario, admin(), entity_id, MOD_A, true, &clock);
    let changed = event::events_by_type<grid_load::DesiredStateChanged>();
    assert!(changed.length() == 1);
    let (changed_entity, module_id, online) = changed[0].desired_state_changed_fields();
    assert!(changed_entity == entity_id && module_id == MOD_A && online);

    let (on, generator, bay, desired) = flags(&mut scenario, entity_id, &clock);
    assert!(on && generator && bay && desired);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

/// The admin switches a fuel bay off and back on.
#[test]
fun admin_toggles_fuel_bay() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_fuel_bay(&mut scenario, admin(), entity_id, false, &clock);
    let toggled = event::events_by_type<grid_fuel::FuelBayToggled>();
    assert!(toggled.length() == 1);
    let (toggled_entity, toggled_id, online) = toggled[0].fuel_bay_toggled_fields();
    assert!(toggled_entity == entity_id && toggled_id == fuel_bay_id() && !online);
    let (_, _, bay, _) = flags(&mut scenario, entity_id, &clock);
    assert!(!bay);

    admin_fuel_bay(&mut scenario, admin(), entity_id, true, &clock);
    let (_, _, bay, _) = flags(&mut scenario, entity_id, &clock);
    assert!(bay);

    clock.destroy_for_testing();
    scenario.end();
}

/// The admin switches a module back offline, releasing its grant.
#[test]
fun admin_sets_module_offline() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);
    admin_power(&mut scenario, admin(), entity_id, true, &clock);
    admin_generator(&mut scenario, admin(), entity_id, true, &clock);
    admin_desired(&mut scenario, admin(), entity_id, MOD_A, true, &clock);

    admin_desired(&mut scenario, admin(), entity_id, MOD_A, false, &clock);
    let (_, _, _, desired) = flags(&mut scenario, entity_id, &clock);
    assert!(!desired);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

// === Admin only ===

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun admin_set_power_grid_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_power(&mut scenario, owner(), entity_id, true, &clock);

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun admin_set_generator_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_generator(&mut scenario, owner(), entity_id, true, &clock);

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun admin_set_fuel_bay_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_fuel_bay(&mut scenario, owner(), entity_id, false, &clock);

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun admin_set_desired_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_desired(&mut scenario, owner(), entity_id, MOD_A, true, &clock);

    abort
}

/// Copilot's route on PR #358: the owner keeps `operate_grid` admin-only on an
/// open creation, so a stranger tries the admin action with the owner function and
/// `access::resolve` instead. The owner function refuses the admin requirement.
#[test, expected_failure(abort_code = core::request::EWrongRequirementType)]
fun stranger_cannot_use_admin_action_with_owner_function() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);
    owner_edits!(&mut scenario, entity_id, |entity, ctx| access::set_open(entity, true, ctx));
    owner_edits!(
        &mut scenario,
        entity_id,
        |entity, ctx| access::set_rule<grid_load::OperateModule>(
            entity,
            option::some(string::utf8(operate_action_name())),
            vector[admin_service::admin_requirement()],
            ctx,
        ),
    );

    ts::next_tx(&mut scenario, stranger());
    let mut entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let mut req = entity.interact(string::utf8(ADMIN_OPERATE), scenario.ctx());
    grid_load::set_desired_state(&mut entity, &mut req, MOD_A, true, &clock);
    access::resolve(&entity, &mut req);
    entity.complete_request(req);

    abort
}

/// The admin action can't drive an owner function, even for the admin.
#[test, expected_failure(abort_code = core::request::EWrongRequirementType)]
fun admin_action_with_owner_function_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    as_admin!(
        &mut scenario,
        admin(),
        entity_id,
        ADMIN_OPERATE,
        |entity, req| grid_load::set_desired_state(entity, req, MOD_A, true, &clock),
    );

    abort
}

/// The owner's action can't drive an admin function.
#[test, expected_failure(abort_code = core::request::EWrongRequirementType)]
fun owner_action_with_admin_function_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    as_owner!(
        &mut scenario,
        entity_id,
        operate_action_name(),
        |entity, req| grid_load::admin_set_desired_state(entity, req, MOD_A, true, &clock),
    );

    abort
}

// === Same checks as the owner path ===

#[test, expected_failure(abort_code = power_grid::EAlreadyOn)]
fun admin_set_power_grid_twice_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);
    admin_power(&mut scenario, admin(), entity_id, true, &clock);

    admin_power(&mut scenario, admin(), entity_id, true, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_generator::EGeneratorAlreadyOffline)]
fun admin_set_generator_already_offline_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_generator(&mut scenario, admin(), entity_id, false, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayAlreadyOnline)]
fun admin_set_fuel_bay_already_online_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_fuel_bay(&mut scenario, admin(), entity_id, true, &clock);

    abort
}

#[test, expected_failure(abort_code = power_grid::EModuleNotConnected)]
fun admin_set_desired_on_unknown_module_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = new_creation(&mut scenario, &clock);

    admin_desired(&mut scenario, admin(), entity_id, MOD_A + 1, true, &clock);

    abort
}
