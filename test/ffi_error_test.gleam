import file_error_test_helper
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}
import gleam/result
import slate
import slate/bag
import slate/duplicate_bag
import slate/set
import test_helper

@external(erlang, "corruption_test_helpers_ffi", "write_garbage")
fn write_garbage(path: String) -> Result(Nil, Nil)

@external(erlang, "corruption_test_ffi", "corrupt_byte")
fn corrupt_byte(path: String, position: Int) -> Result(Nil, Nil)

@external(erlang, "file_error_test_ffi", "unmatched_errors")
fn unmatched_errors() -> List(#(slate.DetsError, String))

@external(erlang, "file_error_test_ffi", "exclusive_nul_open_errors")
fn exclusive_nul_open_errors() -> List(slate.DetsError)

@external(erlang, "unicode_filename_test_ffi", "info_path_cases")
fn info_path_cases() -> List(
  #(Result(String, slate.DetsError), Result(String, slate.DetsError)),
)

pub fn unmatched_error_tuples_retain_context_test() -> Nil {
  unmatched_errors()
  |> list.each(fn(test_case) {
    let #(error, expected) = test_case
    let assert slate.UnexpectedError(detail) = error
    assert detail == expected
  })
}

pub fn exclusive_open_nul_path_returns_unexpected_error_test() -> Nil {
  exclusive_nul_open_errors()
  |> list.each(fn(error) {
    assert error == slate.UnexpectedError("badarg")
  })
}

pub fn info_path_checks_both_handle_representations_test() -> Nil {
  info_path_cases()
  |> list.each(fn(test_case) {
    let #(actual, expected) = test_case
    assert actual == expected
  })
}

pub fn open_nul_path_returns_unexpected_error_test() -> Nil {
  let path = "bad\u{0}path.dets"
  [
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
      |> result.map(fn(_) { Nil }),
    bag.open(path, key_decoder: decode.string, value_decoder: decode.int)
      |> result.map(fn(_) { Nil }),
    duplicate_bag.open(
      path,
      key_decoder: decode.string,
      value_decoder: decode.int,
    )
      |> result.map(fn(_) { Nil }),
  ]
  |> list.each(fn(opened) {
    let assert Error(slate.UnexpectedError(detail)) = opened
    assert detail == "badarg"
  })
}

pub fn error_code_and_message_helpers_test() -> Nil {
  let context = slate.FileErrorContext(path: None, reason: "diagnostic")
  assert slate.error_code(slate.NotFound) == "not_found"
  assert slate.error_code(slate.UnexpectedError("boom")) == "unexpected_error"
  assert slate.error_code(slate.NotADetsFile(context)) == "not_a_dets_file"
  assert slate.error_code(slate.NeedsRepair(context)) == "needs_repair"

  assert slate.error_message(slate.AccessDenied(context))
    == "The requested operation is not allowed with the current access mode."
  assert slate.error_message(slate.UnexpectedError("boom"))
    == "An unexpected DETS error occurred."
  assert slate.error_message(slate.NotADetsFile(context))
    == "The file exists but is not a valid DETS file."
  assert slate.error_message(slate.NeedsRepair(context))
    == "The table file was not closed cleanly and needs repair. Open with AutoRepair or ForceRepair."
}

pub fn not_a_dets_file_error_test() -> Nil {
  let path = "test_not_a_dets_error.dets"
  // Write garbage to simulate a non-DETS file
  let assert Ok(Nil) = write_garbage(path)
  let result =
    set.open_with(
      path:,
      repair: slate.NoRepair,
      key_decoder: decode.string,
      value_decoder: decode.string,
    )
  assert result
    == Error(
      slate.NotADetsFile(file_error_test_helper.context(path, "not_a_dets_file")),
    )
  test_helper.cleanup(path)
}

pub fn needs_repair_error_test() -> Nil {
  let path = "test_needs_repair_error.dets"
  // Create a valid table
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.string)
  let assert Ok(Nil) = set.insert(table, "key", "val")
  let assert Ok(Nil) = set.close(table)
  // Corrupt the "closed properly" flag
  let assert Ok(Nil) = corrupt_byte(path, 11)
  // NoRepair should return NeedsRepair
  let result =
    set.open_with(
      path:,
      repair: slate.NoRepair,
      key_decoder: decode.string,
      value_decoder: decode.string,
    )
  assert result
    == Error(
      slate.NeedsRepair(file_error_test_helper.context(path, "needs_repair")),
    )
  test_helper.cleanup(path)
}

pub fn set_info_closed_table_returns_table_does_not_exist_test() -> Nil {
  let path = "test_set_info_closed_table.dets"
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "a", 1)
  let assert Ok(Nil) = set.close(table)

  assert set.info(table) == Error(slate.TableDoesNotExist)

  test_helper.cleanup(path)
}
