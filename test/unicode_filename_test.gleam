import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}
import gleam/string
import slate
import slate/set

type ForeignFilename {
  InvalidBinary
  IncompleteBinary
  InvalidCodepoint
}

pub fn invalid_translation_keeps_filename_and_reason_test() -> Nil {
  list.append(translation_cases(), encoded_error_cases())
  |> list.each(fn(test_case) {
    let #(error, raw_filename, reason) = test_case
    let assert slate.UnexpectedError(detail) = error
    assert string.contains(detail, raw_filename)
    assert string.contains(detail, reason)
    assert bit_array.is_utf8(bit_array.from_string(detail))
  })
}

pub fn invalid_rename_keeps_both_filenames_and_nested_reason_test() -> Nil {
  rename_cases()
  |> list.each(fn(test_case) {
    let #(error, expected) = test_case
    let assert slate.AccessDenied(slate.FileErrorContext(None, reason)) = error
    assert reason == expected
    assert string.contains(reason, "destination.dets")
    assert string.contains(reason, "{error,eacces}")
    assert bit_array.is_utf8(bit_array.from_string(reason))
  })
}

pub fn invalid_exclusive_input_returns_typed_error_test() -> Nil {
  exclusive_input_errors()
  |> list.each(fn(test_case) {
    let #(error, raw_filename) = test_case
    let assert slate.UnexpectedError(detail) = error
    assert string.starts_with(detail, "{filename_encoding,")
    assert string.contains(detail, raw_filename)
    assert bit_array.is_utf8(bit_array.from_string(detail))
  })
}

pub fn valid_unicode_and_raw_byte_identity_test() -> Nil {
  assert identity_checks()
}

pub fn registry_loss_still_cleans_foreign_fixture_test() -> Nil {
  registry_failure()
}

pub fn invalid_foreign_binary_does_not_stop_open_or_fence_test() -> Nil {
  check_foreign(InvalidBinary)
}

pub fn incomplete_foreign_binary_does_not_stop_open_or_fence_test() -> Nil {
  check_foreign(IncompleteBinary)
}

pub fn invalid_foreign_codepoint_does_not_stop_open_or_fence_test() -> Nil {
  check_foreign(InvalidCodepoint)
}

fn check_foreign(kind: ForeignFilename) -> Nil {
  use path, fence <- with_foreign_filename(kind)
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "key", 42)
  let assert Ok(Nil) = set.close(table)
  await_released(path)
  fence()
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  assert set.lookup(table, "key") == Ok(42)
  let assert Ok(Nil) = set.close(table)
  await_released(path)
}

@external(erlang, "unicode_filename_test_ffi", "translation_cases")
fn translation_cases() -> List(#(slate.DetsError, String, String))

@external(erlang, "unicode_filename_test_ffi", "rename_cases")
fn rename_cases() -> List(#(slate.DetsError, String))

@external(erlang, "unicode_filename_test_ffi", "encoded_error_cases")
fn encoded_error_cases() -> List(#(slate.DetsError, String, String))

@external(erlang, "unicode_filename_test_ffi", "exclusive_input_errors")
fn exclusive_input_errors() -> List(#(slate.DetsError, String))

@external(erlang, "unicode_filename_test_ffi", "identity_checks")
fn identity_checks() -> Bool

@external(erlang, "unicode_filename_test_ffi", "registry_failure")
fn registry_failure() -> Nil

@external(erlang, "unicode_filename_test_ffi", "with_foreign_filename")
fn with_foreign_filename(
  kind: ForeignFilename,
  callback: fn(String, fn() -> Nil) -> Nil,
) -> Nil

@external(erlang, "close_lifetime_test_ffi", "await_released")
fn await_released(path: String) -> Nil
