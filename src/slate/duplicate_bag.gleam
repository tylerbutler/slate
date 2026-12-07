//// DETS duplicate bag tables: multiple values per key, including duplicates.
////
//// Duplicate bag tables are like bag tables but allow storing identical
//// key-value pairs multiple times.
////
//// ## Example
////
//// ```gleam
//// import gleam/dynamic/decode
//// import slate/duplicate_bag
////
//// let assert Ok(table) = duplicate_bag.open("events.dets",
////   key_decoder: decode.string, value_decoder: decode.string)
//// let assert Ok(Nil) = duplicate_bag.insert(table, "click", "button_a")
//// let assert Ok(Nil) = duplicate_bag.insert(table, "click", "button_a")
//// let assert Ok(["button_a", "button_a"]) =
////   duplicate_bag.lookup(table, "click")
//// let assert Ok(Nil) = duplicate_bag.close(table)
//// ```
////

import gleam/dynamic/decode.{type Decoder, type Dynamic}
import gleam/list
import gleam/result
import slate.{type AccessMode, type DetsError, type RepairPolicy, AutoRepair}
import slate/exclusive
import slate/internal
import slate/internal/exclusive_session

/// An open DETS duplicate bag table with typed keys and values.
pub opaque type DuplicateBag(k, v) {
  DuplicateBag(
    reference: TableReference,
    key_decoder: Decoder(k),
    value_decoder: Decoder(v),
  )
}

/// Internal reference to the DETS table.
type TableReference =
  exclusive_session.TableHandle

// ── Lifecycle ───────────────────────────────────────────────────────────

/// Open or create a DETS duplicate bag table at the given file path.
///
/// The parent directory must exist. This function uses `AutoRepair` and
/// `ReadWrite`.
///
/// Reads use your decoders to check stored data. Opening a table does not
/// check all its entries.
///
/// ```gleam
/// import gleam/dynamic/decode
/// let assert Ok(table) = duplicate_bag.open("data/events.dets",
///   key_decoder: decode.string, value_decoder: decode.string)
/// ```
///
pub fn open(
  path: String,
  key_decoder key_decoder: Decoder(k),
  value_decoder value_decoder: Decoder(v),
) -> Result(DuplicateBag(k, v), DetsError) {
  open_with(path, AutoRepair, key_decoder:, value_decoder:)
}

/// Open or create a DETS duplicate bag table with a specific repair policy.
///
/// The repair policy controls what happens when the table file was not
/// closed cleanly, for example after an abnormal node shutdown:
///
/// - `AutoRepair`: Attempt repair if needed. This is the default for `open`.
/// - `ForceRepair`: Repair even if the file was closed properly.
/// - `NoRepair`: Return `NeedsRepair` if the file requires repair.
///
/// Make a backup before you repair a file with data you need to keep.
/// Repair does not guarantee recovery of all data.
///
/// ```gleam
/// import gleam/dynamic/decode
/// import slate.{ForceRepair}
/// let assert Ok(table) = duplicate_bag.open_with(path: "data/events.dets",
///   repair: ForceRepair,
///   key_decoder: decode.string, value_decoder: decode.string)
/// ```
///
pub fn open_with(
  path path: String,
  repair repair: RepairPolicy,
  key_decoder key_decoder: Decoder(k),
  value_decoder value_decoder: Decoder(v),
) -> Result(DuplicateBag(k, v), DetsError) {
  ffi_open_duplicate_bag(path, repair)
  |> result.map(fn(reference) {
    DuplicateBag(reference:, key_decoder:, value_decoder:)
  })
}

/// Open a DETS duplicate bag table with repair and access mode options.
///
/// Use `ReadOnly` to open a table for reading only. Write operations
/// on a read-only table will return `Error(AccessDenied(context))`.
///
/// ```gleam
/// import gleam/dynamic/decode
/// import slate.{AutoRepair, ReadOnly}
/// let assert Ok(table) = duplicate_bag.open_with_access(path: "data/events.dets",
///   repair: AutoRepair, access: ReadOnly,
///   key_decoder: decode.string, value_decoder: decode.string)
/// let assert Ok(values) = duplicate_bag.lookup(table, key: "key")
/// // duplicate_bag.insert(table, "key", "val") would return Error(AccessDenied(context))
/// ```
///
pub fn open_with_access(
  path path: String,
  repair repair: RepairPolicy,
  access access: AccessMode,
  key_decoder key_decoder: Decoder(k),
  value_decoder value_decoder: Decoder(v),
) -> Result(DuplicateBag(k, v), DetsError) {
  ffi_open_duplicate_bag_with_access(path, repair, access)
  |> result.map(fn(reference) {
    DuplicateBag(reference:, key_decoder:, value_decoder:)
  })
}

/// Release this opener's reference to the table.
///
/// The final close flushes all pending writes to disk. If another opener
/// remains, a successful close does not guarantee a flush. Call `sync` and
/// handle its result before closing if you need a flush before leaving
/// your scope.
///
/// Do not use this table handle after closing.
pub fn close(table: DuplicateBag(k, v)) -> Result(Nil, DetsError) {
  ffi_close(table.reference)
}

/// Flush pending writes to disk without closing the table.
///
/// By default, DETS saves the table after three minutes without table access.
/// Call `sync` and handle its result when you need to write pending updates
/// to disk before continuing. This also applies before `close` or before
/// returning from a `with_table` callback if another opener remains.
pub fn sync(table: DuplicateBag(k, v)) -> Result(Nil, DetsError) {
  ffi_sync(table.reference)
}

/// Use a table within a callback with repair and access mode options.
///
/// Select the repair policy and access mode as for `open_with_access`.
/// The callback must return a `Result`. `ReadOnly` requires an existing
/// file, and writes return `Error(AccessDenied(context))`. `NoRepair` returns
/// `Error(NeedsRepair(context))` if the file was not closed cleanly.
///
/// If opening fails, returns the open error without calling the callback.
/// Otherwise, runs the callback and attempts to close the table. If close
/// fails after a successful callback, returns the close error. If both fail,
/// returns the callback error. If the callback raises, attempts close before
/// re-raising the original exception.
///
/// Cleanup closes only this opener's reference. The final close flushes
/// pending writes to disk. If another opener remains and you need a flush
/// before leaving the callback, call `sync` and handle its result before
/// returning.
///
/// Keep the table handle within the callback; do not use it after cleanup.
/// This cannot guarantee cleanup if the process is killed.
///
/// ```gleam
/// import gleam/dynamic/decode
/// import slate.{NoRepair, ReadOnly}
/// import slate/duplicate_bag
///
/// use table <- duplicate_bag.with_table(path: "data/events.dets",
///   repair: NoRepair, access: ReadOnly,
///   key_decoder: decode.string, value_decoder: decode.string)
/// duplicate_bag.lookup(table, key: "click")
/// ```
///
pub fn with_table(
  path path: String,
  repair repair: RepairPolicy,
  access access: AccessMode,
  key_decoder key_decoder: Decoder(k),
  value_decoder value_decoder: Decoder(v),
  callback callback: fn(DuplicateBag(k, v)) -> Result(a, DetsError),
) -> Result(a, DetsError) {
  case open_with_access(path, repair, access, key_decoder:, value_decoder:) {
    Ok(table) -> exclusive_session.with_close(table, callback, close)
    Error(error) -> Error(error)
  }
}

/// Use a table under exclusive ownership across OS processes.
///
/// All clients, including readers, must participate. Ownership covers open,
/// repair, the callback, and clean close. `wait` limits acquisition only.
/// Keep the handle within the callback; do not reopen or manually close it.
/// A nested same-file session contends for ownership.
/// Callback errors do not roll back writes. Exceptions are re-raised after
/// cleanup; cleanup failures are logged. Unconfirmed cleanup can retain
/// ownership until VM exit.
///
/// Requires the native component and a qualified local filesystem. Symlinks
/// are resolved; hard-linked data and unsafe sidecars are rejected. Data paths
/// and persistent sidecars must remain stable while clients can run sessions.
///
/// `ReadOnly` still requires read and write permission on
/// `<resolved-data-path>.slate.lock`, plus directory write permission to create
/// that sidecar if absent. It limits writes to the DETS table, not the sidecar.
///
/// ```gleam
/// import gleam/dynamic/decode
/// import slate.{NoRepair, ReadOnly}
/// import slate/duplicate_bag
/// import slate/exclusive
///
/// use table <- duplicate_bag.with_exclusive_table(
///   path: "data/events.dets", repair: NoRepair, access: ReadOnly,
///   wait: exclusive.WaitUpTo(1000),
///   key_decoder: decode.string, value_decoder: decode.string,
/// )
/// duplicate_bag.lookup(table, key: "click")
/// ```
pub fn with_exclusive_table(
  path path: String,
  repair repair: RepairPolicy,
  access access: AccessMode,
  wait wait: exclusive.Wait,
  key_decoder key_decoder: Decoder(k),
  value_decoder value_decoder: Decoder(v),
  callback callback: fn(DuplicateBag(k, v)) -> Result(a, DetsError),
) -> Result(a, exclusive.SessionError) {
  exclusive_session.with_table(
    path,
    wait,
    fn(path) { ffi_open_exclusive(path, repair, access) },
    fn(reference) {
      callback(DuplicateBag(reference:, key_decoder:, value_decoder:))
    },
  )
}

// ── Read ────────────────────────────────────────────────────────────────

/// Look up all values for a key, including duplicates, in an unspecified order.
///
/// Returns `Ok([])` if the key does not exist. This differs from
/// `set.lookup`, which returns `Error(NotFound)` for missing keys.
/// Returns `Error(DecodeErrors(_))` if any stored object is not an exact
/// key-value pair or its key or value does not match the supplied decoders.
pub fn lookup(
  from table: DuplicateBag(k, v),
  key key: k,
) -> Result(List(v), DetsError) {
  case ffi_lookup_all(table.reference, key) {
    Ok(entries) ->
      internal.decode_entries(entries, table.key_decoder, table.value_decoder)
      |> result.map(fn(pairs) { list.map(pairs, fn(pair) { pair.1 }) })
    Error(error) -> Error(error)
  }
}

/// Check if a key exists without returning the values.
pub fn member(
  of table: DuplicateBag(k, v),
  key key: k,
) -> Result(Bool, DetsError) {
  ffi_member(table.reference, key)
}

/// Return all entries as a list in an unspecified order, including duplicates.
///
/// This loads the entire table into memory.
/// Returns `Error(DecodeErrors(_))` if any entry does not match the
/// expected types.
pub fn to_list(
  from table: DuplicateBag(k, v),
) -> Result(List(#(k, v)), DetsError) {
  case ffi_to_list(table.reference) {
    Ok(entries) ->
      internal.decode_entries(entries, table.key_decoder, table.value_decoder)
    Error(error) -> Error(error)
  }
}

/// Fold over all entries. Order is unspecified.
///
/// Returns `Error(DecodeErrors(_))` if any entry does not match the
/// expected types. The fold stops at the first decode error. If the callback
/// raises, the exception is re-raised.
pub fn fold(
  over table: DuplicateBag(k, v),
  from initial: acc,
  with callback: fn(acc, k, v) -> acc,
) -> Result(acc, DetsError) {
  let entry_decoder =
    internal.tuple_decoder(table.key_decoder, table.value_decoder)
  let wrapper = fn(entry: Dynamic, accumulator_result: Result(acc, DetsError)) {
    case accumulator_result {
      Error(error) -> Error(error)
      Ok(accumulator) ->
        case decode.run(entry, entry_decoder) {
          Ok(#(key, value)) -> Ok(callback(accumulator, key, value))
          Error(errors) -> Error(slate.DecodeErrors(errors))
        }
    }
  }
  ffi_fold(table.reference, wrapper, Ok(initial))
  |> result.flatten
}

/// Call your callback once for each entry, in an unspecified order.
///
/// Pass the decoded entry as `Ok(#(key, value))`, or its decode errors as
/// `Error(decode_errors)`. Each duplicate copy counts as an entry.
/// The callback returns the next accumulator value.
/// Unlike `fold`, this function continues after a decode error.
///
/// The function returns `Ok(accumulator)` when it finishes. A table error,
/// such as `TableDoesNotExist`, makes the function return `Error(error)`.
/// If the callback raises an exception, that exception propagates to the caller.
///
/// ## Examples
///
/// Skip entries that fail to decode:
///
/// ```gleam
/// duplicate_bag.fold_results(table, [], fn(acc, entry) {
///   case entry {
///     Ok(#(key, value)) -> [#(key, value), ..acc]
///     Error(_) -> acc
///   }
/// })
/// ```
///
/// Collect decoded entries and decode errors separately:
///
/// ```gleam
/// duplicate_bag.fold_results(table, #([], []), fn(acc, entry) {
///   case entry {
///     Ok(#(key, value)) -> #([#(key, value), ..acc.0], acc.1)
///     Error(errors) -> #(acc.0, [errors, ..acc.1])
///   }
/// })
/// ```
pub fn fold_results(
  over table: DuplicateBag(k, v),
  from initial: acc,
  with callback: fn(acc, Result(#(k, v), List(decode.DecodeError))) -> acc,
) -> Result(acc, DetsError) {
  let entry_decoder =
    internal.tuple_decoder(table.key_decoder, table.value_decoder)
  // The outer Result belongs to traversal, never to the user's accumulator.
  let wrapper = fn(entry: Dynamic, accumulator: Result(acc, DetsError)) {
    result.map(accumulator, fn(value) {
      callback(value, decode.run(entry, entry_decoder))
    })
  }
  ffi_fold(table.reference, wrapper, Ok(initial))
  |> result.flatten
}

/// Return the number of stored entries, not the number of distinct keys.
///
/// Each copy of a key-value pair counts as an entry.
pub fn size(of table: DuplicateBag(k, v)) -> Result(Int, DetsError) {
  ffi_info_size(table.reference)
}

// ── Write ───────────────────────────────────────────────────────────────

/// Insert a key-value pair. Duplicates are stored separately.
///
/// Unlike set and bag tables, duplicate bag does not provide an `insert_new`
/// function because duplicate key-value pairs are explicitly allowed.
pub fn insert(
  into table: DuplicateBag(k, v),
  key key: k,
  value value: v,
) -> Result(Nil, DetsError) {
  ffi_insert(table.reference, #(key, value))
}

/// Insert multiple key-value pairs.
pub fn insert_list(
  into table: DuplicateBag(k, v),
  entries entries: List(#(k, v)),
) -> Result(Nil, DetsError) {
  ffi_insert_list(table.reference, entries)
}

// ── Delete ──────────────────────────────────────────────────────────────

/// Delete all values for the given key.
///
/// Returns `Ok(Nil)` even if the key does not exist.
pub fn delete_key(
  from table: DuplicateBag(k, v),
  key key: k,
) -> Result(Nil, DetsError) {
  ffi_delete_key(table.reference, key)
}

/// Delete all occurrences of a specific key-value pair from the table.
///
/// In a duplicate bag, this removes every copy of the exact pair.
/// Other values (or different duplicates) for the same key are preserved.
///
/// ```gleam
/// import gleam/dynamic/decode
/// let assert Ok(table) = duplicate_bag.open("events.dets",
///   key_decoder: decode.string, value_decoder: decode.string)
/// let assert Ok(Nil) = duplicate_bag.insert(table, "click", "btn_a")
/// let assert Ok(Nil) = duplicate_bag.insert(table, "click", "btn_a")
/// let assert Ok(Nil) = duplicate_bag.insert(table, "click", "btn_b")
/// let assert Ok(Nil) = duplicate_bag.delete_object(table, "click", "btn_a")
/// // Only "btn_b" remains
/// ```
///
pub fn delete_object(
  from table: DuplicateBag(k, v),
  key key: k,
  value value: v,
) -> Result(Nil, DetsError) {
  ffi_delete_object(table.reference, #(key, value))
}

/// Delete all entries and keep the table open.
pub fn delete_all(from table: DuplicateBag(k, v)) -> Result(Nil, DetsError) {
  ffi_delete_all(table.reference)
}

// ── Info ────────────────────────────────────────────────────────────────

/// Get the file size in bytes, entry count, and absolute path of an open table.
///
/// Returns `Error(TableDoesNotExist)` if the table is no longer open.
pub fn info(table: DuplicateBag(k, v)) -> Result(slate.TableInfo, DetsError) {
  use file_size <- result.try(ffi_info_file_size(table.reference))
  use object_count <- result.try(ffi_info_size(table.reference))
  use file_path <- result.try(ffi_info_path(table.reference))
  Ok(slate.TableInfo(file_size:, object_count:, file_path:))
}

// ── FFI bindings ────────────────────────────────────────────────────────

@external(erlang, "slate_dets_ffi", "open_duplicate_bag")
fn ffi_open_duplicate_bag(
  path: String,
  repair: RepairPolicy,
) -> Result(TableReference, DetsError)

@external(erlang, "slate_dets_ffi", "open_duplicate_bag_with_access")
fn ffi_open_duplicate_bag_with_access(
  path: String,
  repair: RepairPolicy,
  access: AccessMode,
) -> Result(TableReference, DetsError)

@external(erlang, "slate_dets_ffi", "open_exclusive_duplicate_bag")
fn ffi_open_exclusive(
  path: String,
  repair: RepairPolicy,
  access: AccessMode,
) -> Result(TableReference, DetsError)

@external(erlang, "slate_dets_ffi", "close")
fn ffi_close(reference: TableReference) -> Result(Nil, DetsError)

@external(erlang, "slate_dets_ffi", "sync")
fn ffi_sync(reference: TableReference) -> Result(Nil, DetsError)

@external(erlang, "slate_dets_ffi", "insert")
fn ffi_insert(
  reference: TableReference,
  objects: #(k, v),
) -> Result(Nil, DetsError)

@external(erlang, "slate_dets_ffi", "insert")
fn ffi_insert_list(
  reference: TableReference,
  objects: List(#(k, v)),
) -> Result(Nil, DetsError)

@external(erlang, "slate_dets_ffi", "lookup_all")
fn ffi_lookup_all(
  reference: TableReference,
  key: k,
) -> Result(List(Dynamic), DetsError)

@external(erlang, "slate_dets_ffi", "member")
fn ffi_member(reference: TableReference, key: k) -> Result(Bool, DetsError)

@external(erlang, "slate_dets_ffi", "to_list")
fn ffi_to_list(reference: TableReference) -> Result(List(Dynamic), DetsError)

@external(erlang, "slate_dets_ffi", "fold")
fn ffi_fold(
  reference: TableReference,
  callback: fn(Dynamic, acc) -> acc,
  accumulator: acc,
) -> Result(acc, DetsError)

@external(erlang, "slate_dets_ffi", "info_size")
fn ffi_info_size(reference: TableReference) -> Result(Int, DetsError)

@external(erlang, "slate_dets_ffi", "info_file_size")
fn ffi_info_file_size(reference: TableReference) -> Result(Int, DetsError)

@external(erlang, "slate_dets_ffi", "info_path")
fn ffi_info_path(reference: TableReference) -> Result(String, DetsError)

@external(erlang, "slate_dets_ffi", "delete_key")
fn ffi_delete_key(reference: TableReference, key: k) -> Result(Nil, DetsError)

@external(erlang, "slate_dets_ffi", "delete_object")
fn ffi_delete_object(
  reference: TableReference,
  object: #(k, v),
) -> Result(Nil, DetsError)

@external(erlang, "slate_dets_ffi", "delete_all")
fn ffi_delete_all(reference: TableReference) -> Result(Nil, DetsError)
