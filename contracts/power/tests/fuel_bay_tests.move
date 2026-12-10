#[test_only]
module power::fuel_bay_tests;

use core::{entity::Entity, test_helpers::setup};
use power::{
    fuel_math,
    grid_fuel::{Self, FuelAdded, FuelBayAttached, FuelBayToggled, FuelLoadDestroyed},
    grid_scenario::{
        Self,
        admin,
        admin_deposit,
        bay_fuel,
        burden,
        catch_up,
        containment_rating,
        deposit_fuel,
        deposit_fuel_into,
        deposit_fuel_via,
        deposit_typed,
        draw,
        destroy_stash,
        enable_admin_deposit,
        enable_manage_stash,
        enable_owner_in_handler,
        firm_power,
        move_stash,
        refit_stash,
        fuel_bay_id,
        fuel_capacity,
        fuel_type,
        impulse,
        install_fuel,
        install_fuel_at_scale,
        install_module,
        kg,
        mw,
        owner,
        power_up,
        projected,
        projected_bay_amount,
        set_desired,
        set_fuel_bay,
        setup_empty_grid,
        setup_empty_grid_in_tenant,
        setup_entity,
        settled_fuel,
        starting_fuel,
        starting_units,
        thermal,
        stashed_fuel,
        uninstall_fuel,
        volatility,
    },
    power_grid
};
use sui::{clock::{Self, Clock}, event, test_scenario as ts};
use variant::variant::Variant;

const FUEL_B: u64 = 9_002;
const MOD_A: u64 = 401;
/// 15 MW at `SCALE`.
const OUTPUT: u64 = 15_000_000_000;
/// 10 MW at `SCALE`.
const DRAW: u64 = 10_000_000_000;
/// Generator fuel factor 90 (MW per kg/s at `SCALE`), as the game server sends it.
const FUEL_FACTOR: u64 = 90_000_000_000;
/// Blended impulse of the overview's two fuels: (1000 × 25 + 500 × 90) ÷ 1500.
const BLEND_FACTOR: u64 = 46_666_666_666;
const GATED_DEPOSIT: vector<u8> = b"gated_deposit";
const OTHER_TYPE: u64 = 8;
const BANNED_TYPE: u64 = 9;
/// In kg; helpers send it at `SCALE`.
const BAY_B_CAPACITY: u64 = 2_000;

// === Helpers ===

/// One online Generator of `OUTPUT`, grid on, `MOD_A` desired and drawing `DRAW`.
fun loaded(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[OUTPUT], vector[FUEL_FACTOR], clock);
    power_up(scenario, entity_id, 1, clock);
    install_module(scenario, entity_id, MOD_A, firm_power(DRAW), clock);
    set_desired(scenario, entity_id, MOD_A, true, clock);
    entity_id
}

/// The overview's blend: fuel A (1000 units) and fuel B (500 units) loaded into
/// `FUEL_B`, the only bay, online. A 10 MW Generator at the blend's factor
/// 46.666666666, as the game server would send it, sends out 10 MW to `MOD_A`.
fun overview_blend(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[DRAW], vector[BLEND_FACTOR], clock);
    uninstall_fuel(scenario, entity_id, fuel_bay_id(), clock);
    install_fuel(scenario, entity_id, FUEL_B, BAY_B_CAPACITY, clock);
    deposit_fuel_into(
        scenario,
        entity_id,
        FUEL_B,
        1_000,
        25_000_000_000,
        4_000_000_000,
        600_000_000,
        clock,
    );
    deposit_fuel_into(
        scenario,
        entity_id,
        FUEL_B,
        500,
        90_000_000_000,
        14_000_000_000,
        500_000_000,
        clock,
    );
    set_fuel_bay(scenario, entity_id, FUEL_B, true, clock);
    power_up(scenario, entity_id, 1, clock);
    install_module(scenario, entity_id, MOD_A, firm_power(DRAW), clock);
    set_desired(scenario, entity_id, MOD_A, true, clock);
    entity_id
}

/// A grid whose owner action `GATED_DEPOSIT` accepts fuel types `fuel_type()` and
/// `OTHER_TYPE`, impulse >= 50, burden <= 15, and 10 to 1_000 units per deposit.
fun gated_deposit(scenario: &mut ts::Scenario, clock: &Clock): ID {
    let entity_id = setup_entity(scenario, vector[], vector[], clock);
    enable_owner_in_handler(
        scenario,
        entity_id,
        GATED_DEPOSIT,
        power_grid::deposit_fuel_requirement(
            vector[fuel_type(), OTHER_TYPE],
            option::some(50_000_000_000),
            option::some(15_000_000_000),
            option::some(10 * kg()),
            option::some(1_000 * kg()),
        ),
    );
    entity_id
}

/// Deposit through `GATED_DEPOSIT` into the default bay.
fun gated(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_type: u64,
    amount: u64,
    impulse: u64,
    burden: u64,
    clock: &Clock,
) {
    deposit_fuel_via(
        scenario,
        entity_id,
        GATED_DEPOSIT,
        fuel_bay_id(),
        fuel_type,
        amount,
        impulse,
        burden,
        volatility(),
        thermal(),
        clock,
    );
}

fun bay_capacity(scenario: &mut ts::Scenario, entity_id: ID, fuel_bay_id: u64): u64 {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let capacity = power_grid::fuel_bay_state(&entity, fuel_bay_id).capacity();
    ts::return_shared(entity);
    capacity
}

fun bay_online(scenario: &mut ts::Scenario, entity_id: ID, fuel_bay_id: u64): bool {
    ts::next_tx(scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let online = power_grid::fuel_bay_state(&entity, fuel_bay_id).bay_online();
    ts::return_shared(entity);
    online
}

// === Install and uninstall ===

#[test]
fun install_fuel_bay_starts_offline_and_empty() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);

    let attached = event::events_by_type<FuelBayAttached>();
    let (_, attached_bay, attached_capacity, attached_rating) = attached[
        0,
    ].fuel_bay_attached_fields();
    assert!(attached_bay == FUEL_B && attached_capacity == BAY_B_CAPACITY * kg());
    assert!(attached_rating == containment_rating());
    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    assert!(power_grid::is_fuel_bay_connected(&entity, FUEL_B));
    let state = power_grid::fuel_bay_state(&entity, FUEL_B);
    assert!(state.capacity() == BAY_B_CAPACITY * kg() && !state.bay_online());
    assert!(state.containment_rating() == containment_rating());
    assert!(state.fuel().quantity() == 0);
    ts::return_shared(entity);

    clock.destroy_for_testing();
    scenario.end();
}

/// Uninstalling stashes the bay's exact fuel on the grid; the other bay keeps its own.
#[test]
fun uninstall_stashes_the_bays_exact_fuel() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        7,
        25_000_000_000,
        4_000_000_000,
        600_000_000,
        &clock,
    );

    uninstall_fuel(&mut scenario, entity_id, FUEL_B, &clock);

    let fuel = stashed_fuel(&mut scenario, entity_id, FUEL_B).destroy_some();
    assert!(fuel.quantity() == 7 * kg() && fuel.impulse() == 25_000_000_000);
    assert!(fuel.containment_burden() == 4_000_000_000 && fuel.volatility() == 600_000_000);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());

    clock.destroy_for_testing();
    scenario.end();
}

/// The snapshot reads every stash as stored, by bay, and the uninstalled bay is no longer among its
/// bays.
#[test]
fun snapshot_reads_the_stashes() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        7,
        25_000_000_000,
        4_000_000_000,
        600_000_000,
        &clock,
    );

    uninstall_fuel(&mut scenario, entity_id, FUEL_B, &clock);

    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let snapshot = power_grid::projected_snapshot(&entity, &clock);
    let bay = FUEL_B;
    assert!(snapshot.snapshot_stashed().length() == 1);
    let stash = power_grid::stashed_fuel(&entity, bay).destroy_some();
    assert!(snapshot.snapshot_stashed()[&bay] == stash);
    assert!(!snapshot.snapshot_bays().contains(&bay));
    ts::return_shared(entity);

    clock.destroy_for_testing();
    scenario.end();
}

/// A stash never burns, even when it came from the only online bay.
#[test]
fun stashed_fuel_never_burns() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);
    clock.set_for_testing(10_000);
    let left = projected_bay_amount(&mut scenario, entity_id, fuel_bay_id(), &clock);

    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);
    clock.set_for_testing(1_000_000);

    assert!(
        stashed_fuel(&mut scenario, entity_id, fuel_bay_id()).destroy_some().quantity() == left,
    );
    let (fuel_left, capacity, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(fuel_left == 0 && capacity == 0);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// Refitting the bay takes its stash back, offline; it feeds the grid once online.
#[test]
fun reinstall_takes_back_its_stash_offline() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);

    install_fuel(&mut scenario, entity_id, fuel_bay_id(), fuel_capacity(), &clock);

    assert!(stashed_fuel(&mut scenario, entity_id, fuel_bay_id()).is_none());
    let fuel = bay_fuel(&mut scenario, entity_id, fuel_bay_id());
    assert!(fuel.quantity() == starting_fuel());
    assert!(fuel.impulse() == impulse() && fuel.containment_burden() == burden());
    assert!(fuel.volatility() == volatility());
    assert!(settled_fuel(&mut scenario, entity_id) == 0);
    set_fuel_bay(&mut scenario, entity_id, fuel_bay_id(), true, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());

    clock.destroy_for_testing();
    scenario.end();
}

/// A different bay id does not take another bay's stash.
#[test]
fun other_bay_does_not_take_the_stash() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);

    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);

    assert!(bay_fuel(&mut scenario, entity_id, FUEL_B).quantity() == 0);
    assert!(stashed_fuel(&mut scenario, entity_id, fuel_bay_id()).is_some());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EFuelOverCapacity)]
fun reinstall_smaller_than_its_stash_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    // The default bay holds 50_000 units, more than a 2_000 unit bay takes.
    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);

    install_fuel(&mut scenario, entity_id, fuel_bay_id(), BAY_B_CAPACITY, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayNotConnected)]
fun uninstall_unknown_fuel_bay_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    uninstall_fuel(&mut scenario, entity_id, FUEL_B, &clock);

    abort
}

/// Fit `count` new bays, from `FUEL_B` up.
fun fill_bays(scenario: &mut ts::Scenario, entity_id: ID, count: u64, clock: &Clock) {
    let mut fuel_bay_id = FUEL_B;
    count.do!(|_| {
        install_fuel(scenario, entity_id, fuel_bay_id, BAY_B_CAPACITY, clock);
        fuel_bay_id = fuel_bay_id + 1;
    });
}

#[test, expected_failure(abort_code = grid_fuel::ETooManyFuelBays)]
fun install_bay_past_max_bays_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    fill_bays(&mut scenario, entity_id, power_grid::max_fuel_bays() - 1, &clock);

    install_fuel(&mut scenario, entity_id, FUEL_B + 100, BAY_B_CAPACITY, &clock);

    abort
}

/// Uninstalling a bay stashes its fuel, so the grid stays full; refitting the
/// same bay still works.
#[test]
fun full_grid_refits_its_own_bay() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    fill_bays(&mut scenario, entity_id, power_grid::max_fuel_bays() - 1, &clock);

    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);
    install_fuel(&mut scenario, entity_id, fuel_bay_id(), fuel_capacity(), &clock);
    assert!(bay_fuel(&mut scenario, entity_id, fuel_bay_id()).quantity() == starting_fuel());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::ETooManyFuelBays)]
fun stash_load_onto_a_full_grid_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let from = setup_entity(&mut scenario, vector[], vector[], &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    fill_bays(&mut scenario, to, power_grid::max_fuel_bays(), &clock);
    uninstall_fuel(&mut scenario, from, fuel_bay_id(), &clock);
    enable_manage_stash(&mut scenario, from);
    enable_manage_stash(&mut scenario, to);

    move_stash(&mut scenario, admin(), from, to, fuel_bay_id());

    abort
}

// === Take, stash and destroy ===

/// The stash follows the bay item to another grid, and a refit there takes it back.
#[test]
fun move_stash_carries_fuel_to_another_grid() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let from = setup_entity(&mut scenario, vector[], vector[], &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    uninstall_fuel(&mut scenario, from, fuel_bay_id(), &clock);
    enable_manage_stash(&mut scenario, from);
    enable_manage_stash(&mut scenario, to);

    move_stash(&mut scenario, admin(), from, to, fuel_bay_id());

    let moved = stashed_fuel(&mut scenario, to, fuel_bay_id()).destroy_some();
    assert!(moved.quantity() == starting_fuel());
    assert!(stashed_fuel(&mut scenario, from, fuel_bay_id()).is_none());
    install_fuel(&mut scenario, to, fuel_bay_id(), fuel_capacity(), &clock);
    let fuel = bay_fuel(&mut scenario, to, fuel_bay_id());
    assert!(fuel.quantity() == starting_fuel() && fuel.impulse() == impulse());

    clock.destroy_for_testing();
    scenario.end();
}

/// The stash can be refitted straight onto another Creation's bay.
#[test]
fun take_stash_refits_on_another_grid() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let from = setup_entity(&mut scenario, vector[], vector[], &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    uninstall_fuel(&mut scenario, from, fuel_bay_id(), &clock);
    enable_manage_stash(&mut scenario, from);

    refit_stash(&mut scenario, admin(), from, to, fuel_bay_id(), fuel_capacity(), &clock);

    assert!(stashed_fuel(&mut scenario, from, fuel_bay_id()).is_none());
    let fuel = bay_fuel(&mut scenario, to, fuel_bay_id());
    assert!(fuel.quantity() == starting_fuel() && fuel.volatility() == volatility());

    clock.destroy_for_testing();
    scenario.end();
}

/// Destroying a stash removes its fuel and frees the grid to be uninstalled.
#[test]
fun destroy_stash_removes_the_fuel() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);
    enable_manage_stash(&mut scenario, entity_id);

    destroy_stash(&mut scenario, admin(), entity_id, fuel_bay_id());

    let destroyed = event::events_by_type<FuelLoadDestroyed>();
    let (destroyed_entity, destroyed_bay, destroyed_quantity, _) = destroyed[
        0,
    ].fuel_load_destroyed_fields();
    assert!(destroyed_entity == entity_id && destroyed_bay == fuel_bay_id());
    assert!(destroyed_quantity == starting_fuel());
    assert!(stashed_fuel(&mut scenario, entity_id, fuel_bay_id()).is_none());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EStashMissing)]
fun take_stash_without_stash_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    enable_manage_stash(&mut scenario, entity_id);

    destroy_stash(&mut scenario, admin(), entity_id, fuel_bay_id());

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EStashExists)]
fun stash_load_onto_a_fitted_bay_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let from = setup_entity(&mut scenario, vector[], vector[], &clock);
    let to = setup_empty_grid(&mut scenario, 2, &clock);
    uninstall_fuel(&mut scenario, from, fuel_bay_id(), &clock);
    install_fuel(&mut scenario, to, fuel_bay_id(), fuel_capacity(), &clock);
    enable_manage_stash(&mut scenario, from);
    enable_manage_stash(&mut scenario, to);

    move_stash(&mut scenario, admin(), from, to, fuel_bay_id());

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EWrongTenant)]
fun stash_load_across_tenants_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let from = setup_entity(&mut scenario, vector[], vector[], &clock);
    let to = setup_empty_grid_in_tenant(&mut scenario, 2, b"OTHER", &clock);
    uninstall_fuel(&mut scenario, from, fuel_bay_id(), &clock);
    enable_manage_stash(&mut scenario, from);
    enable_manage_stash(&mut scenario, to);

    move_stash(&mut scenario, admin(), from, to, fuel_bay_id());

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EWrongFuelBay)]
fun refit_load_on_another_bay_id_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);
    enable_manage_stash(&mut scenario, entity_id);

    ts::next_tx(&mut scenario, admin());
    let mut entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let (_req, load) = grid_scenario::take_stash(&mut entity, fuel_bay_id(), scenario.ctx());
    let _install = grid_fuel::install_with_fuel(
        &mut entity,
        FUEL_B,
        option::none(),
        fuel_capacity(),
        containment_rating(),
        load,
        false,
        &clock,
        scenario.ctx(),
    );

    abort
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun take_stash_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);
    enable_manage_stash(&mut scenario, entity_id);

    destroy_stash(&mut scenario, owner(), entity_id, fuel_bay_id());

    abort
}

// === Online and offline ===

#[test]
fun set_fuel_bay_toggles_online() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);

    set_fuel_bay(&mut scenario, entity_id, FUEL_B, true, &clock);

    let toggled = event::events_by_type<FuelBayToggled>();
    let (_, toggled_bay, toggled_online) = toggled[0].fuel_bay_toggled_fields();
    assert!(toggled_bay == FUEL_B && toggled_online);
    assert!(bay_online(&mut scenario, entity_id, FUEL_B));
    set_fuel_bay(&mut scenario, entity_id, FUEL_B, false, &clock);
    assert!(!bay_online(&mut scenario, entity_id, FUEL_B));

    clock.destroy_for_testing();
    scenario.end();
}

/// Taking the only fuelled bay offline drops capacity to 0.
#[test]
fun set_fuel_bay_offline_drops_capacity() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);
    let (_, before, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(before > 0);

    set_fuel_bay(&mut scenario, entity_id, fuel_bay_id(), false, &clock);

    let (_, capacity, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(capacity == 0);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayAlreadyOnline)]
fun set_fuel_bay_online_twice_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);

    set_fuel_bay(&mut scenario, entity_id, fuel_bay_id(), true, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayAlreadyOffline)]
fun set_fuel_bay_offline_while_offline_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);

    set_fuel_bay(&mut scenario, entity_id, FUEL_B, false, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayNotConnected)]
fun set_unknown_fuel_bay_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);

    set_fuel_bay(&mut scenario, entity_id, FUEL_B, true, &clock);

    abort
}

/// A reserve bay keeps its fuel while the online bay burns.
#[test]
fun offline_bay_keeps_its_fuel() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        7,
        impulse(),
        burden(),
        volatility(),
        &clock,
    );

    clock.set_for_testing(10_000);
    assert!(projected_bay_amount(&mut scenario, entity_id, FUEL_B, &clock) == 7 * kg());
    let default_left = projected_bay_amount(&mut scenario, entity_id, fuel_bay_id(), &clock);
    assert!(default_left == starting_fuel() - 1_111_111_112);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(bay_fuel(&mut scenario, entity_id, FUEL_B).quantity() == 7 * kg());

    clock.destroy_for_testing();
    scenario.end();
}

/// With every fuel-holding bay offline the grid has no capacity and trips;
/// bringing the bay back leaves it tripped until the owner switches it on.
#[test]
fun all_fuel_offline_cuts_power() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    set_fuel_bay(&mut scenario, entity_id, fuel_bay_id(), false, &clock);
    let (fuel_left, capacity, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(fuel_left == 0 && capacity == 0);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    set_fuel_bay(&mut scenario, entity_id, fuel_bay_id(), true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    grid_scenario::power(&mut scenario, entity_id, true, &clock);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == DRAW);

    clock.destroy_for_testing();
    scenario.end();
}

// === Volume ===

/// 1_000 kg at 1 m³/kg and 1_000 kg at 3 m³/kg blend to 2 m³/kg: 4_000 m³,
/// exactly what the bay holds.
#[test]
fun deposit_blends_unit_volume_by_mass() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, 4_000, &clock);
    let scale = power_grid::scale();

    grid_scenario::deposit_at_volume(&mut scenario, entity_id, FUEL_B, 1_000, scale, &clock);
    grid_scenario::deposit_at_volume(&mut scenario, entity_id, FUEL_B, 1_000, 3 * scale, &clock);

    let added = event::events_by_type<FuelAdded>();
    assert!(grid_fuel::fuel_added_unit_volume(&added[0]) == 2 * scale);
    let fuel = bay_fuel(&mut scenario, entity_id, FUEL_B);
    assert!(fuel.quantity() == 2_000 * kg() && fuel.unit_volume() == 2 * scale);
    assert!(power_grid::fuel_volume(&fuel) == ((4_000 * kg()) as u128));

    clock.destroy_for_testing();
    scenario.end();
}

/// The same two deposits need 4_000 m³; a 3_999 m³ bay refuses the second.
#[test, expected_failure(abort_code = grid_fuel::EFuelOverCapacity)]
fun deposit_over_volume_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, 3_999, &clock);
    let scale = power_grid::scale();
    grid_scenario::deposit_at_volume(&mut scenario, entity_id, FUEL_B, 1_000, scale, &clock);

    grid_scenario::deposit_at_volume(&mut scenario, entity_id, FUEL_B, 1_000, 3 * scale, &clock);

    abort
}

/// A dense fuel (0.5 m³/kg) fits 2_000 kg in a 1_000 m³ bay.
#[test]
fun dense_fuel_fits_more_mass() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, 1_000, &clock);

    grid_scenario::deposit_at_volume(
        &mut scenario,
        entity_id,
        FUEL_B,
        2_000,
        power_grid::scale() / 2,
        &clock,
    );

    let fuel = bay_fuel(&mut scenario, entity_id, FUEL_B);
    assert!(power_grid::fuel_volume(&fuel) == ((1_000 * kg()) as u128));

    clock.destroy_for_testing();
    scenario.end();
}

/// The blend's unit volume rounds up, so the bay's volume is never under-counted:
/// 2 kg at 1 m³/kg and 1 kg at 1 m³/kg + 1 average to 1 m³/kg + 1/3, stored as + 1.
#[test]
fun blended_unit_volume_rounds_up() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, 10, &clock);
    let scale = power_grid::scale();

    grid_scenario::deposit_at_volume(&mut scenario, entity_id, FUEL_B, 2, scale, &clock);
    grid_scenario::deposit_at_volume(&mut scenario, entity_id, FUEL_B, 1, scale + 1, &clock);

    assert!(bay_fuel(&mut scenario, entity_id, FUEL_B).unit_volume() == scale + 1);

    clock.destroy_for_testing();
    scenario.end();
}

/// A fuel light enough to fit the volume still can't pass the mass cap, which
/// keeps every bay's fuel within a u64.
#[test, expected_failure(abort_code = grid_fuel::EFuelBayTooHeavy)]
fun deposit_over_the_mass_cap_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    grid_scenario::install_fuel_at_scale(
        &mut scenario,
        entity_id,
        FUEL_B,
        std::u64::max_value!(),
        &clock,
    );

    grid_scenario::deposit_at_volume(
        &mut scenario,
        entity_id,
        FUEL_B,
        power_grid::max_fuel_bay_quantity() / kg() + 1,
        1,
        &clock,
    );

    abort
}

// === Deposit ===

/// Equal amounts average the stats: impulse (90 + 10) / 2, volatility (1 + 7) / 2.
/// Burden takes the max of 14 and 4.
#[test]
fun deposit_blends_by_weighted_average() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        fuel_bay_id(),
        starting_units(),
        10_000_000_000,
        4_000_000_000,
        7_000_000_000,
        &clock,
    );

    let added = event::events_by_type<FuelAdded>();
    assert!(added.length() == 1);
    let (_, bay, _, amount, resulting, impulse, burden, volatility, _) = added[
        0,
    ].fuel_added_fields();
    assert!(bay == fuel_bay_id() && amount == starting_units() * kg());
    assert!(resulting == 2 * starting_fuel());
    assert!(impulse == 50_000_000_000 && burden == burden() && volatility == 4_000_000_000);
    assert!(settled_fuel(&mut scenario, entity_id) == 2 * starting_fuel());

    clock.destroy_for_testing();
    scenario.end();
}

/// The overview's blend: 1000 units of A and 500 of B. Stats keep nine decimals,
/// rounded down: impulse 46.666666666, volatility 0.566666666. Burden is the max, 14.
#[test]
fun deposit_matches_overview_blend() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = overview_blend(&mut scenario, &clock);

    let fuel = bay_fuel(&mut scenario, entity_id, FUEL_B);
    assert!(fuel.quantity() == 1_500 * kg());
    assert!(fuel.impulse() == 46_666_666_666);
    assert!(fuel.containment_burden() == 14_000_000_000);
    assert!(fuel.volatility() == 566_666_666);

    clock.destroy_for_testing();
    scenario.end();
}

/// A pool's containment burden is the max of its online bays, not their average:
/// a bay at 14 beside a smaller bay at 20 reads 20.
#[test]
fun pool_burden_is_the_max_of_its_bays() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, fuel_capacity(), &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        starting_units() / 4,
        impulse(),
        20_000_000_000,
        volatility(),
        &clock,
    );
    set_fuel_bay(&mut scenario, entity_id, FUEL_B, true, &clock);

    ts::next_tx(&mut scenario, owner());
    let entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let grid = power_grid::power_grid(&entity);
    assert!(grid.pool_fuel(fuel_type()).containment_burden() == 20_000_000_000);
    assert!(grid.online_fuel().containment_burden() == 20_000_000_000);
    ts::return_shared(entity);

    clock.destroy_for_testing();
    scenario.end();
}

/// A deposit blends only the bay it names.
#[test]
fun deposit_blends_only_its_bay() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);

    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        7,
        10_000_000_000,
        4_000_000_000,
        7_000_000_000,
        &clock,
    );

    let default_fuel = bay_fuel(&mut scenario, entity_id, fuel_bay_id());
    assert!(default_fuel.quantity() == starting_fuel() && default_fuel.impulse() == impulse());
    assert!(bay_fuel(&mut scenario, entity_id, FUEL_B).impulse() == 10_000_000_000);

    clock.destroy_for_testing();
    scenario.end();
}

/// A tiny deposit pulls impulse 90 down to 89.9946603203..., which rounds down to
/// nine decimals.
#[test]
fun deposit_blend_rounds_down() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    deposit_fuel(&mut scenario, entity_id, 3, 1_000_000_000, 14_000_000_000, &clock);

    let fuel = bay_fuel(&mut scenario, entity_id, fuel_bay_id());
    assert!(fuel.impulse() == 89_994_660_320);
    assert!(fuel.containment_burden() == 14_000_000_000);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EFuelOverCapacity)]
fun deposit_over_capacity_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    let room = fuel_capacity() - starting_units();
    deposit_fuel(&mut scenario, entity_id, room + 1, impulse(), burden(), &clock);

    abort
}

#[test]
fun deposit_up_to_capacity_succeeds() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    let room = fuel_capacity() - starting_units();
    deposit_fuel(&mut scenario, entity_id, room, impulse(), burden(), &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == fuel_capacity() * power_grid::scale());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EFuelBayNotConnected)]
fun deposit_into_unknown_bay_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        7,
        impulse(),
        burden(),
        volatility(),
        &clock,
    );

    abort
}

// === Fuel type ===

/// An empty bay takes the type of its first deposit.
#[test]
fun first_deposit_sets_the_bay_type() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, BAY_B_CAPACITY, &clock);
    assert!(bay_fuel(&mut scenario, entity_id, FUEL_B).fuel_type().is_none());

    deposit_typed(&mut scenario, entity_id, FUEL_B, OTHER_TYPE, 7, impulse(), thermal(), &clock);

    let fuel = bay_fuel(&mut scenario, entity_id, FUEL_B);
    assert!(fuel.fuel_type() == option::some(OTHER_TYPE));
    assert!(fuel.thermal_inefficiency() == thermal());

    clock.destroy_for_testing();
    scenario.end();
}

/// A bay holding one type refuses another.
#[test, expected_failure(abort_code = grid_fuel::EFuelTypeMismatch)]
fun deposit_of_another_type_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);

    deposit_typed(
        &mut scenario,
        entity_id,
        fuel_bay_id(),
        OTHER_TYPE,
        7,
        impulse(),
        thermal(),
        &clock,
    );

    abort
}

/// The same type blends thermal inefficiency by weight, like the other stats.
#[test]
fun same_type_blends_thermal() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);

    deposit_typed(
        &mut scenario,
        entity_id,
        fuel_bay_id(),
        fuel_type(),
        starting_units(),
        impulse(),
        3 * thermal(),
        &clock,
    );

    let added = event::events_by_type<FuelAdded>();
    let (_, _, added_type, _, _, _, _, _, thermal_after) = added[0].fuel_added_fields();
    assert!(added_type == fuel_type() && thermal_after == 2 * thermal());
    let fuel = bay_fuel(&mut scenario, entity_id, fuel_bay_id());
    assert!(fuel.fuel_type() == option::some(fuel_type()));
    assert!(fuel.thermal_inefficiency() == 2 * thermal());

    clock.destroy_for_testing();
    scenario.end();
}

/// The bay's containment rating is stored only: fuel whose burden is above it
/// is still accepted.
#[test]
fun deposit_above_containment_rating_is_accepted() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    assert!(burden() > containment_rating());

    deposit_fuel(&mut scenario, entity_id, 7, impulse(), burden(), &clock);

    let fuel = bay_fuel(&mut scenario, entity_id, fuel_bay_id());
    assert!(fuel.quantity() == starting_fuel() + 7 * kg());
    assert!(fuel.containment_burden() == burden());

    clock.destroy_for_testing();
    scenario.end();
}

/// Zero-impulse fuel holds no energy and is refused.
#[test, expected_failure(abort_code = grid_fuel::EZeroImpulse)]
fun deposit_zero_impulse_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);

    deposit_typed(&mut scenario, entity_id, fuel_bay_id(), fuel_type(), 7, 0, thermal(), &clock);

    abort
}

/// Zero-volatility fuel gives no output and is refused.
#[test, expected_failure(abort_code = grid_fuel::EZeroVolatility)]
fun deposit_zero_volatility_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);

    deposit_fuel_into(&mut scenario, entity_id, fuel_bay_id(), 7, impulse(), burden(), 0, &clock);

    abort
}

/// A bay that runs dry clears its type and then takes any type.
#[test]
fun dry_bay_clears_its_type() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);

    clock.set_for_testing(10_000_000_000);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    let fuel = bay_fuel(&mut scenario, entity_id, fuel_bay_id());
    assert!(fuel.quantity() == 0 && fuel.fuel_type().is_none());

    deposit_typed(
        &mut scenario,
        entity_id,
        fuel_bay_id(),
        OTHER_TYPE,
        7,
        impulse(),
        thermal(),
        &clock,
    );
    assert!(
        bay_fuel(&mut scenario, entity_id, fuel_bay_id()).fuel_type() == option::some(OTHER_TYPE),
    );

    clock.destroy_for_testing();
    scenario.end();
}

/// The type and thermal inefficiency travel with the stash and come back on reinstall.
#[test]
fun stash_keeps_type_and_thermal() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);

    uninstall_fuel(&mut scenario, entity_id, fuel_bay_id(), &clock);
    let stashed = stashed_fuel(&mut scenario, entity_id, fuel_bay_id()).destroy_some();
    assert!(stashed.fuel_type() == option::some(fuel_type()));
    assert!(stashed.thermal_inefficiency() == thermal());
    install_fuel(&mut scenario, entity_id, fuel_bay_id(), fuel_capacity(), &clock);

    let fuel = bay_fuel(&mut scenario, entity_id, fuel_bay_id());
    assert!(fuel.fuel_type() == option::some(fuel_type()));
    assert!(fuel.thermal_inefficiency() == thermal());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EZeroFuel)]
fun deposit_zero_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    deposit_fuel(&mut scenario, entity_id, 0, impulse(), burden(), &clock);

    abort
}

#[test]
fun deposit_meeting_fuel_requirement_succeeds() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = gated_deposit(&mut scenario, &clock);
    gated(&mut scenario, entity_id, fuel_type(), 500, 60_000_000_000, 10_000_000_000, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel() + 500 * power_grid::scale());

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = grid_fuel::EFuelTypeNotAllowed)]
fun deposit_disallowed_fuel_type_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = gated_deposit(&mut scenario, &clock);
    gated(&mut scenario, entity_id, BANNED_TYPE, 500, 60_000_000_000, 10_000_000_000, &clock);

    abort
}

#[test, expected_failure(abort_code = power_grid::EImpulseBelowMin)]
fun deposit_low_impulse_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = gated_deposit(&mut scenario, &clock);
    gated(&mut scenario, entity_id, fuel_type(), 500, 40_000_000_000, 10_000_000_000, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EBurdenAboveMax)]
fun deposit_high_burden_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = gated_deposit(&mut scenario, &clock);
    gated(&mut scenario, entity_id, fuel_type(), 500, 60_000_000_000, 20_000_000_000, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelAmountBelowMin)]
fun deposit_below_min_amount_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = gated_deposit(&mut scenario, &clock);
    gated(&mut scenario, entity_id, fuel_type(), 5, 60_000_000_000, 10_000_000_000, &clock);

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelAmountAboveMax)]
fun deposit_above_max_amount_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = gated_deposit(&mut scenario, &clock);
    gated(&mut scenario, entity_id, fuel_type(), 2_000, 60_000_000_000, 10_000_000_000, &clock);

    abort
}

// === Admin deposit ===

#[test]
fun admin_deposit_loads_fuel_without_owner() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    enable_admin_deposit(&mut scenario, entity_id);

    admin_deposit(
        &mut scenario,
        admin(),
        entity_id,
        fuel_bay_id(),
        fuel_type(),
        7,
        impulse(),
        &clock,
    );

    let added = event::events_by_type<FuelAdded>();
    assert!(added.length() == 1);
    let (_, bay, added_type, amount, resulting, _, _, _, _) = added[0].fuel_added_fields();
    assert!(bay == fuel_bay_id() && added_type == fuel_type() && amount == 7 * kg());
    assert!(resulting == starting_fuel() + 7 * power_grid::scale());
    assert!(settled_fuel(&mut scenario, entity_id) == resulting);

    clock.destroy_for_testing();
    scenario.end();
}

/// The owner's `FuelRequirement` caps deposits at 1_000 units; the admin path ignores it.
#[test]
fun admin_deposit_skips_owner_fuel_requirement() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = gated_deposit(&mut scenario, &clock);
    enable_admin_deposit(&mut scenario, entity_id);

    admin_deposit(
        &mut scenario,
        admin(),
        entity_id,
        fuel_bay_id(),
        fuel_type(),
        2_000,
        impulse(),
        &clock,
    );
    assert!(
        settled_fuel(&mut scenario, entity_id) == starting_fuel() + 2_000 * power_grid::scale(),
    );

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = core::admin_service::EUnauthorizedAdmin)]
fun admin_deposit_by_non_admin_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    enable_admin_deposit(&mut scenario, entity_id);

    admin_deposit(
        &mut scenario,
        owner(),
        entity_id,
        fuel_bay_id(),
        fuel_type(),
        7,
        impulse(),
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EZeroFuel)]
fun admin_deposit_zero_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    enable_admin_deposit(&mut scenario, entity_id);

    admin_deposit(
        &mut scenario,
        admin(),
        entity_id,
        fuel_bay_id(),
        fuel_type(),
        0,
        impulse(),
        &clock,
    );

    abort
}

#[test, expected_failure(abort_code = grid_fuel::EFuelOverCapacity)]
fun admin_deposit_over_capacity_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[], vector[], &clock);
    enable_admin_deposit(&mut scenario, entity_id);
    let room = fuel_capacity() - starting_units();

    admin_deposit(
        &mut scenario,
        admin(),
        entity_id,
        fuel_bay_id(),
        fuel_type(),
        room + 1,
        impulse(),
        &clock,
    );

    abort
}

// === Burn ===

/// 10 MW at impulse 90 burns 0.111111111 units/s: 1_111_111_112 at `SCALE` over
/// 10 s, rounded up. The view matches the state after the next settle.
#[test]
fun burn_over_time_and_view_matches_settle() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);

    clock.set_for_testing(10_000);
    let (fuel_left, capacity, used_mw, online) = projected(&mut scenario, entity_id, &clock);
    assert!(fuel_left == starting_fuel() - 1_111_111_112);
    assert!(capacity == OUTPUT);
    assert!(used_mw == DRAW);
    assert!(online == vector[MOD_A]);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());

    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == fuel_left);

    clock.destroy_for_testing();
    scenario.end();
}

/// The overview's generator example: 10 MW on the blend (factor 46.666666666) burns
/// 0.214285715 units in a second, the overview's 0.214.
#[test]
fun overview_blend_burns_at_its_factor() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = overview_blend(&mut scenario, &clock);

    clock.set_for_testing(1_000);
    let (fuel_left, _, _, _) = projected(&mut scenario, entity_id, &clock);
    assert!(fuel_left == 1_500 * kg() - 214_285_715);

    clock.destroy_for_testing();
    scenario.end();
}

/// Two online bays share the burn by what they hold: 4/5 and 1/5 of 1_111_111_112.
/// The rounding remainder comes off the larger bay, and the view matches the settle.
#[test]
fun online_bays_burn_in_proportion() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, fuel_capacity(), &clock);
    let quarter = starting_units() / 4;
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        quarter,
        impulse(),
        burden(),
        volatility(),
        &clock,
    );
    set_fuel_bay(&mut scenario, entity_id, FUEL_B, true, &clock);

    clock.set_for_testing(10_000);
    let default_left = projected_bay_amount(&mut scenario, entity_id, fuel_bay_id(), &clock);
    let b_left = projected_bay_amount(&mut scenario, entity_id, FUEL_B, &clock);
    assert!(default_left == starting_fuel() - 888_888_890);
    assert!(b_left == quarter * power_grid::scale() - 222_222_222);

    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(bay_fuel(&mut scenario, entity_id, fuel_bay_id()).quantity() == default_left);
    assert!(bay_fuel(&mut scenario, entity_id, FUEL_B).quantity() == b_left);

    clock.destroy_for_testing();
    scenario.end();
}

/// Online bays run dry at the same moment, and the module loses its grant.
#[test]
fun online_bays_run_dry_together() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);
    install_fuel(&mut scenario, entity_id, FUEL_B, fuel_capacity(), &clock);
    deposit_fuel_into(
        &mut scenario,
        entity_id,
        FUEL_B,
        starting_units() / 4,
        impulse(),
        burden(),
        volatility(),
        &clock,
    );
    set_fuel_bay(&mut scenario, entity_id, FUEL_B, true, &clock);

    clock.set_for_testing(10_000_000_000);
    assert!(projected_bay_amount(&mut scenario, entity_id, fuel_bay_id(), &clock) == 0);
    assert!(projected_bay_amount(&mut scenario, entity_id, FUEL_B, &clock) == 0);
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

/// Stored fuel still shows the full tank. The check must burn first, then fail.
#[test, expected_failure(abort_code = power_grid::EFuelBelowMin)]
fun assert_power_grid_rejects_fuel_already_burned() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);

    clock.set_for_testing(10_000);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());
    grid_scenario::temp_action!(
        &mut scenario,
        entity_id,
        power_grid::power_grid_requirement(
            true,
            option::some(starting_fuel()),
            option::none(),
            0,
            option::none(),
        ),
        |entity, req| power_grid::assert_power_grid(entity, req, &clock),
    );

    abort
}

/// 120 MW of 150 MW. Gen A (100 MW, factor 90) serves 80 MW; Gen B (50 MW,
/// factor 30) serves 40 MW. 888_888_889 + 1_333_333_334 per second at `SCALE`,
/// each rounded up.
#[test]
fun each_generator_burns_its_share() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(
        &mut scenario,
        vector[mw(100), mw(50)],
        vector[90_000_000_000, 30_000_000_000],
        &clock,
    );
    power_up(&mut scenario, entity_id, 2, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(mw(120)), &clock);
    set_desired(&mut scenario, entity_id, MOD_A, true, &clock);

    clock.set_for_testing(1_000);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(
        settled_fuel(&mut scenario, entity_id) == starting_fuel() - (888_888_889 + 1_333_333_334),
    );

    clock.destroy_for_testing();
    scenario.end();
}

/// Ten 100 ms settles burn 10 × 11_111_112; one 1 s settle burns 111_111_112. Rounding up
/// costs at most one step per settle and never gives free power.
#[test]
fun frequent_settles_never_burn_less() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = loaded(&mut scenario, &clock);

    10u64.do!(|i| {
        clock.set_for_testing((i + 1) * 100);
        catch_up(&mut scenario, entity_id, MOD_A, &clock);
    });
    let frequent = starting_fuel() - settled_fuel(&mut scenario, entity_id);
    assert!(frequent == 111_111_120);

    clock.set_for_testing(2_000);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    let once = starting_fuel() - frequent - settled_fuel(&mut scenario, entity_id);
    assert!(once == 111_111_112);

    clock.destroy_for_testing();
    scenario.end();
}

/// No load, no burn: an idle powered grid keeps its fuel.
#[test]
fun idle_grid_burns_nothing() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let mut clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[OUTPUT], vector[FUEL_FACTOR], &clock);
    power_up(&mut scenario, entity_id, 1, &clock);
    install_module(&mut scenario, entity_id, MOD_A, firm_power(DRAW), &clock);

    clock.set_for_testing(1_000_000);
    catch_up(&mut scenario, entity_id, MOD_A, &clock);
    assert!(settled_fuel(&mut scenario, entity_id) == starting_fuel());
    assert!(draw(&mut scenario, entity_id, MOD_A, &clock) == 0);

    clock.destroy_for_testing();
    scenario.end();
}

// === Access ===

/// Only the owner can switch a fuel bay.
#[test, expected_failure(abort_code = core::request::ERequestNotComplete)]
fun set_fuel_bay_by_non_owner_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[OUTPUT], vector[FUEL_FACTOR], &clock);

    grid_scenario::as_stranger!(
        &mut scenario,
        entity_id,
        grid_scenario::operate_action_name(),
        |entity, req| grid_fuel::set_fuel_bay(entity, req, fuel_bay_id(), false, &clock),
    );

    abort
}

/// Only the owner can load fuel into their bays.
#[test, expected_failure(abort_code = core::request::ERequestNotComplete)]
fun deposit_by_non_owner_aborts() {
    let mut scenario = ts::begin(admin());
    setup(&mut scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let entity_id = setup_entity(&mut scenario, vector[OUTPUT], vector[FUEL_FACTOR], &clock);

    let variant_id = grid_scenario::fuel_variant(
        &mut scenario,
        fuel_type(),
        impulse(),
        burden(),
        volatility(),
        thermal(),
    );
    ts::next_tx(&mut scenario, grid_scenario::stranger());
    let mut entity = ts::take_shared_by_id<Entity>(&scenario, entity_id);
    let fuel = ts::take_immutable_by_id<Variant>(&scenario, variant_id);
    let mut req = entity.interact(
        std::string::utf8(grid_scenario::deposit_action_name()),
        scenario.ctx(),
    );
    grid_fuel::deposit_fuel(&mut entity, &mut req, fuel_bay_id(), &fuel, 100 * kg(), &clock);
    entity.complete_request(req);

    abort
}
