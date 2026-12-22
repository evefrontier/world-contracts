/// The settle and regrant that walk the grid fewer times must match the
/// reference ones they replaced (`power_grid::settle_reference` and
/// `regrant_reference`) exactly: bays, fuel, on, grants, `DrawChanged` events,
/// projections and run-outs, on random grids up to the caps. So must
/// `module_idxs` at any batch size.
#[test_only]
module power::merged_walks_tests;

use power::power_grid::{Self, DrawChanged, PowerGrid};
use sui::{clock, event, random::{Self, RandomGenerator}, vec_map};

const SCALE: u64 = 1_000_000_000;
const TYPES: vector<u64> = vector[7, 8, 9, 10];
const START_MS: u64 = 1_000;
/// Random grids per small-grid test.
const SMALL_ROUNDS: u64 = 10;
/// Random batches per `module_idxs` test.
const IDX_ROUNDS: u64 = 3;
/// Elapsed times to settle over, in ms: none, short, and long enough to run
/// pools dry.
const ELAPSED: vector<u64> = vector[
    0, 1, 1_000, 60_000, 3_600_000, 1_000_000_000, 1_000_000_000_000,
];

/// `(module_ids, power_reqs, firms)` for a random subset of the modules.
public struct Changes has drop {
    module_ids: vector<u64>,
    power_reqs: vector<u64>,
    firms: vector<bool>,
}

// Several seeds, each a test of its own: test gas grows faster than linearly
// with the instructions one test runs.

#[test]
fun small_grids_match_a() { small_grids(b"a") }

#[test]
fun small_grids_match_b() { small_grids(b"b") }

#[test]
fun small_grids_match_c() { small_grids(b"c") }

#[test]
fun small_grids_match_d() { small_grids(b"d") }

#[test]
fun small_grids_match_e() { small_grids(b"e") }

#[test]
fun small_grids_match_f() { small_grids(b"f") }

#[test]
fun small_grids_match_g() { small_grids(b"g") }

#[test]
fun small_grids_match_h() { small_grids(b"h") }

#[test]
fun grid_at_the_caps_matches_a() { grid_at_the_caps(b"a") }

#[test]
fun grid_at_the_caps_matches_b() { grid_at_the_caps(b"b") }

#[test]
fun grid_at_the_caps_matches_c() { grid_at_the_caps(b"c") }

#[test]
fun module_idxs_match_a() { module_idxs_match(b"a") }

#[test]
fun module_idxs_match_b() { module_idxs_match(b"b") }

#[test]
fun module_idxs_match_c() { module_idxs_match(b"c") }

#[test]
fun module_idxs_match_d() { module_idxs_match(b"d") }

fun small_grids(seed: vector<u8>) {
    let mut rng = random::new_generator_from_seed_for_testing(seed);
    SMALL_ROUNDS.do!(|_| compare(&mut rng, 12, 6, 30));
}

fun grid_at_the_caps(seed: vector<u8>) {
    let mut rng = random::new_generator_from_seed_for_testing(seed);
    compare(&mut rng, power_grid::max_generators(), 20, power_grid::max_connected());
}

/// `module_idxs` against one lookup per id, for random batches of up to 60
/// ids on random grids of up to the cap.
fun module_idxs_match(seed: vector<u8>) {
    let mut rng = random::new_generator_from_seed_for_testing(seed);
    IDX_ROUNDS.do!(|_| {
        let grid = random_grid(&mut rng, 2, 1, power_grid::max_connected());
        let mut order = power_grid::modules(&grid).keys();
        let count = order.length();
        let mut picked = vector[];
        let k = if (count == 0) 0 else rng.generate_u64_in_range(1, count.min(60));
        rng.shuffle(&mut order);
        k.do!(|i| picked.push_back(order[i]));
        if (k > 0)
            assert!(
                power_grid::module_idxs_for_testing(&grid, &picked)
                == power_grid::module_idxs_reference(&grid, &picked),
            );
        grid.destroy_for_testing();
    });
}

/// Settle and regrant a copy of a random grid each way, with the same spec
/// changes in between, and compare everything they leave and emit.
fun compare(rng: &mut RandomGenerator, generators: u64, bays: u64, modules: u64) {
    let mut ctx = tx_context::dummy();
    let entity_id = object::id_from_address(@0xE);
    let grid = random_grid(rng, generators, bays, modules);
    let now_ms = START_MS + ELAPSED[rng.generate_u64_in_range(0, ELAPSED.length() - 1)];

    // Reads before any write: projection and run-outs.
    let (bays_new, on_new, capacity_new, draws_new) = grid.project_for_testing(now_ms);
    let (bays_ref, on_ref, capacity_ref, draws_ref) = grid.project_reference(now_ms);
    assert!(bays_new == bays_ref && on_new == on_ref);
    assert!(capacity_new == capacity_ref && draws_new == draws_ref);
    let views = grid.pool_views_for_testing(now_ms);
    let run_outs = grid.run_outs_reference(now_ms);
    views.keys().do!(|fuel_type| {
        let run_out = power_grid::run_out_ms(&views[&fuel_type]);
        if (run_outs.contains(&fuel_type)) assert!(run_out == option::some(run_outs[&fuel_type]))
        else assert!(run_out.is_none());
    });

    // The update: settle, change some specs, regrant.
    let changes = random_changes(rng, &grid);
    let mut reference = grid.copy_for_testing();
    let mut merged = grid;
    let before = event::events_by_type<DrawChanged>().length();
    reference.settle_reference(now_ms);
    apply(&mut reference, &changes);
    reference.regrant_reference(entity_id);
    let mid = event::events_by_type<DrawChanged>().length();
    let mut clock = clock::create_for_testing(&mut ctx);
    clock.set_for_testing(now_ms);
    merged.settle(&clock);
    apply(&mut merged, &changes);
    merged.regrant(entity_id);
    let events = event::events_by_type<DrawChanged>();
    assert!(events.length() - mid == mid - before);
    (mid - before).do!(|i| assert!(events[before + i] == events[mid + i]));
    power_grid::assert_same_for_testing(&reference, &merged);
    assert!(merged.has_online_fuel() == (merged.online_fuel().quantity() > 0));

    // A second regrant changes nothing, so `refresh` may skip it when no time passed.
    let settled = event::events_by_type<DrawChanged>().length();
    merged.regrant(entity_id);
    merged.refresh(entity_id, &clock);
    assert!(event::events_by_type<DrawChanged>().length() == settled);
    power_grid::assert_same_for_testing(&reference, &merged);

    // Once time passes, `refresh` is the reference settle and regrant.
    let later_ms = now_ms + 60_000;
    clock.set_for_testing(later_ms);
    reference.settle_reference(later_ms);
    reference.regrant_reference(entity_id);
    let mid = event::events_by_type<DrawChanged>().length();
    merged.refresh(entity_id, &clock);
    let events = event::events_by_type<DrawChanged>();
    assert!(events.length() - mid == mid - settled);
    (mid - settled).do!(|i| assert!(events[settled + i] == events[mid + i]));
    power_grid::assert_same_for_testing(&reference, &merged);

    clock.destroy_for_testing();
    reference.destroy_for_testing();
    merged.destroy_for_testing();
}

fun random_changes(rng: &mut RandomGenerator, grid: &PowerGrid): Changes {
    let mut module_ids = vector[];
    power_grid::modules(grid)
        .keys()
        .do!(|id| if (rng.generate_u8_in_range(0, 3) == 0) module_ids.push_back(id));
    let count = module_ids.length();
    Changes {
        module_ids,
        power_reqs: vector::tabulate!(count, |_| random_mw(rng)),
        firms: vector::tabulate!(count, |_| rng.generate_bool()),
    }
}

fun apply(grid: &mut PowerGrid, changes: &Changes) {
    if (changes.module_ids.is_empty()) return;
    grid.set_modules_power(&changes.module_ids, &changes.power_reqs, &changes.firms);
}

/// A grid with up to the given counts, random fuel in random pools, random
/// Generators over them, and modules some of which hold grants from a regrant
/// at the last settle and some of which hold stale ones.
fun random_grid(rng: &mut RandomGenerator, generators: u64, bays: u64, modules: u64): PowerGrid {
    let types = TYPES;
    let type_count = rng.generate_u64_in_range(1, types.length());
    let mut generator_map = vec_map::empty();
    rng.generate_u64_in_range(0, generators).do!(|i| {
        let mut selectable = vector[];
        types.do!(|t| if (rng.generate_bool()) selectable.push_back(t));
        let fuel_type = if (rng.generate_u8_in_range(0, 4) == 0) 99 else pick_type(rng, type_count);
        generator_map.insert(
            100 + i,
            power_grid::generator_state_for_testing(
                fuel_type,
                selectable,
                rng.generate_u64_in_range(1, 50 * SCALE),
                rng.generate_u64_in_range(50, 150) * SCALE,
                rng.generate_u64_in_range(SCALE / 4, 2 * SCALE),
                rng.generate_u8_in_range(0, 4) != 0,
            ),
        );
    });
    let mut bay_map = vec_map::empty();
    rng.generate_u64_in_range(0, bays).do!(|i| {
        let fuel = if (rng.generate_u8_in_range(0, 5) == 0) power_grid::empty_fuel()
        else {
            // Some pools hold little, so they run dry inside the window.
            let quantity = if (rng.generate_bool()) rng.generate_u64_in_range(1, 1_000_000)
            else rng.generate_u64_in_range(SCALE, 100_000 * SCALE);
            power_grid::new_fuel(
                pick_type(rng, type_count),
                quantity,
                rng.generate_u64_in_range(50, 120) * SCALE,
                rng.generate_u64_in_range(0, 20) * SCALE,
                rng.generate_u64_in_range(SCALE / 5, 3 * SCALE / 2),
                rng.generate_u64_in_range(0, 3) * SCALE,
                SCALE,
            )
        };
        bay_map.insert(
            20_000 + i,
            power_grid::bay_state_for_testing(
                std::u64::max_value!(),
                rng.generate_u8_in_range(0, 4) != 0,
                fuel,
            ),
        );
    });
    let mut module_map = vec_map::empty();
    rng.generate_u64_in_range(0, modules).do!(|i| {
        let kind = if (rng.generate_bool()) power_grid::firm() else power_grid::elastic();
        let spec = power_grid::module_power_spec(random_mw(rng), kind, 0, 0);
        module_map.insert(
            30_000 + 7 * i,
            power_grid::module_state_for_testing(
                spec,
                rng.generate_u8_in_range(0, 9) < 7,
                if (rng.generate_u8_in_range(0, 4) == 0) random_mw(rng) else 0,
            ),
        );
    });
    let mut grid = power_grid::new_for_testing(
        rng.generate_u8_in_range(0, 4) != 0,
        START_MS,
        module_map,
        generator_map,
        bay_map,
    );
    // Most grids hold the grants their last regrant gave.
    if (rng.generate_u8_in_range(0, 3) != 0) {
        grid.regrant_reference(object::id_from_address(@0xE));
    };
    grid
}

/// 0 to 20 MW, sometimes exactly 0.
fun random_mw(rng: &mut RandomGenerator): u64 {
    if (rng.generate_u8_in_range(0, 9) == 0) 0 else rng.generate_u64_in_range(1, 20 * SCALE)
}

/// One of the first `type_count` fuel types.
fun pick_type(rng: &mut RandomGenerator, type_count: u64): u64 {
    let types = TYPES;
    types[rng.generate_u64_in_range(0, type_count - 1)]
}
