# dotes

A simple note-taking CLI built with [slate](https://github.com/tylerbutler/slate) — demonstrates the full slate API across all three table types.

## Running

Install the pinned tools, including Rebar3 for the Erlang HTTP dependencies,
then build Slate's native lock component from the repository root:

```sh
mise install
just native-build
cd examples/dotes
```

Run the commands below from `examples/dotes`. Dotes opens every table in an
exclusive session, so it requires the native component and a qualified local
filesystem. If either is unavailable, startup reports an error rather than
opening the files without locks.

### Interactive TUI

Launch the interactive terminal UI:

```sh
gleam run -m dotes/tui
```

> **Note:** The TUI requires Erlang/OTP 28+ (via [Shore](https://hex.pm/packages/shore)).

Navigate with arrow keys, press `n` to create notes, `Enter` to view details,
`e` to edit, `d` to delete, and `Ctrl+X` to exit.

The CLI and TUI show control characters in titles, bodies, history, and tags
as visible escapes such as `\x1b`. They keep newlines, tabs, and normal Unicode
unchanged. Stored text does not change. In TUI forms, a field with control
characters shows masked input and an escaped preview. You can edit and save
the original text without converting it to escape strings.

### Web App

Launch the web interface:

```sh
gleam run -m dotes/web
```

Then open [http://localhost:3000](http://localhost:3000) in your browser. Uses
[Lustre](https://hex.pm/packages/lustre) server components — the app runs on the
server with full DETS access and sends DOM patches to the browser over WebSocket.

Create and edit forms accept multiline note bodies. Titles remain single-line.
Editing a body preserves its other lines when you save and reopen the note.

The server accepts only `Host: localhost:3000` or `Host: 127.0.0.1:3000` on
all routes. WebSocket connections also require `Origin: http://localhost:3000`
or `Origin: http://127.0.0.1:3000`. A missing WebSocket Origin or an unlisted
Host or Origin receives HTTP 403 before a component starts. Mist rejects
requests without Host before routing. Other local ports are not trusted.
These checks block cross-site WebSocket access and DNS rebinding; they do not
authenticate local programs. Keep the server bound to localhost.

### CLI

From this directory:

```sh
gleam run -- <command>
```

Successful commands print to stdout and exit with status zero. Invalid note IDs,
store-open failures, command failures, and store-close failures print diagnostics
to stderr and exit with status one after cleanup. If a command and cleanup both
fail, dotes reports both errors. A failed tags or history read also returns
status one while keeping the readable note sections on stdout.

## CLI Commands

```sh
# Create a new note
gleam run -- create "Shopping List" "Milk, eggs, bread"

# Create a numeric title without editing note #1
gleam run -- create "1" "A note with a numeric title"

# Edit an existing note (archives the old body in history)
gleam run -- save 1 "Milk, eggs, bread, butter"

# List all notes
gleam run -- show

# Show a single note with tags and edit history
gleam run -- show 1

# Toggle a tag (adds if missing, removes if present)
gleam run -- tag 1 "groceries"

# Delete a note and all its tags/history
gleam run -- delete 1
```

Use `create "Title" "Body"` for every new note. It always treats the title as
text, including `"1"`.

The legacy `save <id-or-title> "Body"` command parses its first argument as an
integer. If parsing succeeds, it edits that note ID; if the ID does not exist,
it reports an error rather than creating a note. Otherwise, it creates a note
with that title. Shell quotes do not change this behavior: `save "1" "Body"`
edits note #1, while `save "Shopping List" "Body"` creates a note.

## How it uses slate

A note needs four kinds of data, and each kind fits a different table type.
dotes uses **four DETS tables**:

| Table | Type | Key → Value | Purpose |
|-------|------|-------------|---------|
| `counter.dets` | `Set(String, Int)` | `"next_id"` → `Int` | Auto-incrementing IDs via `update_counter` |
| `notes.dets` | `Set(Int, Note)` | note ID → `Note` | Primary note storage |
| `tags.dets` | `Bag(Int, String)` | note ID → tag strings | Multiple distinct tags per note |
| `history.dets` | `DuplicateBag(Int, Revision)` | note ID → revisions | Edit history that accumulates over time |

Follow one note through its life to see how the tables work together. `create`
takes a new ID from the counter and stores the body under it. A later `save`
moves the old body into the history and stores the new one. `tag` adds or
removes one tag in the bag. `delete` removes the note's tags and history, then
the note itself. Dotes preserves old bodies in the duplicate bag, but returns
history without a chronological or edit-order guarantee. Revision timestamps
have second precision, so edits within the same second can share a timestamp.
Sorting by timestamp cannot recover the order of those edits. An edit-order
guarantee would require a separate ordering key.

### slate API coverage

Each command uses only the functions that its step needs:

| Command | API functions used |
|---------|-------------------|
| `create` (or legacy `save` with a non-integer title) | `set.insert_new`, `set.update_counter` |
| `save` (edit) | `set.lookup`, `set.insert`, `duplicate_bag.insert` |
| `show` (list) | `set.fold_results` |
| `show` (one) | `set.lookup`, `bag.lookup`, `duplicate_bag.lookup` |
| `tag` | `set.lookup`, `bag.lookup`, `bag.insert`, `bag.delete_object` |
| `delete` | `set.member`, `set.delete_key`, `bag.delete_key`, `duplicate_bag.delete_key` |

Data is stored in a `.dotes/` directory in the current working directory.

### Ownership and failure handling

Four tables mean four files that must stay consistent with each other, so
dotes lets only one process change them. One dotes process owns a data
directory at a time. While the web app or TUI is
running, another CLI, TUI, or web process reports that the store is in use.
Close the running app before switching interfaces. Multiple browser clients
can use the same web process.

The store owner acquires exclusive sessions for all four tables and serializes
complete note operations. Concurrent edits retain each acknowledged body in the
current note or its history. Deletion removes tags and history before the note,
so a failed dependent deletion leaves the note available for a retry.

Startup unwinds earlier sessions if a later table cannot open. Shutdown attempts
cleanup for every session and reports failures. A cleanup failure can retain
ownership until the VM exits. Do not delete or replace `.slate.lock` sidecars
while a process can access the store.

These operations do not provide transactions or rollback. A failed operation
can have written some data; a process failure does not prove that a write failed.
Do not automatically repeat a write after an unknown outcome. Abrupt VM
termination can still leave files needing repair.

If tags or history cannot load, the interfaces keep readable note content and
successful sections visible and show an error for each failed section.

List screens keep only note IDs, titles, and creation times. The store projects
these summaries during its fold; the caller sorts them by ID after the owner
replies. Opening a detail view loads the full body through `get_detail`.
`list_notes` remains available for callers that need full notes and uses the
same caller-side sort.

If a note record cannot be decoded, the interfaces list the readable notes
and report how many records could not be read. CLI `show` writes that warning
to standard error and exits with status 1. An unreadable record is not an empty
store. If you know its ID, close the TUI or web app and run `dotes delete <id>`.
Deletion checks key membership without decoding the note, tags, or history.
Malformed records remain on disk until you delete them.

## Tests

Run `gleam test` from this directory after the native build. Tests use Unitest,
as the Slate library does. Keep the default sequential execution.
They cover independent-VM contention, concurrent mutations, failed startup and
cleanup, asynchronous results, and real loopback WebSocket connections.
Tests use isolated directories under `build/` and remove data and sidecars only
after the owning processes have stopped.

The tests also check how the interfaces handle work that arrives late or
fails. Both interfaces ignore repeat submissions of the same pending action
until the draft changes, the user navigates, or the result arrives. A later
intentional action or a retry after an error can still run.
A late operation result cannot replace a newer draft, request, or
screen, including a later visit to the same note. Both interfaces refresh
stored tags when a toggle replies, even if you have typed the next tag.
They clear the input only if its draft revision still matches the toggle.
Typing while the detail refresh is pending does not start another read.
The web server returns
HTTP 500 if the Lustre runtime is unavailable. If a WebSocket component cannot
start, it logs the failure and closes the connection. A failed frame send
stops the WebSocket and shuts down its component.
