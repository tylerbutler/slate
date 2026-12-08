import dotes/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import simplifile
import slate/bag
import slate/duplicate_bag
import slate/set

pub type Fault {
  CleanupFailures
  NestedStartupFailure
  RetryTags
  RetryHistory
  SerialUpdates
  UpdateThenDelete
  OwnerDiesDuringRequest
  OwnerDiesDuringClose
  OwnerDiesDuringStartup
  NativeUnavailable
  ParentDiesDuringCleanup
  WebBusy
  TuiStartupExit
  WebRuntimeExit
  TuiRuntimeExit
  CliCommands
}

pub fn directory() -> String {
  "build/store-test-" <> int.to_string(unique_integer())
}

pub fn with_store(run: fn(store.Store, String) -> Nil) -> Nil {
  let path = directory()
  let assert Ok(client) = store.open_in(path)
  run(client, path)
  let assert Ok(Nil) = store.close(client)
  let assert Ok(Nil) = simplifile.delete(path)
  Nil
}

pub fn with_malformed_note(run: fn(store.Store, String) -> Nil) -> Nil {
  let path = directory()
  let assert Ok(client) = store.open_in(path)
  let assert Ok(1) =
    store.create_note(client, "readable title", "readable body")
  let assert Ok(2) = store.create_note(client, "damaged", "old body")
  let assert Ok(Nil) = store.update_note(client, 2, "new body")
  let assert Ok(True) = store.toggle_tag(client, 2, "tag")
  let assert Ok(Nil) = store.close(client)
  let assert Ok(notes) =
    set.open(path <> "/notes.dets", decode.int, decode.string)
  let assert Ok(Nil) = set.insert(notes, 2, "private malformed note")
  let assert Ok(Nil) = set.close(notes)
  let assert Ok(tags) = bag.open(path <> "/tags.dets", decode.int, decode.int)
  let assert Ok(Nil) = bag.insert(tags, 2, 42)
  let assert Ok(Nil) = bag.close(tags)
  let assert Ok(history) =
    duplicate_bag.open(path <> "/history.dets", decode.int, decode.string)
  let assert Ok(Nil) = duplicate_bag.insert(history, 2, "malformed revision")
  let assert Ok(Nil) = duplicate_bag.close(history)
  let assert Ok(client) = store.open_in(path)
  run(client, path)
  let assert Ok(Nil) = store.close(client)
  assert_no_protocol_leaks()
  let assert Ok(Nil) = simplifile.delete(path)
  Nil
}

// Only acquisition is retried, never a write with unknown outcome.
pub fn reacquire(path: String, remaining: Int) -> store.Store {
  case store.open_in(path) {
    Ok(client) -> client
    Error(error) -> {
      assert remaining > 0 as store.error_message(error)
      process.sleep(1)
      reacquire(path, remaining - 1)
    }
  }
}

pub fn await_stopped(client: store.Store, remaining: Int) -> Nil {
  case store.get_note(client, 1) {
    Error(store.OwnerStopped(_)) -> Nil
    Ok(_) -> {
      assert remaining > 0 as "Store outlived its parent"
      process.sleep(1)
      await_stopped(client, remaining - 1)
    }
    Error(error) -> panic as store.error_message(error)
  }
}

// Test-only FFI: launching private VMs and rewriting BEAM external calls are
// deliberately not production APIs and have no typed dependency equivalent.
@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "store_test_ffi", "contention")
pub fn contention(directory: String) -> Nil

@external(erlang, "store_test_ffi", "run_case")
pub fn run_case(fault: Fault, directory: String) -> Nil

@external(erlang, "store_test_ffi", "install")
pub fn install(fault: Fault) -> Nil

@external(erlang, "store_test_ffi", "checkpoint")
pub fn checkpoint() -> process.Pid

@external(erlang, "store_test_ffi", "resume")
pub fn resume(pid: process.Pid) -> Nil

@external(erlang, "store_test_ffi", "last_writer")
pub fn last_writer() -> process.Pid

@external(erlang, "store_test_ffi", "opening_owner")
pub fn opening_owner(guardian: process.Pid) -> process.Pid

@external(erlang, "store_test_ffi", "await_queued")
pub fn await_queued(owner: process.Pid) -> Nil

@external(erlang, "store_test_ffi", "close_attempts")
pub fn close_attempts() -> List(String)

@external(erlang, "store_test_ffi", "assert_no_protocol_leaks")
pub fn assert_no_protocol_leaks() -> Nil

@external(erlang, "store_test_ffi", "assert_caller_sort")
pub fn assert_caller_sort(run: fn() -> value) -> value

@external(erlang, "store_test_ffi", "capture_output")
pub fn capture_output(run: fn() -> Nil) -> String

// Records the real named stderr device; only allowed in run_case's private VM.
@external(erlang, "store_test_ffi", "capture_error")
pub fn capture_error(run: fn() -> Nil) -> String

@external(erlang, "entrypoint_test_ffi", "exercise")
pub fn exercise_entrypoint(fault: Fault, directory: String) -> Nil

@external(erlang, "entrypoint_test_ffi", "command")
pub fn cli_command(arguments: List(String)) -> String

@external(erlang, "entrypoint_test_ffi", "cli_outcomes")
pub fn cli_outcomes(directory: String) -> Nil

// Reuses the private-VM OS-stream harness for #156 output regressions.
@external(erlang, "entrypoint_test_ffi", "cli_actual_output")
pub fn cli_actual_output(directory: String) -> Nil
