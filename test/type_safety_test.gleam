//// Tests verifying runtime type safety via decoders.
////
//// These tests confirm that opening a DETS file with the wrong type
//// decoders produces DecodeErrors instead of silently returning
//// incorrectly-typed data.

import gleam/dynamic/decode
import slate
import slate/bag
import slate/duplicate_bag
import slate/set
import test_helper

// ── Set: wrong value decoder ────────────────────────────────────────────

pub fn set_wrong_value_decoder_lookup_test() -> Nil {
  let path = "test_ts_set_wrong_val.dets"
  // Write as String/Int
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "key", 42)
  let assert Ok(Nil) = set.close(table)
  // Reopen with wrong value decoder (String instead of Int)
  let assert Ok(table2) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.string)
  let assert Error(slate.DecodeErrors(_)) = set.lookup(table2, key: "key")
  let assert Ok(Nil) = set.close(table2)
  test_helper.cleanup(path)
}

pub fn set_wrong_value_decoder_to_list_test() -> Nil {
  let path = "test_ts_set_wrong_to_list.dets"
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "a", 1)
  let assert Ok(Nil) = set.insert(table, "b", 2)
  let assert Ok(Nil) = set.close(table)
  // Reopen with wrong value decoder
  let assert Ok(table2) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.string)
  let assert Error(slate.DecodeErrors(_)) = set.to_list(table2)
  let assert Ok(Nil) = set.close(table2)
  test_helper.cleanup(path)
}

pub fn set_wrong_value_decoder_fold_test() -> Nil {
  let path = "test_ts_set_wrong_fold.dets"
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "a", 100)
  let assert Ok(Nil) = set.close(table)
  // Reopen with wrong value decoder
  let assert Ok(table2) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.string)
  let assert Error(slate.DecodeErrors(_)) =
    set.fold(table2, "", fn(acc, _key, value) { acc <> value })
  let assert Ok(Nil) = set.close(table2)
  test_helper.cleanup(path)
}

// ── Set: correct decoders still work ────────────────────────────────────

pub fn set_correct_decoders_work_test() -> Nil {
  let path = "test_ts_set_correct.dets"
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "x", 99)
  let assert Ok(Nil) = set.close(table)
  // Reopen with correct decoders
  let assert Ok(table2) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(99) = set.lookup(table2, key: "x")
  let assert Ok(entries) = set.to_list(table2)
  assert entries == [#("x", 99)]
  let assert Ok(sum) = set.fold(table2, 0, fn(acc, _key, value) { acc + value })
  assert sum == 99
  let assert Ok(Nil) = set.close(table2)
  test_helper.cleanup(path)
}

// ── Bag: wrong value decoder ────────────────────────────────────────────

pub fn bag_wrong_value_decoder_lookup_test() -> Nil {
  let path = "test_ts_bag_wrong_val.dets"
  let assert Ok(table) =
    bag.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = bag.insert(table, "key", 42)
  let assert Ok(Nil) = bag.insert(table, "key", 99)
  let assert Ok(Nil) = bag.close(table)
  // Reopen with wrong value decoder
  let assert Ok(table2) =
    bag.open(path, key_decoder: decode.string, value_decoder: decode.string)
  let assert Error(slate.DecodeErrors(_)) = bag.lookup(table2, key: "key")
  let assert Ok(Nil) = bag.close(table2)
  test_helper.cleanup(path)
}

pub fn bag_wrong_value_decoder_fold_test() -> Nil {
  let path = "test_ts_bag_wrong_fold.dets"
  let assert Ok(table) =
    bag.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = bag.insert(table, "a", 10)
  let assert Ok(Nil) = bag.close(table)
  let assert Ok(table2) =
    bag.open(path, key_decoder: decode.string, value_decoder: decode.string)
  let assert Error(slate.DecodeErrors(_)) =
    bag.fold(table2, "", fn(acc, _key, value) { acc <> value })
  let assert Ok(Nil) = bag.close(table2)
  test_helper.cleanup(path)
}

// ── DuplicateBag: wrong value decoder ───────────────────────────────────

pub fn duplicate_bag_wrong_value_decoder_lookup_test() -> Nil {
  let path = "test_ts_dupbag_wrong_val.dets"
  let assert Ok(table) =
    duplicate_bag.open(
      path,
      key_decoder: decode.string,
      value_decoder: decode.int,
    )
  let assert Ok(Nil) = duplicate_bag.insert(table, "key", 42)
  let assert Ok(Nil) = duplicate_bag.insert(table, "key", 42)
  let assert Ok(Nil) = duplicate_bag.close(table)
  // Reopen with wrong value decoder
  let assert Ok(table2) =
    duplicate_bag.open(
      path,
      key_decoder: decode.string,
      value_decoder: decode.string,
    )
  let assert Error(slate.DecodeErrors(_)) =
    duplicate_bag.lookup(table2, key: "key")
  let assert Ok(Nil) = duplicate_bag.close(table2)
  test_helper.cleanup(path)
}

pub fn duplicate_bag_wrong_value_decoder_to_list_test() -> Nil {
  let path = "test_ts_dupbag_wrong_to_list.dets"
  let assert Ok(table) =
    duplicate_bag.open(
      path,
      key_decoder: decode.string,
      value_decoder: decode.int,
    )
  let assert Ok(Nil) = duplicate_bag.insert(table, "a", 1)
  let assert Ok(Nil) = duplicate_bag.close(table)
  let assert Ok(table2) =
    duplicate_bag.open(
      path,
      key_decoder: decode.string,
      value_decoder: decode.string,
    )
  let assert Error(slate.DecodeErrors(_)) = duplicate_bag.to_list(table2)
  let assert Ok(Nil) = duplicate_bag.close(table2)
  test_helper.cleanup(path)
}

// ── Wrong key decoder ───────────────────────────────────────────────────

pub fn set_wrong_key_decoder_to_list_test() -> Nil {
  let path = "test_ts_set_wrong_key.dets"
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "key", 42)
  let assert Ok(Nil) = set.close(table)
  // Reopen with wrong KEY decoder (Int instead of String)
  let assert Ok(table2) =
    set.open(path, key_decoder: decode.int, value_decoder: decode.int)
  let assert Error(slate.DecodeErrors(_)) = set.to_list(table2)
  let assert Ok(Nil) = set.close(table2)
  test_helper.cleanup(path)
}

fn both_field_errors() -> slate.DetsError {
  slate.DecodeErrors([
    decode.DecodeError("accepted key", "String", ["0"]),
    decode.DecodeError("String", "Int", ["1"]),
  ])
}

pub fn set_lookup_preserves_both_field_errors_test() -> Nil {
  let path = "test_ts_set_both_fields.dets"
  let assert Ok(writer) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(writer, "key", 42)
  let assert Ok(Nil) = set.close(writer)
  let assert Ok(reader) =
    set.open(
      path,
      key_decoder: decode.failure("", "accepted key"),
      value_decoder: decode.string,
    )
  let expected = both_field_errors()
  assert set.lookup(reader, "key") == Error(expected)
  assert set.to_list(reader) == Error(expected)
  assert set.fold(reader, Nil, fn(_, _, _) { panic }) == Error(expected)
  assert set.fold_results(reader, [], fn(acc, entry) { [entry, ..acc] })
    == Ok([
      Error([
        decode.DecodeError("accepted key", "String", ["0"]),
        decode.DecodeError("String", "Int", ["1"]),
      ]),
    ])
  let assert Ok(Nil) = set.close(reader)
  test_helper.cleanup(path)
}

pub fn bag_lookup_preserves_both_field_errors_test() -> Nil {
  let path = "test_ts_bag_both_fields.dets"
  let assert Ok(writer) =
    bag.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = bag.insert(writer, "key", 42)
  let assert Ok(Nil) = bag.close(writer)
  let assert Ok(reader) =
    bag.open_with_access(
      path,
      slate.AutoRepair,
      slate.ReadOnly,
      key_decoder: decode.failure("", "accepted key"),
      value_decoder: decode.string,
    )
  assert bag.lookup(reader, "key") == Error(both_field_errors())
  let assert Ok(Nil) = bag.close(reader)
  test_helper.cleanup(path)
}

pub fn duplicate_bag_lookup_preserves_both_field_errors_test() -> Nil {
  let path = "test_ts_duplicate_bag_both_fields.dets"
  let assert Ok(writer) =
    duplicate_bag.open(
      path,
      key_decoder: decode.string,
      value_decoder: decode.int,
    )
  let assert Ok(Nil) = duplicate_bag.insert(writer, "key", 42)
  let assert Ok(Nil) = duplicate_bag.close(writer)
  let assert Ok(reader) =
    duplicate_bag.open_with(
      path,
      slate.NoRepair,
      key_decoder: decode.failure("", "accepted key"),
      value_decoder: decode.string,
    )
  assert duplicate_bag.lookup(reader, "key") == Error(both_field_errors())
  let assert Ok(Nil) = duplicate_bag.close(reader)
  test_helper.cleanup(path)
}
