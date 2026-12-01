/// Who besides the owner may act on an entity: its main manifest, per-permission
/// rules, the open switch and its ownership status.
///
/// Every entity gets one from `entity::new`; `core::access` reads and edits it.
/// See ADR 0007.
module core::policy;

use core::requirement::Requirement;
use std::{ascii, string::String, type_name};
use sui::vec_map::{Self, VecMap};

// === Errors ===

#[error(code = 0)]
const EWrongVersion: vector<u8> = b"Policy version does not match the package version";
#[error(code = 1)]
const ETooManyRules: vector<u8> = b"Policy would exceed its maximum number of rules";

// === Constants ===

const VERSION: u64 = 1;
const MAX_RULES: u64 = 100;

// === Structs ===

public struct Policy has store {
    version: u64,
    /// Anyone meets a permission that has no rule.
    open: bool,
    status: Status,
    /// The main manifest; none = owner only.
    manifest: Option<ID>,
    /// Requirements per permission, or per permission and action.
    rules: VecMap<RuleKey, vector<Requirement>>,
}

public enum Status has copy, drop, store {
    Owned,
    Released,
    Abandoned,
}

public struct RuleKey has copy, drop, store {
    /// Permission type name, recorded `with_original_ids`.
    permission: ascii::String,
    /// None = every action.
    action: Option<String>,
}

// === Public Functions ===

public fun rule_key(permission: ascii::String, action: Option<String>): RuleKey {
    RuleKey { permission, action }
}

public fun owned(): Status { Status::Owned }

public fun released(): Status { Status::Released }

public fun abandoned(): Status { Status::Abandoned }

// === View Functions ===

public fun version(policy: &Policy): u64 {
    policy.version
}

public fun open(policy: &Policy): bool {
    policy.open
}

public fun status(policy: &Policy): Status {
    policy.status
}

public fun manifest(policy: &Policy): Option<ID> {
    policy.manifest
}

public fun rules(policy: &Policy): &VecMap<RuleKey, vector<Requirement>> {
    &policy.rules
}

public fun is_owned(policy: &Policy): bool {
    policy.status == Status::Owned
}

public fun is_released(policy: &Policy): bool {
    policy.status == Status::Released
}

public fun is_abandoned(policy: &Policy): bool {
    policy.status == Status::Abandoned
}

public fun permission(key: &RuleKey): ascii::String {
    key.permission
}

public fun action(key: &RuleKey): Option<String> {
    key.action
}

public fun max_rules(): u64 {
    MAX_RULES
}

// === Package Functions ===

/// A closed, Owned policy with no manifest or rules.
public(package) fun new(): Policy {
    Policy {
        version: VERSION,
        open: false,
        status: Status::Owned,
        manifest: option::none(),
        rules: vec_map::empty(),
    }
}

/// Drop a policy when its entity is deleted.
public(package) fun destroy(policy: Policy) {
    let Policy { version: _, open: _, status: _, manifest: _, rules: _ } = policy;
}

/// True for requirement types defined in `core::access` or `core::manifest`,
/// which no rule or owner-enabled action may hold.
public(package) fun is_reserved_requirement(requirement: &Requirement): bool {
    let requirement_type = requirement.type_name();
    let core_type = type_name::with_original_ids<Policy>();
    let module_name = requirement_type.module_string();
    requirement_type.address_string() == core_type.address_string()
        && (module_name == ascii::string(b"access") || module_name == ascii::string(b"manifest"))
}

public(package) fun assert_version(policy: &Policy) {
    assert!(policy.version == VERSION, EWrongVersion);
}

public(package) fun set_open(policy: &mut Policy, open: bool) {
    policy.open = open;
}

public(package) fun set_status(policy: &mut Policy, status: Status) {
    policy.status = status;
}

public(package) fun set_manifest(policy: &mut Policy, manifest: Option<ID>) {
    policy.manifest = manifest;
}

/// Set or replace the rule under `key`; at most `MAX_RULES` keys.
public(package) fun set_rule(policy: &mut Policy, key: RuleKey, rule: vector<Requirement>) {
    if (policy.rules.contains(&key)) {
        let (_, _old) = policy.rules.remove(&key);
    } else {
        assert!(policy.rules.length() < MAX_RULES, ETooManyRules);
    };
    policy.rules.insert(key, rule);
}

/// Remove the rule under `key`; true if one was there.
public(package) fun remove_rule(policy: &mut Policy, key: RuleKey): bool {
    if (!policy.rules.contains(&key)) return false;
    let (_, _old) = policy.rules.remove(&key);
    true
}

/// Copy every field of `from`, for `access::migrate`.
public(package) fun copy_from(policy: &mut Policy, from: &Policy) {
    policy.open = from.open;
    policy.status = from.status;
    policy.manifest = from.manifest;
    policy.rules = vec_map::empty();
    from.rules.keys().do!(|key| {
        let rule = from.rules.get(&key).map_ref!(|r| r.clone());
        policy.rules.insert(key, rule);
    });
}
