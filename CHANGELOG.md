# Changelog

## 2.2.5 - 2026-12-08

### Fixed

#### You can still close open tables after a coordination failure.

If Slate's coordination service stops, `close` still attempts DETS
cleanup instead of stopping before it reaches DETS.

#### Unix exclusive sessions reject lock files owned by another user.

Slate also checks that the lock path still points to the file it locked.
It checks the data file without waiting on a special file or following a
final symlink. Keep table and lock files in a trusted directory: Slate
cannot verify that DETS opened the same data file it checked.

#### Exclusive sessions report table inspection errors instead of crashing.

An invalid or unavailable filename from another open DETS table can
prevent a session from starting. Slate reports the error and attempts to
release the lock. If Slate has already opened the requested table, it
keeps the lock when it cannot confirm that the table closed.

#### Exclusive sessions require UTF-8 filename mode on Unix.

With Latin-1 filename mode, exclusive sessions return
`AcquisitionFailed(UnsupportedPlatform(_))` before locking or opening
the table. Start the VM with `+fnu` so Slate and DETS use the same
filename encoding. Ordinary opens are unchanged.

#### Interrupted folds release their DETS fixation.

A decode error in `fold` or a callback exception in `fold` or
`fold_results` no longer leaves the fold's fixation or process link in
place. DETS can reclaim space once any remaining fixations end. Slate
preserves caller-owned fixations and re-raises callback exceptions unchanged.

#### Invalid open arguments return `UnexpectedError`.

Slate used to report invalid open arguments as `TableDoesNotExist`.
Unrecognized error tuples keep their diagnostic details, and filename
queries apply the same checks to ordinary and exclusive handles.

#### Slate preserves table ownership if the first opener exits during startup.

Slate no longer loses track of service startup if the first caller
exits. If the service stops after startup, restart the VM before opening
more tables. If its supervisor fails to start, `close` still attempts
DETS cleanup.

#### Exclusive locks check the filesystem of the opened file.

On macOS and Windows, Slate checks filesystem support on the opened file
instead of looking up its path again. On Windows, Slate also verifies the
lock file's volume and file identity. For native lock errors without a path,
`FileErrorContext.path` is `None`.

#### A rejected `delete_all` leaves the read-only handle usable.

After `delete_all` returns `AccessDenied`, you can read the original data
and close the same set, bag, or duplicate bag handle.

#### Invalid filenames on other DETS tables no longer block ordinary opens.

You can open and close Slate tables even if another DETS table has a
filename Slate cannot convert to UTF-8. Slate still tracks the original
filename bytes and includes the filename and reason in file error
details when path conversion fails.

#### Waiting exclusive sessions keep their original file target.

Slate resolves relative paths against the VM working directory at the
start of the call. If that directory changes while the session waits for
the lock, the callback still uses the requested table. Symlinks and `..`
work as before.


### Performance

#### Exclusive sessions do less work when acquiring and releasing locks.

After the native lock library loads, later sessions skip platform
detection and library loading. While the operating system unlocks and
closes a file, Slate can acquire or release locks on other files.

#### Table reads do less decoding setup and allocation.

Slate prepares decoders when you open the table and reuses them for
reads. Bag and duplicate bag lookups skip an intermediate list while
still validating both keys and values.

`info` gets the file size, entry count, and path in one DETS request, so
the fields reflect the same table state.

## 2.2.4 - 2026-11-30

### Security

Escript native loading rejects non-absolute script paths.

Exclusive sessions now return `NativeUnavailable` for relative escript launches
instead of resolving the companion library against a possibly changed working
directory. Launch the script with an absolute path and keep its `slate_native`
companion in a trusted installation directory. Absolute-path launches retain
their existing behavior. Other APIs remain usable.

## 2.2.3 - 2026-11-17

### Fixed

#### Concurrent table writers wait their turn without random retry delays.

Queued writers get the next turn before a previous writer can acquire the same
lock again. Restart the BEAM VM when upgrading; do not hot-load this change
alongside callers that use the old locks. No API or data-file migration is
required.
#### Filename reporting returns valid UTF-8 paths and preserves file error categories in Unicode working directories.

This fixes reporting only. Input-path decoding and existing filenames are
unchanged: ordinary opens can still select the wrong file for a non-ASCII path.
Do not assume that reopening a reported non-ASCII filename selects the same
file.
#### Fixed `bag.insert_new` returning false `KeyAlreadyPresent` errors for distinct pairs that contain literal `_` or `$N` atoms, including nested terms.
#### Lookups return `DecodeErrors` for malformed DETS objects instead of raising or silently dropping entries.

Lookups and traversal require exact key-value pairs whose keys and values match
the configured decoders. `set.update_counter` returns `CounterValueNotInteger`
for malformed records without changing stored data. Rewrite records created
outside Slate as exact key-value pairs if they use other tuple sizes.
Slate-written pairs need no migration.

## 2.2.2 - 2026-11-15

### Changed

#### Hex packages and GitHub Releases now include signed CycloneDX software bills of materials (SBOMs) for Slate's Gleam and Rust dependencies. Signatures use detached GitHub attestations; recovery preserves the original qualified document bytes.

## 2.2.1 - 2026-11-02

### Fixed

#### Fixed opening tables at the wrong location when an absolute path contains `..` segments that go above its root.

Unix roots, Windows drive roots, and UNC share roots remain intact.
#### Fixed `fold`, `fold_results`, and `to_list` so callers can handle corrupt-table failures as `DetsError` values.

Fixed `fold_results` stopping after one record when you use an `Error` or nested `Result` as the accumulator.
#### Fixed races between table opens and closes that could lose writes or damage files when several processes used the same table.

This protection applies to Slate operations within one Erlang VM. Use exclusive sessions when separate VMs can access the same file.

Restart the VM when upgrading with active tables. A failure of Slate's table-lifetime service stops new opens with `UnexpectedError`; restart the VM to recover.
#### Fixed `update_counter` changing a stored float before reporting an error.

Noninteger counter values remain unchanged when an update is rejected, including when other Slate callers write to the same table.

## 2.2.0 - 2026-10-18

### Added

#### Raised the minimum supported Gleam version from 1.7.0 to 1.14.0.

Use Gleam 1.14.0 or later to build slate. The public API is unchanged.

## 2.1.0 - 2026-10-11

### Added

#### Added exclusive table sessions across OS processes with immediate and bounded acquisition waits.

`with_exclusive_table` is available for set, bag, and duplicate bag tables. Sessions acquire native ownership before DETS open or repair and close before release. Typed session errors preserve cleanup failures. All clients of a shared file must participate. Supported native targets require qualified local filesystems; escripts need a native companion directory.

### Fixed

#### Corrected website and API documentation for saving, repair, error handling, and table operations. Clarified examples and terminology.
#### Prevented false AlreadyOpen errors when concurrent table opens compete for an internal table name.

## 2.0.0 - 2026-09-10

### Breaking

#### Added structured context to expected file errors.

`FileNotFound`, `AlreadyOpen`, `AccessDenied`, `TypeMismatch`, `NeedsRepair`,
`NotADetsFile`, and `FileSizeLimitExceeded` now each carry
`FileErrorContext(path: Option(String), reason: String)`. The FFI retains
OTP filenames and lower-level reasons, including nested file errors.
Open operations retain the known path when OTP omits it from an
`AlreadyOpen` error. Other pathless errors use `None`, not an empty
string or a guessed filename.
`no_more_space_on_file` now maps to `FileSizeLimitExceeded`.

Before:

```gleam
let assert Error(slate.AccessDenied) = set.insert(table, "key", "value")
let error = slate.NeedsRepair
```

After:

```gleam
import gleam/option.{None}

let assert Error(slate.AccessDenied(_)) = set.insert(table, "key", "value")
let error = slate.NeedsRepair(
  slate.FileErrorContext(path: None, reason: "application requires repair"),
)
```

Bind `(context)` instead of `(_)` to inspect `context.path` and
`context.reason`. Update all seven constructor patterns and values,
including those inside `set.TableError`.

This breaks source and in-memory error representation compatibility.
Table handles, operation signatures, and ordinary DETS file contents do
not change; applications that persist `DetsError` values must migrate
those records. `NotFound`, `KeyAlreadyPresent`, and `DecodeErrors` keep
their existing semantics. Every `error_code` and safe `error_message`
output is unchanged. Context is diagnostic data and can be sensitive.
See `docs/file-error-context-migration.md` for the full migration guide.
#### `TableInfo` now includes the table's file path.

`info(table)` in `slate/set`, `slate/bag`, and `slate/duplicate_bag`
returns `TableInfo(file_size: Int, object_count: Int, file_path: String)`.
Read `info.file_path` for the normalized absolute path used by `open`.
Symlinks are not resolved.

Update constructor calls and full constructor patterns:

Before:

```gleam
let slate.TableInfo(file_size, object_count) = info
let copy = slate.TableInfo(file_size:, object_count:)
```

After:

```gleam
let slate.TableInfo(file_size, object_count, file_path) = info
let copy = slate.TableInfo(file_size:, object_count:, file_path:)
```

Existing field access and partial patterns with `..` remain valid.
`info()` still returns `TableDoesNotExist` if the table is no longer open.
Ordinary DETS records need no migration, but applications that persist
`TableInfo` records must migrate those records to the new shape.
#### `with_table` now requires repair and access options and uses `callback:`.

In `slate/set`, `slate/bag`, and `slate/duplicate_bag`, pass `repair`
and `access` to `with_table`. Use `AutoRepair` and `ReadWrite` to
preserve the behavior of existing calls.

Before:

```gleam
use table <- set.with_table("data/config.dets",
  key_decoder: decode.string, value_decoder: decode.string)
set.lookup(table, key: "theme")
```

After:

```gleam
import slate

use table <- set.with_table("data/config.dets",
  repair: slate.AutoRepair, access: slate.ReadWrite,
  key_decoder: decode.string, value_decoder: decode.string)
set.lookup(table, key: "theme")
```

The callback result, cleanup on return or exception, and error
precedence are unchanged. Ordinary DETS records need no migration.

The callback argument label changed from `fun:` to `callback:`.
Update explicitly labelled callback arguments:

Before:

```gleam
set.with_table("data/config.dets",
  key_decoder: decode.string, value_decoder: decode.string,
  fun: fn(table) { set.lookup(table, key: "theme") })
```

After:

```gleam
set.with_table("data/config.dets",
  repair: slate.AutoRepair, access: slate.ReadWrite,
  key_decoder: decode.string, value_decoder: decode.string,
  callback: fn(table) { set.lookup(table, key: "theme") })
```

The label rename does not affect positional callback arguments or `use` syntax.

## 1.0.2 - 2026-09-08

### Changed

#### Prefixed internal Erlang module names with `slate_`.

The new names reduce the risk of conflicts with modules in other
dependencies. The public Gleam API is unchanged.

## 1.0.1 - 2026-07-27


### Fixed

#### Module documentation now renders on HexDocs.

Module-level doc comments used `///` instead of `////`, so the package and
module docs (including the Quick Start and Limitations sections) were
silently dropped from generated documentation.

Also includes non-breaking style cleanup from a Gleam conventions review:
qualified imports and full type annotations in the test suite, hardened
test assertions, and clearer internal names. No public API changes.

## 1.0.0 - 2026-04-07


### Breaking

#### Refined the public error API for DETS operations.

**`ErlangError` renamed to `UnexpectedError`** — The `ErlangError(detail)`
variant on `DetsError` is now `UnexpectedError(detail)`, making it explicit
that the payload is diagnostic-only. Replace any `ErlangError` pattern match
arm with `UnexpectedError`:

```gleam
// Before
case err {
  slate.NotFound -> ...
  slate.ErlangError(detail) -> io.println("unexpected: " <> detail)
  _ -> ...
}

// After
case err {
  slate.NotFound -> ...
  slate.UnexpectedError(detail) -> io.println("unexpected: " <> detail)
  _ -> ...
}
```

For stable error classification without matching on the string payload, use
the new `slate.error_code` and `slate.error_message` helpers.

**`update_counter` now returns `UpdateCounterError`** —
`slate/set.update_counter` returns `Result(Int, UpdateCounterError)` instead
of `Result(Int, DetsError)`. The new error type has two variants:
`CounterValueNotInteger` (the stored value is not an integer) and
`TableError(DetsError)` (shared DETS failures). Update call sites that match
on the error:

```gleam
// Before
case set.update_counter(table, "hits", 1) {
  Ok(n) -> ...
  Error(slate.NotFound) -> ...
  Error(_) -> ...
}

// After
case set.update_counter(table, "hits", 1) {
  Ok(n) -> ...
  Error(set.CounterValueNotInteger) -> ...
  Error(set.TableError(slate.NotFound)) -> ...
  Error(set.TableError(_)) -> ...
}
```

**New `DetsError` variant: `TableNamePoolExhausted`** — Returned when all
internal table name slots are in use. Close unused tables to free slots.

**New helpers: `slate.error_code` and `slate.error_message`** — Return a
stable machine-readable code or a concise user-facing description for any
`DetsError`, useful for logging and user-facing output without matching
on every variant.

#### Removed `Kind` type and `TableInfo.kind` field.

`Kind` was an enum (`Set | Bag | DuplicateBag`) returned in `TableInfo`.
Since callers already know the table type from the module they imported, it
was unnecessary. Remove any match on `table_info.kind` or pattern
`TableInfo(kind:, ..)`. The `file_size` and `object_count` fields are
unchanged.

#### Renamed `bag.insert` to `bag.insert_new`; added idempotent `bag.insert`.

Previously `bag.insert` rejected duplicate key-value pairs (returning
`Error(KeyAlreadyPresent)`). It has been replaced by two functions that make
the behavior explicit:

- `bag.insert` — now idempotent; silently ignores duplicate key-value pairs
- `bag.insert_new` — returns `Error(KeyAlreadyPresent)` if the exact pair exists

If you relied on `bag.insert` to detect duplicates, switch to
`bag.insert_new`. If you didn't care about duplicates, no change needed —
`bag.insert` still works but now silently deduplicates instead of erroring.

#### Added labels to `open_with` and `open_with_access` across all table modules.

Call sites using positional arguments must now use labels:

```gleam
// Before
set.open_with("data/cache.dets", ForceRepair,
  decode.string, decode.int)

// After
set.open_with(path: "data/cache.dets", repair: ForceRepair,
  key_decoder: decode.string, value_decoder: decode.int)
```

`open` and `with_table` are unchanged — only `open_with` and
`open_with_access` gained labels on the `path`, `repair`, and `access`
parameters.

#### DETS file-open errors and fold callback failures now surface explicitly.

`slate.DetsError` now exposes `NotADetsFile` and `NeedsRepair` for those
known DETS open failures instead of routing them through
`UnexpectedError(_)`. `fold` and `fold_results` also now re-raise callback
exceptions instead of wrapping them as DETS errors.

Before:

```gleam
case set.open_with(
  path: path,
  repair: slate.NoRepair,
  key_decoder: key_decoder,
  value_decoder: value_decoder,
) {
  Error(slate.UnexpectedError(_)) -> handle_open_failure()
  other -> other
}

case set.fold(table, initial, fun) {
  Error(slate.UnexpectedError(_)) -> handle_callback_failure()
  other -> other
}
```

After:

```gleam
case set.open_with(
  path: path,
  repair: slate.NoRepair,
  key_decoder: key_decoder,
  value_decoder: value_decoder,
) {
  Error(slate.NeedsRepair) -> repair_or_retry()
  Error(slate.NotADetsFile) -> handle_invalid_file()
  other -> other
}

// Callback exceptions now propagate instead of being returned as DetsError.
let fold_result = set.fold(table, initial, fun)
let fold_results_result = set.fold_results(table, initial, fun)
```

Callback-raised failures from `fold` and `fold_results` are no longer
returned as `DetsError`. If you previously matched
`Error(slate.UnexpectedError(_))` for callback failures, move that handling
outside the fold callback and ensure the callback itself does not raise.


### Added

#### Add `fold_results` to `set`, `bag`, and `duplicate_bag` modules.

Unlike `fold`, decode failures do not abort the traversal. Each entry is
presented to the callback as `Ok(#(key, value))` on success or
`Error(decode_errors)` on failure, letting the caller skip, collect, or
partition bad records instead of losing the entire read. DETS-level errors
(e.g., the table is not open) still fail the entire operation via the outer
`Result`.

```gleam
// Skip entries that fail to decode, keeping only valid ones:
set.fold_results(table, [], fn(acc, entry) {
  case entry {
    Ok(#(k, v)) -> [#(k, v), ..acc]
    Error(_) -> acc
  }
})
```

#### Added `dotes`, an example note-taking CLI in `examples/dotes/`.

Demonstrates using all three slate table types together: a set for note
storage with `update_counter` for atomic ID generation, a bag for per-note
tags, and a duplicate bag for revision history. Shows how to open and close
multiple tables safely and use `slate.error_message` for user-facing errors.

#### Added `NotADetsFile` and `NeedsRepair` variants to `DetsError`.

`NotADetsFile` is returned when opening a file that exists but is not a valid
DETS file. `NeedsRepair` is returned when a file was not closed cleanly and
`NoRepair` was requested. Both were previously reported as
`UnexpectedError(...)` with an opaque string detail.


### Fixed

#### Path normalization now collapses `.` and `..` segments.

Paths like `./test.dets` and `../cwd/test.dets` that refer to the same file
now correctly resolve to a single table, avoiding spurious `AlreadyOpen`
errors and unnecessary table-name pool consumption. Symlinks are not resolved.

#### Improved error translation for known DETS error tuples.

`{no_such_table, _}` now maps to `TableDoesNotExist` instead of
`UnexpectedError`. `{not_a_dets_file, _}` and `{needs_repair, _}` now map to
the new dedicated `NotADetsFile` and `NeedsRepair` variants respectively.

## 0.1.0 - 2026-04-06


#### Added

##### Initial release of slate, a type-safe Gleam wrapper for Erlang DETS (Disk Erlang Term Storage).

### Table types

- **Set** (`slate/set`) — one value per key; insert overwrites
- **Bag** (`slate/bag`) — multiple distinct values per key; `insert` silently
  deduplicates, `insert_new` returns `Error(KeyAlreadyPresent)` for duplicates
- **Duplicate bag** (`slate/duplicate_bag`) — allows duplicate key-value pairs

### Operations

All three table types share a consistent API surface:

- `open`, `open_with`, `open_with_access` — open or create a table with configurable
  repair policy and access mode
- `close`, `sync` — flush writes and close, or flush without closing
- `with_table` — open a table within a callback, guaranteeing close afterward
  (including when the callback raises an exception)
- `insert`, `insert_new`, `insert_list` — write operations
- `lookup`, `member`, `to_list`, `fold`, `size` — read operations
- `delete_key`, `delete_object`, `delete_all` — delete operations
- `update_counter` — atomic integer increment (set tables only)
- `info` — file size and object count
- `is_dets_file` — check if a file is a valid DETS file

### Type safety

All table-opening functions require `key_decoder` and `value_decoder` parameters.
Data read from disk is validated against expected Gleam types at runtime. A
`DecodeErrors(List(decode.DecodeError))` variant on `DetsError` is returned when
stored data doesn't match the expected types.

```gleam
import gleam/dynamic/decode
import slate/set

let assert Ok(table) = set.open("cache.dets",
  key_decoder: decode.string, value_decoder: decode.int)
let assert Ok(42) = set.lookup(table, "hits")
```

### Error handling

All public functions return `Result` types. The `DetsError` type covers:
`NotFound`, `KeyAlreadyPresent`, `FileNotFound`, `AccessDenied`, `TypeMismatch`,
`AlreadyOpen`, `FileSizeLimitExceeded`, `TableDoesNotExist`, `DecodeErrors`,
and `UnexpectedError`.

### Configuration

- Repair policies: `AutoRepair`, `ForceRepair`, `NoRepair`
- Access modes: `ReadWrite`, `ReadOnly`

### Limitations

- Erlang target only
- 2 GB maximum file size per table
- Bounded table-name pool (4096 slots) — at most 4096 distinct tables can be
  open concurrently
- Disk I/O on every operation — not suitable for high-frequency reads
- Tables must be closed properly; use `with_table` to avoid leaking handles
