import gleam/dynamic/decode
import slate
import slate/bag
import slate/duplicate_bag
import slate/set
import test_helper

@external(erlang, "test_helpers_ffi", "with_dets_info_trace")
fn with_dets_info_trace(callback: fn() -> a) -> #(a, Int, Int)

@external(erlang, "test_helpers_ffi", "aggregate_info_checks")
fn aggregate_info_checks(path: String) -> Nil

pub fn table_info_coherent_snapshot_test() -> Nil {
  aggregate_info_checks("test_table_info_snapshot.dets")
  aggregate_info_checks("test_table_info_snapshot_東京_café.dets")
}

pub fn table_info_constructor_and_pattern_test() -> Nil {
  let info =
    slate.TableInfo(
      file_size: 1024,
      object_count: 3,
      file_path: "/data/store.dets",
    )
  let slate.TableInfo(file_size, object_count, file_path) = info
  assert slate.TableInfo(file_size:, object_count:, file_path:) == info
  let slate.TableInfo(file_size: retained_size, ..) = info
  assert retained_size == 1024
}

pub fn set_info_before_and_after_close_test() -> Nil {
  let path = "test_set_info_before_and_after_close.dets"
  let assert Ok(table) =
    set.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = set.insert(table, "key", 1)

  let assert #(Ok(info), 1, 1) = with_dets_info_trace(fn() { set.info(table) })
  assert info.object_count == 1
  assert info.file_size > 0

  let assert Ok(Nil) = set.close(table)
  assert set.info(table) == Error(slate.TableDoesNotExist)
  test_helper.cleanup(path)
}

pub fn bag_info_before_and_after_close_test() -> Nil {
  let path = "test_bag_info_before_and_after_close.dets"
  let assert Ok(table) =
    bag.open(path, key_decoder: decode.string, value_decoder: decode.int)
  let assert Ok(Nil) = bag.insert_list(table, [#("key", 1), #("key", 2)])

  let assert #(Ok(info), 1, 1) = with_dets_info_trace(fn() { bag.info(table) })
  assert info.object_count == 2
  assert info.file_size > 0

  let assert Ok(Nil) = bag.close(table)
  assert bag.info(table) == Error(slate.TableDoesNotExist)
  test_helper.cleanup(path)
}

pub fn duplicate_bag_info_before_and_after_close_test() -> Nil {
  let path = "test_duplicate_bag_info_before_and_after_close.dets"
  let assert Ok(table) =
    duplicate_bag.open(
      path,
      key_decoder: decode.string,
      value_decoder: decode.int,
    )
  let assert Ok(Nil) =
    duplicate_bag.insert_list(table, [#("key", 1), #("key", 1)])

  let assert #(Ok(info), 1, 1) =
    with_dets_info_trace(fn() { duplicate_bag.info(table) })
  assert info.object_count == 2
  assert info.file_size > 0

  let assert Ok(Nil) = duplicate_bag.close(table)
  assert duplicate_bag.info(table) == Error(slate.TableDoesNotExist)
  test_helper.cleanup(path)
}
