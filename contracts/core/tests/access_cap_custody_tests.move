#[test_only]
module core::access_cap_custody_tests;

use core::{
    access_cap::{Self, AccessCap},
    admin_service,
    entity::{Self, Entity},
    test_helpers::{setup, take_acl, create_entity}
};
use sui::test_scenario as ts;

const ADMIN: address = @0xA;
const OWNER: address = @0xB;

/// A builder object that holds an owner cap.
public struct Vault has key {
    id: UID,
}

/// Mint `entity_id`'s cap to `owner` in an ADMIN tx.
fun mint_cap(scenario: &mut ts::Scenario, entity_id: ID, owner: address, transferable: bool) {
    ts::next_tx(scenario, ADMIN);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let mut req = e.mint_access(owner, transferable, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    ts::return_shared(e);
    ts::return_shared(acl);
}

/// Share a vault and park `entity_id`'s cap on it; returns the vault id.
fun vault_with_cap(scenario: &mut ts::Scenario, entity_id: ID, transferable: bool): ID {
    ts::next_tx(scenario, OWNER);
    let vault = Vault { id: object::new(scenario.ctx()) };
    let vault_id = object::id(&vault);
    transfer::share_object(vault);
    mint_cap(scenario, entity_id, vault_id.to_address(), transferable);
    vault_id
}

fun held_cap_id(parent: ID): ID {
    ts::most_recent_id_for_address<AccessCap>(parent.to_address()).destroy_some()
}

#[test]
fun vault_lends_and_takes_back_cap() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation = create_entity(&mut scenario, 1);
    let vault_id = vault_with_cap(&mut scenario, creation, true);

    ts::next_tx(&mut scenario, OWNER);
    {
        let cap_id = held_cap_id(vault_id);
        let mut vault = ts::take_shared_by_id<Vault>(&scenario, vault_id);
        let ticket = ts::receiving_ticket_by_id<AccessCap>(cap_id);
        let (cap, receipt) = access_cap::receive(&mut vault.id, ticket);
        assert!(cap.entity() == creation);
        access_cap::return_to(&mut vault.id, cap, receipt);
        ts::return_shared(vault);
    };

    ts::next_tx(&mut scenario, OWNER);
    assert!(ts::has_most_recent_for_address<AccessCap>(vault_id.to_address()));
    scenario.end();
}

#[test]
fun vault_transfers_cap_to_new_owner() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation = create_entity(&mut scenario, 1);
    let vault_id = vault_with_cap(&mut scenario, creation, true);

    ts::next_tx(&mut scenario, OWNER);
    {
        let cap_id = held_cap_id(vault_id);
        let mut vault = ts::take_shared_by_id<Vault>(&scenario, vault_id);
        let ticket = ts::receiving_ticket_by_id<AccessCap>(cap_id);
        let (cap, receipt) = access_cap::receive(&mut vault.id, ticket);
        access_cap::transfer_from(&mut vault.id, cap, receipt, OWNER);
        ts::return_shared(vault);
    };

    ts::next_tx(&mut scenario, OWNER);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    assert!(cap.entity() == creation);
    ts::return_to_sender(&scenario, cap);
    scenario.end();
}

#[test, expected_failure(abort_code = access_cap::EReturnOnly)]
fun received_cap_cannot_transfer_with_receipt() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation = create_entity(&mut scenario, 1);
    let vault_id = vault_with_cap(&mut scenario, creation, true);

    ts::next_tx(&mut scenario, OWNER);
    let cap_id = held_cap_id(vault_id);
    let mut vault = ts::take_shared_by_id<Vault>(&scenario, vault_id);
    let ticket = ts::receiving_ticket_by_id<AccessCap>(cap_id);
    let (cap, receipt) = access_cap::receive(&mut vault.id, ticket);
    access_cap::transfer_with_receipt(cap, receipt, OWNER);
    abort
}

#[test, expected_failure(abort_code = access_cap::ENotTransferable)]
fun soulbound_cap_cannot_leave_vault() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation = create_entity(&mut scenario, 1);
    let vault_id = vault_with_cap(&mut scenario, creation, false);

    ts::next_tx(&mut scenario, OWNER);
    let cap_id = held_cap_id(vault_id);
    let mut vault = ts::take_shared_by_id<Vault>(&scenario, vault_id);
    let ticket = ts::receiving_ticket_by_id<AccessCap>(cap_id);
    let (cap, receipt) = access_cap::receive(&mut vault.id, ticket);
    access_cap::transfer_from(&mut vault.id, cap, receipt, OWNER);
    abort
}

#[test, expected_failure(abort_code = access_cap::EReceiptMismatch)]
fun receipt_from_other_parent_aborts() {
    let mut scenario = ts::begin(ADMIN);
    setup(&mut scenario);
    let creation = create_entity(&mut scenario, 1);
    let vault_id = vault_with_cap(&mut scenario, creation, true);

    ts::next_tx(&mut scenario, OWNER);
    let cap_id = held_cap_id(vault_id);
    let mut vault = ts::take_shared_by_id<Vault>(&scenario, vault_id);
    let mut other = Vault { id: object::new(scenario.ctx()) };
    let ticket = ts::receiving_ticket_by_id<AccessCap>(cap_id);
    let (cap, receipt) = access_cap::receive(&mut vault.id, ticket);
    access_cap::return_to(&mut other.id, cap, receipt);
    abort
}
