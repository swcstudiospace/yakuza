// SPDX-License-Identifier: Apache-2.0

//! An anchor canister: a ledger's anchors on the Internet Computer.
//!
//! One identity, named when the canister is installed, adds anchor lines. Anyone reads them all.
//! Both are update calls, so the subnet signs what it answers and a reader checks that signature
//! against the network's root key: no single node can make an anchor up or leave one out.
//!
//! The canister has no way to change or remove a line. Whoever controls the canister could still
//! reinstall it and start again, so it has to be left with **no controller**, and a reader has to
//! check that, and that it runs this code. It refuses to be upgraded.

mod log;

use std::cell::{Cell, RefCell};

use candid::Principal;
use ic_cdk::api::{accept_message, msg_caller, msg_method_name, trap};
use ic_cdk::{init, inspect_message, post_upgrade, update};

use crate::log::Log;

thread_local! {
    static WRITER: Cell<Principal> = const { Cell::new(Principal::anonymous()) };
    static LOG: RefCell<Log> = RefCell::default();
}

#[init]
fn init(writer: Principal) {
    if writer == Principal::anonymous() {
        trap("the writer cannot be anonymous: anyone could write anchors");
    }
    WRITER.set(writer);
}

/// An upgrade would lose the list. Trapping here undoes the whole upgrade.
#[post_upgrade]
fn post_upgrade() {
    trap("an anchor canister is not upgraded");
}

/// Turns away what would be refused anyway before the canister pays for it.
#[inspect_message]
fn inspect() {
    let welcome = match msg_method_name().as_str() {
        "anchor" => msg_caller() == WRITER.get(),
        "anchors" => true,
        _ => false,
    };
    if welcome {
        accept_message();
    }
}

/// Adds an anchor line and answers its place in the list.
#[update]
fn anchor(line: String) -> u64 {
    if msg_caller() != WRITER.get() {
        trap("only the anchoring identity writes anchors");
    }
    LOG.with_borrow_mut(|log| log.add(line))
        .unwrap_or_else(|refusal| trap(refusal.reason()))
}

/// The anchor lines from place `start` on, a page at a time. An update call, not a query: a query
/// would be one node's word.
#[update]
fn anchors(start: u64) -> Vec<String> {
    LOG.with_borrow(|log| log.page(start))
}
