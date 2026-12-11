/// Docking through a Creation's "dock" action: the docked-to Creation's policy
/// decides who may dock, and the game sponsors it. See ADR 0007.
module core::docking;

use core::{
    access,
    admin_service,
    entity::Entity,
    request::Request,
    requirement::{Self, Requirement}
};
use std::internal;

// === Errors ===

#[error(code = 0)]
const EWrongEntity: vector<u8> = b"Request targets a different entity";

// === Structs ===

/// Permission to dock at a Creation (ADR 0007).
public struct Dock() has drop;

/// Marker held by the "dock" action; `dock` meets it.
public struct DockAction() has drop;

// === Public Functions ===

/// Requirement for the "dock" action.
public fun dock_requirement(): Requirement {
    requirement::from_config(option::none(), DockAction())
}

/// Dock `chaser` at `target`; the frame then requires `Dock` and the sponsor.
public fun dock(target: &mut Entity, chaser: &mut Entity, req: &mut Request) {
    assert!(req.entity_id() == option::some(target.id()), EWrongEntity);
    let (_requirement, mut frame) = req.take_next(internal::permit<DockAction>());
    target.record_dock(chaser);
    frame.require(access::requirement<Dock>());
    frame.require(admin_service::sponsor_requirement());
    req.enqueue(frame);
}
