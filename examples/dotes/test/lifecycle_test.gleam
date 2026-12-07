import dotes/store
import simplifile
import store_test_helper

pub fn lifecycle_joins_cleanup_and_owned_children_test() -> Nil {
  let directory = store_test_helper.directory()
  lifecycle(directory, fn() { panic as "lifecycle startup panic" })
  let assert Ok(Nil) = simplifile.delete(directory)
  Nil
}

pub fn lifecycle_workers_follow_owner_and_propagate_failure_test() -> Nil {
  workers(fn() { panic as "effect worker panic" })
}

pub fn web_blocked_store_keeps_component_responsive_test() -> Nil {
  use client, _ <- store_test_helper.with_store
  blocked_web(client)
}

pub fn lifecycle_cleanup_failure_keeps_quarantine_test() -> Nil {
  quarantine(store_test_helper.directory())
}

@external(erlang, "lifecycle_test_ffi", "lifecycle")
fn lifecycle(directory: String, crash: fn() -> Nil) -> Nil

@external(erlang, "lifecycle_test_ffi", "workers")
fn workers(crash: fn() -> Nil) -> Nil

@external(erlang, "lifecycle_test_ffi", "blocked_web")
fn blocked_web(client: store.Store) -> Nil

@external(erlang, "lifecycle_test_ffi", "quarantine")
fn quarantine(directory: String) -> Nil
