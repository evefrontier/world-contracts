/// A shared list of characters that Creations can follow for access.
///
/// Whoever holds the `ManifestCap` is the author and edits the list. The author or an
/// admin can delete it through a request. One manifest can serve many Creations; a tribe makes one per role.
/// See ADR 0007.
module core::manifest;

use core::{
    access_cap::AccessCap,
    admin_service,
    entity::Entity,
    request::{Self, Request},
    requirement::{Self, Requirement}
};
use std::{internal, string::String};
use sui::{bcs, event, table::{Self, Table}};

// === Errors ===

#[error(code = 0)]
const EWrongVersion: vector<u8> = b"Manifest version does not match the package version";
#[error(code = 1)]
const EWrongCap: vector<u8> = b"ManifestCap does not edit this manifest";
#[error(code = 2)]
const EAlreadyListed: vector<u8> = b"Character is already on the manifest";
#[error(code = 3)]
const ENotListed: vector<u8> = b"Character is not on the manifest";
#[error(code = 4)]
const ETooManyCharacters: vector<u8> = b"Manifest would exceed its maximum size";
#[error(code = 5)]
const EWrongManifest: vector<u8> = b"Requirement names a different manifest";
#[error(code = 6)]
const ECharactersLeft: vector<u8> = b"Delete must name every character on the manifest";

// === Constants ===

const VERSION: u64 = 1;
const MAX_CHARACTERS: u64 = 1000;

// === Structs ===

/// One shared list of character entity ids.
public struct Manifest has key {
    id: UID,
    version: u64,
    cap_id: ID,
    name: String,
    characters: Table<ID, bool>,
    /// Bumped on every removal, so Seal policies can rotate keys away from removed characters.
    roster_version: u64,
}

/// The author's key to one manifest.
public struct ManifestCap has key, store {
    id: UID,
    manifest_id: ID,
}

/// Requirement marker: the caller's character is on manifest `ID`.
public struct Member(ID) has drop;

/// Requirement marker: the caller holds the cap of manifest `ID`.
public struct Author(ID) has drop;

/// Issuer tag for delete requests.
public struct Delete() has drop;

// === Events ===

public struct ManifestCreated has copy, drop {
    manifest_id: ID,
    cap_id: ID,
    name: String,
}

public struct ManifestRenamed has copy, drop {
    manifest_id: ID,
    name: String,
}

public struct CharactersAdded has copy, drop {
    manifest_id: ID,
    characters: vector<ID>,
}

public struct CharactersRemoved has copy, drop {
    manifest_id: ID,
    characters: vector<ID>,
    roster_version: u64,
}

public struct ManifestDeleted has copy, drop {
    manifest_id: ID,
}

// === Public Functions ===

/// Share a new empty manifest and return its author cap.
public fun new(name: String, ctx: &mut TxContext): ManifestCap {
    let id = object::new(ctx);
    let manifest_id = id.to_inner();
    let cap = ManifestCap { id: object::new(ctx), manifest_id };
    let cap_id = object::id(&cap);
    event::emit(ManifestCreated { manifest_id, cap_id, name });
    transfer::share_object(Manifest {
        id,
        version: VERSION,
        cap_id,
        name,
        characters: table::new(ctx),
        roster_version: 0,
    });
    cap
}

/// Rename the manifest.
public fun rename(manifest: &mut Manifest, cap: &ManifestCap, name: String) {
    manifest.assert_author(cap);
    manifest.name = name;
    event::emit(ManifestRenamed { manifest_id: manifest.id.to_inner(), name });
}

/// Add characters by entity id.
public fun add_characters(manifest: &mut Manifest, cap: &ManifestCap, characters: vector<ID>) {
    manifest.assert_author(cap);
    assert!(
        manifest.characters.length() + characters.length() <= MAX_CHARACTERS,
        ETooManyCharacters,
    );
    characters.do_ref!(|character| {
        assert!(!manifest.characters.contains(*character), EAlreadyListed);
        manifest.characters.add(*character, true);
    });
    event::emit(CharactersAdded { manifest_id: manifest.id.to_inner(), characters });
}

/// Remove characters by entity id and bump the roster version once.
public fun remove_characters(manifest: &mut Manifest, cap: &ManifestCap, characters: vector<ID>) {
    manifest.assert_author(cap);
    characters.do_ref!(|character| {
        assert!(manifest.characters.contains(*character), ENotListed);
        manifest.characters.remove(*character);
    });
    manifest.roster_version = manifest.roster_version + 1;
    event::emit(CharactersRemoved {
        manifest_id: manifest.id.to_inner(),
        characters,
        roster_version: manifest.roster_version,
    });
}

/// Start deleting the manifest as its author: meet with `verify_author`, then `delete`.
public fun request_author_delete(manifest: &Manifest): Request {
    assert!(manifest.version == VERSION, EWrongVersion);
    let manifest_id = manifest.id.to_inner();
    request::new_for(internal::permit<Delete>(), vector[author_requirement(manifest_id)])
}

/// Delete the manifest with a completed delete request, clearing `characters` (every one listed)
/// so their storage is rebated. `Member` checks against it can no longer pass; open access,
/// Abandoned Creations and other rules are unaffected.
public fun delete(manifest: Manifest, request: Request, characters: vector<ID>) {
    assert!(manifest.version == VERSION, EWrongVersion);
    let manifest_id = manifest.id.to_inner();
    request.authorized_id().do!(|id| assert!(id == manifest_id, EWrongManifest));
    request.complete_for(internal::permit<Delete>());
    let Manifest { id, characters: mut list, .. } = manifest;
    characters.do!(|character| {
        assert!(list.contains(character), ENotListed);
        list.remove(character);
    });
    assert!(list.is_empty(), ECharactersLeft);
    list.destroy_empty();
    event::emit(ManifestDeleted { manifest_id });
    id.delete();
}

/// Burn a manifest cap, e.g. after its manifest is deleted. Burning a live manifest's cap
/// freezes its list: only an admin can delete it after that.
public fun destroy_cap(cap: ManifestCap) {
    let ManifestCap { id, .. } = cap;
    id.delete();
}

/// Requirement: the caller holds the cap of `manifest_id`.
public fun author_requirement(manifest_id: ID): Requirement {
    requirement::from_config(option::none(), Author(manifest_id))
}

/// Satisfy the next `Author` requirement with the cap it names; records the manifest id.
public fun verify_author(request: &mut Request, cap: &ManifestCap) {
    let (requirement, frame) = request.take_next(internal::permit<Author>());
    let manifest_id = bcs::new(requirement.data()).peel_address().to_id();
    assert!(cap.manifest_id == manifest_id, EWrongCap);
    request.set_authorized_id(manifest_id);
    frame.destroy_empty_frame();
}

/// Requirement: the caller's character is on `manifest_id`.
public fun member_requirement(manifest_id: ID): Requirement {
    requirement::from_config(option::none(), Member(manifest_id))
}

/// Satisfy the next `Member` requirement with a listed character's current cap.
public fun verify_character(
    manifest: &Manifest,
    request: &mut Request,
    character: &Entity,
    character_cap: &AccessCap,
) {
    assert!(manifest.version == VERSION, EWrongVersion);
    character.assert_current_cap(character_cap);
    let (requirement, frame) = request.take_next(internal::permit<Member>());
    let manifest_id = member_manifest_id(&requirement);
    assert!(manifest_id == manifest.id.to_inner(), EWrongManifest);
    let character_id = character.id();
    assert!(manifest.characters.contains(character_id), ENotListed);
    request.set_authorized_id(character_id);
    frame.destroy_empty_frame();
}

// === View Functions ===

public fun version(manifest: &Manifest): u64 {
    manifest.version
}

public fun cap_id(manifest: &Manifest): ID {
    manifest.cap_id
}

public fun name(manifest: &Manifest): String {
    manifest.name
}

public fun characters(manifest: &Manifest): &Table<ID, bool> {
    &manifest.characters
}

/// True when `character` is on the manifest.
public fun contains(manifest: &Manifest, character: ID): bool {
    manifest.characters.contains(character)
}

public fun size(manifest: &Manifest): u64 {
    manifest.characters.length()
}

public fun roster_version(manifest: &Manifest): u64 {
    manifest.roster_version
}

public fun manifest_id(cap: &ManifestCap): ID {
    cap.manifest_id
}

public fun max_characters(): u64 {
    MAX_CHARACTERS
}

// === Admin Functions ===

/// Start deleting the manifest as an admin: meet with `admin_service::verify_admin`, then `delete`.
public fun request_admin_delete(): Request {
    request::new_for(internal::permit<Delete>(), vector[admin_service::admin_requirement()])
}

// === Package Functions ===

/// True when `cap` edits `manifest`.
public(package) fun is_author(manifest: &Manifest, cap: &ManifestCap): bool {
    cap.manifest_id == manifest.id.to_inner()
}

/// Manifest id named by a `Member` requirement.
public(package) fun member_manifest_id(requirement: &Requirement): ID {
    bcs::new(requirement.data()).peel_address().to_id()
}

// === Private Functions ===

fun assert_author(manifest: &Manifest, cap: &ManifestCap) {
    assert!(manifest.version == VERSION, EWrongVersion);
    assert!(manifest.is_author(cap), EWrongCap);
}
