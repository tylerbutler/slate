import gleam/erlang/process.{type Pid}
import slate

type Table

type Fixture {
  Plain
  Raw
  DeletedParent
}

pub fn exclusive_inspection_raw_filename_result_test() -> Nil {
  with_raw_fixture(Raw, fn(_, table) {
    let assert Error(slate.UnexpectedError(_)) = table_filename(table)
    let assert Ok(_) = table_pid(table)
    Nil
  })
}

pub fn exclusive_inspection_deleted_parent_filename_test() -> Nil {
  case deleted_parent_supported() {
    True ->
      with_fixture(DeletedParent, fn(_, table) {
        let assert Ok(_) = table_filename(table)
        Nil
      })
    False -> Nil
  }
}

pub fn exclusive_inspection_disappeared_pid_result_test() -> Nil {
  // The fixture closes the genuine table on scope exit, then inspection uses
  // that same, now-stale handle through the production Gleam FFI declaration.
  let table = with_fixture(Plain, fn(_, table) { table })
  let assert Error(slate.UnexpectedError(_)) = table_pid(table)
  let assert Error(slate.UnexpectedError(_)) = table_filename(table)
  Nil
}

fn with_raw_fixture(mode: Fixture, callback: fn(String, Table) -> Nil) -> Nil {
  // DETS accepts charlists, not binaries. The genuine raw-byte fixture needs a
  // Linux +fnl VM; the independent-VM regressions launch one explicitly there.
  case raw_filenames_supported() {
    True -> with_fixture(mode, callback)
    False -> Nil
  }
}

@external(erlang, "exclusive_inspection_test_ffi", "raw_filenames_supported")
fn raw_filenames_supported() -> Bool

@external(erlang, "exclusive_inspection_test_ffi", "deleted_parent_supported")
fn deleted_parent_supported() -> Bool

@external(erlang, "exclusive_inspection_test_ffi", "with_fixture")
fn with_fixture(mode: Fixture, callback: fn(String, Table) -> a) -> a

@external(erlang, "slate_exclusive_table_ffi", "table_filename")
fn table_filename(table: Table) -> Result(String, slate.DetsError)

@external(erlang, "slate_exclusive_table_ffi", "table_pid")
fn table_pid(table: Table) -> Result(Pid, slate.DetsError)
