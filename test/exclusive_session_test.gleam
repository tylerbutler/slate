import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string
import slate
import slate/exclusive
import slate/internal/exclusive_session
import slate/set
import test_helper

type CallbackValue {
  CallbackValue(items: List(Int), nested: Result(String, String))
}

pub fn exclusive_session_payload_stays_in_caller_test() -> Nil {
  let path = "test_exclusive_session_payload.dets"
  let value =
    CallbackValue(list.repeat(42, 20_000), Error("callback-owned-value"))
  let #(result, messages) =
    with_trace(fn() {
      set.with_exclusive_table(
        path:,
        repair: slate.NoRepair,
        access: slate.ReadWrite,
        wait: exclusive.Immediate,
        key_decoder: decode.string,
        value_decoder: decode.int,
        callback: fn(_) { Ok(value) },
      )
    })
  test_helper.cleanup(path)
  cleanup_sidecar(path)
  assert result == Ok(value)
  // The result is a large list rather than just a ref-counted binary. Reject
  // either copying pass without depending on private protocol constructor tags.
  assert messages == True
}

pub fn exclusive_session_nested_result_test() -> Nil {
  let path = "test_exclusive_session_nested.dets"
  assert set.with_exclusive_table(
      path:,
      repair: slate.NoRepair,
      access: slate.ReadWrite,
      wait: exclusive.Immediate,
      key_decoder: decode.string,
      value_decoder: decode.int,
      callback: fn(_) { Ok(Error(CallbackValue([1, 2], Ok("nested")))) },
    )
    == Ok(Error(CallbackValue([1, 2], Ok("nested"))))
  test_helper.cleanup(path)
  cleanup_sidecar(path)
}

pub fn exclusive_session_original_exception_test() -> Nil {
  let path = "test_exclusive_session_exception.dets"
  let #(Nil, messages) =
    with_trace(fn() {
      assert check_original_exception(fn() {
          set.with_exclusive_table(
            path:,
            repair: slate.NoRepair,
            access: slate.ReadWrite,
            wait: exclusive.Immediate,
            key_decoder: decode.string,
            value_decoder: decode.int,
            callback: fn(_) { raise_original() },
          )
        })
        == True
    })
  assert messages == True
  assert test_helper.is_table_open(path) == False
  test_helper.cleanup(path)
  cleanup_sidecar(path)
}

pub fn exclusive_session_trace_return_cleanup_test() -> Nil {
  let value = Error(CallbackValue([42], Ok("nested")))
  let #(#(tracer, returned), safe) =
    with_trace(fn() { #(current_tracer(), value) })
  assert returned == value
  assert safe == True
  assert trace_is_clean(tracer) == True
}

pub fn exclusive_session_trace_exception_cleanup_test() -> Nil {
  let tracers = process.new_subject()
  assert check_original_exception(fn() {
      with_trace(fn() {
        process.send(tracers, current_tracer())
        raise_original()
      })
    })
    == True
  let assert Ok(tracer) = process.receive(tracers, 0)
  assert trace_is_clean(tracer) == True
  // Sequential tests reuse this process; another scope must work immediately.
  assert with_trace(fn() { 42 }) == #(42, True)
}

pub fn exclusive_session_trace_assertion_cleanup_test() -> Nil {
  let tracers = process.new_subject()
  let unrelated = process.new_subject()
  process.send(unrelated, "keep")
  assert check_assertion_exception(fn() {
      with_trace(fn() {
        process.send(tracers, current_tracer())
        assert process.self() == current_tracer()
      })
    })
    == True
  let assert Ok(tracer) = process.receive(tracers, 0)
  assert trace_is_clean(tracer) == True
  assert process.receive(unrelated, 0) == Ok("keep")
  assert with_trace(fn() { 42 }) == #(42, True)
}

pub fn exclusive_session_with_close_precedence_test() -> Nil {
  let value = Error(CallbackValue([42], Error("inner error")))
  assert exclusive_session.with_close(Nil, fn(_) { Ok(value) }, fn(_) {
      Ok(Nil)
    })
    == Ok(value)
  assert exclusive_session.with_close(Nil, fn(_) { Ok(value) }, fn(_) {
      Error(slate.TableDoesNotExist)
    })
    == Error(slate.TableDoesNotExist)
  assert exclusive_session.with_close(
      Nil,
      fn(_) { Error(slate.NotFound) },
      fn(_) { Ok(Nil) },
    )
    == Error(slate.NotFound)
  assert exclusive_session.with_close(
      Nil,
      fn(_) { Error(slate.NotFound) },
      fn(_) { Error(slate.TableDoesNotExist) },
    )
    == Error(slate.NotFound)
}

pub fn exclusive_session_with_close_original_exception_test() -> Nil {
  let attempts = process.new_subject()
  assert check_original_exception(fn() {
      exclusive_session.with_close(Nil, fn(_) { raise_original() }, fn(_) {
        process.send(attempts, Nil)
        raise_cleanup()
      })
    })
    == True
  assert process.receive(attempts, 0) == Ok(Nil)
  assert process.receive(attempts, 0) == Error(Nil)
}

pub fn exclusive_session_with_close_retries_raised_close_test() -> Nil {
  let attempts = process.new_subject()
  assert check_original_exception(fn() {
      exclusive_session.with_close(Nil, fn(_) { Ok(42) }, fn(_) {
        process.send(attempts, Nil)
        raise_original()
      })
    })
    == True
  assert process.receive(attempts, 0) == Ok(Nil)
  assert process.receive(attempts, 0) == Ok(Nil)
  assert process.receive(attempts, 0) == Error(Nil)
}

pub fn exclusive_session_wait_keeps_invocation_target_test() -> Nil {
  let callbacks = process.new_subject()
  let #(result, _, _) =
    with_waiting_target(False, fn(path, milliseconds) {
      set.with_exclusive_table(
        path:,
        repair: slate.NoRepair,
        access: slate.ReadWrite,
        wait: exclusive.WaitUpTo(milliseconds),
        key_decoder: decode.string,
        value_decoder: decode.int,
        callback: fn(_) {
          process.send(callbacks, Nil)
          Ok(Nil)
        },
      )
    })
  assert result == Error(exclusive.AcquisitionFailed(exclusive.TimedOut))
  assert process.receive(callbacks, 0) == Error(Nil)
}

pub fn exclusive_session_retry_acquires_original_target_test() -> Nil {
  let #(result, original, _) =
    with_waiting_target(True, fn(path, milliseconds) {
      set.with_exclusive_table(
        path:,
        repair: slate.NoRepair,
        access: slate.ReadWrite,
        wait: exclusive.WaitUpTo(milliseconds),
        key_decoder: decode.string,
        value_decoder: decode.int,
        callback: fn(table) {
          use info <- result.try(set.info(table))
          Ok(info.file_path)
        },
      )
    })
  assert result == Ok(original)
}

pub fn exclusive_session_capture_preserves_absolute_target_test() -> Nil {
  with_capture_symlink(fn(_, target) {
    assert capture_path(target) == Ok(target)
  })
}

pub fn exclusive_session_capture_preserves_symlink_parent_test() -> Nil {
  with_capture_symlink(fn(path, _) {
    let assert Ok(Nil) = ensure_native_loaded()
    let assert Ok(target) = native_resolve(path)
    let assert Ok(captured) = capture_path(path)
    assert string.ends_with(captured, "/link/../cache.dets")
    assert native_resolve(captured) == Ok(target)
    let assert Ok(Nil) =
      set.with_exclusive_table(
        path:,
        repair: slate.NoRepair,
        access: slate.ReadWrite,
        wait: exclusive.Immediate,
        key_decoder: decode.string,
        value_decoder: decode.int,
        callback: fn(table) { set.insert(table, "key", 42) },
      )
    let assert Ok(42) =
      set.with_exclusive_table(
        path: target,
        repair: slate.NoRepair,
        access: slate.ReadOnly,
        wait: exclusive.Immediate,
        key_decoder: decode.string,
        value_decoder: decode.int,
        callback: fn(table) { set.lookup(table, "key") },
      )
    Nil
  })
}

pub fn exclusive_session_capture_windows_volume_test() -> Nil {
  assert check_windows_path_anchoring() == True
}

pub fn exclusive_session_fixture_preserves_cleanup_exception_test() -> Nil {
  assert check_scope_cleanup_exception() == True
}

@external(erlang, "exclusive_session_test_ffi", "check_windows_path_anchoring")
fn check_windows_path_anchoring() -> Bool

@external(erlang, "exclusive_session_test_ffi", "check_scope_cleanup_exception")
fn check_scope_cleanup_exception() -> Bool

@external(erlang, "slate_exclusive_table_ffi", "capture_path")
fn capture_path(path: String) -> Result(String, exclusive.LockError)

@external(erlang, "slate_lock_nif", "ensure_loaded")
fn ensure_native_loaded() -> Result(Nil, exclusive.LockError)

@external(erlang, "slate_lock_nif", "resolve")
fn native_resolve(path: String) -> Result(String, exclusive.LockError)

@external(erlang, "exclusive_session_test_ffi", "with_waiting_target")
fn with_waiting_target(
  release_a: Bool,
  callback: fn(String, Int) -> a,
) -> #(a, String, String)

@external(erlang, "exclusive_session_test_ffi", "with_capture_symlink")
fn with_capture_symlink(callback: fn(String, String) -> a) -> a

@external(erlang, "exclusive_session_test_ffi", "with_trace")
fn with_trace(callback: fn() -> a) -> #(a, Bool)

@external(erlang, "exclusive_session_test_ffi", "current_tracer")
fn current_tracer() -> process.Pid

@external(erlang, "exclusive_session_test_ffi", "trace_is_clean")
fn trace_is_clean(tracer: process.Pid) -> Bool

@external(erlang, "exclusive_session_test_ffi", "check_assertion_exception")
fn check_assertion_exception(callback: fn() -> a) -> Bool

@external(erlang, "exclusive_session_test_ffi", "raise_original")
fn raise_original() -> Result(Nil, slate.DetsError)

@external(erlang, "exclusive_session_test_ffi", "raise_cleanup")
fn raise_cleanup() -> Result(Nil, slate.DetsError)

@external(erlang, "exclusive_session_test_ffi", "check_original_exception")
fn check_original_exception(callback: fn() -> a) -> Bool

@external(erlang, "exclusive_test_ffi", "cleanup_sidecar")
fn cleanup_sidecar(path: String) -> Nil
