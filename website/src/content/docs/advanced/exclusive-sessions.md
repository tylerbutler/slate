---
title: Exclusive sessions across processes
description: Serialize short DETS sessions between independent BEAM VMs.
---

Think of a CLI that caches package metadata in a DETS file. Each run of the
command is a separate BEAM VM, so two runs can open the file at the same time.
DETS does not coordinate between VMs, and simultaneous access can lose writes
or damage the file.

`with_exclusive_table` makes the runs take turns. Each session acquires an OS
lock, opens the current table, runs your callback, closes DETS, then releases
the lock. The helper returns `Ok(value)` only after close and release succeed:

```gleam
import gleam/dynamic/decode
import slate
import slate/exclusive
import slate/set

use table <- set.with_exclusive_table(
  path: "data/cache.dets",
  repair: slate.AutoRepair,
  access: slate.ReadWrite,
  wait: exclusive.WaitUpTo(1000),
  key_decoder: decode.string,
  value_decoder: decode.string,
)
set.insert(table, "package", "metadata")
```

Create the parent directory first. The same helper exists in `slate/bag` and
`slate/duplicate_bag`, with their own typed handles and lookup return types.

## Two sessions around network work

A cache miss means a network fetch, and a fetch can take seconds. If the CLI
holds the lock during the fetch, every other run waits for it. Split the work
into two short sessions instead:

1. Take a locked read session. Read cached entries, close DETS, and release
   ownership.
2. Fetch missing metadata without a table or lock.
3. Take a new locked write session. Insert fetched entries into the current
   table, close DETS, and release ownership.

Competing commands can now fetch in parallel and take turns only for storage
access. Another run can write to the table between your two sessions, so write
your new entries into the current table. Do not replace it with a snapshot from
step 1. Inserts for different keys then accumulate across sessions.

Inserts for the same key are different. Ordinary set inserts use
last-write-wins, so an older network response can replace newer data. If that
must not happen, keep the freshness check, the comparison, and the conditional
insert inside one callback. The same rule applies to any read-modify-write
sequence, such as a counter:

```gleam
import gleam/dynamic/decode
import gleam/result
import slate
import slate/exclusive
import slate/set

use table <- set.with_exclusive_table(
  path: "data/counters.dets",
  repair: slate.AutoRepair, access: slate.ReadWrite,
  wait: exclusive.WaitUpTo(1000),
  key_decoder: decode.string, value_decoder: decode.int,
)
let current = case set.lookup(table, "count") {
  Ok(value) -> Ok(value)
  Error(slate.NotFound) -> Ok(0)
  Error(error) -> Error(error)
}
use value <- result.try(current)
set.insert(table, "count", value + 1)
```

If ownership were released between the read and the write, two runs could
read the same count, and one increment would be lost.

## Acquisition waits and errors

While one run holds the lock, the others wait. The `wait` argument sets how
long. `Immediate` tries once. `WaitUpTo(milliseconds)` retries contention until one
monotonic deadline; zero means immediate and a negative value returns
`InvalidWait`. There is no infinite-wait option. Slate runs native filesystem
work on BEAM dirty I/O schedulers.

The wait bounds contention retries. OS filesystem calls and BEAM scheduling
can delay the result; it is not a hard wall-clock limit on a stalled syscall.
Slate retries at intervals of at most 20 ms. A late acquisition after the
deadline releases its lock without opening DETS.

Once Slate acquires ownership, the deadline does not limit open, repair, or the
callback, and does not expire the lock.

A cache is optional, so a CLI does not have to fail when the cache is busy.
This example matches the two contention errors, reports a warning, and lets
the command continue without the cached result:

```gleam
import gleam/io
import slate/exclusive

case session_result {
  Ok(value) -> Ok(value)
  Error(exclusive.AcquisitionFailed(exclusive.Busy)) -> {
    io.println("Cache busy; continuing without this cache result.")
    Error(exclusive.AcquisitionFailed(exclusive.Busy))
  }
  Error(exclusive.AcquisitionFailed(exclusive.TimedOut)) -> {
    io.println("Cache wait expired; continuing without this cache result.")
    Error(exclusive.AcquisitionFailed(exclusive.TimedOut))
  }
  Error(error) -> {
    io.println(exclusive.error_message(error))
    Error(error)
  }
}
```

These acquisition errors occur before DETS opens or the callback runs, so the
table is unchanged. Other acquisition failures include unsupported targets or
filesystems, missing native code, unsafe aliases, and OS errors. Slate does not
use an unlocked fallback for any of them.

Acquisition is only the first step that can fail. The callback returns `Result(a, slate.DetsError)`. The helper returns
`Result(a, exclusive.SessionError)`:

| Error | Meaning |
|-------|---------|
| `AcquisitionFailed(error)` | Ownership acquisition failed |
| `SessionFailed(OpenFailure(error))` | DETS open or repair failed |
| `SessionFailed(CallbackFailure(error))` | Callback returned a storage error |
| `CleanupFailed(primary, failures)` | Close, release, or guardian failure; retains any primary failure |

Use `exclusive.error_code` or `exclusive.error_message` for safe output.
Diagnostic paths and reasons belong in trusted logs. See
[error handling](/advanced/error-handling/#exclusive-session-errors).

## Caller death and cleanup recovery

A lock is only safe if it is released after DETS closes, even when the caller
fails. The callback runs in the original calling process. A separate guardian owns
the DETS open and monitors that caller. On callback return or exception, Slate
waits for cleanup. On caller death, the guardian closes DETS before releasing
ownership. Slate confirms that the underlying DETS server has stopped, not
just that one DETS user has closed.

If close fails, another DETS user keeps the server open, or the guardian dies,
Slate keeps the native lock unless it can confirm safe cleanup. Ownership can
remain until the VM exits. Treat `CleanupFailed` as a quarantine condition:
report the error and stop using that file in the surviving VM. Do not delete
the sidecar to recover it.

Callback exceptions retain their class, reason, and stacktrace. Slate re-raises
them after cleanup and logs cleanup failures. It also logs cleanup failures
when the caller dies, plus unexpected guardian termination. Logger reports
use `slate_exclusive_cleanup_failed` or `slate_exclusive_guardian_stopped` as
their `event` field.

VM exit or crash releases OS ownership without deleting the sidecar. The next
open may need DETS repair. `NoRepair` returns `NeedsRepair`;
`AutoRepair` attempts recovery under ownership. Back up a closed file before
repairing data you need to keep.

## Ownership restrictions

The lock is advisory: it protects the file only if every client asks for it.
Thus all clients of the shared file must use exclusive sessions, including readers
while writes can occur. Raw DETS, older Slate versions, and APIs that do not use
exclusive sessions ignore the advisory lock. Exclusive sessions reject an
already-open same-file table in the VM. They serialize sessions; they do not
permit simultaneous DETS access from independent VMs.

Keep the handle and all table work inside the callback. Do not reopen or
close the table yourself, save the handle, or pass it to work that outlives the
callback. Nested same-file sessions contend for ownership; they are not
reentrant. Different files use independent locks.

A callback error does not roll back earlier inserts. Exclusive sessions add
no transaction or power-loss guarantee. Repair can lose data.

## Paths, sidecars, and filesystem limits

Two runs must agree on which lock belongs to which file, even if they spell
the path differently. Slate resolves directory and file symlinks before choosing
`<resolved-data-path>.slate.lock` and passes the resolved path to DETS.
For a new file, the parent must exist. Relative, absolute, and supported
filesystem aliases use the same sidecar. Slate checks identity again under
ownership before opening DETS.

Unix exclusive sessions require UTF-8 VM filename encoding. Start the VM with
`+fnu` if needed. Latin-1 mode (`+fnl`) returns
`AcquisitionFailed(UnsupportedPlatform(detail))` before taking a lock or opening
DETS, for both read-only and read-write sessions. This restriction also applies
to ASCII paths: a symlink can resolve to a non-ASCII filename. Ordinary opens
are unchanged.

Existing data files must have one hard link. Slate rejects hard-linked data
files, dangling symlinks, and symlinked, hard-linked, or non-regular sidecars.
On Linux, Slate also rejects individual file mount points for data files and
sidecars. Mount a directory instead of mounting the DETS file itself. Slate
checks the opened file's filesystem and mount identity before accepting it.
The sidecar persists across sessions and repair. Its presence does not mean
an owner exists; the OS lock determines ownership.

Even with `access: slate.ReadOnly`, you need read and write permission on
`<resolved-data-path>.slate.lock`. If the sidecar does not exist, you also need
write permission on the parent directory to create it. `ReadOnly` limits writes
to the DETS table; Slate opens the sidecar for reading and writing in either
access mode. A readable DETS file alone is not enough. Sidecar permission
failures return `AcquisitionFailed(OsFailure(context))` before DETS opens.

Keep the namespace trusted and stable. Do not rename, replace, or remove data
paths or sidecars, or create new links while clients can start sessions.
Hostile concurrent namespace mutation is outside the support contract.

Use only the native release targets and allowed local filesystems listed below.

## Exclusive-session native component

Hex releases include the native files for these targets:

| OS | Architecture | Baseline | Allowed filesystems |
|----|--------------|----------|---------------------|
| Linux | x64, ARM64 | glibc 2.35+, kernel 5.8+ | Local ext2/3/4, tmpfs |
| macOS | x64, ARM64 | macOS 15+ | Local APFS |
| Windows | x64 | Windows Server 2022 / Windows 10+ with the MSVC runtime | Fixed-drive NTFS |

Release CI must pass independent-VM and package-loading proofs on all five
targets before publishing. The native component uses Rust standard-library
locks through Rustler, and it requires NIF ABI 2.17 (OTP 26+).

Unsupported platforms or filesystems return typed acquisition errors, and
Slate does not open the table without a lock. Musl Linux, network mounts,
FUSE, overlay filesystems, and other unqualified types are unsupported.

The lock coordinates processes on one host only, so use a local filesystem.
Sharing a network volume or a sidecar between hosts does not extend the
support contract. Keep the data directory
trusted and stable, and keep the sidecar beside the data file. tmpfs loses its
contents on host restart; use persistent storage for data you must retain.
On Linux, mount the containing directory rather than individual data or
sidecar files. Slate requires kernel mount-identity metadata and rejects
file mount points, including bind-mounted files.

### Source checkouts

A source checkout has no prebuilt native files, so you build them yourself.
Install Rust/Cargo 1.91 with your native linker, then run:

```sh
just native-build
```

The crate pins its Rust toolchain and dependencies under
`priv/slate_lock/source/`. The build copies the native library to
`priv/slate_lock/<target>/`. If you use an extracted Hex source package instead
of a checkout, run `escript priv/slate_lock/source/build.escript`.
Source builds need no Elixir runtime. Normal Hex consumers need no Rust compiler
and do not download native code at runtime.

### Erlang shipments and escripts

The native files must travel with your application when you deploy it.
`gleam export erlang-shipment` copies the application's `priv` directory.
Keep it in the shipment when you move or deploy the application.

`gleam export escript` does **not** include native files. Copy the target's
library from Slate's `priv/slate_lock/<target>/` and the native `licenses/`
directory to a companion directory:

```text
my-cli
slate_native/
  x86_64-linux-gnu/
    slate_lock.so
  licenses/
    THIRD_PARTY_NOTICES.txt
    manifest.json
    rust/
      ...
```

Copy the complete `licenses/` directory. The crate notice file contains full
license texts and attribution; the `rust/` directory contains separate Rust
runtime notices.

Use `slate_lock.so` for Linux/macOS or `slate_lock.dll` for Windows. For a CLI
that runs on more than one target, include each target directory. Slate finds
`slate_native` beside the script when you launch the script with an absolute
path. This lookup does not depend on later changes to the current working
directory. For example, on Unix:

```sh
escript "$(pwd)/my-cli"
```

Relative launches, such as `escript ./my-cli` or `escript bin/my-cli`, return
`NativeUnavailable` for exclusive sessions. Slate loads native code lazily and
cannot safely recover the launch directory after a cwd change. Use an absolute
script path, even if your application does not change its cwd.

Keep the script and companion directory together when you relocate them, and
keep both in a trusted installation directory. A missing or incompatible
library also returns `NativeUnavailable`. Other APIs remain usable because
only exclusive sessions load native code.

## Open and close overhead

Each session opens and closes DETS, so short sessions have a fixed cost. One
local Linux x64 measurement used OTP 27.3.4.13, a release native build,
local ext4 storage, and an existing set with 1,000 integer entries.
For 200 sequential, uncontended sessions with one lookup each, the shared
exclusive lifecycle took a median of 1.108 ms and a 95th percentile of
1.586 ms per session. The measurement included acquisition, DETS open,
lookup, close, and release, without Gleam decoder work.

These observations are not latency guarantees. File size, repair, pending
writes, storage, and contention can increase costs. Measure your workload
before choosing a long-lived owner service or another storage backend.
