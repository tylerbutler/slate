---
title: Limitations
description: Known limitations of DETS and slate.
---

slate wraps Erlang's [DETS](https://www.erlang.org/doc/apps/stdlib/dets.html).
DETS is simple because it does less than a database, and slate keeps most of
its limits. Each section below describes one limit and what to do when you
reach it. Use them to decide whether slate fits your storage needs.

## File size limit

DETS limits each table file to **2 GB**. You cannot configure this limit.
A write that would exceed it returns `Error(FileSizeLimitExceeded(context))`.

:::tip
If you need more than 2 GB of storage, split data across tables or use a
database such as SQLite or Postgres.
:::

## No `ordered_set` table type

Unlike Erlang's ETS (in-memory storage), DETS does not support `ordered_set` tables. Only `set`, `bag`, and `duplicate_bag` are available. Keys are stored in an unspecified order, so `to_list` and `fold` visit entries in an unspecified order too. To process keys in order, collect them and sort the result.

<a id="disk-io-on-every-operation"></a>

## Disk-backed performance

DETS stores data on disk, so performance depends on disk I/O, buffering, and
your workload. Buffering also means that a successful insert is not
necessarily on disk yet. Use `sync` to flush pending writes and `close` when
you finish with a table. Handle errors from both operations.

Disk access is the cost of persistence. For frequent reads with low latency,
load data into ETS at startup and use DETS only for persistence.

:::note
The related library [shelf](https://github.com/tylerbutler/shelf) provides
ETS tables backed by DETS. Reads use memory. Persistence still depends on
when writes reach disk.
:::

## Tables must be closed properly

DETS keeps recent writes in memory and saves them later, at the latest when
the table closes. VM or node termination and power loss can prevent a DETS table from closing properly.
Then pending writes may be lost, and the file may need repair on the next
open. Thus a file on disk does not guarantee that all writes survive a crash.

An individual Erlang process exit is less severe. DETS tracks processes that
open a table and normally closes it when the last user exits.
[`with_table`](/advanced/with-table/) also attempts to close the table after
its callback returns or raises. The helper cannot run cleanup after a forced
kill of the owning process. For longer-lived tables, call `close` yourself.

If a file does need repair, the repair policy selects what happens on open.
slate's default `AutoRepair` policy attempts repair when needed. `ForceRepair`
repairs even a properly closed file. `NoRepair` returns `NeedsRepair` when
repair is required. None of these policies guarantees full data recovery.

For this reason, back up a closed file before attempting repair. Keep primary
data files on persistent storage and maintain backups. Deleting or replacing
a DETS file loses the data in that file.

## Erlang target only

DETS is a BEAM feature. slate supports only Gleam's Erlang target.
It does not support the JavaScript target.

## Bounded table-name pool

slate names each open DETS table with an atom. The BEAM does not free atoms,
so a new atom for each path would grow the atom table without a limit.
Instead, slate reuses a pool of 4096 DETS table names. Thus up to 4096
distinct normalized paths can be open at once.
Closing a table releases its slot for reuse. If all slots are in use,
new opens for other paths return `TableNamePoolExhausted`.

## File aliases

On Unix, including macOS, ordinary `open*` and `with_table` calls within one
BEAM node share a DETS server for verified aliases of the same file. Slate
resolves file and directory symlinks before reducing `..` and compares device
and inode information for existing files. Case variants share a server when
the filesystem identifies them as the same file. Hard links are supported.
Slate serializes open admission through file creation and identity publication
so concurrent first opens through aliases cannot start separate Slate writers.
Opens of unrelated files also wait for this admission step.

Repair can replace the opened directory entry with a new file, leaving other
hard links on the older file. Slate retains both identities until the table
finishes closing. Opening an older hard link during that time returns
`AlreadyOpen(context)`. After closing, that link accesses the older file, not
the repaired data. Back up files before repair and use the repaired pathname
afterward. No stored-data migration is required, but code that compares
`file_path` strings must allow the shared table's filename.

This protection is node-local, not an OS lock. Keep paths and directory entries
stable while tables are open. Slate can discover a raw DETS table already open
through an alias, but cannot coordinate raw clients racing an open or close.
External renames, replacements, link changes, and independent VMs remain outside
the ordinary-open guarantee. A Unix filesystem that supplies no verified
nonzero inode returns an error rather than assuming two files are identical.

### Windows

**Hard-linked table files are unsupported on Windows.** Ordinary Windows opens
remain native-free and enabled, but OTP does not expose a verified file
identity. Slate does not detect or reject Windows hard links at runtime.
Concurrent access through hard-link aliases can start independent DETS writers
and lose acknowledged writes or damage the file, including during final close.
Remove hard-link aliases and use one stable absolute pathname for all callers.

Case variants and file or directory symlinks on Windows also remain
identity-unprotected; using them concurrently carries the same data-integrity
risk. Do not mix alias spellings. For independent VMs, use
[`with_exclusive_table`](/advanced/exclusive-sessions/) on a supported local
filesystem with a non-hard-linked data file and the required native component.

## Serialized access from multiple OS processes

Multiple Erlang processes within one BEAM node can share an unlocked table.
Independent VMs cannot. Unlocked `open*` and `with_table` APIs do not
coordinate with other OS processes, and simultaneous unlocked access can lose
writes or damage the file.

For this reason, independent VMs must use
[`with_exclusive_table`](/advanced/exclusive-sessions/) for every access to a
shared DETS file, including reads. The helper opens the current file under an
OS lock and closes DETS before releasing ownership. Competing commands take
turns; their DETS handles do not remain open between sessions.

The lock has its own requirements. Exclusive sessions require supported native
code and an
[allowed local filesystem](/advanced/exclusive-sessions/#exclusive-session-native-component).
Network, FUSE, and overlay mounts are unsupported. Keep the directory namespace
trusted and stable. Slate rejects hard-linked data and unsafe sidecars.
Do not delete or replace the persistent sidecar while clients can start
sessions.

The lock makes sessions take turns, but it adds no other guarantee. The
acquisition wait does not limit an acquired callback. Callback errors do not
undo writes, and locks add no power-loss guarantee. Unsafe cleanup can retain
ownership until VM exit; report `CleanupFailed` rather than deleting a lock
file.

## Validating DETS files

A DETS file needs no special name or extension, so a filename does not tell
you what a file contains. Use `slate.is_dets_file` to identify a DETS file
before opening it:

```gleam
import slate

let assert Ok(True) = slate.is_dets_file("data/cache.dets")
let assert Ok(False) = slate.is_dets_file("README.md")
```

Use this when scanning a directory for DETS files. A result of `Ok(True)`
does not guarantee file integrity, successful decoding, or safe access to
a user-provided path. Apply your application's path and access rules separately.

## Comparison with alternatives

If one of these limits rules out DETS, another BEAM storage option can fit
better. This table compares them:

<table class="slate-comparison" role="table">
  <caption class="sr-only">DETS compared with other BEAM storage options</caption>
  <thead role="rowgroup">
    <tr role="row">
      <th scope="col">Feature</th>
      <th scope="col">DETS (slate)</th>
      <th scope="col">ETS</th>
      <th scope="col">SQLite</th>
      <th scope="col">Mnesia</th>
    </tr>
  </thead>
  <tbody role="rowgroup">
    <tr role="row">
      <th scope="row" role="rowheader">Persistence</th>
      <td role="cell" data-label="DETS (slate)">Disk</td>
      <td role="cell" data-label="ETS">Memory only</td>
      <td role="cell" data-label="SQLite">Disk</td>
      <td role="cell" data-label="Mnesia">Memory or disk, depending on table configuration</td>
    </tr>
    <tr role="row">
      <th scope="row" role="rowheader">Maximum size</th>
      <td role="cell" data-label="DETS (slate)">2 GB per file</td>
      <td role="cell" data-label="ETS">RAM</td>
      <td role="cell" data-label="SQLite">Depends on configuration and storage</td>
      <td role="cell" data-label="Mnesia">Depends on table type, configuration, and storage</td>
    </tr>
    <tr role="row">
      <th scope="row" role="rowheader">Query capability</th>
      <td role="cell" data-label="DETS (slate)">Key lookup, fold</td>
      <td role="cell" data-label="ETS">Key lookup, match specs</td>
      <td role="cell" data-label="SQLite">Full SQL</td>
      <td role="cell" data-label="Mnesia">Match specs, QLC</td>
    </tr>
    <tr role="row">
      <th scope="row" role="rowheader">Ordered keys</th>
      <td role="cell" data-label="DETS (slate)">No</td>
      <td role="cell" data-label="ETS">Yes (<code>ordered_set</code>)</td>
      <td role="cell" data-label="SQLite">Yes</td>
      <td role="cell" data-label="Mnesia">Yes</td>
    </tr>
    <tr role="row">
      <th scope="row" role="rowheader">Storage engine</th>
      <td role="cell" data-label="DETS (slate)">Included in OTP</td>
      <td role="cell" data-label="ETS">Included in OTP</td>
      <td role="cell" data-label="SQLite">Separate library</td>
      <td role="cell" data-label="Mnesia">Included in OTP</td>
    </tr>
    <tr role="row">
      <th scope="row" role="rowheader">Performance</th>
      <td role="cell" data-label="DETS (slate)">Depends on disk I/O and workload</td>
      <td role="cell" data-label="ETS">In-memory reads</td>
      <td role="cell" data-label="SQLite">Depends on workload</td>
      <td role="cell" data-label="Mnesia">Depends on configuration and workload</td>
    </tr>
    <tr role="row">
      <th scope="row" role="rowheader">Concurrent processes</th>
      <td role="cell" data-label="DETS (slate)">Serialized exclusive sessions on one host</td>
      <td role="cell" data-label="ETS">Single node</td>
      <td role="cell" data-label="SQLite">Multiple</td>
      <td role="cell" data-label="Mnesia">Distributed</td>
    </tr>
  </tbody>
</table>
