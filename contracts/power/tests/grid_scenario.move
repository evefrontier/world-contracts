/// Shared setup and helpers for power grid tests.
#[test_only]
module power::grid_scenario;

use core::{
    access,
    access_cap::{Self, AccessCap},
    action,
    admin_service::{Self, AdminACL},
    entity::{Self, Entity},
    request::Request,
    requirement::Requirement,
    test_helpers::{claim, take_acl, take_registry, tenant}
};
use creation::layout;
use power::{
    grid_fuel::{Self, FuelLoad},
    grid_generator,
    grid_load,
    power_grid::{Self, DrawKind, Fuel, ModulePowerSpec}
};
use std::string;
use sui::{clock::Clock, test_scenario as ts};
use variant::variant::{Self, Variant, VariantRegistry};

const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const STRANGER: address = @0xC;
const GENERATOR_BASE: u64 = 101;
/// Base burn rate of every Generator, 1 unit per second.
/// Component id of the fuel bay every `setup_entity` grid gets.
const FUEL_BAY_ID: u64 = 9_001;
/// Capacity of that bay in m³ (as many kg of test fuel); helpers send it at `SCALE`.
const FUEL_CAPACITY: u64 = 100_000;
/// Starting fuel of that bay in kg; helpers send it at `SCALE`.
const STARTING_FUEL: u64 = 50_000;
/// Fuel stats at `SCALE` (1e9): impulse 90, burden 14, volatility 1.
const IMPULSE: u64 = 90_000_000_000;
const BURDEN: u64 = 14_000_000_000;
const VOLATILITY: u64 = 1_000_000_000;
/// Generators' volatility limit 0.5: the test fuels sit above it, so Generators
/// send out their full rated output.
const VOLATILITY_LIMIT: u64 = 500_000_000;
const FUEL_TYPE: u64 = 7;
const THERMAL: u64 = 2_000_000_000;
/// Bay containment rating 10, below `BURDEN`: deposits are not checked against it.
const CONTAINMENT_RATING: u64 = 10_000_000_000;
/// Component id of the Command Module every `setup_entity` Creation gets.
const COMMAND_MODULE_ID: u64 = 8_001;
/// Base units (1e-9 kg) per kg: helpers take plain kg and deposit at 1e9.
const KG: u64 = 1_000_000_000;
/// Test fuel takes 1 m³ per kg (density 1 kg/m³), so a bay's capacity in m³
/// equals the kg it holds and helpers can size bays in kg.
const UNIT_VOLUME: u64 = 1_000_000_000;

const OPERATE: vector<u8> = b"operate_grid";
const DEPOSIT_FUEL: vector<u8> = b"deposit_fuel";
const TEMP_ACTION: vector<u8> = b"temp_action";
const TAKE_STASH: vector<u8> = b"take_stash";
const STASH_LOAD: vector<u8> = b"stash_load";
const WITHDRAW_FUEL: vector<u8> = b"withdraw_fuel";
const SIPHON: vector<u8> = b"siphon";
const ADMIN_DEPOSIT_FUEL: vector<u8> = b"admin_deposit_fuel";
const FITTED: vector<u8> = b"operate_fitted";
const SET_POWER_SPEC: vector<u8> = b"admin_set_power_spec";
const SET_POWER_SPEC_FITTED: vector<u8> = b"admin_set_power_spec_fitted";
const SET_GENERATOR_OUTPUT: vector<u8> = b"admin_set_generator_output";

/// A stand-in consuming module (Inventory, Thruster, ...).
public struct Consumer has store {}

public fun admin(): address { ADMIN }

public fun owner(): address { OWNER }

/// A player who holds no cap for the test entity.
public fun stranger(): address { STRANGER }

/// Name of the owner's grid action `setup_entity` exposes.
public fun operate_action_name(): vector<u8> { OPERATE }

/// Name of the owner's deposit action `setup_entity` exposes.
public fun deposit_action_name(): vector<u8> { DEPOSIT_FUEL }

/// Component id of the `index`-th Generator from `setup_entity`.
public fun generator_id(index: u64): u64 { GENERATOR_BASE + index }

public fun fuel_bay_id(): u64 { FUEL_BAY_ID }

public fun fuel_capacity(): u64 { FUEL_CAPACITY }

/// Starting fuel as the bay stores it, at `SCALE`.
public fun starting_fuel(): u64 { STARTING_FUEL * power_grid::scale() }

/// Starting fuel as deposited, plain units.
public fun starting_units(): u64 { STARTING_FUEL }

public fun impulse(): u64 { IMPULSE }

public fun burden(): u64 { BURDEN }

public fun volatility(): u64 { VOLATILITY }

public fun volatility_limit(): u64 { VOLATILITY_LIMIT }

public fun fuel_type(): u64 { FUEL_TYPE }

public fun thermal(): u64 { THERMAL }

public fun containment_rating(): u64 { CONTAINMENT_RATING }

/// `n` whole MW at `SCALE`.
public fun mw(n: u64): u64 { n * power_grid::scale() }

/// Firm power for a module with no line loss and priority 0.
public fun firm_power(power_req: u64): ModulePowerSpec {
    power_grid::module_power_spec(power_req, power_grid::firm(), 0, 0)
}

/// Elastic power for a module with no line loss and priority 0.
public fun elastic_power(power_req: u64): ModulePowerSpec {
    power_grid::module_power_spec(power_req, power_grid::elastic(), 0, 0)
}

/// Share an entity with an installed, off grid, offline Generators of
/// `max_outputs_mw` and `impulse_limits` burning `fuel_type()` at full output
/// on any fuel with volatility of at least `volatility_limit()`, and an online fuel bay holding
/// `starting_fuel()`. Modules are installed afterwards with `install_module`.
public fun setup_entity(
    scenario: &mut ts::Scenario,
    max_outputs_mw: vector<u64>,
    impulse_limits: vector<u64>,
    clock: &Clock,
): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut entity = claim(&mut registry, &acl, 1, scenario.ctx());
    let mut req = power_grid::install(&mut entity, false, clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    max_outputs_mw.length().do!(|i| {
        let mut req = grid_generator::install(
            &mut entity,
            generator_id(i),
            option::none(),
            FUEL_TYPE,
            vector[],
            max_outputs_mw[i],
            impulse_limits[i],
            VOLATILITY_LIMIT,
            false,
            clock,
            scenario.ctx(),
        );
        admin_service::verify_admin(&mut req, &acl, scenario.ctx());
        entity.complete_request(req);
    });
    let mut req = grid_fuel::install(
        &mut entity,
        FUEL_BAY_ID,
        option::none(),
        FUEL_CAPACITY * KG,
        CONTAINMENT_RATING,
        false,
        clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    install_layout(&mut entity, &acl, scenario.ctx());
    let mut req = entity.mint_access(OWNER, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    let entity_id = entity.id();
    entity.share();
    ts::return_shared(acl);
    ts::return_shared(registry);

    let any = option::none();
    enable_owner_in_handler(
        scenario,
        entity_id,
        DEPOSIT_FUEL,
        power_grid::deposit_fuel_requirement(vector[], any, any, any, any),
    );
    deposit_fuel(scenario, entity_id, STARTING_FUEL, IMPULSE, BURDEN, clock);
    enable_owner_in_handler(scenario, entity_id, OPERATE, power_grid::operate_grid_requirement());
    set_fuel_bay(scenario, entity_id, FUEL_BAY_ID, true, clock);
    entity_id
}

/// Install a `Consumer` module, off the grid, and a Layout listing it.
public fun install_layout(entity: &mut Entity, acl: &AdminACL, ctx: &mut TxContext) {
    let mut req = entity.install(
        COMMAND_MODULE_ID,
        option::none(),
        Consumer {},
        1,
        std::internal::permit<Consumer>(),
        ctx,
    );
    admin_service::verify_admin(&mut req, acl, ctx);
    entity.complete_request(req);
    layout::install_for_testing(entity, acl, COMMAND_MODULE_ID, ctx);
}

/// Install a `Consumer` under `module_id` with `spec`, connecting it to the grid desired offline.
public fun install_module(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    spec: ModulePowerSpec,
    clock: &Clock,
) {
    install_module_in_state(scenario, entity_id, module_id, spec, false, clock);
}

/// Install a `Consumer` under `module_id` with `spec`, connecting it to the grid desired `online`.
public fun install_module_in_state(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    spec: ModulePowerSpec,
    online: bool,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.install(
        module_id,
        option::none(),
        Consumer {},
        1,
        std::internal::permit<Consumer>(),
        scenario.ctx(),
    );
    grid_load::connect<Consumer>(
        &mut entity,
        module_id,
        spec,
        online,
        std::internal::permit<Consumer>(),
        clock,
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// Install a `Consumer` under each of `module_ids` with `specs[i]`, connecting
/// them all to the grid desired `onlines[i]` in one batch.
public fun install_modules_in_state(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_ids: vector<u64>,
    specs: vector<ModulePowerSpec>,
    onlines: vector<bool>,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    // Connecting needs the entity locked, so the last install's request stays
    // open until every module is connected.
    let last = module_ids.length() - 1;
    let mut open = option::none();
    module_ids.length().do!(|i| {
        let req = entity.install(
            module_ids[i],
            option::none(),
            Consumer {},
            1,
            std::internal::permit<Consumer>(),
            scenario.ctx(),
        );
        if (i == last) open.fill(req)
        else {
            let mut req = req;
            admin_service::verify_admin(&mut req, &acl, scenario.ctx());
            entity.complete_request(req);
        };
    });
    grid_load::connect_many<Consumer>(
        &mut entity,
        module_ids,
        specs,
        onlines,
        std::internal::permit<Consumer>(),
        clock,
    );
    let mut req = open.destroy_some();
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// Disconnect `Consumer`'s module from the grid without uninstalling it. Only
/// `Consumer`'s own package holds its permit, so tests call this in place of a
/// foreign module.
public fun disconnect_consumer(entity: &mut Entity, module_id: u64, clock: &Clock) {
    grid_load::disconnect<Consumer>(entity, module_id, std::internal::permit<Consumer>(), clock);
}

/// `disconnect_consumer` for many modules in one batch.
public fun disconnect_consumers(entity: &mut Entity, module_ids: vector<u64>, clock: &Clock) {
    grid_load::disconnect_batch<Consumer>(
        entity,
        module_ids,
        std::internal::permit<Consumer>(),
        clock,
    );
}

/// Uninstall the `Consumer` at `module_id`, leaving the grid.
public fun uninstall_module(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let (consumer, mut req) = entity.uninstall<Consumer>(
        module_id,
        std::internal::permit<Consumer>(),
        scenario.ctx(),
    );
    let Consumer {} = consumer.unwrap(std::internal::permit<Consumer>());
    grid_load::disconnect<Consumer>(
        &mut entity,
        module_id,
        std::internal::permit<Consumer>(),
        clock,
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// Uninstall every `Consumer` in `module_ids` in one batch, leaving the grid.
public fun uninstall_modules(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_ids: vector<u64>,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let (consumers, mut req) = entity.uninstall_batch<Consumer>(
        module_ids,
        std::internal::permit<Consumer>(),
        scenario.ctx(),
    );
    consumers.do!(|c| { let Consumer {} = c.unwrap(std::internal::permit<Consumer>()); });
    grid_load::disconnect_batch<Consumer>(
        &mut entity,
        module_ids,
        std::internal::permit<Consumer>(),
        clock,
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

public fun enable_admin(
    entity: &mut Entity,
    acl: &AdminACL,
    name: vector<u8>,
    target: Requirement,
    ctx: &mut TxContext,
) {
    let mut req = entity.enable_admin_action(string::utf8(name), action::new(vector[target]), ctx);
    admin_service::verify_admin(&mut req, acl, ctx);
    entity.complete_request(req);
}

/// OWNER enables an owner-gated action `name` with `requirements`.
fun enable_action_with(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    name: vector<u8>,
    requirements: vector<Requirement>,
) {
    ts::next_tx(scenario, OWNER);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let act = action::new(requirements);
    let mut req = entity.enable_action(string::utf8(name), act, scenario.ctx());
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

/// OWNER runs action `$name`, satisfying its requirement with `$handler`.
public macro fun as_owner(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $name: vector<u8>,
    $handler: |&mut Entity, &mut Request|,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, owner());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut req = entity.interact(string::utf8($name), scenario.ctx());
    $handler(&mut entity, &mut req);
    access::verify_owner(&entity, &mut req, &cap);
    entity.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

/// STRANGER runs action `$name` with `$handler` but holds no cap to sign it, so
/// the request is left with the owner requirement unmet.
public macro fun as_stranger(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $name: vector<u8>,
    $handler: |&mut Entity, &mut Request|,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, stranger());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let mut req = entity.interact(string::utf8($name), scenario.ctx());
    $handler(&mut entity, &mut req);
    entity.complete_request(req);
    ts::return_shared(entity);
}

/// Expose `name` as an owner action requiring only `target`. The owner's cap is
/// not part of the action: `deposit_fuel` requires it in its own handler.
public fun enable_owner_in_handler(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    name: vector<u8>,
    target: Requirement,
) {
    enable_action_with(scenario, entity_id, name, vector[target]);
}

/// Name of the temporary action `temp_action!` enables.
public fun temp_action_name(): vector<u8> { TEMP_ACTION }

/// Enable, run and disable a temporary owner action bundling `$target`.
public macro fun temp_action(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $target: Requirement,
    $handler: |&mut Entity, &mut Request|,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, owner());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let name = string::utf8(temp_action_name());
    let act = action::new(vector[access_cap::owner_requirement(), $target]);
    let mut req = entity.enable_action(name, act, scenario.ctx());
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = entity.interact(name, scenario.ctx());
    entity.verify_owner(&mut req, &cap);
    $handler(&mut entity, &mut req);
    entity.complete_request(req);
    let mut req = entity.disable_action(name, scenario.ctx());
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

/// Power the grid on or off.
public fun power(scenario: &mut ts::Scenario, entity_id: ID, on: bool, clock: &Clock) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| power_grid::set_power_grid(entity, req, on, clock),
    );
}

/// Bring the `index`-th Generator online or offline.
public fun set_generator(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    index: u64,
    online: bool,
    clock: &Clock,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_generator::set_generator(
            entity,
            req,
            generator_id(index),
            online,
            clock,
        ),
    );
}

/// OWNER brings every Generator in `generator_ids` online or offline in one request.
public fun set_generators(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    generator_ids: vector<u64>,
    online: bool,
    clock: &Clock,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_generator::set_generators(entity, req, generator_ids, online, clock),
    );
}

/// OWNER brings every fuel bay in `fuel_bay_ids` online or offline in one request.
public fun set_fuel_bays(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_ids: vector<u64>,
    online: bool,
    clock: &Clock,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_fuel::set_fuel_bays(entity, req, fuel_bay_ids, online, clock),
    );
}

/// ADMIN installs Generator `generator_id`, offline.
public fun install_generator(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    generator_id: u64,
    fuel_type: u64,
    selectable_fuel_types: vector<u64>,
    max_output_mw: u64,
    impulse_limit: u64,
    volatility_limit: u64,
    clock: &Clock,
) {
    install_generator_in_state(
        scenario,
        entity_id,
        generator_id,
        fuel_type,
        selectable_fuel_types,
        max_output_mw,
        impulse_limit,
        volatility_limit,
        false,
        clock,
    );
}

/// Install Generator `generator_id`, `online` or offline.
public fun install_generator_in_state(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    generator_id: u64,
    fuel_type: u64,
    selectable_fuel_types: vector<u64>,
    max_output_mw: u64,
    impulse_limit: u64,
    volatility_limit: u64,
    online: bool,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = grid_generator::install(
        &mut entity,
        generator_id,
        option::none(),
        fuel_type,
        selectable_fuel_types,
        max_output_mw,
        impulse_limit,
        volatility_limit,
        online,
        clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// OWNER switches Generator `generator_id` to burn `fuel_type`.
public fun set_generator_fuel_type(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    generator_id: u64,
    fuel_type: u64,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_generator::set_generator_fuel_type(entity, req, generator_id, fuel_type),
    );
}

/// Power the grid on and bring every one of its `count` Generators online.
public fun power_up(scenario: &mut ts::Scenario, entity_id: ID, count: u64, clock: &Clock) {
    power(scenario, entity_id, true, clock);
    count.do!(|i| set_generator(scenario, entity_id, i, true, clock));
}

/// OWNER sets `module_id`'s desired state.
public fun set_desired(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    online: bool,
    clock: &Clock,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_load::set_desired_state(entity, req, module_id, online, clock),
    );
}

/// OWNER sets the desired state of every module in `module_ids` in one request.
public fun set_desired_batch(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_ids: vector<u64>,
    online: bool,
    clock: &Clock,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_load::set_desired_states(entity, req, module_ids, online, clock),
    );
}

/// OWNER moves `module_id` into a priority group.
public fun set_priority(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    priority: u64,
    clock: &Clock,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_load::set_priority(entity, req, module_id, priority, clock),
    );
}

/// Bring fuel bay `fuel_bay_id` online or offline.
public fun set_fuel_bay(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    online: bool,
    clock: &Clock,
) {
    as_owner!(
        scenario,
        entity_id,
        OPERATE,
        |entity, req| grid_fuel::set_fuel_bay(entity, req, fuel_bay_id, online, clock),
    );
}

/// Install empty fuel bay `fuel_bay_id` with `capacity` m³ (as many kg of test fuel), offline.
public fun install_fuel(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    capacity: u64,
    clock: &Clock,
) {
    install_fuel_at_scale(scenario, entity_id, fuel_bay_id, capacity * KG, clock);
}

/// Install empty fuel bay `fuel_bay_id` with `capacity` nano-m³, offline.
public fun install_fuel_at_scale(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    capacity: u64,
    clock: &Clock,
) {
    install_fuel_in_state(scenario, entity_id, fuel_bay_id, capacity, false, clock);
}

/// Install empty fuel bay `fuel_bay_id` with `capacity` nano-m³, `online` or offline.
public fun install_fuel_in_state(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    capacity: u64,
    online: bool,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = grid_fuel::install(
        &mut entity,
        fuel_bay_id,
        option::none(),
        capacity,
        CONTAINMENT_RATING,
        online,
        clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// Uninstall fuel bay `fuel_bay_id`; its fuel stays on the grid as a stash.
public fun uninstall_fuel(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = grid_fuel::uninstall(&mut entity, fuel_bay_id, clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// The grid's stashed fuel for `fuel_bay_id`, if any.
public fun stashed_fuel(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
): Option<Fuel> {
    ts::next_tx(scenario, OWNER);
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let stashed = power_grid::power_grid(&entity).stashed();
    let fuel = if (stashed.contains(&fuel_bay_id)) option::some(stashed[&fuel_bay_id])
    else option::none();
    ts::return_shared(entity);
    fuel
}

/// ADMIN exposes the `take_stash` and `stash_load` admin actions on `entity_id`.
public fun enable_manage_stash(scenario: &mut ts::Scenario, entity_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    enable_admin(
        &mut entity,
        &acl,
        TAKE_STASH,
        power_grid::manage_stash_requirement(),
        scenario.ctx(),
    );
    enable_admin(
        &mut entity,
        &acl,
        STASH_LOAD,
        power_grid::manage_stash_requirement(),
        scenario.ctx(),
    );
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` takes `fuel_bay_id`'s stash out of `entity`. Close the request with
/// `close_admin`; use the load in the same transaction.
public fun take_stash(
    entity: &mut Entity,
    fuel_bay_id: u64,
    ctx: &mut TxContext,
): (Request, FuelLoad) {
    let mut req = entity.interact(string::utf8(TAKE_STASH), ctx);
    let load = grid_fuel::take_stash(entity, &mut req, fuel_bay_id);
    (req, load)
}

/// Satisfy `req`'s admin frame with `acl` and complete it on `entity`.
public fun close_admin(entity: &mut Entity, mut req: Request, acl: &AdminACL, ctx: &mut TxContext) {
    admin_service::verify_admin(&mut req, acl, ctx);
    entity.complete_request(req);
}

/// `sender` moves the stash of `fuel_bay_id` from `from_id` to `to_id`:
/// `take_stash` on one, `stash_load` on the other, in one transaction.
public fun move_stash(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    fuel_bay_id: u64,
) {
    ts::next_tx(scenario, sender);
    let mut from = ts::take_shared_by_id<Entity>(scenario, from_id);
    let mut to = ts::take_shared_by_id<Entity>(scenario, to_id);
    let acl = take_acl(scenario);
    let (from_req, load) = take_stash(&mut from, fuel_bay_id, scenario.ctx());
    let mut to_req = to.interact(string::utf8(STASH_LOAD), scenario.ctx());
    grid_fuel::stash_load(&mut to, &mut to_req, load);
    close_admin(&mut from, from_req, &acl, scenario.ctx());
    close_admin(&mut to, to_req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
}

/// `sender` takes `fuel_bay_id`'s stash from `from_id` and refits the bay on
/// `to_id` with it, in one transaction.
public fun refit_stash(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    fuel_bay_id: u64,
    capacity: u64,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut from = ts::take_shared_by_id<Entity>(scenario, from_id);
    let mut to = ts::take_shared_by_id<Entity>(scenario, to_id);
    let acl = take_acl(scenario);
    let (from_req, load) = take_stash(&mut from, fuel_bay_id, scenario.ctx());
    let to_req = grid_fuel::install_with_fuel(
        &mut to,
        fuel_bay_id,
        option::none(),
        capacity * KG,
        CONTAINMENT_RATING,
        load,
        false,
        clock,
        scenario.ctx(),
    );
    close_admin(&mut from, from_req, &acl, scenario.ctx());
    close_admin(&mut to, to_req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
}

/// `sender` takes `fuel_bay_id`'s stash out of `entity_id` and destroys it.
public fun destroy_stash(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    fuel_bay_id: u64,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let (req, load) = take_stash(&mut entity, fuel_bay_id, scenario.ctx());
    grid_fuel::destroy_fuel_load(load);
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// OWNER exposes `FITTED`: the owner's grid operation followed by the
/// overload pre-filter.
public fun enable_fitted(scenario: &mut ts::Scenario, entity_id: ID) {
    enable_action_with(
        scenario,
        entity_id,
        FITTED,
        vector[power_grid::operate_grid_requirement(), power_grid::fits_requirement()],
    );
}

/// OWNER runs `$op` through `FITTED`, so the pre-filter checks the result.
public macro fun fitted(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $op: |&mut Entity, &mut Request|,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, owner());
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let mut req = entity.interact(string::utf8(fitted_action_name()), scenario.ctx());
    $op(&mut entity, &mut req);
    access::verify_owner(&entity, &mut req, &cap);
    power_grid::assert_fits(&mut entity, &mut req);
    entity.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

/// Name of the action `enable_fitted` exposes.
public fun fitted_action_name(): vector<u8> { FITTED }

/// ADMIN exposes the `withdraw_fuel` admin action on `entity_id`.
public fun enable_withdraw(scenario: &mut ts::Scenario, entity_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    enable_admin(
        &mut entity,
        &acl,
        WITHDRAW_FUEL,
        power_grid::withdraw_fuel_requirement(),
        scenario.ctx(),
    );
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` withdraws `quantity` (at `SCALE`) from the `fuel_type()` pool.
public fun withdraw(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    quantity: u64,
    clock: &Clock,
) {
    withdraw_type(scenario, sender, entity_id, FUEL_TYPE, quantity, clock);
}

/// `sender` withdraws `quantity` (at `SCALE`) from the `fuel_type` pool.
public fun withdraw_type(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    fuel_type: u64,
    quantity: u64,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(WITHDRAW_FUEL), scenario.ctx());
    grid_fuel::withdraw_fuel(&mut entity, &mut req, fuel_type, option::none(), quantity, clock);
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` withdraws `quantity` (at `SCALE`) of `fuel_type` from bay `fuel_bay_id` only.
public fun withdraw_from_bay(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    fuel_type: u64,
    fuel_bay_id: u64,
    quantity: u64,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(WITHDRAW_FUEL), scenario.ctx());
    grid_fuel::withdraw_fuel(
        &mut entity,
        &mut req,
        fuel_type,
        option::some(fuel_bay_id),
        quantity,
        clock,
    );
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// ADMIN exposes the `siphon` admin action on `entity_id`.
public fun enable_siphon(scenario: &mut ts::Scenario, entity_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    enable_admin(&mut entity, &acl, SIPHON, power_grid::siphon_requirement(), scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` siphons `quantity` (at `SCALE`) out of bay `fuel_bay_id`.
public fun siphon(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    fuel_bay_id: u64,
    quantity: u64,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(SIPHON), scenario.ctx());
    grid_fuel::siphon(
        &mut entity,
        &mut req,
        fuel_bay_id,
        quantity,
        clock,
    );
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// ADMIN exposes the `admin_deposit_fuel` admin action on `entity_id`.
public fun enable_admin_deposit(scenario: &mut ts::Scenario, entity_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    enable_admin(
        &mut entity,
        &acl,
        ADMIN_DEPOSIT_FUEL,
        power_grid::admin_deposit_fuel_requirement(),
        scenario.ctx(),
    );
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` loads `amount` of `fuel_type` into bay `fuel_bay_id` through the
/// admin deposit action, with the default burden, volatility and thermal.
public fun admin_deposit(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    fuel_bay_id: u64,
    fuel_type: u64,
    amount: u64,
    impulse: u64,
    clock: &Clock,
) {
    let variant_id = fuel_variant(scenario, fuel_type, impulse, BURDEN, VOLATILITY, THERMAL);
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let fuel = ts::take_immutable_by_id<Variant>(scenario, variant_id);
    let mut req = entity.interact(string::utf8(ADMIN_DEPOSIT_FUEL), scenario.ctx());
    grid_fuel::admin_deposit_fuel(&mut entity, &mut req, fuel_bay_id, &fuel, amount * KG, clock);
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_immutable(fuel);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// Load `amount` of fuel with the given stats and `volatility()` into the
/// default bay, through the default (unrestricted) deposit action.
public fun deposit_fuel(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    amount: u64,
    impulse: u64,
    burden: u64,
    clock: &Clock,
) {
    deposit_fuel_into(scenario, entity_id, FUEL_BAY_ID, amount, impulse, burden, VOLATILITY, clock);
}

/// Load fuel into bay `fuel_bay_id` through the default deposit action.
public fun deposit_fuel_into(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    amount: u64,
    impulse: u64,
    burden: u64,
    volatility: u64,
    clock: &Clock,
) {
    deposit_fuel_via(
        scenario,
        entity_id,
        DEPOSIT_FUEL,
        fuel_bay_id,
        FUEL_TYPE,
        amount,
        impulse,
        burden,
        volatility,
        THERMAL,
        clock,
    );
}

/// Load `amount` of `fuel_type` at `impulse` and `thermal` into bay `fuel_bay_id`
/// through the default deposit action, with the default burden and volatility.
public fun deposit_typed(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    fuel_type: u64,
    amount: u64,
    impulse: u64,
    thermal: u64,
    clock: &Clock,
) {
    deposit_fuel_via(
        scenario,
        entity_id,
        DEPOSIT_FUEL,
        fuel_bay_id,
        fuel_type,
        amount,
        impulse,
        BURDEN,
        VOLATILITY,
        thermal,
        clock,
    );
}

/// OWNER signs owner action `name` to deposit fuel; ADMIN sponsors the gas.
public fun deposit_fuel_via(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    name: vector<u8>,
    fuel_bay_id: u64,
    fuel_type: u64,
    amount: u64,
    impulse: u64,
    burden: u64,
    volatility: u64,
    thermal: u64,
    clock: &Clock,
) {
    let variant_id = fuel_variant(scenario, fuel_type, impulse, burden, volatility, thermal);
    deposit_variant(scenario, entity_id, name, fuel_bay_id, variant_id, amount, clock);
}

/// Owner deposits `amount` kg of the default fuel at `unit_volume` (m³ per kg at
/// `SCALE`) into bay `fuel_bay_id`, through the `deposit_fuel` action.
public fun deposit_at_volume(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    amount: u64,
    unit_volume: u64,
    clock: &Clock,
) {
    let variant_id = fuel_variant_with_volume(
        scenario,
        FUEL_TYPE,
        IMPULSE,
        BURDEN,
        VOLATILITY,
        THERMAL,
        unit_volume,
    );
    deposit_variant(scenario, entity_id, DEPOSIT_FUEL, fuel_bay_id, variant_id, amount, clock);
}

/// Owner deposits `amount` kg of variant `variant_id` through action `name`.
fun deposit_variant(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    name: vector<u8>,
    fuel_bay_id: u64,
    variant_id: ID,
    amount: u64,
    clock: &Clock,
) {
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let fuel = ts::take_immutable_by_id<Variant>(scenario, variant_id);
    let mut req = entity.interact(string::utf8(name), scenario.ctx());
    grid_fuel::deposit_fuel(&mut entity, &mut req, fuel_bay_id, &fuel, amount * KG, clock);
    access::verify_owner(&entity, &mut req, &cap);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_immutable(fuel);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// Base units per kg; helpers take plain kg.
public fun kg(): u64 { KG }

/// m³ per kg of the test fuel, at `SCALE`.
public fun unit_volume(): u64 { UNIT_VOLUME }

/// The fuel variant of `fuel_type` with these stats (at `SCALE`) and
/// `UNIT_VOLUME` in the test tenant, registered on first use. Returns its ID.
public fun fuel_variant(
    scenario: &mut ts::Scenario,
    fuel_type: u64,
    impulse: u64,
    burden: u64,
    volatility: u64,
    thermal: u64,
): ID {
    fuel_variant_with_volume(scenario, fuel_type, impulse, burden, volatility, thermal, UNIT_VOLUME)
}

/// `fuel_variant` at `unit_volume` m³ per kg (at `SCALE`).
public fun fuel_variant_with_volume(
    scenario: &mut ts::Scenario,
    fuel_type: u64,
    impulse: u64,
    burden: u64,
    volatility: u64,
    thermal: u64,
    unit_volume: u64,
): ID {
    ts::next_tx(scenario, ADMIN);
    if (!ts::has_most_recent_shared<VariantRegistry>()) {
        variant::init_for_testing(scenario.ctx());
        ts::next_tx(scenario, ADMIN);
    };
    let mut registry = ts::take_shared<VariantRegistry>(scenario);
    // One variant per set of stats, as in the game.
    let mixed =
        (((impulse as u128) * 1_000_003 + (burden as u128)) * 1_000_003
        + (volatility as u128)) * 1_000_003 + (thermal as u128);
    let mixed = mixed * 1_000_003 + (unit_volume as u128);
    let variant_id = 1 + ((mixed % 1_000_000_007) as u64);
    let key = variant::new_key(tenant(), fuel_type, variant_id);
    if (!registry.exists(key)) {
        // Ascending ids: impulse 208, thermal 209, burden 210, volatility 211.
        registry.register_for_testing(
            tenant(),
            fuel_type,
            variant_id,
            variant::mass(),
            unit_volume,
            vector[208, 209, 210, 211],
            vector[impulse as u128, thermal as u128, burden as u128, volatility as u128],
            vector[false, false, false, false],
        );
    };
    let id = object::id_from_address(registry.derive_id(key));
    ts::return_shared(registry);
    id
}

/// Put ADMIN on the sponsor list.
fun ensure_admin_sponsors(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, ADMIN);
    let mut acl = take_acl(scenario);
    if (!admin_service::is_sponsor(&acl, ADMIN)) {
        admin_service::add_sponsors(&mut acl, vector[ADMIN], scenario.ctx());
    };
    ts::return_shared(acl);
}

/// Next tx is signed by OWNER with ADMIN as gas sponsor.
fun next_tx_owner_signs_admin_pays(scenario: &mut ts::Scenario) {
    let epoch = scenario.ctx().epoch();
    let timestamp = scenario.ctx().epoch_timestamp_ms();
    let rgp = scenario.ctx().reference_gas_price();
    let builder = ts::ctx_builder_from_sender(OWNER)
        .set_epoch(epoch)
        .set_epoch_timestamp(timestamp)
        .set_reference_gas_price(rgp)
        .set_sponsor(ADMIN);
    ts::next_with_context(scenario, builder);
}

/// `(projected_fuel, effective_capacity_mw, used_mw, online module ids)` at `clock`.
public fun projected(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    clock: &Clock,
): (u64, u64, u64, vector<u64>) {
    ts::next_tx(scenario, OWNER);
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let fuel_left = power_grid::projected_fuel(&entity, clock);
    let (capacity, used_mw, online) = power_grid::projected_status(&entity, clock);
    ts::return_shared(entity);
    (fuel_left, capacity, used_mw, online)
}

/// `module_id`'s live draw at `clock`.
public fun draw(scenario: &mut ts::Scenario, entity_id: ID, module_id: u64, clock: &Clock): u64 {
    ts::next_tx(scenario, OWNER);
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let draw = power_grid::module_draw(&entity, module_id, clock);
    ts::return_shared(entity);
    draw
}

/// `module_id`'s stored draw as of the last settle.
public fun stored_draw(scenario: &mut ts::Scenario, entity_id: ID, module_id: u64): u64 {
    ts::next_tx(scenario, OWNER);
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let draw = power_grid::power_grid(&entity)
        .module_state(module_id)
        .active_draw_at_last_settled();
    ts::return_shared(entity);
    draw
}

/// Stored (settled) fuel in the online bays.
public fun settled_fuel(scenario: &mut ts::Scenario, entity_id: ID): u64 {
    ts::next_tx(scenario, OWNER);
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let quantity = power_grid::power_grid(&entity).online_fuel().quantity();
    ts::return_shared(entity);
    quantity
}

/// Bay `fuel_bay_id`'s stored (settled) fuel.
public fun bay_fuel(scenario: &mut ts::Scenario, entity_id: ID, fuel_bay_id: u64): Fuel {
    ts::next_tx(scenario, OWNER);
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let fuel = power_grid::fuel_bay_state(&entity, fuel_bay_id).fuel();
    ts::return_shared(entity);
    fuel
}

/// Bay `fuel_bay_id`'s projected fuel amount at `clock`.
public fun projected_bay_amount(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    fuel_bay_id: u64,
    clock: &Clock,
): u64 {
    ts::next_tx(scenario, OWNER);
    let entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let bays = power_grid::projected_bays(&entity, clock);
    let amount = bays[&fuel_bay_id].fuel().quantity();
    ts::return_shared(entity);
    amount
}

/// Owner runs a no-op mutation that settles the grid at `clock`.
public fun catch_up(scenario: &mut ts::Scenario, entity_id: ID, module_id: u64, clock: &Clock) {
    set_priority(scenario, entity_id, module_id, 0, clock);
}

/// Share an entity under `game_id` with an empty, off grid and no owner.
public fun setup_empty_grid(scenario: &mut ts::Scenario, game_id: u64, clock: &Clock): ID {
    setup_empty_grid_in_state(scenario, game_id, false, clock)
}

/// Share an entity under `game_id` with an empty grid, `on` or off, and no owner.
public fun setup_empty_grid_in_state(
    scenario: &mut ts::Scenario,
    game_id: u64,
    on: bool,
    clock: &Clock,
): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut entity = claim(&mut registry, &acl, game_id, scenario.ctx());
    let mut req = power_grid::install(&mut entity, on, clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    let entity_id = entity.id();
    entity.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    entity_id
}

/// `setup_empty_grid` under another `tenant`.
public fun setup_empty_grid_in_tenant(
    scenario: &mut ts::Scenario,
    game_id: u64,
    tenant: vector<u8>,
    clock: &Clock,
): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let (mut entity, mut req) = entity::new(&mut registry, game_id, string::utf8(tenant));
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    let mut req = power_grid::install(&mut entity, false, clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    let entity_id = entity.id();
    entity.share();
    ts::return_shared(acl);
    ts::return_shared(registry);
    entity_id
}

/// `sender` moves the `Consumer` at `module_id` from `from_id` to `to_id`, the
/// way a module package's migrate does. With `uninstall_first` false the
/// component stays on `from_id`, to exercise the guard.
public fun migrate_module(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    module_id: u64,
    uninstall_first: bool,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut from = ts::take_shared_by_id<Entity>(scenario, from_id);
    let mut to = ts::take_shared_by_id<Entity>(scenario, to_id);
    let acl = take_acl(scenario);
    let from_req = if (uninstall_first) {
        let (consumer, req) = from.uninstall<Consumer>(
            module_id,
            std::internal::permit<Consumer>(),
            scenario.ctx(),
        );
        let Consumer {} = consumer.unwrap(std::internal::permit<Consumer>());
        option::some(req)
    } else option::none();
    let mut to_req = to.install(
        module_id,
        option::none(),
        Consumer {},
        1,
        std::internal::permit<Consumer>(),
        scenario.ctx(),
    );
    grid_load::migrate<Consumer>(
        &mut from,
        &mut to,
        module_id,
        std::internal::permit<Consumer>(),
        clock,
    );
    from_req.do!(|mut req| {
        admin_service::verify_admin(&mut req, &acl, scenario.ctx());
        from.complete_request(req);
    });
    admin_service::verify_admin(&mut to_req, &acl, scenario.ctx());
    to.complete_request(to_req);
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
}

/// `sender` moves Generator `generator_id` from `from_id` to `to_id`.
public fun migrate_generator(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    generator_id: u64,
    clock: &Clock,
) {
    migrate_with!(scenario, sender, from_id, to_id, |from, to, ctx| {
        grid_generator::migrate(from, to, generator_id, clock, ctx)
    });
}

/// `sender` installs Generators `generator_ids` on `entity_id` in one batch,
/// burning `FUEL_TYPE`.
public fun install_generators(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    generator_ids: vector<u64>,
    max_outputs_mw: vector<u64>,
    impulse_limits: vector<u64>,
    onlines: vector<bool>,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let n = generator_ids.length();
    let mut req = grid_generator::install_batch(
        &mut entity,
        generator_ids,
        vector::tabulate!(n, |_| option::none()),
        vector::tabulate!(n, |_| FUEL_TYPE),
        vector::tabulate!(n, |_| vector[]),
        max_outputs_mw,
        impulse_limits,
        vector::tabulate!(n, |_| VOLATILITY_LIMIT),
        onlines,
        clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` uninstalls Generators `generator_ids` from `entity_id` in one batch.
public fun uninstall_generators(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    generator_ids: vector<u64>,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = grid_generator::uninstall_batch(
        &mut entity,
        generator_ids,
        clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` moves Generators `generator_ids` from `from_id` to `to_id` in one batch.
public fun migrate_generators(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    generator_ids: vector<u64>,
    clock: &Clock,
) {
    migrate_with!(scenario, sender, from_id, to_id, |from, to, ctx| {
        grid_generator::migrate_batch(from, to, generator_ids, clock, ctx)
    });
}

/// `sender` moves fuel bay `fuel_bay_id` from `from_id` to `to_id`.
public fun migrate_fuel(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    fuel_bay_id: u64,
    clock: &Clock,
) {
    migrate_with!(scenario, sender, from_id, to_id, |from, to, ctx| {
        grid_fuel::migrate(from, to, fuel_bay_id, clock, ctx)
    });
}

/// `sender` installs fuel bays `fuel_bay_ids` on `entity_id` in one batch.
public fun install_fuel_bays(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    fuel_bay_ids: vector<u64>,
    capacities: vector<u64>,
    onlines: vector<bool>,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let n = fuel_bay_ids.length();
    let mut req = grid_fuel::install_batch(
        &mut entity,
        fuel_bay_ids,
        vector::tabulate!(n, |_| option::none()),
        capacities,
        vector::tabulate!(n, |_| CONTAINMENT_RATING),
        onlines,
        clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` uninstalls fuel bays `fuel_bay_ids` from `entity_id` in one batch.
public fun uninstall_fuel_bays(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    fuel_bay_ids: vector<u64>,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = grid_fuel::uninstall_batch(&mut entity, fuel_bay_ids, clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` moves fuel bays `fuel_bay_ids` from `from_id` to `to_id` in one batch.
public fun migrate_fuel_bays(
    scenario: &mut ts::Scenario,
    sender: address,
    from_id: ID,
    to_id: ID,
    fuel_bay_ids: vector<u64>,
    clock: &Clock,
) {
    migrate_with!(scenario, sender, from_id, to_id, |from, to, ctx| {
        grid_fuel::migrate_batch(from, to, fuel_bay_ids, clock, ctx)
    });
}

macro fun migrate_with(
    $scenario: &mut ts::Scenario,
    $sender: address,
    $from_id: ID,
    $to_id: ID,
    $migrate: |&mut Entity, &mut Entity, &mut TxContext| -> (Request, Request),
) {
    let scenario = $scenario;
    ts::next_tx(scenario, $sender);
    let mut from = ts::take_shared_by_id<Entity>(scenario, $from_id);
    let mut to = ts::take_shared_by_id<Entity>(scenario, $to_id);
    let acl = take_acl(scenario);
    let (mut from_req, mut to_req) = $migrate(&mut from, &mut to, scenario.ctx());
    admin_service::verify_admin(&mut from_req, &acl, scenario.ctx());
    from.complete_request(from_req);
    admin_service::verify_admin(&mut to_req, &acl, scenario.ctx());
    to.complete_request(to_req);
    ts::return_shared(acl);
    ts::return_shared(to);
    ts::return_shared(from);
}

/// ADMIN exposes the `admin_set_power_spec` admin action on `entity_id`, and a
/// variant of it followed by the overload pre-filter.
public fun enable_set_power_spec(scenario: &mut ts::Scenario, entity_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    enable_admin(
        &mut entity,
        &acl,
        SET_POWER_SPEC,
        power_grid::admin_set_power_spec_requirement(),
        scenario.ctx(),
    );
    let mut req = entity.enable_admin_action(
        string::utf8(SET_POWER_SPEC_FITTED),
        action::new(vector[
            power_grid::admin_set_power_spec_requirement(),
            power_grid::fits_requirement(),
        ]),
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` sets `module_id`'s power spec through the admin action.
public fun admin_set_power_spec(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    module_id: u64,
    power_req: u64,
    draw_kind: DrawKind,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(SET_POWER_SPEC), scenario.ctx());
    grid_load::admin_set_power_spec(&mut entity, &mut req, module_id, power_req, draw_kind, clock);
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// ADMIN sets many modules' power specs in one request through the admin action.
public fun admin_set_power_specs(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_ids: vector<u64>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(SET_POWER_SPEC), scenario.ctx());
    grid_load::admin_set_power_specs(
        &mut entity,
        &mut req,
        module_ids,
        power_reqs,
        firms,
        clock,
    );
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// ADMIN sets many Generators' rated outputs in one request; `indexes` as for `generator_id`.
public fun admin_set_generator_outputs(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    indexes: vector<u64>,
    max_outputs: vector<u64>,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(SET_GENERATOR_OUTPUT), scenario.ctx());
    grid_generator::admin_set_generator_outputs(
        &mut entity,
        &mut req,
        indexes.map!(|i| generator_id(i)),
        max_outputs,
        clock,
    );
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// ADMIN sets `module_id`'s power spec through the action with the overload pre-filter.
public fun admin_set_power_spec_fitted(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    module_id: u64,
    power_req: u64,
    draw_kind: DrawKind,
    clock: &Clock,
) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(SET_POWER_SPEC_FITTED), scenario.ctx());
    grid_load::admin_set_power_spec(&mut entity, &mut req, module_id, power_req, draw_kind, clock);
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    power_grid::assert_fits(&mut entity, &mut req);
    entity.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// ADMIN exposes the `admin_set_generator_output` admin action on `entity_id`.
public fun enable_set_generator_output(scenario: &mut ts::Scenario, entity_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    enable_admin(
        &mut entity,
        &acl,
        SET_GENERATOR_OUTPUT,
        power_grid::admin_set_generator_output_requirement(),
        scenario.ctx(),
    );
    ts::return_shared(acl);
    ts::return_shared(entity);
}

/// `sender` sets Generator `index`'s rated output through the admin action.
public fun admin_set_generator_output(
    scenario: &mut ts::Scenario,
    sender: address,
    entity_id: ID,
    index: u64,
    max_output_mw: u64,
    clock: &Clock,
) {
    ts::next_tx(scenario, sender);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = entity.interact(string::utf8(SET_GENERATOR_OUTPUT), scenario.ctx());
    grid_generator::admin_set_generator_output(
        &mut entity,
        &mut req,
        generator_id(index),
        max_output_mw,
        clock,
    );
    close_admin(&mut entity, req, &acl, scenario.ctx());
    ts::return_shared(acl);
    ts::return_shared(entity);
}
